#!/usr/bin/env bash
# tests/app_bundle_check.sh — increment A0's exit gate: round-trip a
# record+payload fixture byte-for-byte, and require a version or digest
# mismatch to be refused by name.
#
# ─── Why a guard and not a host test ───────────────────────────────────────
# The subject is a FORMAT: a 512-byte header, the canonical form the identity
# digest is taken over, and four named refusals. None of that needs a kernel,
# a compiler or a boot — which is exactly why the bundle plan makes A0 its own
# increment (§6): it is the one step verifiable on a host with no toolchain.
# tools/app_bundle.py is the writer; this guard is the reader that does not
# trust it, driving the CLI as a black box so the tool cannot grade itself.
#
# ─── The invariants ────────────────────────────────────────────────────────
#   A. The tool, the header it pins and a working python3 exist (else exit 2:
#      the guard could not be evaluated at all). The tool imports stdlib only,
#      because it must run on CI's verify job and a fresh build host before
#      anything is installed.
#   B. The PIN holds: `pin` re-walks struct EnvCkptRecord in
#      kernel/env_ckpt.h — field order, C alignment, array bounds from the
#      header's own #defines — and refuses if any placement offset, count,
#      magic or version disagrees with the tool's table. This is the clause
#      that catches a field inserted in the middle of the record: nothing in
#      either language's compiler checks a Python offset table.
#   C. Round-trip: a fixture record, payload and extent come back
#      byte-for-byte, and the recomputed digest matches.
#   D. The canonical form excludes placement, not content: two bundles whose
#      records differ ONLY in §4's re-keyed facts (sequence, partition, index,
#      console, chans, state_lba) and whose headers differ only in captured
#      provenance digest IDENTICALLY. If this fails, the digest records where
#      a bundle sits rather than what it contains.
#   E. Refusals are named and specific: a flipped payload byte, a non-placement
#      record field, a bundle-version bump, a record-version bump, a truncated
#      file, a broken magic and an inconsistent length each produce their own
#      code — not just a non-zero exit.
#
# ─── Teeth ─────────────────────────────────────────────────────────────────
# tests/app_bundle_smoke.sh mutates a copy of the tool and the header once per
# invariant and requires this guard to go red on that clause, then requires it
# green on the untouched tree.
#
# Optional argument: the repository root to inspect (the smoke's hermetic seam;
# every real caller passes nothing and gets this script's own parent).
#
# Exit: 0 all invariants hold, 1 one failed, 2 precondition missing.
set -u

ROOT="${1:-$(cd "$(dirname "$0")/.." && pwd)}"
cd "$ROOT" || { echo "ABORT: cannot enter $ROOT" >&2; exit 2; }
. "$ROOT/tests/usable_python.sh" || exit 2

TOOL="tools/app_bundle.py"
HDR="kernel/env_ckpt.h"

fail() { echo "FAIL: $*" >&2; exit 1; }

# ─── A. What this guard reads exists ───────────────────────────────────────
[ -f "$TOOL" ] || { echo "ABORT: $TOOL not found in $ROOT" >&2; exit 2; }
[ -f "$HDR" ] || { echo "ABORT: $HDR not found in $ROOT" >&2; exit 2; }
python3 -c 'import sys' >/dev/null 2>&1 || {
    echo "ABORT: python3 does not run here; the bundle format cannot be checked." >&2
    exit 2
}

# A2. Stdlib only. The allowlist is the point: this must run before anything
# is installed, so a third-party import is a broken build host, not a feature.
ALLOWED="argparse hashlib os re struct sys tempfile"
imports="$(sed -n 's/^[[:space:]]*\(import\|from\)[[:space:]]\+\([A-Za-z_][A-Za-z0-9_]*\).*/\2/p' "$TOOL")"
for module in $imports; do
    hit=""
    for allowed in $ALLOWED; do
        [ "$module" = "$allowed" ] && hit=1
    done
    [ -n "$hit" ] || fail "A/stdlib: $TOOL imports '$module', which is not stdlib allowlisted ($ALLOWED)"
done

TMP="$(mktemp -d)" || { echo "ABORT: cannot create a temp dir" >&2; exit 2; }
trap 'rm -rf "$TMP"' EXIT

# ─── B. The pin ────────────────────────────────────────────────────────────
out="$(python3 "$TOOL" pin --root "$ROOT" 2>&1)"
rc=$?
if [ "$rc" -ne 0 ]; then
    fail "B/pin: the record layout in $HDR and the tool's table disagree: $out"
fi

# ─── C. Round-trip ─────────────────────────────────────────────────────────
# Deterministic fixtures: a structurally valid EnvCkptRecord (magic, version,
# size, then a byte pattern under the fields), a payload and an extent that
# are nothing but pattern, so a byte that moves is a byte the guard sees.
cat > "$TMP/fixture.py" <<'PY'
import struct
import sys

