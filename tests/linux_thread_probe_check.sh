#!/usr/bin/env bash
# linux_thread_probe_check.sh — E7 TG-1 I2's native two-thread live probe.
#
# The source half of I2 (clone flags/context, group admission/leave,
# gettid/getpid/exit classes) is pinned by the host tests and the source
# guards. This is the LIVE half: boot the ordinary ISO, wait for the
# sidecar-spawned `e7.thread.probe.0` child, and assert that one Linux
# process really created a sibling in its own address space, that both
# threads saw the group id, that the child's write was visible to the
# parent, that `exit` (60) released only the child, and that `exit_group`
# (231) tore the group down exactly once.
#
# Markers on serial (fixtures/e7_thread_probe.S):
#   E7TG-START       the program ran
#   E7TG-CHILD-OK    the parent saw the child's tid and shared write
#   E7TG-SHARED-OK   the parent's own write after the settle window
#   E7TG-PARTIAL-OK  every one-missing shared-flag clone was refused -EINVAL
#   E7TG-LIMIT-OK    the group filled to 8 live threads; the 9th clone was -EAGAIN
#   E7TG-NS-OK       all seven namespace flags were refused -EINVAL by clone
#   E7TG-NS3-OK      clone3 refused a namespace flag -EINVAL
#   E7TG-SETTID-OK   clone3 refused both set_tid list shapes -EINVAL
#   E7TG-NOPROC-OK   /proc/self/stat, status and maps all opened -ENOENT
#   E7TG-FAIL        any refusal/mismatch (must be absent)
# Kernel lines:
#   [E7] clone: TID <tid> joins group <gid> (leader <gid>)
#   [E7] thread exit: TID <tid> group <gid> code=0
#   [E7] group exit: group <gid> (leader <gid>) torn down once   (exactly 1)
#
# GUARD-KIND: runtime (needs the built ISO + QEMU + a serial pipe).
set -u
cd "$(dirname "$0")/.." || exit 1

# ─── Source half (runs even where the ISO/QEMU is unavailable) ───────────
src_fails=0
sok()  { echo "ok:   $1"; }
sbad() { echo "FAIL: $1"; src_fails=$((src_fails + 1)); }

[ -s user/sidecar/fixtures/e7_thread_probe.flat ] \
    && sok "the probe's flat payload is present" \
    || sbad "user/sidecar/fixtures/e7_thread_probe.flat is missing/empty"
if grep -qF 'E7TG-SHARED-OK' user/sidecar/fixtures/e7_thread_probe.S 2>/dev/null; then
    sok "the fixture carries the shared-write marker"
else
    sbad "the fixture no longer carries E7TG-SHARED-OK"
fi
grep -qF 'pub mod e7_thread_probe;' user/sidecar/src/lib.rs \
    && sok "the sidecar declares the thread-probe module" \
    || sbad "user/sidecar/src/lib.rs does not declare e7_thread_probe"
grep -qF 'crate::e7_thread_probe::spawn' user/sidecar/src/entry.rs \
    && sok "the sidecar boot spawns the thread probe through the real create" \
    || sbad "entry.rs no longer spawns e7_thread_probe"

# I5's source shape: the pthread pair at syscall level — CLEARTID with its
# word in args[3], set_robust_list with the 24-byte head, and both markers.
TFIX=user/sidecar/fixtures/e7_thread_probe.S
grep -qF 'mov     $0x002D0F00, %edi' "$TFIX" \
    && grep -qF 'lea     0x18(%r12), %r10' "$TFIX" \
    && sok "the fixture's clone carries CLONE_CHILD_CLEARTID and names the shared tid word" \
    || sbad "the fixture lost the CLEARTID flag or the word it names"
grep -qF 'mov     $273, %eax' "$TFIX" \
    && grep -qF 'mov     $24, %esi' "$TFIX" \
    && sok "the fixture registers a robust list with the 24-byte head" \
    || sbad "the fixture no longer calls set_robust_list(273) with sizeof(struct robust_list_head)"
grep -qF 'E7TG-CTID-OK' "$TFIX" && grep -qF 'E7TG-ROBUST-OK' "$TFIX" \
    && sok "the fixture carries both I5 markers" \
    || sbad "the fixture lost E7TG-CTID-OK or E7TG-ROBUST-OK"
grep -qF 'E7TG-CHILD-FWD-OK' "$TFIX" && grep -qF '.Lchild_fwd' "$TFIX" \
    && sok "P1-A: the child forwards on its own pair while the parent is parked" \
    || sbad "P1-A: the fixture lost the child's own-pair forward marker"
grep -qF 'E7TG-PARTIAL-OK' "$TFIX" && grep -qF '.Lpartial_masks:' "$TFIX" \
    && sok "item 5: the fixture sends all six one-missing shared-flag masks" \
    || sbad "item 5: the fixture lost its partial-flag refusal check"
grep -qF 'E7TG-LIMIT-OK' "$TFIX" && grep -qF 'cmp     $-11, %rax' "$TFIX" \
    && sok "item 5: the fixture fills a group to eight and requires -EAGAIN on the ninth" \
    || sbad "item 5: the fixture lost its 8-thread cap check"
