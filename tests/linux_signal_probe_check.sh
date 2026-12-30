#!/usr/bin/env bash
# linux_signal_probe_check.sh — E7 increment 28's LIVE half: a handler
# actually executes in ring 3.
#
# The static half (frame layout, request decoding, the park bridge, the
# install offsets, the wire's three ends) is pinned by
# tests/linux_sigdeliver_host_test.c and guard clauses P–P11. None of that
# can show that a task is ENTERED in a handler: that needs a real boot with
# a real ring-3 program.
#
# The program is the existing probe (fixtures/e7_linux_probe.S), whose last
# step installs SIGUSR1 -> .Lhandler and raises it with tkill, so this check
# adds no new fixture, no new spawn hook and no new archive variant — the
# boot that already runs the probe now also measures the delivery.
#
# Markers on serial (fixtures/e7_linux_probe.S):
#   [E7] sig 10 (code 0) -> handler 0x...     the kernel's own delivery line
#   SIGHAND-OK                                written by the HANDLER, i.e.
#                                             ring-3 code the kernel jumped to
#   SIGRET-OK                                 written AFTER the tkill returned —
#                                             only reachable if the handler
#                                             RETURNED into the interrupted
#                                             context (increment 29)
#   SIGRET-NOHAND-OK                          written after a rt_sigreturn(15)
#                                             issued with NO handler entered
#                                             came back -EINVAL: the refusal
#                                             branch of the gate, proven live
#                                             (increment 29c) and not only by
#                                             the host test and the tooth
#   [E7] rt_sigreturn: restored rip ...       the kernel's own restore line
#   SIGPROBE-EXIT 43                          placehold: the probe's exit
#                                             code (see below)
# Absent-on-success markers (the 391/392 discipline):
#   409   the tkill returned instead of delivering
#   410   rt_sigaction refused the install
#   411   the restorer's rt_sigreturn was refused (no restore happened)
#   412   a 15 with no handler entered was not -EINVAL
#   413   rt_sigreturn did not restore fpstate (handler's xmm0 clobber survived)
#   414   rt_sigaction refused the cross-task SIGUSR2 handler install
#   415   fork refused in the cross-task flow
#   416   wait4 for the tgkill target did not see normal exit 0
#   417   wait4 for the kill target did not see signal-9 death (status 0x900)
#   418   tgkill(child, child, SIGUSR2) answered nonzero
#   419   kill(child, SIGKILL) answered nonzero
#   420   the tgkill target returned from poll without receiving its signal
#   421   rt_sigaction refused the sibling SIGALRM handler install
#   422   fork refused in the sibling-to-sibling flow
#   423   the sender sibling's tgkill(sibling, sibling, SIGALRM) was nonzero
#   424   parent wait4 for the sibling target did not see normal exit 0
#   425   parent wait4 for the sender sibling did not see normal exit 0
#   426   the sibling target returned from poll without receiving its signal
#   427   rt_sigaction refused the process-group SIGALRM handler install
#   428   parent could not set its own SIGALRM disposition to SIG_IGN
#   429   fork refused in the process-group flow
#   430   kill(-pgid, SIGALRM) was nonzero
#   431   parent wait4 for a process-group child failed or saw nonzero status
#   432   a process-group child returned from poll without receiving the signal
#   433   rt_sigaction refused the SIGRT 32 handler install
#   434   fork refused in the real-time queue flow
#   435   tgkill(child, child, SIGRT 32) was nonzero
#   436   parent wait4 for the real-time queue child failed or saw nonzero status
#   437   rt_sigaction refused a blocked standard signal handler install
#   438   fork refused in the blocked standard signal flow
#   439   the blocked standard signal self-send answered nonzero
#   440   parent wait4 for the blocked standard signal child failed
#
# Cross-task live evidence (E7 increment 39):
#   XKILL-TG-OK          written by the TARGET child's SIGUSR2 handler
#   XKILL-TG-WAIT-OK     parent wait4 reaped the target with exit status 0
#   XKILL-KILL-WAIT-OK   parent wait4 reaped the kill target with status 0x900
#   [E7] sig 12 ...      the kernel's own frame delivery line for the target
#   XKILL-TG-POLL-RET    absent: the target stayed parked until the frame came
#   XSIB-SEND-OK         written by the sender sibling after tgkill returned 0
#   XSIB-TG-OK           written by the sibling target's SIGALRM handler
#   XSIB-WAIT-OK         parent wait4 reaped both siblings with exit status 0
#   [E7] sig 14 ...      the kernel's own frame delivery line for the sibling
#   XSIB-POLL-RET        absent: the sibling target stayed parked until the frame
#   XGRP-TG-OK (2+)      both group children's SIGALRM handlers ran
#   XGRP-WAIT-OK         parent wait4 reaped both group children with status 0
#   XGRP-POLL-RET        absent: group children stayed parked until the frame
#   XRTQ-HAND-OK (3+)    three queued SIGRT 32 instances each entered the handler
#   XRTQ-P1/P2/P3-OK     each queued si_value reached its handler in FIFO order
#   XRTQ-PAYLOAD-BAD     absent: no handler saw the wrong si_code or si_value
#   XRTQ-DONE-OK         the child completed all three polls and exited 0
#   XRTQ-WAIT-OK         parent wait4 reaped the real-time child with status 0
#
# What proves the handler ran, in order of strength:
#   1. SIGHAND-OK appears — only .Lhandler writes those bytes;
#   2. the [E7] sig 10 line names a handler address — only a delivery prints
#      it, and nothing else in the boot gives this task a handler;
#   3. the probe's own success markers (E7FD-WRITE-OK, E7MEM-*) all appear
#      FIRST, so the flow that reached the handler is the one that passed
#      every seam before it;
#   4. 409 is absent — had the syscall returned, the probe would have printed
#      it and never reached the handler.
#
# GUARD-KIND: runtime (needs the built ISO + QEMU + a serial pipe).
set -u
cd "$(dirname "$0")/.." || exit 1

