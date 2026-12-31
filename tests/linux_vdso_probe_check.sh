#!/usr/bin/env bash
# linux_vdso_probe_check.sh — E7 increment 49 live proof: no vDSO.
#
# Markers on serial (fixtures/e7_vdso_probe.S):
#   E7VD-START     the probe ran
#   E7VD-AUX-OK    AT_SYSINFO_EHDR (33) was absent from the initial auxv
#   E7VD-CLOCK-OK  clock_gettime REALTIME/MONOTONIC and gettimeofday returned
#                  the pinned epoch / nonzero monotonic replies
#   E7VD-FAIL      absent on success
#
# The sidecar must ALSO log the two real syscall crossings for THIS child:
#   [E7] linux: num=000000E4 child=e7.vdso.probe.0 ok + payload
#   [E7] linux: num=00000060 child=e7.vdso.probe.0 ok + payload
# Those lines prove the clock reads crossed the Linux trap seam; a vDSO or a
# local shortcut would leave them missing.
#
# Usage: bash tests/linux_vdso_probe_check.sh
#   E7VD_LOG=path  keep the boot serial log there (default /tmp/linux_vdso_probe_boot.log)
set -uo pipefail
cd "$(dirname "$0")/.." || exit 2

fails=0
ok()  { echo "ok:   $*"; }
bad() { echo "FAIL: $*"; fails=$((fails + 1)); }

src_fails=0
sok()  { echo "ok:   $*"; }
sbad() { echo "FAIL: $*"; src_fails=$((src_fails + 1)); }

VFIX=user/sidecar/fixtures/e7_vdso_probe.S
VFLAT=user/sidecar/fixtures/e7_vdso_probe.flat

# ─── Source half ──────────────────────────────────────────────────────────
[ -s "$VFLAT" ] \
    && sok "$VFLAT is present and non-empty" \
    || sbad "$VFLAT is missing/empty (run fixtures/build_vdso_probe.sh)"
for marker in E7VD-START E7VD-AUX-OK E7VD-CLOCK-OK E7VD-FAIL; do
    grep -qF "$marker" "$VFIX" \
        && sok "the fixture carries $marker" \
        || sbad "the fixture lost $marker"
done
grep -qF 'cmp     $33, %rax' "$VFIX" \
    && sok "the fixture tests auxv type 33 (AT_SYSINFO_EHDR) for presence" \
    || sbad "the fixture no longer tests AT_SYSINFO_EHDR (33)"
grep -qF 'mov     $228, %eax' "$VFIX" \
    && sok "the fixture traps clock_gettime (228)" \
    || sbad "the fixture lost clock_gettime (228)"
grep -qF 'mov     $96, %eax' "$VFIX" \
    && sok "the fixture traps gettimeofday (96)" \
    || sbad "the fixture lost gettimeofday (96)"
grep -qF 'pub mod e7_vdso_probe;' user/sidecar/src/lib.rs \
    && sok "user/sidecar/src/lib.rs declares e7_vdso_probe" \
    || sbad "user/sidecar/src/lib.rs does not declare e7_vdso_probe"
grep -qF 'crate::e7_vdso_probe::spawn' user/sidecar/src/entry.rs \
    && sok "entry.rs spawns e7_vdso_probe" \
    || sbad "entry.rs no longer spawns e7_vdso_probe"

[ "$src_fails" -eq 0 ] || { echo "linux_vdso_probe_check: $src_fails source failure(s)"; exit 1; }

. tests/live_iso.inc || {
    echo "ABORT: tests/live_iso.inc missing — cannot refresh sls_operating_system.iso." >&2
    exit 2
}
ensure_fresh_iso "$(pwd)"
_iso_rc=$?
[ "$_iso_rc" -eq 0 ] || exit "$_iso_rc"

W="$(mktemp -d)"
SER="$W/serial"
IMG="$W/disk.img"
LOG="$W/boot.log"
LOG_OUT="${E7VD_LOG:-/tmp/linux_vdso_probe_boot.log}"
qemu-img create -f raw "$IMG" 10G >/dev/null 2>&1
mkfifo "$SER.in" "$SER.out" 2>/dev/null || true
cat "$SER.out" > "$LOG" &
CATPID=$!

ACCEL="${QEMU_ACCEL:-}"
if [ -z "$ACCEL" ]; then
    if [ -e /dev/kvm ] && [ -r /dev/kvm ]; then
        ACCEL="-accel kvm"
    else
        ACCEL="-accel tcg,thread=multi"
    fi
fi

qemu_err() { [ -s "$W/qemu.err" ] && sed 's/^/      qemu: /' "$W/qemu.err" >&2; }

qemu-system-x86_64 -cdrom sls_operating_system.iso \
    -drive id=disk,file="$IMG",if=none,format=raw \
    -device nvme,drive=disk,serial=slsdev0 \
    -netdev user,id=net0 \
    -device e1000,netdev=net0,mac=52:54:00:12:34:01 \
    -display none -m 4G -smp 4 -boot d -no-reboot \
    $ACCEL \
    -serial pipe:"$SER" 2>"$W/qemu.err" &
QPID=$!

cleanup() { kill ${QPID:-} 2>/dev/null; kill ${CATPID:-} 2>/dev/null; rm -rf ${W:-}; }
trap cleanup EXIT
trap 'cleanup; exit 1' TERM INT

saw=0
for _ in $(seq 1 600); do
    if grep -aqF 'E7VD-CLOCK-OK' "$LOG" 2>/dev/null; then saw=1; break; fi
    if ! kill -0 "$QPID" 2>/dev/null; then break; fi
    sleep 1
done

if [ "$saw" = 1 ]; then
    ok "the live boot reached E7VD-CLOCK-OK"
else
    qemu_err
    bad "timed out waiting for E7VD-CLOCK-OK"
fi

for marker in E7VD-START E7VD-AUX-OK E7VD-CLOCK-OK; do
    grep -aqF "$marker" "$LOG" \
        && ok "serial carries $marker" \
        || bad "serial is missing $marker"
done
if grep -aqF 'E7VD-FAIL' "$LOG"; then
    bad "serial carries E7VD-FAIL (an auxv/clock check failed)"
else
    ok "no E7VD-FAIL on serial"
fi

grep -aqF '[E7] linux: num=000000E4 child=e7.vdso.probe.0 ok + payload' "$LOG" \
    && ok "sidecar logged the real clock_gettime (228/E4) crossing for e7.vdso.probe.0" \
    || bad "no sidecar clock_gettime line for e7.vdso.probe.0"
grep -aqF '[E7] linux: num=00000060 child=e7.vdso.probe.0 ok + payload' "$LOG" \
    && ok "sidecar logged the real gettimeofday (96/60) crossing for e7.vdso.probe.0" \
    || bad "no sidecar gettimeofday line for e7.vdso.probe.0"

kill ${QPID:-} 2>/dev/null
wait ${QPID:-} 2>/dev/null
kill ${CATPID:-} 2>/dev/null
wait ${CATPID:-} 2>/dev/null
cp "$LOG" "$LOG_OUT" 2>/dev/null && echo "boot log: $LOG_OUT" || true

if [ "$fails" -eq 0 ]; then
    echo "linux_vdso_probe_check: PASS"
    exit 0
fi
echo "linux_vdso_probe_check: $fails failure(s)"
exit 1
