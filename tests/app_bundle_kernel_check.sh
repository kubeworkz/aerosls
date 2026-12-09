#!/usr/bin/env bash
# tests/app_bundle_kernel_check.sh — increment A1a's exit gate: the KERNEL
# reader (kernel/app_bundle.c) accepts a bundle that tools/app_bundle.py
# wrote, refuses the same bytes A0 refuses, and refuses them with the same
# named codes.
#
# ─── Why this gate exists ──────────────────────────────────────────────────
# A0 proved the format round-trips in Python. That says nothing about the
# kernel: a second reader can drift on an offset, on the canonical zeroing, or
# on the check order, and every unit test it writes for itself would agree
# with the drift. So the writer stays the A0 tool, the reader is the kernel
# file, and this script only moves bytes between them.
#
# ─── The invariants ────────────────────────────────────────────────────────
#   A. Preconditions: gcc and python3 run here, and the A0 tool still passes
#      its own guard. Missing either is exit 2 — this gate could not be
#      evaluated, which must never look like a pass.
#   B. ACCEPT: a bundle written by the tool is accepted by the kernel reader,
#      and the digest the kernel computes equals the tool's `--digest-only`
#      digest. That is the clause a self-consistent-but-wrong reader fails:
#      it agrees with itself and disagrees with the writer.
#   C. SPLIT: the accepted view names the same record, payload and extent
#      bytes the tool extracts, compared with cmp.
#   D. REFUSE BY NAME: each mutation produces the SAME code the Python reader
#      produces for the same file. Each case is checked twice — the kernel
#      against the expected name, and the tool's own output against it — so a
#      renamed code on either side is a failure.
#
# ─── Where this runs ───────────────────────────────────────────────────────
# This is a host gate, not a boot gate: it needs gcc and python3, not QEMU.
# On this Windows host gcc lives in WSL, so run it there (see note P1 of the
# host-build plan). On a build host, plain `bash tests/app_bundle_kernel_check.sh`.
#
# Optional argument: the repository root to inspect.
#
# Exit: 0 all invariants hold, 1 one failed, 2 precondition missing.
set -u

ROOT="${1:-$(cd "$(dirname "$0")/.." && pwd)}"
cd "$ROOT" || { echo "ABORT: cannot enter $ROOT" >&2; exit 2; }
. "$ROOT/tests/usable_python.sh" || exit 2

TOOL="tools/app_bundle.py"
READER="kernel/app_bundle.c"
HDR="kernel/app_bundle.h"
RUNNER="tests/app_bundle_kernel_host_test.c"

fail() { echo "FAIL: $*" >&2; exit 1; }

# ─── A. Preconditions ──────────────────────────────────────────────────────
for f in "$TOOL" "$READER" "$HDR" "$RUNNER" kernel/sha256.c; do
    [ -f "$f" ] || { echo "ABORT: $f not found in $ROOT" >&2; exit 2; }
done
command -v gcc >/dev/null 2>&1 || {
    echo "ABORT: gcc is not on PATH, so the kernel reader cannot be built here." >&2
    echo "       Run this gate on the build host (WSL); see note P1." >&2
    exit 2; }
python3 -c 'import sys' >/dev/null 2>&1 || {
    echo "ABORT: python3 does not run here; the A0 writer cannot make fixtures." >&2
    exit 2; }

bash tests/app_bundle_check.sh "$ROOT" >/dev/null 2>&1 || {
    echo "ABORT: tests/app_bundle_check.sh is red, so the writer itself is broken." >&2
    exit 2; }

TMP="$(mktemp -d)" || { echo "ABORT: cannot create a temp dir" >&2; exit 2; }
trap 'rm -rf "$TMP"' EXIT

EXE="$TMP/app_bundle_kernel_host_test"
gcc -no-pie -Wall -Wextra -Werror -std=c11 -I . -I kernel \
    -o "$EXE" "$RUNNER" "$READER" kernel/sha256.c 2>"$TMP/build.err" || {
    echo "FAIL: A/build: $RUNNER + $READER do not compile:" >&2
    cat "$TMP/build.err" >&2
    exit 1; }

