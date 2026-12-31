#!/usr/bin/env bash
# linux_epoll_probe_check.sh — E7 increment 52 live proof: eventfd is an
# epoll event source and epoll_pwait blocks with a deadline.
#
# Markers on serial (fixtures/e7_epoll_probe.S):
#   E7EP-START       the probe ran
#   E7EP-READY-OK    epoll_pwait returned the EPOLLIN event and data word
#   E7EP-TIMEOUT-OK  a 20 ms empty epoll_pwait returned 0
#   E7EP-SOCK-OK     the unix socketpair read end was ready in epoll
#   E7EP-PIPE-OK     the pipe read end was ready in epoll
#   E7EP-NEST-OK     the nested epoll instance reported the inner readiness
#   E7EP-SIGMASK-OK  epoll_pwait sigmask: EINVAL size, timed wait, mask restored
#   E7EP-OK          the exchange completed
#   E7EP-FAIL        absent on success
#
# Sidecar lines must show the eventfd/epoll crossings for e7.epoll.probe.0
# and the parked epoll wait:
#   [E7] linux: num=00000091 child=e7.epoll.probe.0 ok
#   [E7] linux: num=00000122 child=e7.epoll.probe.0 ok + payload
#   [E7] linux: num=00000119 child=e7.epoll.probe.0 wait (epoll)
#   [E7] linux: num=00000119 child=e7.epoll.probe.0 epoll wake
#   [E7] linux: num=0000000E child=e7.epoll.probe.0 ok + payload  (mask query)
#
# Usage: bash tests/linux_epoll_probe_check.sh
#   E7EP_LOG=path  keep the boot serial log there (default /tmp/linux_epoll_probe_boot.log)
set -uo pipefail
cd "$(dirname "$0")/.." || exit 2

fails=0
ok()  { echo "ok:   $*"; }
bad() { echo "FAIL: $*"; fails=$((fails + 1)); }

src_fails=0
sok()  { echo "ok:   $*"; }
sbad() { echo "FAIL: $*"; src_fails=$((src_fails + 1)); }

VFIX=user/sidecar/fixtures/e7_epoll_probe.S
VFLAT=user/sidecar/fixtures/e7_epoll_probe.flat

[ -s "$VFLAT" ] \
    && sok "$VFLAT is present and non-empty" \
    || sbad "$VFLAT is missing/empty (run fixtures/build_epoll_probe.sh)"
for marker in E7EP-START E7EP-READY-OK E7EP-TIMEOUT-OK E7EP-SOCK-OK E7EP-PIPE-OK E7EP-NEST-OK E7EP-SIGMASK-OK E7EP-OK E7EP-FAIL; do
    grep -qF "$marker" "$VFIX" \
        && sok "the fixture carries $marker" \
        || sbad "the fixture lost $marker"
done
grep -qF 'mov     $291, %eax' "$VFIX" \
    && sok "the fixture calls epoll_create1 (291)" \
    || sbad "the fixture lost epoll_create1 (291)"
grep -qF 'mov     $290, %eax' "$VFIX" \
    && sok "the fixture calls eventfd2 (290)" \
    || sbad "the fixture lost eventfd2 (290)"
grep -qF 'mov     $53, %eax' "$VFIX" \
    && sok "the fixture calls socketpair (53)" \
    || sbad "the fixture lost socketpair (53)"
grep -qF 'mov     $293, %eax' "$VFIX" \
    && sok "the fixture calls pipe2 (293)" \
    || sbad "the fixture lost pipe2 (293)"
grep -qF 'mov     $233, %eax' "$VFIX" \
    && sok "the fixture calls epoll_ctl (233)" \
    || sbad "the fixture lost epoll_ctl (233)"
grep -qF 'mov     $281, %eax' "$VFIX" \
    && sok "the fixture calls epoll_pwait (281)" \
    || sbad "the fixture lost epoll_pwait (281)"
grep -qF 'mov     $14, %eax' "$VFIX" \
    && sok "the fixture queries the signal mask with rt_sigprocmask (14)" \
    || sbad "the fixture lost rt_sigprocmask (14)"
grep -qF 'pub mod e7_epoll_probe;' user/sidecar/src/lib.rs \
    && sok "user/sidecar/src/lib.rs declares e7_epoll_probe" \
    || sbad "user/sidecar/src/lib.rs does not declare e7_epoll_probe"
