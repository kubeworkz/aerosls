#!/usr/bin/env bash
# tests/app_import_kernel_check.sh — the A1b import verb's HOST gate: the
# refusals a boot cannot reach.
#
# ─── Why this gate exists ──────────────────────────────────────────────────
# tests/app_bundle_import_check.sh boots the ISO as it ships, so it sees only
# the refusals init happens to ask for (an uncovered address, AB_REFUSE_CAP).
# Two refusals cannot be asked for on that boot:
#
#   * A BAD DIGEST needs a bundle that fails verification, and the initrd
#     carries the one bundle that must keep working.
#   * AN OVER-QUOTA DESTINATION needs a destination that starts inside a MEM
#     cap and ends past it. init's destinations are sized to fit, and a live
#     probe for it would exist only for the test.
#   * AN OVER-QUOTA STORE needs a partition whose quota is already met by what
#     the store holds — a state two boots create, not one.
#
# They are decisions about bytes, ranges and accounting, so this gate builds
# the verb (kernel/app_import.c), the reader (kernel/app_bundle.c) and the
# store (kernel/env_storage.c, kernel/storage_quota.c) on the HOST with the
# kernel services they call stubbed: the serial writer, the caller's identity,
# the cap table, the newc lookup, the partition table and the NVMe device (a
# RAM disk). The kernel files are the real ones — nothing here reimplements
# them.
#
# ─── The invariants ────────────────────────────────────────────────────────
#   A. Preconditions: gcc and python3 run here and the A0 tool writes the
#      fixture. Missing one is exit 2 — not evaluated must never look like a
#      pass.
#   B. The fixture is ACCEPTED, and it is the shape the boot uses: manifest
#      236 + image 856.
#   C. A BAD DIGEST is refused by name (AB_REFUSE_DIGEST) and copies NOTHING:
#      both destinations still hold the test's canary. The kernel logs the
#      same name.
#   D. OVER QUOTA is refused both ways — a declared buffer one byte too small
#      (AB_REFUSE_ARGS) and a destination that starts inside a MEM cap and
#      ends past it (AB_REFUSE_CAP) — and copies nothing.
#   E. The rest of the gate: a destination below the view, a cap whose view
#      passes its object, and a cap without CAP_PERM_W are refused; a
#      4096-page view (LEN stored as 0) still covers, so init's own 16 MiB
#      budget cap cannot regress to covering nothing.
#   F. The accepting shape still copies all three parts and replies with
#      (manifest_len << 32) | image_len, plus the extent length.
#   G. A bad extent request is refused before any attach: a region that is not
#      a whole page (AB_REFUSE_ARGS) and a range past its cap (AB_REFUSE_CAP).
#   H. AN OVER-QUOTA ATTACH refuses before a byte is copied: the store's
#      persisted occupancy no longer fits the partition's quota, so the verb
#      returns AB_REFUSE_QUOTA, all three destinations still hold the canary,
#      and the store keeps its identity and its charged pages.
#
# ─── Where this runs ───────────────────────────────────────────────────────
# Host gate: needs gcc and python3, not QEMU. On this Windows host gcc lives in
# WSL; on a build host, plain `bash tests/app_import_kernel_check.sh`.
#
# Optional argument: the repository root to inspect.
#
# Exit: 0 all invariants hold, 1 one failed, 2 a precondition is missing.
set -u

ROOT="${1:-$(cd "$(dirname "$0")/.." && pwd)}"
cd "$ROOT" || { echo "ABORT: cannot enter $ROOT" >&2; exit 2; }
. "$ROOT/tests/usable_python.sh" || exit 2

TOOL="tools/app_bundle.py"
VERB="kernel/app_import.c"
READER="kernel/app_bundle.c"
RUNNER="tests/app_import_kernel_host_test.c"

fail() { echo "FAIL: $*" >&2; exit 1; }

# ─── A. Preconditions ──────────────────────────────────────────────────────
for f in "$TOOL" "$VERB" "$READER" "$RUNNER" kernel/sha256.c \
         kernel/env_storage.c kernel/storage_quota.c; do
    [ -f "$f" ] || { echo "ABORT: $f not found in $ROOT" >&2; exit 2; }
done
command -v gcc >/dev/null 2>&1 || {
    echo "ABORT: gcc is not on PATH, so the import verb cannot be built here." >&2
    echo "       Run this gate on the build host (WSL); see note P1." >&2
    exit 2; }