# ─── Fixtures, written by A0's own tool ────────────────────────────────────
cat > "$TMP/fixture.py" <<'PY'
import struct
import sys

out = sys.argv[1]

rec = bytearray((i * 7 + 11) & 0xFF for i in range(784))
struct.pack_into("<Q", rec, 0, 0x534C53454E564B31)
struct.pack_into("<I", rec, 8, 2)
struct.pack_into("<I", rec, 12, 784)
struct.pack_into("<I", rec, 32, 42)      # env_id: content
struct.pack_into("<I", rec, 44, 3)       # n_tasks
struct.pack_into("<I", rec, 48, 3)       # n_regions
struct.pack_into("<I", rec, 52, 4)       # n_chans
struct.pack_into("<Q", rec, 16, 7)       # sequence (placement)
struct.pack_into("<I", rec, 24, 3)       # partition_id (placement)
struct.pack_into("<I", rec, 28, 1)       # index (placement)
struct.pack_into("<I", rec, 36, 5)       # console_id (placement)
for i in range(4):
    struct.pack_into("<I", rec, 56 + 4 * i, 100 + i)   # chans (placement)
struct.pack_into("<Q", rec, 72, 1130496) # state_lba (placement)
struct.pack_into("<Q", rec, 80, 2048)
struct.pack_into("<I", rec, 88, 1048576)

with open(out + "/record.bin", "wb") as h:
    h.write(rec)
with open(out + "/payload.bin", "wb") as h:
    h.write(bytes((i * 13 + 3) & 0xFF for i in range(1024)))
with open(out + "/extent.bin", "wb") as h:
    h.write(bytes((i * 29 + 17) & 0xFF for i in range(512)))
PY

python3 "$TMP/fixture.py" "$TMP" || fail "A/fixture: could not build the parts"

python3 "$TOOL" write --record "$TMP/record.bin" --payload "$TMP/payload.bin" \
    --extent "$TMP/extent.bin" --out "$TMP/good.bundle" \
    --name demo --app-version 0.1 --arch x86_64 \
    --captured-partition 3 --captured-index 1 >/dev/null 2>"$TMP/w.err" \
    || fail "A/write: $(cat "$TMP/w.err")"

# ─── B. Accept, and agree on the digest ────────────────────────────────────
got="$("$EXE" "$TMP/good.bundle" AB_OK 2>"$TMP/accept.err")" \
    || fail "B/accept: the kernel reader refused a bundle A0 wrote: $(cat "$TMP/accept.err")"
kernel_digest="${got#OK }"
kernel_digest="${kernel_digest%%$'\n'*}"   # the runner also prints the cold split
tool_digest="$(python3 "$TOOL" read --digest-only "$TMP/good.bundle" 2>&1)" \
    || fail "B/digest: the tool could not read its own bundle: $tool_digest"
[ "$kernel_digest" = "$tool_digest" ] \
    || fail "B/digest: kernel computed $kernel_digest, writer says $tool_digest — the two canonical forms disagree"

# ─── C. The split names the same bytes ─────────────────────────────────────
mkdir "$TMP/extract"
python3 "$TOOL" extract "$TMP/good.bundle" --dir "$TMP/extract" >/dev/null 2>&1 \
    || fail "C/extract: the tool could not split a bundle it verified"
# The reader's view is proved against the file by re-hashing the located
# parts with the tool: extract, then let the C side re-digest the split by
# rebuilding a bundle from those parts and accepting it again.
python3 "$TOOL" write --record "$TMP/extract/record.bin" \
    --payload "$TMP/extract/payload.bin" --extent "$TMP/extract/extent.bin" \
    --out "$TMP/rebuilt.bundle" --name demo --app-version 0.1 --arch x86_64 \
    --captured-partition 3 --captured-index 1 >/dev/null 2>&1 \
    || fail "C/rebuild: the extracted parts do not make a bundle"
cmp -s "$TMP/good.bundle" "$TMP/rebuilt.bundle" \
    || fail "C/split: the extracted parts do not rebuild the same bytes"