grep -qF 'E7TG-NS-OK' "$TFIX" && grep -qF 'E7TG-NS3-OK' "$TFIX" \
    && grep -qF '.Lns_masks:' "$TFIX" \
    && sok "item 6: the fixture requests every namespace bit on clone and clone3" \
    || sbad "item 6: the fixture lost its namespace-refusal checks"
grep -qF 'E7TG-SETTID-OK' "$TFIX" && grep -qF 'mov     $435, %eax' "$TFIX" \
    && sok "item 6: the fixture exercises clone3 set_tid refusal shapes" \
    || sbad "item 6: the fixture lost its set_tid refusal check"
grep -qF 'E7TG-NOPROC-OK' "$TFIX" && grep -qF '/proc/self/stat' "$TFIX" \
    && grep -qF '/proc/self/status' "$TFIX" && grep -qF '/proc/self/maps' "$TFIX" \
    && sok "item 6: the fixture probes three /proc/self files for ENOENT" \
    || sbad "item 6: the fixture lost its no-/proc checks"

[ "$src_fails" -eq 0 ] || { echo "linux_thread_probe_check: $src_fails source failure(s)"; exit 1; }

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
for _ in $(seq 1 300); do
    if grep -aqF 'E7TG-LIMIT-OK' "$LOG" 2>/dev/null; then saw=1; break; fi
    if ! kill -0 "$QPID" 2>/dev/null; then break; fi
    sleep 1
done

# The parent prints SHARED-OK, runs the limit fill, prints LIMIT-OK and then
# asks for exit_group; the teardown line lands after that. Several Linux
# groups clone in the same boot, so pick a clone line that carries the full
# I5 evidence (robust head, clear-TID, robust walk, thread-exit line) instead
# of blindly taking the first clone in the log, then wait for that group's
# teardown (or a dead QEMU / timeout).
clone_line=""
while IFS= read -r cand; do
    c_tid="$(printf '%s\n' "$cand" | sed -n 's/.*clone: TID \([0-9][0-9]*\) joins group \([0-9][0-9]*\).*/\1/p')"
    [ -n "$c_tid" ] || continue
    if grep -aqF "[E7] clear-TID: TID $c_tid word " "$LOG" 2>/dev/null && \
       grep -aqF "[E7] set_robust_list: TID $c_tid head=" "$LOG" 2>/dev/null && \
       grep -aqE "\[E7\] robust list: TID $c_tid walked 1 entries, released [1-9]" "$LOG" 2>/dev/null && \
       grep -aqF "[E7] thread exit: TID $c_tid " "$LOG" 2>/dev/null; then
        clone_line="$cand"
        break
    fi
done < <(grep -aF '[E7] clone: TID ' "$LOG" 2>/dev/null)
ctid="$(printf '%s\n' "$clone_line" | sed -n 's/.*clone: TID \([0-9][0-9]*\) joins group \([0-9][0-9]*\).*/\1/p')"
gid="$(printf '%s\n' "$clone_line" | sed -n 's/.*clone: TID \([0-9][0-9]*\) joins group \([0-9][0-9]*\).*/\2/p')"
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
    echo "FAIL: the thread probe did not reach E7TG-LIMIT-OK in 300s"
    qemu_err
    tail -40 "$LOG" 2>/dev/null | sed 's/^/      /'
    cp "$LOG" "${E7TP_LOG:-/tmp/linux_thread_probe_boot.log}" 2>/dev/null && \
        echo "      boot log kept at ${E7TP_LOG:-/tmp/linux_thread_probe_boot.log}"
    exit 1
}

grep -aqF 'E7TG-START' "$LOG" \
    && ok "the probe printed its start marker" \
    || bad "E7TG-START is missing"
grep -aqF 'E7TG-CHILD-OK' "$LOG" \
    && ok "the child thread saw its own tid, the group's tgid and wrote the shared word" \
    || bad "E7TG-CHILD-OK is missing"
grep -aqF 'E7TG-SHARED-OK' "$LOG" \
    && ok "the parent observed the child's shared-memory write" \
    || bad "E7TG-SHARED-OK is missing"
grep -aqF 'E7TG-PARTIAL-OK' "$LOG" \
    && ok "E7TG-PARTIAL-OK: all six one-missing shared-flag clones were refused -EINVAL" \
    || bad "E7TG-PARTIAL-OK is missing"
grep -aqF 'E7TG-LIMIT-OK' "$LOG" \
    && ok "E7TG-LIMIT-OK: the group held 8 live threads and the 9th clone returned -EAGAIN" \
    || bad "E7TG-LIMIT-OK is missing"
grep -aqF 'E7TG-NS-OK' "$LOG" \
    && ok "E7TG-NS-OK: clone refused all seven namespace/cgroup flags with -EINVAL" \
    || bad "E7TG-NS-OK is missing"
grep -aqF 'E7TG-NS3-OK' "$LOG" \
    && ok "E7TG-NS3-OK: clone3 refused a namespace flag with -EINVAL" \
    || bad "E7TG-NS3-OK is missing"