fails=0
ok()  { echo "ok:   $1"; }
bad() { echo "FAIL: $1"; fails=$((fails + 1)); }

echo "── source half ────────────────────────────────────────────────"
FIX=user/sidecar/fixtures/e7_linux_probe.S
[ -s user/sidecar/fixtures/e7_linux_probe.flat ] \
    && ok "the probe's flat payload is present" \
    || bad "user/sidecar/fixtures/e7_linux_probe.flat is missing/empty"
grep -qF '.Lsig_try:' "$FIX" && grep -qF 'SIGHAND-OK' "$FIX" \
    && ok "the fixture carries the signal flow and its handler's marker" \
    || bad "the fixture lost the signal flow or SIGHAND-OK"
grep -qF 'mov     $200, %eax' "$FIX" && grep -qF 'mov     $13, %eax' "$FIX" \
    && ok "the flow is rt_sigaction(13) then tkill(200) — the wired pair" \
    || bad "the fixture no longer issues 13 and 200"
grep -qF '[E7] sig %u (code %u) -> handler %lx' kernel/process.c \
    && ok "the kernel still prints the delivery line this check reads" \
    || bad "kernel/process.c no longer prints the [E7] sig line"
grep -qF 'int linux_sig_return_apply(struct ProcessDescriptor* pd)' kernel/process.c \
    && grep -qF '[E7] rt_sigreturn: restored rip %lx rsp %lx rax %lx mask %lx' kernel/process.c \
    && ok "the return trip exists and prints the line this check reads" \
    || bad "kernel/process.c lost linux_sig_return_apply or its restore line"
grep -qF '.Lrestorer:' "$FIX" && grep -qF 'mov     $15, %eax' "$FIX" \
    && grep -qF 'SIGRET-OK' "$FIX" \
    && ok "the fixture returns through rt_sigreturn(15) and marks the other side" \
    || bad "the fixture lost its restorer, its rt_sigreturn or SIGRET-OK"

grep -qF 'pcmpeqd %xmm0, %xmm0' "$FIX" && grep -qF 'mov     $413, %eax' "$FIX" \n    && ok "the fixture saves xmm0 across the delivery, clobbers it in the handler, and marks 413 on mismatch" \n    || bad "the fixture lost its fpstate xmm0 check or MARKER 413"

