#!/usr/bin/env bash
# linux_futex_probe_check.sh — E7 TG-1 I3's native futex live probe.
#
# The source half of I3 (op allowlist, deadline conversion, group/address
# keying, expiry) is pinned by tests/linux_futex_host_test.c. This is the LIVE
# half: boot the ordinary ISO, wait for the sidecar-spawned `e7.futex.probe.0`
# child, and assert that a parent really PARKED in FUTEX_WAIT_PRIVATE, that its
# cloned sibling's FUTEX_WAKE_PRIVATE returned 1 and resumed it with 0, that a
# 20 ms relative timeout returned ETIMEDOUT through the timer tick, that the
# child's exit(60) was thread-local, and that exit_group tore the group down
# exactly once.
#
# Markers on serial (fixtures/e7_futex_probe.S):
#   E7FX-START        the program ran
#   E7FX-WAIT-OK      the wait returned 0 and the child published wake=1
#   E7FX-TIMEOUT-OK   the relative timeout returned -ETIMEDOUT
#   E7FX-BITSET-TIMEOUT-OK  WAIT_BITSET refused bitset 0 (EINVAL) and answered
#                     ETIMEDOUT for monotonic and CLOCK_REALTIME past timespecs
#   E7FX-BITSET-OK    WAIT_BITSET parked; mismatched wake returned 0, matching woke
#   E7FX-REQUEUE-OK   CMP_REQUEUE mismatch EAGAIN, a parked waiter requeued and woken
#   E7FX-WAKE-OP-OK   WAKE_OP woke a parked waiter and updated the second word
#   E7FX-PI-OK        LOCK_PI/UNLOCK_PI/TRYLOCK_PI acquired, blocked, handed off
#   E7FX-OWNER-DIED-OK  a dying PI owner handed its word to the waiter with OWNER_DIED
#   E7FX-GETFS-OK     arch_prctl(ARCH_GET_FS) returned the set base and refused NULL
#   E7FX-WINSZ-OK     ioctl(TIOCGWINSZ) returned a zeroed winsize and refused an unserved request
#   E7FX-OK           the exchange completed
#   E7FX-FAIL         any refusal/mismatch (must be absent)
# Kernel lines:
#   [E7] clone: TID <tid> joins group <gid> (leader <gid>)
#   [E7] futex wait: TID <gid> group <gid> uaddr=0x... deadline=0 parked
#   [E7] futex wake: group <gid> uaddr=0x... woken=1
#   [E7] futex timeout: TID <gid> resumed with -ETIMEDOUT
#   [E7] futex bitset wait: TID <gid> group <gid> uaddr=0x... bitset=0x2 parked
#   [E7] futex bitset wake: group <gid> uaddr=0x... bitset=0x2 woken=1
#   [E7] thread exit: TID <ctid> group <gid> code=0
#   [E7] group exit: group <gid> (leader <gid>) torn down once   (exactly 1)
#
# The probe's group is identified by the clone line whose group also owns a
# futex-wait line: the I2 thread probe clones into a group with no futex use,
# so the two live probes cannot be confused even though both print clone lines.
#
# GUARD-KIND: runtime (needs the built ISO + QEMU + a serial pipe).
set -u
cd "$(dirname "$0")/.." || exit 1

# ─── Source half (runs even where the ISO/QEMU is unavailable) ───────────
src_fails=0
sok()  { echo "ok:   $1"; }
sbad() { echo "FAIL: $1"; src_fails=$((src_fails + 1)); }

[ -s user/sidecar/fixtures/e7_futex_probe.flat ] \
    && sok "the futex probe's flat payload is present" \
    || sbad "user/sidecar/fixtures/e7_futex_probe.flat is missing/empty"
