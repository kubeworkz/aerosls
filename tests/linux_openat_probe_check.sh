#!/usr/bin/env bash
# linux_openat_probe_check.sh — E7 TG-1 I4's native openat live probe.
#
# The source half of I4 (the 257 ABI row, the args[1] path plan, the pair a
# cloned thread forwards on) is pinned by the host tests. This is the LIVE
# half: boot the ordinary ISO, wait for the sidecar-spawned `e7.openat.probe.0`
# child, and assert that its CLONED SIBLING — never the leader — forwarded
# openat(257, AT_FDCWD, "/", O_RDONLY|O_DIRECTORY) and got a real fd, that the
# same sibling's close(3) returned 0, that the sidecar registered the CHILD's
# own channel pair (P1-A), that the child exited thread-locally and that
# exit_group tore the group down exactly once.
#
# Markers on serial (fixtures/e7_openat_probe.S):
#   E7OA-START      the program ran
#   E7OA-OPEN-OK    the sibling's openat returned fd >= 3
#   E7OA-CLOSE-OK   the sibling's close of that fd returned 0
#   E7OA-OK         the exchange completed
#   E7OA-FAIL       any refusal/mismatch (must be absent)
# Kernel lines:
#   [E7] clone: TID <ctid> joins group <gid> (leader <gid>)
#   [E7] linux: num=4C545031 child=e7.openat.probe.0 tid=<ctid> pair registered
#   [E7] thread exit: TID <ctid> group <gid> code=0
#   [E7] group exit: group <gid> (leader <gid>) torn down once   (exactly 1)
#
# This probe's group is identified by the SIDECAR's `pair registered` line
# naming `e7.openat.probe.0`: P1-A mints one channel pair per thread at clone
# and the kernel announces it on the child's TID, so that line names both this
# environment and the cloned sibling. The retired group forward lease used to
# serve as that anchor; it is gone (P1-A) and nothing replaces it, because two
# threads no longer contend for one reply. A missing registration line for the
# child while E7OA-OK is present is a REGRESSION, not a pass: it means the
# sibling fell back to the group's pair (the kernel logs the DEGRADED line in
# that case), which is exactly the serialization P1-A removed.
#
# GUARD-KIND: runtime (needs the built ISO + QEMU + a serial pipe).
set -u
cd "$(dirname "$0")/.." || exit 1

# ─── Source half (runs even where the ISO/QEMU is unavailable) ───────────
src_fails=0
sok()  { echo "ok:   $1"; }
sbad() { echo "FAIL: $1"; src_fails=$((src_fails + 1)); }

[ -s user/sidecar/fixtures/e7_openat_probe.flat ] \
    && sok "the openat probe's flat payload is present" \
    || sbad "user/sidecar/fixtures/e7_openat_probe.flat is missing/empty"
grep -qF 'E7OA-OPEN-OK' user/sidecar/fixtures/e7_openat_probe.S 2>/dev/null \
    && sok "the fixture carries the open marker" \
    || sbad "the fixture no longer carries E7OA-OPEN-OK"
grep -qF 'pub mod e7_openat_probe;' user/sidecar/src/lib.rs \
    && sok "the sidecar declares the openat-probe module" \
    || sbad "user/sidecar/src/lib.rs does not declare e7_openat_probe"
grep -qF 'crate::e7_openat_probe::spawn' user/sidecar/src/entry.rs \
    && sok "the sidecar boot spawns the openat probe through the real create" \
    || sbad "entry.rs no longer spawns e7_openat_probe"
grep -qE '\{ *257, *LSC_FD,' kernel/linux_abi.c \
    && sok "openat (257) has a real ABI table row" \
    || sbad "kernel/linux_abi.c has no { 257, LSC_FD } row"
grep -qF 'LINUX_OPENAT' kernel/linux_abi.c \
    && sok "the path plan knows openat" \
    || sbad "kernel/linux_abi.c no longer names LINUX_OPENAT"

# P1-A: the forward is posted on the FORWARDING THREAD's own pair. The single
# resolution point both the park/resume and the post use must be reachable
# from the dispatcher, or a cloned sibling would already be back on a shared
# pair. The lease that used to sit between the two is retired, and its absence
# is pinned here: a fence that reappears would serialise the child behind its
# leader again even with the per-thread pair minted.
grep -qF 'cap_linux_find_channels(cur->pid, &ch_w, &ch_r)' kernel/syscall_dispatch.c \
    && sok "the dispatcher resolves the forwarding thread's own channel pair" \
    || sbad "syscall_dispatch.c no longer resolves the forwarder's pair through cap_linux_find_channels"
if grep -qF 'linux_group_fwd_' kernel/syscall_dispatch.c; then
    sbad "syscall_dispatch.c names the retired group forward lease again"
else
    sok "no group-wide forward lease in the dispatcher (P1-A: one pair per thread)"
fi
grep -qF 'proc_table[pi].linux_pair_owned &&' kernel/cap.c \
    && sok "pair resolution prefers the thread's own slots over the leader's" \
    || sbad "kernel/cap.c no longer prefers a cloned thread's own pair"
grep -qF 'num == LINUX_THREAD_PAIR_TAG' user/sidecar/src/linux.rs \
    && sok "the sidecar registers a thread's announced pair (the live anchor's source)" \
    || sbad "user/sidecar/src/linux.rs no longer registers LINUX_THREAD_PAIR_TAG"

grep -qF 'LINUX_OPENAT' user/sidecar/src/linux.rs \
    && sok "the sidecar serves openat" \
    || sbad "user/sidecar/src/linux.rs no longer serves openat"