if grep -qF '.Lxkill_flow:' "$FIX" && grep -qF '.Lxkill_handler:' "$FIX"    && grep -qF 'XKILL-TG-OK' "$FIX" && grep -qF 'XKILL-TG-WAIT-OK' "$FIX"    && grep -qF 'XKILL-KILL-WAIT-OK' "$FIX" && grep -qF 'XKILL-TG-POLL-RET' "$FIX"    && grep -qF '.Lsib_sender_child:' "$FIX" && grep -qF '.Lsib_handler:' "$FIX"    && grep -qF 'XSIB-TG-OK' "$FIX" && grep -qF 'XSIB-SEND-OK' "$FIX"    && grep -qF 'XSIB-WAIT-OK' "$FIX" && grep -qF 'XSIB-POLL-RET' "$FIX"    && grep -qF 'mov     $57, %eax' "$FIX" && grep -qF 'mov     $234, %eax' "$FIX"    && grep -qF 'mov     $62, %eax' "$FIX" && grep -qF 'mov     $61, %eax' "$FIX"    && grep -qF '.Lgrp_handler:' "$FIX" && grep -qF '.Lgrp_child:' "$FIX"    && grep -qF 'XGRP-TG-OK' "$FIX" && grep -qF 'XGRP-WAIT-OK' "$FIX"    && grep -qF 'XGRP-POLL-RET' "$FIX" && grep -qF 'mov     $39, %eax' "$FIX"    && grep -qF 'neg     %rdi' "$FIX" && grep -qF '.Lrtq_handler:' "$FIX"    && grep -qF '.Lrtq_child:' "$FIX" && grep -qF 'XRTQ-HAND-OK' "$FIX"    && grep -qF 'XRTQ-P1-OK' "$FIX"    && grep -qF 'XRTQ-P2-OK' "$FIX" && grep -qF 'XRTQ-P3-OK' "$FIX"    && grep -qF 'XRTQ-PAYLOAD-BAD' "$FIX" && grep -qF 'XRTQ-DONE-OK' "$FIX" && grep -qF 'XRTQ-WAIT-OK' "$FIX"    && grep -qF 'mov     $297, %eax' "$FIX"    && grep -qF 'mov     $32, %edi' "$FIX"    && grep -qF '.Lstdq_child:' "$FIX"    && grep -qF '.Lstdq_inner:' "$FIX"    && grep -qF 'XSTDQ-HAND-OK' "$FIX"    && grep -qF 'XSTDQ-P1-OK' "$FIX"    && grep -qF 'XSTDQ-PAYLOAD-BAD' "$FIX"    && grep -qF 'XSTDQ-OLDSET-OK' "$FIX"    && grep -qF 'XSTDQ-DONE-OK' "$FIX"    && grep -qF 'XSTDQ-WAIT-OK' "$FIX"    && grep -qF 'mov     $129, %eax' "$FIX"; then
    ok "the fixture forks a child, sends it tgkill(SIGUSR2) and kill(SIGKILL), forks a sibling pair whose sender tgkills its target, sends kill(-pgid) to two group children, queues three SIGRT 32 sigqueue payloads to a polling child, blocks SIGUSR1, queues two standard payloads, then unblocks with rt_sigprocmask so the syscall itself delivers the handler and writes the blocked mask to oldset, waits for all, and carries the target handler markers"
else
    bad "the fixture lost the cross-task fork/tgkill/kill/wait, sibling-to-sibling, process-group, real-time queue, or blocked standard signal payload flow or its target handler markers"
fi

# The refusal's own source shape, read from .Lsig_try up to the install's
# failure arm so the restorer's 15 (below .Lhandler) is out of scope: a 15
# that expects exactly -EINVAL, and an install that comes AFTER it — the
# ordering is the "no handler entered" the live claim rests on.
sigsec="$(sed -n '/^\.Lsig_try:/,/^\.Lsig_install_bad:/p' "$FIX" 2>/dev/null)"
n15="$(grep -n 'mov     \$15, %eax' <<< "$sigsec" | head -1 | cut -d: -f1)"
n13="$(grep -n 'mov     \$13, %eax' <<< "$sigsec" | head -1 | cut -d: -f1)"
if [ -n "$sigsec" ] && [ -n "$n15" ] && [ -n "$n13" ] && [ "$n15" -lt "$n13" ] \
   && grep -qF 'cmp     $-22, %rax' <<< "$sigsec" \
   && grep -qF 'mov     $412, %eax' <<< "$sigsec" \
   && grep -qF 'SIGRET-NOHAND-OK' <<< "$sigsec"; then
    ok "the fixture issues rt_sigreturn(15) BEFORE it installs SIGUSR1, expects exactly -EINVAL, marks it SIGRET-NOHAND-OK and issues MARKER 412 on any other answer"
else
    bad "the fixture's no-handler refusal is not the shape this check measures: the 15 must come first, expect -22, and carry both its marker and MARKER 412"
fi

. tests/live_iso.inc || {
    echo "ABORT: tests/live_iso.inc missing — cannot refresh sls_operating_system.iso." >&2
    exit 2
}
ensure_fresh_iso "$(pwd)"
_iso_rc=$?
[ "$_iso_rc" -eq 0 ] || exit "$_iso_rc"

echo "── live half (boot) ───────────────────────────────────────────"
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
for _ in $(seq 1 420); do
    if grep -aqF 'SIGHAND-OK' "$LOG" 2>/dev/null; then saw=1; break; fi
    if ! kill -0 "$QPID" 2>/dev/null; then break; fi
    sleep 1
done
# SIGHAND-OK is the handler's FIRST instruction, not its return. The
# restorer's rt_sigreturn(15) is a forwarded syscall with a sidecar round trip
# behind it, so a fixed settle races it on a loaded host: CI run 46779959821
# copied the transcript with the handler between its marker and its return —
# no SIGRET-OK, no 411, and one restore in the boot (the fault arm's) — while
# the same image returns cleanly here. Wait for the trip itself, bounded so a
# return that never comes still fails by name below; 411/412 already say the
# trip answered wrongly, so either one ends the wait early.
for _ in $(seq 1 "${SIGRET_WAIT_S:-120}"); do
    grep -aqF '|SIGRET-OK.|' "$LOG" 2>/dev/null && break
    grep -aqF 'num=411' "$LOG" 2>/dev/null && break
    grep -aqF 'num=412' "$LOG" 2>/dev/null && break
    ! kill -0 "$QPID" 2>/dev/null && break
    sleep 1