if grep -qF 'E7FX-TIMEOUT-OK' user/sidecar/fixtures/e7_futex_probe.S 2>/dev/null && \
   grep -qF 'E7FX-BITSET-TIMEOUT-OK' user/sidecar/fixtures/e7_futex_probe.S && \
   grep -qF 'E7FX-BITSET-OK' user/sidecar/fixtures/e7_futex_probe.S &&    grep -qF 'E7FX-REQUEUE-OK' user/sidecar/fixtures/e7_futex_probe.S &&    grep -qF 'mov     $132, %esi' user/sidecar/fixtures/e7_futex_probe.S &&    grep -qF 'mov     $131, %esi' user/sidecar/fixtures/e7_futex_probe.S && grep -qF 'E7FX-WAKE-OP-OK' user/sidecar/fixtures/e7_futex_probe.S && grep -qF 'mov     $133, %esi' user/sidecar/fixtures/e7_futex_probe.S && grep -qF 'E7FX-PI-OK' user/sidecar/fixtures/e7_futex_probe.S && grep -qF 'mov     $134, %esi' user/sidecar/fixtures/e7_futex_probe.S && grep -qF 'mov     $136, %esi' user/sidecar/fixtures/e7_futex_probe.S && grep -qF 'E7FX-OWNER-DIED-OK' user/sidecar/fixtures/e7_futex_probe.S && grep -qF 'testl   $0x40000000, %eax' user/sidecar/fixtures/e7_futex_probe.S && grep -qF 'E7FX-GETFS-OK' user/sidecar/fixtures/e7_futex_probe.S && grep -qF 'mov     $0x1003, %edi' user/sidecar/fixtures/e7_futex_probe.S && grep -qF 'E7FX-WINSZ-OK' user/sidecar/fixtures/e7_futex_probe.S && grep -qF 'mov     $0x5413, %esi' user/sidecar/fixtures/e7_futex_probe.S && grep -qF 'LINUX_TIOCGWINSZ' kernel/linux_abi.h && grep -qF 'LINUX_WINSIZE_BYTES' kernel/linux_abi.c; then
    sok "the fixture carries the timeout, bitset and requeue markers"
else
    sbad "the fixture lost E7FX-TIMEOUT-OK, E7FX-BITSET-TIMEOUT-OK or E7FX-BITSET-OK"
fi
if grep -qF 'LINUX_FUTEX_OP_WAIT_BITSET' kernel/linux_futex.h && \
   grep -qF 'linux_futex_deadline_abs' kernel/linux_futex.c && \
   grep -qF 'linux_futex_wake_collect_bitset' kernel/linux_futex.c && \
   grep -qF 'linux_futex_wake_threads_bitset' kernel/syscall_dispatch.c && \
   grep -qF 'LINUX_FUTEX_OP_WAKE_BITSET' kernel/syscall_dispatch.c && \
   grep -qF 'linux_futex_deadline_abs' kernel/syscall_dispatch.c && \
   grep -qF 'linux_futex_wait_enqueue_bitset' kernel/process.c &&    grep -qF 'LINUX_FUTEX_OP_CMP_REQUEUE' kernel/syscall_dispatch.c &&    grep -qF 'linux_futex_requeue_collect' kernel/linux_futex.c &&    grep -qF 'linux_futex_requeue_threads' kernel/process.c && grep -qF 'LINUX_FUTEX_OP_WAKE_OP' kernel/linux_futex.c && grep -qF 'linux_futex_wake_op_word' kernel/syscall_dispatch.c && grep -qF 'linux_futex_wake_op_threads' kernel/process.c && grep -qF 'LINUX_FUTEX_OP_LOCK_PI' kernel/linux_futex.c && grep -qF 'linux_futex_pi_lock' kernel/syscall_dispatch.c && grep -qF 'linux_futex_pi_unlock' kernel/process.c && grep -qF 'linux_futex_pi_owner_died' kernel/process.c && grep -qF 'OWNER_DIED_BIT' kernel/process.c && grep -qF 'linux_arch_prctl_is_get_fs' kernel/syscall_dispatch.c && grep -qF 'linux_arch_prctl_is_get_fs' kernel/linux_abi.c; then
    sok "the kernel carries the WAIT_BITSET/WAKE_BITSET allowlist, absolute deadline, bitset table, requeue ops and dispatch"
else
    sbad "a kernel bitset-futex symbol is missing"
fi
grep -qF 'pub mod e7_futex_probe;' user/sidecar/src/lib.rs \
    && sok "the sidecar declares the futex-probe module" \
    || sbad "user/sidecar/src/lib.rs does not declare e7_futex_probe"
grep -qF 'crate::e7_futex_probe::spawn' user/sidecar/src/entry.rs \
    && sok "the sidecar boot spawns the futex probe through the real create" \
    || sbad "entry.rs no longer spawns e7_futex_probe"
grep -qF 'LSC_FUTEX' kernel/linux_abi.c \
    && sok "futex (202) has a real ABI table row" \
    || sbad "kernel/linux_abi.c no longer classifies futex"
grep -qF 'linux_futex_block' kernel/syscall_dispatch.c \
    && sok "the dispatcher routes futex to the kernel-local block path" \
    || sbad "syscall_dispatch.c no longer calls linux_futex_block"
grep -qF 'linux_futex_deadline_tick' kernel/timer.c \
    && sok "the timer ISR expires futex waiters" \
    || sbad "timer.c no longer calls linux_futex_deadline_tick"
[ -s tests/linux_futex_host_test.c ] \
    && sok "the futex host test is present" \
    || sbad "tests/linux_futex_host_test.c is missing"

[ "$src_fails" -eq 0 ] || { echo "linux_futex_probe_check: $src_fails source failure(s)"; exit 1; }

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

