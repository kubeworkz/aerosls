#!/usr/bin/env bash
# tests/app_bundle_import_tooth_check.sh — A1d's negative half: the store-marker
# handshake must be what makes clause N green, not decoration.
#
# The boot gate's clause N requires init to write the marker only AFTER the
# app's first read of that offset, and the app's first read to come back zero.
# That order is a handshake: the sidecar sends MSG_STORE_READ when it serves
# the read, and init waits for it. This tooth builds the sidecar WITHOUT the
# notice (`AB_STORE_NOTICE_TOOTH=1`), so init's wait (the proof build's)
# times out, it writes the marker with its own "WITHOUT the read notice" line,
# and the app's first read sees the marker instead of zeros.
#
# What this script requires:
#   1. the gate exits 1 (red), and
#   2. the red is exactly `FAIL: N/order: init wrote the marker without the
#      app's read notice`, and
#   3. the rest of the run still worked (M OK, the app ran), so the red comes
#      from the missing notice and not from an unrelated breakage.
#
# The tooth is a PROOF build with the notice removed, so both switches go on:
#   AB_STORE_PROOF=1 AB_STORE_NOTICE_TOOTH=1 CARGO_INCREMENTAL=0 make selfhost-bootimage
#   make -B -j4 x86-iso && cp sls_operating_system.iso /tmp/app_bundle_import_tooth.iso
# Then, from the same tree, re-pack and rebuild WITHOUT either variable so the
# committed sidecars.cpio never carries the tooth:
#   CARGO_INCREMENTAL=0 make selfhost-bootimage && make -B -j4 x86-iso
#
# Usage: tests/app_bundle_import_tooth_check.sh [iso]
# Exit: 0 the tooth reddened the gate as named, 1 it did not, 2 a precondition
#       is missing.
#
# GUARD-KIND: runtime (needs the tooth-built ISO at /tmp/app_bundle_import_tooth.iso
# or the argument; a default gate run with no tooth ISO aborts as an owed skip).
set -u

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT" || { echo "ABORT: cannot enter $ROOT" >&2; exit 2; }

ISO="${1:-/tmp/app_bundle_import_tooth.iso}"
OUT="/tmp/app_bundle_import_tooth_gate.log"
EXPECT="FAIL: N/order: init wrote the marker without the app's read notice"

[ -f "$ISO" ] || {
    echo "ABORT: $ISO not found — build the tooth ISO (see this file's header)." >&2
    exit 2; }

echo "tooth: booting $ISO with the sidecar built without the store-read notice"
bash tests/app_bundle_import_check.sh "$ISO" >"$OUT" 2>&1
RC=$?

if [ "$RC" -ne 1 ]; then
    echo "FAIL: the gate exited $RC, not 1 — a missing read notice did not redden it" >&2
    tail -25 "$OUT" >&2
    exit 1
fi
if ! grep -qF "$EXPECT" "$OUT"; then
    echo "FAIL: the gate went red, but not with '$EXPECT'" >&2
    tail -25 "$OUT" >&2
    exit 1
fi
if ! grep -qF 'WITHOUT the read notice' "$OUT"; then
    echo "FAIL: init's unproven-order line is not in the gate output" >&2
    tail -25 "$OUT" >&2
    exit 1
fi
# The red must be the missing notice alone: the import, the store view, the
# app's run and its read of the extent all still have to hold. The gate prints
# its "OK" lines only when every clause passes, so these are read from the
# boot log the gate just made.
BOOT_LOG="/tmp/app_bundle_import_boot.log"
for pat in \
    '[APP] store view bytes=00100000' \
    '[hello] linux app: extent 112e4b6885a2bfdc' \
    '[hello] linux app: done'; do
    if ! grep -a -qF "$pat" "$BOOT_LOG"; then
        echo "FAIL: '$pat' is missing, so this red is not the handshake's" >&2
        tail -25 "$OUT" >&2
        exit 1
    fi
done

echo "OK: without the read notice clause N fails by name — the handshake is load-bearing"