done
# Let the return's own teardown lines land behind the marker.
sleep 1
# Wait for the parent's cross-task flow after the self-signal return.
for _ in $(seq 1 "${XKILL_WAIT_S:-300}"); do
    if grep -aqF 'XRTQ-WAIT-OK' "$LOG" 2>/dev/null \
       && grep -aqF 'E7CHLD-FUTEX-WAIT-OK' "$LOG" 2>/dev/null \
       && grep -aqF 'E7FR-OK' "$LOG" 2>/dev/null; then break; fi
    grep -aqF 'num=414' "$LOG" 2>/dev/null && break
    grep -aqF 'num=415' "$LOG" 2>/dev/null && break
    grep -aqF 'num=416' "$LOG" 2>/dev/null && break
    grep -aqF 'num=417' "$LOG" 2>/dev/null && break
    grep -aqF 'num=418' "$LOG" 2>/dev/null && break
    grep -aqF 'num=419' "$LOG" 2>/dev/null && break
    grep -aqF 'num=420' "$LOG" 2>/dev/null && break
    grep -aqF 'num=421' "$LOG" 2>/dev/null && break
    grep -aqF 'num=422' "$LOG" 2>/dev/null && break
    grep -aqF 'num=423' "$LOG" 2>/dev/null && break
    grep -aqF 'num=424' "$LOG" 2>/dev/null && break
    grep -aqF 'num=425' "$LOG" 2>/dev/null && break
    grep -aqF 'num=426' "$LOG" 2>/dev/null && break
    grep -aqF 'num=427' "$LOG" 2>/dev/null && break
    grep -aqF 'num=428' "$LOG" 2>/dev/null && break
    grep -aqF 'num=429' "$LOG" 2>/dev/null && break
    grep -aqF 'num=430' "$LOG" 2>/dev/null && break
    grep -aqF 'num=431' "$LOG" 2>/dev/null && break
    grep -aqF 'num=432' "$LOG" 2>/dev/null && break
    grep -aqF 'num=433' "$LOG" 2>/dev/null && break
    grep -aqF 'num=434' "$LOG" 2>/dev/null && break
    grep -aqF 'num=435' "$LOG" 2>/dev/null && break
    grep -aqF 'num=436' "$LOG" 2>/dev/null && break
    grep -aqF 'num=437' "$LOG" 2>/dev/null && break
    grep -aqF 'num=438' "$LOG" 2>/dev/null && break
    grep -aqF 'num=439' "$LOG" 2>/dev/null && break
    grep -aqF 'num=440' "$LOG" 2>/dev/null && break
    ! kill -0 "$QPID" 2>/dev/null && break
    sleep 1
done
for _ in $(seq 1 "${XKILL_WAIT_S:-300}"); do
    grep -aqF 'XSTDQ-WAIT-OK' "$LOG" 2>/dev/null && break
    grep -aqF 'num=437' "$LOG" 2>/dev/null && break
    grep -aqF 'num=438' "$LOG" 2>/dev/null && break
    grep -aqF 'num=439' "$LOG" 2>/dev/null && break
    grep -aqF 'num=440' "$LOG" 2>/dev/null && break
    ! kill -0 "$QPID" 2>/dev/null && break
    sleep 1
done
sleep 1

if [ "$saw" -eq 1 ]; then
    ok "SIGHAND-OK reached the serial log — the bytes were written by the HANDLER"
else
    bad "no SIGHAND-OK: the handler never ran (see the log excerpt above)"
fi

if grep -aqF '[E7] sig 10 (code 0) -> handler ' "$LOG" 2>/dev/null; then
    ok "the kernel printed its own delivery line: [E7] sig 10 -> handler ..."
else
    bad "the kernel's [E7] sig 10 -> handler line is absent: no delivery was built"
fi

# %lx, no 0x prefix — the line as kernel_serial_printf writes it:
#   [E7] sig 10 (code 0) -> handler 400000000427, frame 400000004c98, mask 200
if grep -aqE '\[E7\] sig 10 \(code 0\) -> handler [0-9a-f]+, frame [0-9a-f]+, mask [0-9a-f]+' "$LOG" 2>/dev/null; then
    ok "the line carries the handler's address, the frame's and the handler's mask — a real build, not a bare render"
else
    bad "the delivery line is malformed (no handler/frame/mask)"
fi

# 0x200 is bit (10-1): the signal itself, blocked for its own handler —
# the mask the sidecar computed and the kernel installed must agree.
if grep -aqE '\[E7\] sig 10 \(code 0\) -> handler [0-9a-f]+, frame [0-9a-f]+, mask 200$' "$LOG" 2>/dev/null; then
    ok "the mask on the delivery line is 0x200 — SIGUSR1's own bit, which is the number both ends computed"
else
    bad "the handler's mask is not 0x200: the two ends disagree about the mask the handler runs under"