python3 -c 'import sys' >/dev/null 2>&1 || {
    echo "ABORT: python3 does not run here; the A0 writer cannot make the fixture." >&2
    exit 2; }

TMP="$(mktemp -d)" || { echo "ABORT: cannot create a temp dir" >&2; exit 2; }
trap 'rm -rf "$TMP"' EXIT

# ─── The fixture, written by A0's own tool ────────────────────────────────
# 236 bytes of manifest and 856 of image: the boot's own split, so a gate pass
# here says something about the boot. The manifest is not parsed by the verb,
# so its content only has to be a length.
python3 - "$TMP" <<'PY' || fail "A/fixture: could not build the parts"
import struct
import sys

tmp = sys.argv[1]

rec = bytearray((i * 7 + 11) & 0xFF for i in range(784))
struct.pack_into("<Q", rec, 0, 0x534C53454E564B31)
struct.pack_into("<I", rec, 8, 2)
struct.pack_into("<I", rec, 12, 784)
struct.pack_into("<I", rec, 32, 42)
struct.pack_into("<I", rec, 44, 3)
struct.pack_into("<I", rec, 48, 3)
struct.pack_into("<I", rec, 52, 4)
struct.pack_into("<Q", rec, 16, 7)
struct.pack_into("<I", rec, 24, 3)
struct.pack_into("<I", rec, 28, 1)
struct.pack_into("<I", rec, 36, 5)
for i in range(4):
    struct.pack_into("<I", rec, 56 + 4 * i, 100 + i)
struct.pack_into("<Q", rec, 72, 1130496)
struct.pack_into("<Q", rec, 80, 2048)
struct.pack_into("<I", rec, 88, 1048576)

open(tmp + "/record.bin", "wb").write(bytes(rec))
open(tmp + "/manifest.bin", "wb").write(bytes((i * 5 + 1) & 0xFF for i in range(236)))
open(tmp + "/image.bin", "wb").write(bytes((i * 13 + 3) & 0xFF for i in range(856)))
open(tmp + "/extent.bin", "wb").write(bytes((i * 29 + 17) & 0xFF for i in range(4096)))
PY

python3 "$TOOL" write --record "$TMP/record.bin" --payload "$TMP/image.bin" \
    --extent "$TMP/extent.bin" --manifest "$TMP/manifest.bin" \
    --out "$TMP/fixture.bundle" --name hello --app-version 0.1 --arch x86_64 \
    >/dev/null 2>"$TMP/w.err" \
    || fail "A/write: $(cat "$TMP/w.err")"

# ─── B. Build the verb + reader, and accept the fixture ──────────────────
EXE="$TMP/app_import_kernel_host_test"
gcc -no-pie -Wall -Wextra -Werror -std=c11 -I . -I kernel \
    -o "$EXE" "$RUNNER" "$VERB" "$READER" kernel/sha256.c \
    kernel/env_storage.c kernel/storage_quota.c 2>"$TMP/build.err" \
    || { echo "FAIL: B/build: $RUNNER + $VERB + env_storage do not compile:" >&2;
         cat "$TMP/build.err" >&2; exit 1; }

OUT="$TMP/run.out"
"$EXE" "$TMP/fixture.bundle" >"$OUT" 2>"$TMP/run.err" \
    || fail "B/run: $(cat "$TMP/run.err")"

want() {   # want <exact line> <why>
    grep -qxF "$1" "$OUT" || {
        echo "--- runner output ---" >&2; cat "$OUT" >&2; echo "--- end ---" >&2
        fail "$2"; }
}

want_prefix() {   # want_prefix <start of line> <why>  (lines that carry an address)
    grep -q "^$1" "$OUT" || {
        echo "--- runner output ---" >&2; cat "$OUT" >&2; echo "--- end ---" >&2
        fail "$2"; }
}

want "FIXTURE manifest=236 image=856 extent=4096" \
     "B/fixture: the runner did not read the expected 236 + 856 + 4096 split"

# ─── C. Bad digest: refused by name, nothing copied ──────────────────────
want "CASE bad-digest rc=-13 name=AB_REFUSE_DIGEST dest=untouched log=refused" \
     "C/bad-digest: a name byte flip did not produce AB_REFUSE_DIGEST with both buffers untouched"