grep -aqF 'E7TG-SETTID-OK' "$LOG" \
    && ok "E7TG-SETTID-OK: clone3 refused both set_tid list shapes with -EINVAL" \
    || bad "E7TG-SETTID-OK is missing"
grep -aqF 'E7TG-NOPROC-OK' "$LOG" \
    && ok "E7TG-NOPROC-OK: /proc/self/stat, status and maps all opened -ENOENT" \
    || bad "E7TG-NOPROC-OK is missing"
if grep -aqF 'E7TG-FAIL' "$LOG"; then
    bad "the probe reported E7TG-FAIL"
else
    ok "no E7TG-FAIL marker"
fi

# ─── I5: the thread-exit glue, live ──────────────────────────────────────
# The child exited with exit(60), so the kernel — not the sidecar, not the
# test — had to clear the tid word its joiner was parked on and mark the
# robust word it owned. Both markers are written by the PARENT after it read
# those words back, so they cannot be produced by the kernel alone.
grep -aqF 'E7TG-CTID-OK' "$LOG" \
    && ok "E7TG-CTID-OK: the child's exit cleared the tid word its joiner was waiting on" \
    || bad "no E7TG-CTID-OK: CLONE_CHILD_CLEARTID did not clear the joiner's word"
grep -aqF 'E7TG-ROBUST-OK' "$LOG" \
    && ok "E7TG-ROBUST-OK: the exit left FUTEX_OWNER_DIED|tid on the mutex word the dead thread owned" \
    || bad "no E7TG-ROBUST-OK: set_robust_list's entry was not walked or not marked"

# ─── P1-A: a cloned thread forwards while its sibling is parked ──────────
# The child prints this through write(1) — a LSC_LOCAL forward — after the
# parent has stored the tid word and set `go`, which is the last step before
# it parks in FUTEX_WAIT. The parent's join cannot return until the child
# exits, and the child exits AFTER this line, so the line is only reachable
# with the child forwarding on its own pair while the leader is blocked in
# the kernel. Before P1-A the pair was the group's and the lease serialized
# that forward behind the leader; the marker's mere presence is the proof
# that the pair (and the sidecar's entry for it) is per-thread.
grep -aqF 'E7TG-CHILD-FWD-OK' "$LOG" \
    && ok "E7TG-CHILD-FWD-OK: the cloned thread forwarded on its own pair while the leader was parked" \
    || bad "no E7TG-CHILD-FWD-OK: the child's forward did not complete on its own pair"

if [ -n "$ctid" ]; then
    grep -aqF "[E7] clear-TID: TID $ctid word " "$LOG" \
        && ok "the kernel logged the clear for the child's own TID ($ctid)" \
        || bad "no '[E7] clear-TID: TID $ctid' line — the exit glue never ran for the child"
    grep -aqF "[E7] set_robust_list: TID $ctid head=" "$LOG" \
        && ok "the kernel recorded the child's robust list head (273 is kernel-local)" \
        || bad "no '[E7] set_robust_list: TID $ctid' line"
    grep -aqE "\[E7\] robust list: TID $ctid walked 1 entries, released [1-9]" "$LOG" \
        && ok "the kernel's walk found exactly the one entry and released it (FUTEX_OWNER_DIED)" \
        || bad "the robust walk did not report one walked and released entry for TID $ctid"
fi

if [ -n "$clone_line" ]; then
    ok "the kernel logged the clone: $clone_line"
    ctid="$(printf '%s\n' "$clone_line" | sed -n 's/.*TID \([0-9][0-9]*\) joins group \([0-9][0-9]*\).*/\1/p')"
    cgid="$(printf '%s\n' "$clone_line" | sed -n 's/.*TID \([0-9][0-9]*\) joins group \([0-9][0-9]*\).*/\2/p')"
    if [ -n "$ctid" ] && [ -n "$cgid" ] && [ "$ctid" != "$cgid" ]; then
        ok "the child TID ($ctid) is distinct from the group id ($cgid)"
    else
        bad "the clone line does not carry two distinct TIDs"
    fi
    grep -aq "\[E7\] thread exit: TID $ctid " "$LOG" \
        && ok "exit(60) logged the child TID $ctid as a thread-local exit" \
        || bad "no thread-exit line for the cloned TID $ctid"
else
    bad "no '[E7] clone: TID' line — clone never created a sibling"
fi

group_exits="$(grep -acF "[E7] group exit: group $gid " "$LOG")"
[ "$group_exits" -eq 1 ] \
    && ok "the group was torn down exactly once (one group-exit line)" \
    || bad "expected exactly one group-exit line, saw $group_exits"

echo ""
echo "linux_thread_probe_check: $fails failure(s)"
cp "$LOG" "${E7TP_LOG:-/tmp/linux_thread_probe_boot.log}" 2>/dev/null && \
    echo "boot log kept at ${E7TP_LOG:-/tmp/linux_thread_probe_boot.log}"
[ "$fails" -eq 0 ]