fi

if grep -aqE '\[E7\] rt_sigreturn: restored rip [0-9a-f]+ rsp [0-9a-f]+ rax [0-9a-f]+ mask [0-9a-f]+' "$LOG" 2>/dev/null; then
    ok "the kernel restored the interrupted context from the frame: [E7] rt_sigreturn: restored rip ... rsp ... rax ... mask ..."
else
    bad "no [E7] rt_sigreturn line: the restorer's 15 never reached linux_sig_return_apply"
fi

# The mask a RETURN restores is the PRE-handler one. Everything the probe
# blocked before the delivery is 0 here, so the restored mask must be 0 —
# 0x200 would mean the frame stored the handler's mask and the signal is now
# blocked forever (the exact defect increment 29's frame fix removes).
if grep -aqE '\[E7\] rt_sigreturn: restored rip [0-9a-f]+ rsp [0-9a-f]+ rax [0-9a-f]+ mask 0$' "$LOG" 2>/dev/null; then
    ok "the restored mask is 0 — the pre-handler set, so a second delivery would be free to run"
else
    bad "the restored mask is not the pre-handler set: the frame kept the handler's mask, and the signal stays blocked after one return"
fi

if grep -aqF '|SIGRET-OK.|' "$LOG" 2>/dev/null; then
    ok "|SIGRET-OK.| reached the serial log — ring 3 resumed AFTER the handler, i.e. the handler RETURNED"
else
    bad "no SIGRET-OK: the context was never resumed after the handler, so nothing returned (the whole point of this increment)"
fi

if grep -aqF 'XKILL-TG-OK' "$LOG" 2>/dev/null; then
    ok "XKILL-TG-OK reached the serial log — the parent's tgkill target child entered its SIGUSR2 handler"
else
    bad "no XKILL-TG-OK: the tgkill target child never ran its handler"
fi
if grep -aqF '[E7] sig 12 (code 0) -> handler ' "$LOG" 2>/dev/null; then
    ok "the kernel printed its own delivery line for signal 12 to the target task"
else
    bad "no [E7] sig 12 delivery line: the cross-task handler frame was not built and entered"
fi
if grep -aqF 'XKILL-TG-WAIT-OK' "$LOG" 2>/dev/null; then
    ok "XKILL-TG-WAIT-OK reached the serial log — parent wait4 reaped the tgkill target with exit status 0"
else
    bad "no XKILL-TG-WAIT-OK: the tgkill target did not exit normally after receiving its signal"
fi
if grep -aqF 'XKILL-KILL-WAIT-OK' "$LOG" 2>/dev/null; then
    ok "XKILL-KILL-WAIT-OK reached the serial log — parent wait4 reaped the kill target with signal-death status 0x900"
else
    bad "no XKILL-KILL-WAIT-OK: the kill target did not terminate with signal 9"
fi
if grep -aqF 'XKILL-TG-POLL-RET' "$LOG" 2>/dev/null; then
    bad "XKILL-TG-POLL-RET appeared: the tgkill target returned from poll without receiving its signal"
else
    ok "XKILL-TG-POLL-RET absent, as success requires"
fi
if grep -aqF 'XSIB-SEND-OK' "$LOG" 2>/dev/null; then
    ok "XSIB-SEND-OK reached the serial log — the sender sibling's tgkill returned 0"
else
    bad "no XSIB-SEND-OK: the sender sibling did not complete its tgkill call"
fi
if grep -aqF 'XSIB-TG-OK' "$LOG" 2>/dev/null; then
    ok "XSIB-TG-OK reached the serial log — the sibling target entered its SIGALRM handler"
else
    bad "no XSIB-TG-OK: the sibling target never ran its handler"
fi
if grep -aqF '[E7] sig 14 (code 0) -> handler ' "$LOG" 2>/dev/null; then
    ok "the kernel printed its own delivery line for signal 14 to the sibling task"
else
    bad "no [E7] sig 14 delivery line: the sibling signal frame was not built and entered"
fi
if grep -aqF 'XSIB-WAIT-OK' "$LOG" 2>/dev/null; then
    ok "XSIB-WAIT-OK reached the serial log — parent wait4 reaped both siblings with exit status 0"
else
    bad "no XSIB-WAIT-OK: the sibling pair did not complete with normal exits"
fi
if grep -aqF 'XSIB-POLL-RET' "$LOG" 2>/dev/null; then
    bad "XSIB-POLL-RET appeared: the sibling target returned from poll without receiving its signal"
else
    ok "XSIB-POLL-RET absent, as success requires"
fi
xgrp_n="$(grep -acE '^XGRP-TG-OK\r?$' "$LOG" 2>/dev/null)"
xgrp_n="${xgrp_n:-0}"
if [ "$xgrp_n" -ge 2 ]; then
    ok "XGRP-TG-OK appeared $xgrp_n times — both process-group children entered their SIGALRM handler"