# Wait for the probe's last positive marker (or a dead QEMU / timeout).
saw=0
for _ in $(seq 1 600); do
    if grep -aqF 'E7FX-OK' "$LOG" 2>/dev/null; then saw=1; break; fi
    if ! kill -0 "$QPID" 2>/dev/null; then break; fi
    sleep 1
done

# The parent prints OK and then asks for exit_group; the teardown line is the
# sidecar's reply, so it lands after the marker. Identify THIS probe's group
# as the clone line whose group also has a futex-wait line.
gid=""
ctid=""
while IFS= read -r line; do
    g="$(printf '%s\n' "$line" | sed -n 's/.*TID \([0-9][0-9]*\) joins group \([0-9][0-9]*\).*/\2/p')"
    t="$(printf '%s\n' "$line" | sed -n 's/.*TID \([0-9][0-9]*\) joins group \([0-9][0-9]*\).*/\1/p')"
    [ -n "$g" ] || continue
    if grep -aqE "\[E7\] futex wait: TID $g group $g [^]]*deadline=[1-9][0-9]* parked" "$LOG" 2>/dev/null; then
        gid="$g"
        ctid="$t"
        break
    fi
done < <(grep -aF '[E7] clone: TID ' "$LOG" 2>/dev/null)

if [ -n "$gid" ]; then
    for _ in $(seq 1 120); do
        if grep -aqF "[E7] group exit: group $gid " "$LOG" 2>/dev/null; then break; fi
        if ! kill -0 "$QPID" 2>/dev/null; then break; fi
        sleep 1
    done
fi

fails=0
ok()  { echo "ok:   $1"; }
bad() { echo "FAIL: $1"; fails=$((fails + 1)); }

[ "$saw" -eq 1 ] || {
    echo "FAIL: the futex probe did not reach E7FX-OK in 600s"
    qemu_err
    tail -50 "$LOG" 2>/dev/null | sed 's/^/      /'
    cp "$LOG" "${E7FX_LOG:-/tmp/linux_futex_probe_boot.log}" 2>/dev/null && \
        echo "      boot log kept at ${E7FX_LOG:-/tmp/linux_futex_probe_boot.log}"
    exit 1
}

grep -aqF 'E7FX-START' "$LOG" \
    && ok "the futex probe printed its start marker" \
    || bad "E7FX-START is missing"
grep -aqF 'E7FX-WAIT-OK' "$LOG" \
    && ok "the parent's FUTEX_WAIT returned 0 after a real wake" \
    || bad "E7FX-WAIT-OK is missing"
grep -aqF 'E7FX-TIMEOUT-OK' "$LOG" \
    && ok "the 20 ms relative FUTEX_WAIT returned ETIMEDOUT" \
    || bad "E7FX-TIMEOUT-OK is missing"
grep -aqF 'E7FX-BITSET-TIMEOUT-OK' "$LOG" \
    && ok "WAIT_BITSET refused bitset 0 and returned ETIMEDOUT for past absolute timespecs" \
    || bad "E7FX-BITSET-TIMEOUT-OK is missing"
grep -aqF 'E7FX-BITSET-OK' "$LOG" \
    && ok "WAIT_BITSET parked, ignored a mismatched bitset wake and resumed on the matching one" \
    || bad "E7FX-BITSET-OK is missing"
grep -aqF 'E7FX-REQUEUE-OK' "$LOG" \
    && ok "CMP_REQUEUE refused a mismatched word, requeued a parked waiter and woke it on the destination" \
    || bad "E7FX-REQUEUE-OK is missing"
grep -aqF 'E7FX-WAKE-OP-OK' "$LOG" \
    && ok "WAKE_OP woke a parked waiter on uaddr and wrote uaddr2" \
    || bad "E7FX-WAKE-OP-OK is missing"
grep -aqF 'E7FX-PI-OK' "$LOG" \
    && ok "LOCK_PI acquired, contended, handed off and TRYLOCK_PI re-acquired" \
    || bad "E7FX-PI-OK is missing"
grep -aqF 'E7FX-OWNER-DIED-OK' "$LOG" \
    && ok "a dying PI owner handed its word to the parked waiter with OWNER_DIED" \
    || bad "E7FX-OWNER-DIED-OK is missing"
grep -aqF 'E7FX-OK' "$LOG" \
    && ok "the probe completed its whole exchange" \
    || bad "E7FX-OK is missing"
if grep -aqF 'E7FX-FAIL' "$LOG"; then
    bad "the probe reported E7FX-FAIL"
else
    ok "no E7FX-FAIL marker"
fi