want "KLOG bad-digest import refused: AB_REFUSE_DIGEST" \
     "C/log: the verb did not log the bad digest's name"

# ─── D. Over quota, both ways: refused by name, nothing copied ───────────
want "CASE quota-capacity rc=-14 name=AB_REFUSE_ARGS dest=untouched log=refused" \
     "D/capacity: a buffer one byte too small did not produce AB_REFUSE_ARGS"
want "KLOG quota-capacity import refused: AB_REFUSE_ARGS (manifest buffer 235 < 236)" \
     "D/log: the verb did not log the small buffer's size and the manifest's"
want "CASE quota-view-end rc=-17 name=AB_REFUSE_CAP dest=untouched log=refused" \
     "D/view-end: a destination starting inside a MEM cap and ending past it was not refused"
want_prefix "KLOG quota-view-end import refused: AB_REFUSE_CAP (manifest dst 0x" \
     "D/log: the verb did not log AB_REFUSE_CAP for the over-quota destination"

# ─── E. The remaining gates ──────────────────────────────────────────────
want "CASE below-view rc=-17 name=AB_REFUSE_CAP dest=untouched log=refused" \
     "E/below: a destination below the cap's view was not refused"
want "CASE view-overrun rc=-17 name=AB_REFUSE_CAP dest=untouched log=refused" \
     "E/stale: a cap whose view passes its object still covered a destination"
want "CASE wrap-len rc=ok name=AB_OK dest=changed log=staged" \
     "E/wrap: a 4096-page view (LEN stored as 0) did not cover its object"
want "CASE no-write rc=-17 name=AB_REFUSE_CAP dest=untouched log=refused" \
     "E/write: a MEM cap without CAP_PERM_W covered a destination"

# ─── G. The extent's own request gates ──────────────────────────────────
want "CASE extent-cap rc=-14 name=AB_REFUSE_ARGS dest=untouched log=refused" \
     "G/extent-cap: a region that is not a whole page did not produce AB_REFUSE_ARGS"
want_prefix "KLOG extent-cap import refused: AB_REFUSE_ARGS (extent region " \
     "G/log: the verb did not log the extent region's size"
want "CASE extent-view-end rc=-17 name=AB_REFUSE_CAP dest=untouched log=refused" \
     "G/extent-view-end: an extent destination past its cap was not refused"
want_prefix "KLOG extent-view-end import refused: AB_REFUSE_CAP (extent dst 0x" \
     "G/log: the verb did not log AB_REFUSE_CAP for the extent"

# ─── F. The accepting shape ──────────────────────────────────────────────
want "CASE covered rc=ok name=AB_OK dest=changed log=staged" \
     "F/covered: a destination inside a W cap was not imported"
want "REPLY covered manifest=236 image=856 extent=4096" \
     "F/reply: the reply is not (manifest_len << 32) | image_len + extent"

# ─── H. The over-quota attach: refused before a byte is copied ──────────
want "CASE quota-store rc=-18 name=AB_REFUSE_QUOTA dest=untouched log=refused" \
     "H/store: an attach the quota cannot cover was not refused AB_REFUSE_QUOTA with the destinations untouched"
want_prefix "KLOG quota-store import refused: AB_REFUSE_QUOTA (extent attach " \
     "H/log: the verb did not log the store's quota refusal"
want "STORE quota-store charged=1 base=kept" \
     "H/entry: the refused attach changed the store's charged pages or its base"

echo "A OK: fixture written by A0 (manifest 236 + image 856)"
echo "B OK: the verb and the reader build on the host and accept the fixture"
echo "C OK: a bad digest refuses by name (AB_REFUSE_DIGEST) and copies nothing"
echo "D OK: over quota refuses both ways — AB_REFUSE_ARGS and AB_REFUSE_CAP — and copies nothing"
echo "E OK: below-view, stale view, wrapping view and read-only cap all decided right"
echo "G OK: a bad extent region is refused (ARGS) and a range past its cap too (CAP)"
echo "F OK: the covered import copies all three parts and replies 236<<32 | 856 + 4096"
echo "H OK: an over-quota attach refuses before a byte is copied, store entry kept"
echo "app_import_kernel_check: OK (digest, capacity, view-end, view-start, stale view, wrap, rights, extent, store, accept)"