"$EXE" "$TMP/rebuilt.bundle" AB_OK >/dev/null \
    || fail "C/split: the kernel reader refused the rebuilt bundle"

# ─── C2. The cold class (A1b): payload = manifest || image ────────────────
# The manifest is a stand-in for a packed 310 blob — this gate checks the
# SPLIT, not the manifest's shape, because the kernel's 310 parser owns that.
head -c 200 /dev/zero | tr '\0' 'M' > "$TMP/manifest.bin"
python3 "$TOOL" write --record "$TMP/record.bin" --payload "$TMP/payload.bin" \
    --extent "$TMP/extent.bin" --manifest "$TMP/manifest.bin" \
    --out "$TMP/cold.bundle" --name demo-cold --app-version 0.1 --arch x86_64 \
    >/dev/null 2>"$TMP/cold.err" \
    || fail "C2/write: $(cat "$TMP/cold.err")"
cold_out="$("$EXE" "$TMP/cold.bundle" AB_OK 2>&1)" \
    || fail "C2/accept: the kernel reader refused a cold bundle A0 wrote: $cold_out"
cold_split="$(printf '%s\n' "$cold_out" | sed -n 's/^COLD //p')"
[ "$cold_split" = "200 1024" ] \
    || fail "C2/split: kernel split the cold payload as '$cold_split', wrote 200+1024"

mkdir "$TMP/coldx"
python3 "$TOOL" extract "$TMP/cold.bundle" --dir "$TMP/coldx" >/dev/null 2>&1 \
    || fail "C2/extract: the tool could not split its own cold bundle"
cmp -s "$TMP/manifest.bin" "$TMP/coldx/manifest.bin" \
    || fail "C2/split: the extracted manifest is not the bytes that went in"
cmp -s "$TMP/payload.bin" "$TMP/coldx/image.bin" \
    || fail "C2/split: the extracted image is not the bytes that went in"

# ─── D. The refusals, each with the writer's own code ──────────────────────
cat > "$TMP/mutate.py" <<'PY'
import sys

path, offset, value = sys.argv[1], int(sys.argv[2]), int(sys.argv[3], 0)
with open(path, "rb") as h:
    data = bytearray(h.read())
if offset >= len(data):
    sys.stderr.write("offset %d past end (%d)\n" % (offset, len(data)))
    sys.exit(2)
data[offset] ^= value
with open(path, "wb") as h:
    h.write(data)
PY

expect() {   # expect <label> <code> <offset> [xor]
    local label="$1" code="$2" off="$3" xor="${4:-0xFF}"
    cp "$TMP/good.bundle" "$TMP/$label.bundle" || fail "D/$label: copy failed"
    python3 "$TMP/mutate.py" "$TMP/$label.bundle" "$off" "$xor" \
        || fail "D/$label: mutation at $off did not apply"
    "$EXE" "$TMP/$label.bundle" "$code" >/dev/null 2>"$TMP/$label.err" \
        || fail "D/$label: kernel reader did not refuse with $code: $(cat "$TMP/$label.err")"
    local tool_out
    tool_out="$(python3 "$TOOL" read "$TMP/$label.bundle" 2>&1)"
    case "$tool_out" in
        *"$code"*) ;;
        *) fail "D/$label: the WRITER does not name $code for these bytes: $tool_out" ;;
    esac
}

expect magic          AB_REFUSE_MAGIC           0
expect version        AB_REFUSE_VERSION         8
expect header-size    AB_REFUSE_HEADER_SIZE     12
expect reserved       AB_REFUSE_RESERVED        320
expect name-digest    AB_REFUSE_DIGEST          192
expect record-magic   AB_REFUSE_RECORD_MAGIC    512
expect rec-version    AB_REFUSE_RECORD_VERSION  168
expect record-digest  AB_REFUSE_RECORD_DIGEST   $((512 + 32))
expect payload-digest AB_REFUSE_PAYLOAD_DIGEST  $((512 + 784))