grep -qF 'crate::e7_epoll_probe::spawn' user/sidecar/src/entry.rs \
    && sok "entry.rs spawns e7_epoll_probe" \
    || sbad "entry.rs no longer spawns e7_epoll_probe"

[ "$src_fails" -eq 0 ] || { echo "linux_epoll_probe_check: $src_fails source failure(s)"; exit 1; }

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
LOG_OUT="${E7EP_LOG:-/tmp/linux_epoll_probe_boot.log}"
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
    if grep -aqF 'E7EP-OK' "$LOG" 2>/dev/null; then saw=1; break; fi
    if ! kill -0 "$QPID" 2>/dev/null; then break; fi
    sleep 1
done

if [ "$saw" = 1 ]; then
    ok "the live boot reached E7EP-OK"
else
    qemu_err
    bad "timed out waiting for E7EP-OK"
    tail -50 "$LOG" 2>/dev/null | sed 's/^/      /'
fi

for marker in E7EP-START E7EP-READY-OK E7EP-TIMEOUT-OK E7EP-SOCK-OK E7EP-PIPE-OK E7EP-NEST-OK E7EP-SIGMASK-OK E7EP-OK; do
    grep -aqF "$marker" "$LOG" \
        && ok "serial carries $marker" \
        || bad "serial is missing $marker"
done
if grep -aqF 'E7EP-FAIL' "$LOG"; then
    bad "serial carries E7EP-FAIL"
else
    ok "no E7EP-FAIL on serial"
fi

grep -aqF '[E7] linux: num=00000122 child=e7.epoll.probe.0 ok' "$LOG" \
    && ok "sidecar logged eventfd2 (290/122)" \
    || bad "no eventfd2 line for e7.epoll.probe.0"
grep -aqF '[E7] linux: num=00000035 child=e7.epoll.probe.0 ok + payload' "$LOG" \
    && ok "sidecar logged socketpair (53/35) with its 8-byte payload" \
    || bad "no socketpair line for e7.epoll.probe.0"
grep -aqF '[E7] linux: num=00000125 child=e7.epoll.probe.0 ok + payload' "$LOG" \
    && ok "sidecar logged pipe2 (293/125) with its 8-byte payload" \
    || bad "no pipe2 line for e7.epoll.probe.0"
grep -aqF '[E7] linux: num=000000E9 child=e7.epoll.probe.0 ok' "$LOG" \
    && ok "sidecar logged epoll_ctl (233/E9) with its 12-byte input" \
    || bad "no epoll_ctl line for e7.epoll.probe.0"
grep -aqF '[E7] linux: num=00000119 child=e7.epoll.probe.0 ok + payload' "$LOG" \
    && ok "sidecar logged epoll_pwait (281/119) returning an event payload" \
    || bad "no epoll_pwait payload line for e7.epoll.probe.0"
grep -aqF '[E7] linux: num=00000119 child=e7.epoll.probe.0 wait (epoll)' "$LOG" \
    && ok "sidecar logged the parked blocking epoll wait" \
    || bad "no wait (epoll) line for e7.epoll.probe.0"
grep -aqF '[E7] linux: num=00000119 child=e7.epoll.probe.0 epoll wake' "$LOG" \
    && ok "sidecar logged the epoll wait wake on timeout" \
    || bad "no epoll wake line for e7.epoll.probe.0"
grep -aqF '[E7] linux: num=0000000E child=e7.epoll.probe.0 ok + payload' "$LOG" \
    && ok "sidecar logged the rt_sigprocmask (14/0E) mask query payload" \
    || bad "no rt_sigprocmask query line for e7.epoll.probe.0"
grep -aqF '[E7] linux sig syscall 281 refused before post: sigsetsize != 8' "$LOG" \
    && ok "kernel refused the foreign epoll_pwait sigsetsize before post" \
    || bad "no kernel sigsetsize refusal line for epoll_pwait"

kill ${QPID:-} 2>/dev/null
wait ${QPID:-} 2>/dev/null
kill ${CATPID:-} 2>/dev/null
wait ${CATPID:-} 2>/dev/null
cp "$LOG" "$LOG_OUT" 2>/dev/null && echo "boot log: $LOG_OUT" || true

if [ "$fails" -eq 0 ]; then
    echo "linux_epoll_probe_check: PASS"
    exit 0
fi
echo "linux_epoll_probe_check: $fails failure(s)"
exit 1