out, variant = sys.argv[1], sys.argv[2]

rec = bytearray((i * 7 + 11) & 0xFF for i in range(784))
struct.pack_into("<Q", rec, 0, 0x534C53454E564B31)   # ENV_CKPT_REC_MAGIC
struct.pack_into("<I", rec, 8, 2)                    # ENV_CKPT_REC_VERSION
struct.pack_into("<I", rec, 12, 784)                 # sizeof(EnvCkptRecord)
struct.pack_into("<I", rec, 44, 3)                   # n_tasks
struct.pack_into("<I", rec, 48, 3)                   # n_regions
struct.pack_into("<I", rec, 52, 4)                   # n_chans

seq, part, idx, console, chan0, lba = 7, 3, 1, 5, 100, 1130496
if variant == "b":
    # Differ ONLY in §4's placement facts: everything the digest must ignore.
    seq, part, idx, console, chan0, lba = 9, 4, 2, 7, 200, 999999

struct.pack_into("<Q", rec, 16, seq)
struct.pack_into("<I", rec, 24, part)
struct.pack_into("<I", rec, 28, idx)
struct.pack_into("<I", rec, 36, console)
for i in range(4):
    struct.pack_into("<I", rec, 56 + 4 * i, chan0 + i)
struct.pack_into("<Q", rec, 72, lba)
struct.pack_into("<Q", rec, 80, 2048)
struct.pack_into("<I", rec, 88, 1048576)
struct.pack_into("<I", rec, 32, 42)                  # env_id: CONTENT, not placement

with open(out + "/record-" + variant + ".bin", "wb") as handle:
    handle.write(rec)

payload = bytes((i * 13 + 3) & 0xFF for i in range(1024))
with open(out + "/payload.bin", "wb") as handle:
    handle.write(payload)

extent = bytes((i * 29 + 17) & 0xFF for i in range(512))
with open(out + "/extent.bin", "wb") as handle:
    handle.write(extent)
PY

python3 "$TMP/fixture.py" "$TMP" a || fail "C/fixture: could not build the fixture"

python3 "$TOOL" write --record "$TMP/record-a.bin" --payload "$TMP/payload.bin" \
    --extent "$TMP/extent.bin" --out "$TMP/bundle-a.bin" \
    --name demo --app-version 0.1 --arch x86_64 \
    --captured-partition 3 --captured-index 1 >/dev/null 2>"$TMP/write.err" \
    || fail "C/write: $(cat "$TMP/write.err")"

python3 "$TOOL" read "$TMP/bundle-a.bin" >/dev/null 2>"$TMP/read.err" \
    || fail "C/read: an untouched bundle was refused: $(cat "$TMP/read.err")"

mkdir "$TMP/extract"
python3 "$TOOL" extract "$TMP/bundle-a.bin" --dir "$TMP/extract" >/dev/null 2>&1 \
    || fail "C/extract: a verified bundle could not be split"
for part in record-a:record payload:payload extent:extent; do
    src="$TMP/${part%%:*}.bin"
    [ "${part%%:*}" = "record-a" ] && src="$TMP/record-a.bin"
    dst="$TMP/extract/${part##*:}.bin"
    cmp -s "$src" "$dst" || fail "C/round-trip: ${part##*:} did not come back byte-for-byte"
done

# ─── D. Placement is not identity ──────────────────────────────────────────
python3 "$TMP/fixture.py" "$TMP" b || fail "D/fixture: could not build variant b"
python3 "$TOOL" write --record "$TMP/record-b.bin" --payload "$TMP/payload.bin" \
    --extent "$TMP/extent.bin" --out "$TMP/bundle-b.bin" \
    --name demo --app-version 0.1 --arch x86_64 \
    --captured-partition 4 --captured-index 2 >/dev/null 2>"$TMP/writeb.err" \
    || fail "D/write: $(cat "$TMP/writeb.err")"

digest_a="$(python3 "$TOOL" read --digest-only "$TMP/bundle-a.bin" 2>&1)" \
    || fail "D/digest: $(echo "$digest_a" | tail -1)"
digest_b="$(python3 "$TOOL" read --digest-only "$TMP/bundle-b.bin" 2>&1)" \
    || fail "D/digest: $(echo "$digest_b" | tail -1)"
[ "$digest_a" = "$digest_b" ] \
    || fail "D/placement: bundles differing only in placement facts digest differently ($digest_a vs $digest_b) — the canonical form is recording placement"

# ─── E. Named refusals ─────────────────────────────────────────────────────
cat > "$TMP/mutate.py" <<'PY'
import sys