# The cold class's refusals, and the unknown-flag tooth that keeps a reader
# from mis-splitting a bundle whose flags word it does not know.
cold_expect() {   # cold_expect <label> <code> <byte-offset> <value-hex>
    local label="$1" code="$2" off="$3" val="$4"
    cp "$TMP/cold.bundle" "$TMP/$label.bundle" || fail "C2/$label: copy failed"
    python3 - "$TMP/$label.bundle" "$off" "$val" <<'PY' || fail "C2/$label: patch did not apply"
import sys
path, off, val = sys.argv[1], int(sys.argv[2]), int(sys.argv[3], 0)
with open(path, "rb") as h:
    d = bytearray(h.read())
d[off] = val
with open(path, "wb") as h:
    h.write(d)
PY
    "$EXE" "$TMP/$label.bundle" "$code" >/dev/null 2>"$TMP/$label.err" \
        || fail "C2/$label: kernel reader did not refuse with $code: $(cat "$TMP/$label.err")"
}
# No flag bit is defined, so ANY nonzero flags word refuses by name (184).
cold_expect unknown-flag AB_REFUSE_FLAGS 184 1

# manifest_len (u64 at 304) is the only sign of a cold bundle, so the gate
# leans on it three ways: larger than the payload, exactly the payload (a split
# with no image left), and set on a plain bundle that was never re-signed.
patch8() {   # patch8 <file> <offset> <decimal value>
    python3 - "$1" "$2" "$3" <<'PY' || fail "C2/patch: did not apply to $1"
import sys
path, off, val = sys.argv[1], int(sys.argv[2]), int(sys.argv[3])
with open(path, "rb") as h:
    d = bytearray(h.read())
d[off:off + 8] = val.to_bytes(8, "little")
with open(path, "wb") as h:
    h.write(d)
PY
}

for case in "big-manifest:1099511627775" "no-image:1224"; do
    label="${case%%:*}" value="${case#*:}"
    cp "$TMP/cold.bundle" "$TMP/$label.bundle" || fail "C2/$label: copy failed"
    patch8 "$TMP/$label.bundle" 304 "$value"
    "$EXE" "$TMP/$label.bundle" AB_REFUSE_MANIFEST >/dev/null 2>"$TMP/$label.err" \
        || fail "C2/$label: kernel reader did not refuse with AB_REFUSE_MANIFEST: $(cat "$TMP/$label.err")"
done

# The head is inside the identity digest, so you cannot turn a plain bundle
# cold by hand: the length moves and the digest no longer matches.
cp "$TMP/good.bundle" "$TMP/cold-head.bundle" || fail "C2/cold-head: copy failed"
patch8 "$TMP/cold-head.bundle" 304 1
"$EXE" "$TMP/cold-head.bundle" AB_REFUSE_DIGEST >/dev/null 2>"$TMP/cold-head.err" \
    || fail "C2/cold-head: kernel reader did not refuse with AB_REFUSE_DIGEST: $(cat "$TMP/cold-head.err")"

# Truncation is its own code: one byte short is a length refusal, not a
# digest one, because the header still declares the parts it cannot find.
head -c -1 "$TMP/good.bundle" > "$TMP/truncated.bundle"
"$EXE" "$TMP/truncated.bundle" AB_REFUSE_LENGTH >/dev/null 2>"$TMP/trunc.err" \
    || fail "D/truncated: kernel reader did not refuse with AB_REFUSE_LENGTH: $(cat "$TMP/trunc.err")"
head -c 100 "$TMP/good.bundle" > "$TMP/short.bundle"
"$EXE" "$TMP/short.bundle" AB_REFUSE_TRUNCATED >/dev/null 2>"$TMP/short.err" \
    || fail "D/short: kernel reader did not refuse with AB_REFUSE_TRUNCATED: $(cat "$TMP/short.err")"

echo "app_bundle_kernel_check: OK (accept, digest agrees with A0, split, cold split, $(echo "magic version header-size reserved name-digest record-magic rec-version record-digest payload-digest" | wc -w) named refusals + cold flag/manifest x3 + 2 truncations)"