else
    bad "XGRP-TG-OK appeared $xgrp_n time(s): both process-group children did not receive kill(-pgid, SIGALRM)"
fi
if grep -aqF 'XGRP-WAIT-OK' "$LOG" 2>/dev/null; then
    ok "XGRP-WAIT-OK reached the serial log — parent wait4 reaped both process-group children with exit status 0"
else
    bad "no XGRP-WAIT-OK: the parent did not reap both process-group children cleanly"
fi
if grep -aqF 'XGRP-POLL-RET' "$LOG" 2>/dev/null; then
    bad "XGRP-POLL-RET appeared: a process-group child returned from poll without receiving its signal"
else
    ok "XGRP-POLL-RET absent, as success requires"
fi
xrtq_n="$(grep -acE '^XRTQ-HAND-OK\r?$' "$LOG" 2>/dev/null)"
xrtq_n="${xrtq_n:-0}"
if [ "$xrtq_n" -ge 3 ]; then
    ok "XRTQ-HAND-OK appeared $xrtq_n times — three queued SIGRT 32 instances each entered the handler"
else
    bad "XRTQ-HAND-OK appeared $xrtq_n time(s): the three queued real-time signals did not each reach the handler"
fi
xrtq_p1="$(grep -acE '^XRTQ-P1-OK\r?$' "$LOG" 2>/dev/null)"; xrtq_p1="${xrtq_p1:-0}"
xrtq_p2="$(grep -acE '^XRTQ-P2-OK\r?$' "$LOG" 2>/dev/null)"; xrtq_p2="${xrtq_p2:-0}"
xrtq_p3="$(grep -acE '^XRTQ-P3-OK\r?$' "$LOG" 2>/dev/null)"; xrtq_p3="${xrtq_p3:-0}"
if [ "$xrtq_p1" -ge 1 ] && [ "$xrtq_p2" -ge 1 ] && [ "$xrtq_p3" -ge 1 ] \
   && ! grep -aqF 'XRTQ-PAYLOAD-BAD' "$LOG" 2>/dev/null; then
    ok "XRTQ-P1/P2/P3-OK all appeared and no XRTQ-PAYLOAD-BAD: every queued si_value reached its handler with SI_QUEUE"
else
    bad "queued sigqueue payload markers missing or bad (P1=$xrtq_p1 P2=$xrtq_p2 P3=$xrtq_p3)"
fi
xrtq_order="$(grep -aoE '^XRTQ-P[123]-OK' "$LOG" 2>/dev/null | tr -d '\r' | tr '\n' ' ')"
if [ "$xrtq_order" = "XRTQ-P1-OK XRTQ-P2-OK XRTQ-P3-OK " ]; then
    ok "queued sigqueue payloads drained in FIFO order (P1, P2, P3)"
else
    bad "queued sigqueue payload order was not FIFO: '$xrtq_order'"
fi
if grep -aqF 'XRTQ-DONE-OK' "$LOG" 2>/dev/null; then
    ok "XRTQ-DONE-OK reached the serial log — the child completed all three poll rounds"
else
    bad "no XRTQ-DONE-OK: the real-time queue child did not finish draining its three signals"
fi
if grep -aqF 'XRTQ-WAIT-OK' "$LOG" 2>/dev/null; then
    ok "XRTQ-WAIT-OK reached the serial log — parent wait4 reaped the real-time child with status 0"
else
    bad "no XRTQ-WAIT-OK: the parent did not reap the real-time queue child cleanly"
fi
xstdq_n="$(grep -acE '^XSTDQ-HAND-OK\r?$' "$LOG" 2>/dev/null)"
xstdq_n="${xstdq_n:-0}"
xstdq_p1="$(grep -acE '^XSTDQ-P1-OK\r?$' "$LOG" 2>/dev/null)"
xstdq_p1="${xstdq_p1:-0}"
if [ "$xstdq_n" -eq 1 ] && [ "$xstdq_p1" -eq 1 ]    && ! grep -aqF 'XSTDQ-PAYLOAD-BAD' "$LOG" 2>/dev/null; then
    ok "XSTDQ-HAND-OK and XSTDQ-P1-OK each appeared once and XSTDQ-PAYLOAD-BAD absent: two blocked standard sends collapsed to one pending instance and delivered the first si_value"
else
    bad "blocked standard payload markers wrong (HAND=$xstdq_n P1=$xstdq_p1, BAD seen?)"
fi
if grep -aqF 'XSTDQ-OLDSET-OK' "$LOG" 2>/dev/null; then
    ok "XSTDQ-OLDSET-OK reached the serial log — rt_sigprocmask wrote the pre-unblock mask 0x200 to oldset before the handler ran"
else
    bad "no XSTDQ-OLDSET-OK: the unblock syscall did not write the oldset before delivering the handler"
fi
if grep -aqF 'XSTDQ-DONE-OK' "$LOG" 2>/dev/null; then
    ok "XSTDQ-DONE-OK reached the serial log — the standard-signal child completed its poll after the retained payload"