if [ -n "$gid" ]; then
    ok "the futex probe's group is $gid (clone TID $ctid)"
    grep -aqF "[E7] futex wait: TID $gid group $gid " "$LOG" \
        && ok "the parent parked under the group's key" \
        || bad "no parked futex wait for the parent's TID $gid"
    grep -aqF "[E7] futex wake: group $gid " "$LOG" \
        && ok "the sibling's wake ran against that group" \
        || bad "no futex wake line for group $gid"
    grep -aqF "[E7] futex wake: group $gid " "$LOG" && grep -aqF 'woken=1' "$LOG" \
        && ok "a wake resumed exactly one waiter" \
        || bad "no woken=1 futex wake line"
    grep -aqF "[E7] futex timeout: TID $gid " "$LOG" \
        && ok "the timed waiter was resumed with -ETIMEDOUT" \
        || bad "no futex timeout line for TID $gid"
    grep -aqF "[E7] futex bitset wait: TID $gid group $gid " "$LOG" \
        && ok "the parent parked in WAIT_BITSET_PRIVATE under the group's key" \
        || bad "no bitset futex wait line for TID $gid"
    grep -aqF "[E7] futex bitset wake: group $gid " "$LOG" && \
        grep -aqF 'bitset=0x2 woken=1' "$LOG" \
        && ok "the matching WAKE_BITSET_PRIVATE (0x2) resumed exactly one waiter" \
        || bad "no bitset=0x2 woken=1 futex bitset wake line for group $gid"
    grep -aqF "[E7] futex requeue: group $gid " "$LOG" && \
        grep -aqF 'nr_wake=0 nr_requeue=1 woken=0 requeued=1' "$LOG" \
        && ok "CMP_REQUEUE_PRIVATE moved one parked waiter and answered 1" \
        || bad "no nr_wake=0 nr_requeue=1 woken=0 requeued=1 futex requeue line for group $gid"
    grep -aqF "[E7] futex wake_op: group $gid " "$LOG" && \
        grep -aqF 'newval=0x4d nr_wake=0 nr_wake2=0 woken=0' "$LOG" \
        && ok "WAKE_OP SET 77 ran on the second word with no waiters" \
        || bad "no WAKE_OP SET 77 log line for group $gid"
    grep -aqF "[E7] futex pi unlock: group $gid " "$LOG" && \
        grep -aqF 'handoff=1' "$LOG" && grep -aqF 'EDEADLK' "$LOG" \
        && ok "an UNLOCK_PI handed the word to the parked PI waiter and a self relock answered EDEADLK" \
        || bad "no handoff=1 UNLOCK_PI line or EDEADLK line for group $gid"
    grep -aqF "[E7] futex pi owner died: group $gid " "$LOG" && \
        grep -aqF 'owner=' "$LOG" && grep -aqF 'next=' "$LOG" \
        && ok "an exiting PI owner handed the word to the next waiter (owner died line)" \
        || bad "no futex pi owner died line for group $gid"
grep -aqF 'E7FX-GETFS-OK' "$LOG" \
    && ok "ARCH_GET_FS wrote the set fs_base back and refused NULL with -EFAULT" \
    || bad "E7FX-GETFS-OK is missing"
grep -aqE "\[E7\] arch_prctl GET_FS: TID [0-9]+ base=0x[0-9a-f]+" "$LOG" && \
    grep -aqE "\[E7\] arch_prctl GET_FS: TID [0-9]+ NULL pointer refused \(EFAULT\)" "$LOG" \
    && ok "the kernel logged both ARCH_GET_FS lines for the probe" \
    || bad "the kernel's ARCH_GET_FS base or NULL-refusal line is missing"
grep -aqF 'E7FX-WINSZ-OK' "$LOG" \
    && ok "ioctl(TIOCGWINSZ) wrote a zeroed 8-byte winsize and refused an unserved request with EINVAL" \
    || bad "E7FX-WINSZ-OK is missing"
    grep -aqF "[E7] thread exit: TID $ctid " "$LOG" \
        && ok "exit(60) logged the child TID $ctid as a thread-local exit" \
        || bad "no thread-exit line for the cloned TID $ctid"
    group_exits="$(grep -acF "[E7] group exit: group $gid " "$LOG")"
    [ "$group_exits" -eq 1 ] \
        && ok "the group was torn down exactly once (one group-exit line)" \
        || bad "expected exactly one group-exit line for group $gid, saw $group_exits"
else
    bad "no futex-probe clone line (clone never created the sibling)"
fi

echo ""
echo "linux_futex_probe_check: $fails failure(s)"
if [ "$fails" -ne 0 ] || [ -n "${E7FX_LOG:-}" ]; then
    cp "$LOG" "${E7FX_LOG:-/tmp/linux_futex_probe_boot.log}" 2>/dev/null && \
        echo "boot log kept at ${E7FX_LOG:-/tmp/linux_futex_probe_boot.log}"
fi
[ "$fails" -eq 0 ]