path, offset, value = sys.argv[1], int(sys.argv[2]), int(sys.argv[3], 0)
with open(path, "rb") as handle:
    data = bytearray(handle.read())
if offset >= len(data):
    sys.stderr.write("offset %d past end (%d bytes)\n" % (offset, len(data)))
    sys.exit(2)
data[offset] ^= value
with open(path, "wb") as handle:
    handle.write(data)
PY

# expect_refusal <label> <expected-code> <bundle>
expect_refusal() {
    out="$(python3 "$TOOL" read "$3" 2>&1)"
    rc=$?
    [ "$rc" -eq 1 ] || fail "E/$1: expected a refusal (exit 1), got exit $rc: $out"
    case "$out" in
        *"$2"*) ;;
        *) fail "E/$1: expected $2, got: $out" ;;
    esac
}

# The header is 512 bytes and the record 784, so the payload's first byte is
# at 1296; flipping 512 would edit the record's magic instead.
cp "$TMP/bundle-a.bin" "$TMP/flip-payload.bin"
python3 "$TMP/mutate.py" "$TMP/flip-payload.bin" 1296 0xFF \
    || fail "E/mutation: payload flip did not apply"
# Per-part digests are checked before the whole: an import must be able to
# name the part that is wrong, so this is the PART refusal, not the bundle one.
expect_refusal "payload byte" AB_REFUSE_PAYLOAD_DIGEST "$TMP/flip-payload.bin"

# A header field no part digest covers (the app name) can only be caught by
# the bundle digest, which is the identity refusal.
cp "$TMP/bundle-a.bin" "$TMP/flip-name.bin"
python3 "$TMP/mutate.py" "$TMP/flip-name.bin" 192 0xFF \
    || fail "E/mutation: name flip did not apply"
expect_refusal "header content" AB_REFUSE_DIGEST "$TMP/flip-name.bin"

cp "$TMP/bundle-a.bin" "$TMP/flip-record.bin"
# env_id at record offset 32: content, so the record keeps its placement
# digest and still must be refused.
python3 "$TMP/mutate.py" "$TMP/flip-record.bin" $((512 + 32)) 0xFF \
    || fail "E/mutation: record flip did not apply"
expect_refusal "record content" AB_REFUSE_RECORD_DIGEST "$TMP/flip-record.bin"

cp "$TMP/bundle-a.bin" "$TMP/version.bin"
python3 "$TMP/mutate.py" "$TMP/version.bin" 8 0x01 \
    || fail "E/mutation: version flip did not apply"
expect_refusal "bundle version" AB_REFUSE_VERSION "$TMP/version.bin"

cp "$TMP/bundle-a.bin" "$TMP/rec-version.bin"
python3 "$TMP/mutate.py" "$TMP/rec-version.bin" 168 0x01 \
    || fail "E/mutation: record-version flip did not apply"
expect_refusal "record version" AB_REFUSE_RECORD_VERSION "$TMP/rec-version.bin"

cp "$TMP/bundle-a.bin" "$TMP/truncated.bin"
python3 - "$TMP/truncated.bin" <<'PY' || fail "E/mutation: truncation did not apply"
import sys
with open(sys.argv[1], "rb") as handle:
    data = handle.read()
with open(sys.argv[1], "wb") as handle:
    handle.write(data[:-1])
PY
expect_refusal "truncated" AB_REFUSE_LENGTH "$TMP/truncated.bin"

cp "$TMP/bundle-a.bin" "$TMP/magic.bin"
python3 "$TMP/mutate.py" "$TMP/magic.bin" 0 0xFF \
    || fail "E/mutation: magic flip did not apply"
expect_refusal "magic" AB_REFUSE_MAGIC "$TMP/magic.bin"

# ─── F. A2's input: the warm bundle ────────────────────────────────────────
# The warm class — a full record with the bundle mark, plus the payload — is
# what A2's import gate reads. Its host test round-trips it and requires a bad
# digest or version to be refused by name. It lives in its own file because it
# drives the tool as a MODULE, which this guard cannot do as a black box.
if [ ! -f "$ROOT/tests/app_bundle_warm_host_test.py" ]; then
    fail "F/warm: tests/app_bundle_warm_host_test.py is missing — the warm bundle has no host test"
fi
if ! out="$(python3 "$ROOT/tests/app_bundle_warm_host_test.py" --root "$ROOT" 2>&1)"; then
    printf '%s\n' "$out" | grep -E '^(FAIL|ABORT)' | sed 's/^/      /' >&2
    fail "F/warm: the warm bundle host test failed (bad digest or version not refused by name, or a part did not round-trip)"
fi

echo "app_bundle_check: OK (pin, round-trip, canonical form, warm bundle, 7 named refusals)"