else
    bad "no XSTDQ-DONE-OK: the blocked standard signal child did not finish its poll"
fi
if grep -aqF 'XSTDQ-WAIT-OK' "$LOG" 2>/dev/null; then
    ok "XSTDQ-WAIT-OK reached the serial log — parent wait4 reaped the blocked standard signal child with status 0"
else
    bad "no XSTDQ-WAIT-OK: the parent did not reap the blocked standard signal child cleanly"
fi

# The refusal branch, live: a 15 with NO handler entered. The sidecar's 15
# arm refuses (E_INVAL) and the gate must fall through to the errno the §5.7
# map produced rather than restoring a frame nobody built — so the task hears
# -EINVAL, keeps running, and writes its marker through the fd seam.
if grep -aqF '|SIGRET-NOHAND-OK.|' "$LOG" 2>/dev/null; then
    ok "|SIGRET-NOHAND-OK.| reached the serial log — a 15 with no handler entered came back as an errno and the task continued after it"
else
    bad "no SIGRET-NOHAND-OK: a 15 with no handler entered either restored a frame nobody built or did not answer -EINVAL"
fi

# Exactly ONE restore may exist in THIS flow: the tkill handler's own return.
# A second one here can only be the refused 15 being restored anyway — the
# defect the gate exists to prevent, which the host test cannot show on a
# boot. (Increment 32 added a second returning handler to the same boot — a
# FAULT-delivered frame whose return its own check owns — so a bare count is
# now bounded by that arm's markers: restores inside its window are its own,
# and everything outside it must still be this one.)
# Every restore must belong to a handler that returned: the tkill and queued
# RT handlers (witnessed by the bare SIGRET-OK line they write after resume),
# the fault-return arm's handler (witnessed by E7FR-OK), and the exec probe's
# two SIGCHLD handlers (witnessed by E7CHLD-HANDLER / E7CHLD-FUTEX-HANDLER).
# The probe is a boot probe and its watchdog respawn runs it again, and those
# other handlers may be in flight at the same time, so a fixed "one per boot"
# count cannot separate their restores. Tying the total to the witnessed
# returns does: a refused 15 restored by mistake adds a restore with no
# returning handler behind it, and still goes red.
#
# Scope the count to ONE complete probe run. When the POSIX sidecar dies,
# INIT respawns it and the new sidecar runs the whole probe suite again, so a
# whole-log total can hold a restore whose post-return marker belongs to a run
# cut in the middle (or a partial extra run). Pick the last complete run: from
# its SIGRET-NOHAND-OK refusal write (the start of the signal flow) to its
# final E7FR-OK fault-return marker. A refused-15 restore still appears as an
# unmatched restore inside that run, so the defect check keeps its teeth.
bounds="$(awk '
  { line = $0; sub(/\r$/, "", line) }
  /\|SIGRET-NOHAND-OK\.\|/ { s = NR }
  line == "E7FR-OK" { if (s) { rs = s; re = NR } }
  END { if (re) print rs, re }
' "$LOG" 2>/dev/null)"
RUNLOG="$W/run.log"
if [ -n "$bounds" ]; then
    rs="${bounds%% *}"
    re="${bounds##* }"
    sed -n "${rs},${re}p" "$LOG" > "$RUNLOG" 2>/dev/null
else
    cp "$LOG" "$RUNLOG" 2>/dev/null || : > "$RUNLOG"
fi
nrest="$(grep -acE '\[E7\] rt_sigreturn: restored rip ' "$RUNLOG" 2>/dev/null)"
sigret_ok="$(grep -acE '^SIGRET-OK\r?$' "$RUNLOG" 2>/dev/null)"
fr_ok="$(grep -acE '^E7FR-OK\r?$' "$RUNLOG" 2>/dev/null)"
chld_ok="$(grep -acE '^E7CHLD-HANDLER\r?$' "$RUNLOG" 2>/dev/null)"
chld_futex_ok="$(grep -acE '^E7CHLD-FUTEX-HANDLER\r?$' "$RUNLOG" 2>/dev/null)"
stdq_done="$(grep -acE '^XSTDQ-DONE-OK\r?$' "$RUNLOG" 2>/dev/null)"
nrest="${nrest:-0}"; sigret_ok="${sigret_ok:-0}"; fr_ok="${fr_ok:-0}"
chld_ok="${chld_ok:-0}"; chld_futex_ok="${chld_futex_ok:-0}"
expected=$((sigret_ok + fr_ok + chld_ok + chld_futex_ok + stdq_done))
if [ "$sigret_ok" -ge 1 ] && [ "$fr_ok" -ge 1 ] && [ "$nrest" -eq "$expected" ]; then
    ok "one [E7] rt_sigreturn: restored line per returned handler in the last probe run ($nrest restore(s): $sigret_ok SIGRET-OK tkill/RT return(s) + $fr_ok E7FR-OK fault return(s) + $chld_ok E7CHLD-HANDLER + $chld_futex_ok E7CHLD-FUTEX-HANDLER + $stdq_done XSTDQ-DONE-OK) — the refused 15 restored nothing"