grep -qF 'proc_group_cap_owner' kernel/chan.c \
    && sok "channel slot resolution is group-aware for cloned siblings" \
    || sbad "kernel/chan.c no longer resolves a member to its group's cap table"
grep -qF 'per_cpu_data[0].kernel_rsp' kernel/process.c \
    && sok "process_find_current uses the per-thread syscall stack" \
    || sbad "kernel/process.c lost the per-thread current match"
[ -s tests/linux_thread_group_host_test.c ] \
    && sok "the group host coverage is present (the group host test)" \
    || sbad "no host test covers the thread group"

[ "$src_fails" -eq 0 ] || { echo "linux_openat_probe_check: $src_fails source failure(s)"; exit 1; }

. tests/live_iso.inc || {
    echo "ABORT: tests/live_iso.inc missing — cannot refresh sls_operating_system.iso." >&2
    exit 2
}
ensure_fresh_iso "$(pwd)"
_iso_rc=$?
[ "$_iso_rc" -eq 0 ] || exit "$_iso_rc"
# A missing emulator is not a probe failure: say so and leave the verdict to a
# host that can boot the image, exactly as the missing-ISO case does.
command -v qemu-system-x86_64 >/dev/null 2>&1 || {
    echo "ABORT: qemu-system-x86_64 not found — the live half cannot run here." >&2
    exit 2
}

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

saw=0
for _ in $(seq 1 300); do
    if grep -aqF 'E7OA-OK' "$LOG" 2>/dev/null; then saw=1; break; fi
    if ! kill -0 "$QPID" 2>/dev/null; then break; fi
    sleep 1
done

# This probe's cloned sibling: the sidecar's own registration line for this
# environment names it, and the kernel's clone line carries its group.
ctid=""
gid=""
reg_line="$(grep -aF 'child=e7.openat.probe.0 tid=' "$LOG" 2>/dev/null \
            | grep -aF ' pair registered' | head -1)"
if [ -n "$reg_line" ]; then
    ctid="$(printf '%s\n' "$reg_line" \
            | sed -n 's/.* child=e7\.openat\.probe\.0 tid=\([0-9][0-9]*\) .*/\1/p')"
fi
clone_line=""
if [ -n "$ctid" ]; then
    clone_line="$(grep -aF "[E7] clone: TID $ctid joins group " "$LOG" 2>/dev/null | head -1)"
    gid="$(printf '%s\n' "$clone_line" \
           | sed -n 's/.*TID \([0-9][0-9]*\) joins group \([0-9][0-9]*\).*/\2/p')"
fi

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
    echo "FAIL: the openat probe did not reach E7OA-OK in 300s"
    qemu_err
    tail -50 "$LOG" 2>/dev/null | sed 's/^/      /'
    cp "$LOG" "${E7OA_LOG:-/tmp/linux_openat_probe_boot.log}" 2>/dev/null && \
        echo "      boot log kept at ${E7OA_LOG:-/tmp/linux_openat_probe_boot.log}"
    exit 1
}

grep -aqF 'E7OA-START' "$LOG" \
    && ok "the openat probe printed its start marker" \
    || bad "E7OA-START is missing"
grep -aqF 'E7OA-OPEN-OK' "$LOG" \
    && ok "the sibling's openat returned a real fd" \
    || bad "E7OA-OPEN-OK is missing"
grep -aqF 'E7OA-CLOSE-OK' "$LOG" \
    && ok "the sibling's close of that fd returned 0" \
    || bad "E7OA-CLOSE-OK is missing"
grep -aqF 'E7OA-OK' "$LOG" \
    && ok "the probe completed its whole exchange" \
    || bad "E7OA-OK is missing"
if grep -aqF 'E7OA-FAIL' "$LOG"; then
    bad "the probe reported E7OA-FAIL"
else
    ok "no E7OA-FAIL marker"
fi

if [ -n "$ctid" ]; then
    ok "the sidecar registered the child's own pair (TID $ctid): $reg_line"
    if [ -n "$gid" ]; then
        ok "the openat probe's group is $gid (clone: $clone_line)"
        if [ "$ctid" != "$gid" ]; then
            ok "the forwarder ($ctid) is a cloned sibling, not the group leader ($gid)"
        else
            bad "the registration names the group id, not a cloned sibling — the leader forwarded"
        fi
    else
        bad "no '[E7] clone: TID $ctid joins group' line — the registered pair belongs to no clone"
    fi
    if grep -aqF "[E7] clone: thread $ctid DEGRADED" "$LOG"; then
        bad "the child DEGRADED to the group pair — the forwards were serialized again (P1-A regression)"
    else
        ok "the child was never degraded to the group pair"
    fi
    grep -aqF "[E7] thread exit: TID $ctid " "$LOG" \
        && ok "exit(60) logged the child TID $ctid as a thread-local exit" \
        || bad "no thread-exit line for the cloned TID $ctid"
    if [ -n "$gid" ]; then
        group_exits="$(grep -acF "[E7] group exit: group $gid " "$LOG")"
        [ "$group_exits" -eq 1 ] \
            && ok "the group was torn down exactly once (one group-exit line)" \
            || bad "expected exactly one group-exit line for group $gid, saw $group_exits"
    fi
else
    bad "no 'child=e7.openat.probe.0 tid=<n> pair registered' line — the child never got (or never announced) its own pair, so the sibling forwarded on the group's"
fi

echo ""
echo "linux_openat_probe_check: $fails failure(s)"
if [ "$fails" -ne 0 ]; then
    cp "$LOG" "${E7OA_LOG:-/tmp/linux_openat_probe_boot.log}" 2>/dev/null && \
        echo "boot log kept at ${E7OA_LOG:-/tmp/linux_openat_probe_boot.log}"
fi
[ "$fails" -eq 0 ]