else
    bad "the last probe run carries $nrest [E7] rt_sigreturn: restored line(s) but only $expected returned handler(s) ($sigret_ok SIGRET-OK + $fr_ok E7FR-OK + $chld_ok E7CHLD-HANDLER + $chld_futex_ok E7CHLD-FUTEX-HANDLER + $stdq_done XSTDQ-DONE-OK): an extra restore is the refused 15 being restored anyway"
fi

# …and the refusal came FIRST: the marker was written before the return trip's
# restore, so the refused 15 is not the line above it.
if awk '/SIGRET-NOHAND-OK/ { m = NR } /\[E7\] rt_sigreturn: restored rip / { r = NR } END { exit !(m && r && m < r) }' "$LOG" 2>/dev/null; then
    ok "the refusal's marker precedes the restore line — the refused 15 happened before the handler ever ran"
else
    bad "the refusal's marker does not precede the restore line: the log's order no longer shows the refusal happening before the delivery"
fi

if grep -aqF 'E7FD-WRITE-OK' "$LOG" && grep -aqF 'E7MEM-SOFT-OK' "$LOG"; then
    ok "the probe's earlier seams all passed in the SAME run (write + soft mprotect)"
else
    bad "the probe did not reach its earlier markers, so this boot proves less than claimed"
fi

for marker in 409 410 411 412 413 414 415 416 417 418 419 420 421 422 423 424 425 426 427 428 429 430 431 432 433 434 435 436 437 438 439 440; do
    if grep -aqE "(^|[^0-9])$marker([^0-9]|$)" "$LOG" 2>/dev/null \
       && grep -aqF "num=$marker" "$LOG" 2>/dev/null; then
        case "$marker" in
            409) why='the tkill returned instead of delivering' ;;
            410) why='rt_sigaction refused the install' ;;
            411) why='the restorer was refused: no restore happened' ;;
            412) why='a 15 with no handler entered was not -EINVAL' ;;
            413) why='the handler clobbered xmm0 and rt_sigreturn did not restore fpstate' ;;
            414) why='rt_sigaction refused the cross-task SIGUSR2 handler install' ;;
            415) why='fork refused in the cross-task flow' ;;
            416) why='wait4 for the tgkill target did not see normal exit 0' ;;
            417) why='wait4 for the kill target did not see signal-9 death (status 0x900)' ;;
            418) why='tgkill(child, child, SIGUSR2) answered nonzero' ;;
            419) why='kill(child, SIGKILL) answered nonzero' ;;
            420) why='the tgkill target returned from poll without receiving its signal' ;;
            421) why='rt_sigaction refused the sibling SIGALRM handler install' ;;
            422) why='fork refused in the sibling-to-sibling flow' ;;
            423) why='the sender sibling tgkill answered nonzero' ;;
            424) why='parent wait4 for the sibling target did not see normal exit 0' ;;
            425) why='parent wait4 for the sender sibling did not see normal exit 0' ;;
            426) why='the sibling target returned from poll without receiving its signal' ;;
            427) why='rt_sigaction refused the process-group SIGALRM handler install' ;;
            428) why='parent could not set SIGALRM to SIG_IGN' ;;
            429) why='fork refused in the process-group flow' ;;
            430) why='kill(-pgid, SIGALRM) was nonzero' ;;
            431) why='parent wait4 for a process-group child failed' ;;
            432) why='a process-group child returned from poll without its signal' ;;
            433) why='rt_sigaction refused the SIGRT 32 handler install' ;;
            434) why='fork refused in the real-time queue flow' ;;
            435) why='tgkill(child, child, SIGRT 32) was nonzero' ;;
            436) why='parent wait4 for the real-time queue child failed' ;;
            437) why='rt_sigaction refused a blocked standard signal handler install' ;;
            438) why='fork refused in the blocked standard signal flow' ;;
            439) why='the blocked standard signal self-send answered nonzero' ;;
            440) why='parent wait4 for the blocked standard signal child failed' ;;
        esac
        bad "MARKER $marker appeared: $why"
    else
        ok "MARKER $marker absent, as success requires"
    fi
done

# Keep the boot transcript for diagnosis either way: a runtime check that
# deletes its own evidence can only report a verdict, and the next reader
# needs the serial lines around the failure.
cp -f "$LOG" /tmp/e7_signal_probe_boot.log 2>/dev/null || true
echo "      (serial transcript: /tmp/e7_signal_probe_boot.log)"

echo
if [ "$fails" -eq 0 ]; then
    echo "linux_signal_probe_check: all clauses hold — the handler ran in ring 3"
    exit 0
fi
echo "linux_signal_probe_check: $fails failed"
exit 1
