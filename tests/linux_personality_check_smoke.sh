#!/usr/bin/env bash
# linux_personality_check_smoke.sh — teeth for tests/linux_personality_check.sh.
#
# A guard nobody has watched fail is a guard nobody trusts, so every clause
# gets an arm that deletes or distorts exactly the thing it names and
# requires the guard to exit 1 SAYING WHICH. Each mutation is a mistake that
# could plausibly be made by a future edit (a store "cleaned up" as dead
# code, a predicate "simplified", a gate factored away), not an artificial
# corruption — the point is that the guard, not the author, catches it.
#
# The mutations run on COPIES (seed() below): the real tree is never
# touched, and the final baseline run on the real tree doubles as the
# seed-fidelity check — if a copy could not carry the wiring faithfully,
# the mutated runs would pass and this file would say so.
#
# A smoke that cannot run proves nothing, so every failure here is a
# failure: non-zero exit, or a mutation the guard did not name.
#
# Run:  bash tests/linux_personality_check_smoke.sh
set -uo pipefail
cd "$(dirname "$0")/.." || exit 2
# A `python3` that actually runs: on Windows, PATH's python3 is the Store
# alias (exit 49), which aborts this smoke instead of proving its teeth.
. "$(dirname "$0")/usable_python.sh" || exit 2

GUARD=tests/linux_personality_check.sh
FILES=(
    kernel/linux_abi.h
    kernel/linux_abi.c
    kernel/process.h
    kernel/process.c
    kernel/linux_thread.h
    kernel/linux_thread.c
    tests/linux_clone_host_test.c
    kernel/cap.h
    kernel/cap.c
    kernel/syscall_dispatch.c
    kernel/chan.c
    arch/x86/user_paging.h
    arch/x86/user_paging.c
    arch/x86/syscall.asm
    user/sidecar/src/linux.rs
    user/sidecar/src/entry.rs
    user/sidecar/src/e7_probe.rs
    user/sidecar/src/e7_candidate.rs
    user/sidecar/src/e7_firstuser.rs
    user/proto/src/manifest.rs
    user/sidecar/fixtures/e7_linux_probe.S
    user/sidecar/fixtures/build_candidate.sh
    kernel/elf64_load.h
    kernel/elf64_load.c
    # O8 reads the host test that EXECUTES the mid-page case (E8a), so the
    # seeded copy needs it exactly as the guard does.
    tests/cap_create_sidecar_host_test.c
    # Q (the SSE gate) reads the enable, its call site, the vector-7 chain
    # and the host test that pins the emitted order — same rule as above.
    arch/x86/fpu_enable.h
    arch/x86/lazy_fpu.c
    arch/x86/idt.c
    arch/x86/interrupt.asm
    arch/x86/switch_lazy.asm
    kernel/kernel.c
    kernel/stubs.c
    tests/fpu_enable_host_test.c
    # R (the signal seam) reads the plan's host test, same rule.
    tests/linux_personality_host_test.c
    # P (increment 26, the signal frame) reads the frame's own host test and
    # the table test that carries the "15 is not in the table yet" absence.
    tests/linux_sigframe_host_test.c
    tests/linux_syscall_table_host_test.c
    # P5–P8 (increment 27, the delivery) read the delivery's own host test;
    # P12 (increment 28) reads the LIVE check's script as well as the probe.
    tests/linux_sigdeliver_host_test.c
    tests/linux_signal_probe_check.sh
    # D (increment 31, the fault's own delivery) reads the fault plan's host
    # test, the live arm's fixture, module and check script — same rule as P12.
    tests/linux_fault_sig_host_test.c
    tests/linux_fault_sig_check.sh
    user/sidecar/fixtures/e7_fault_handler_probe.S
    user/sidecar/fixtures/e7_fault_handler_probe.flat
    user/sidecar/src/e7_thread_death.rs
    # AB (increment 32, the fault handler's return) reads its own host test,
    # the returning arm's fixture and its check script — same rule as D.
    tests/linux_fault_return_host_test.c
    tests/linux_fault_return_check.sh
    # AC (increment 33, the mask inside a trap handler) and AD (increment 34,
    # the reveal an unmask owes) read their own host test, the revealing arm's
    # fixture and its LIVE check — same rule as above.
    tests/linux_sig_mask_host_test.c
    tests/linux_fault_reveal_check.sh
    user/sidecar/fixtures/e7_fault_reveal_probe.S
    user/sidecar/fixtures/e7_fault_reveal_probe.flat
    tests/linux_fault_abandon_check.sh
    user/sidecar/fixtures/e7_fault_abandon_probe.S
    user/sidecar/fixtures/e7_fault_abandon_probe.flat
    user/sidecar/fixtures/e7_fault_return_probe.S
    user/sidecar/fixtures/e7_fault_return_probe.flat
    # Y (the soft mprotect transition) reads the helper's fake-table test.
    tests/user_map_identity_host_test.c
    # W (increment 20) reads the capture, the record, the task's name on the
    # wire, the manager that names it, and both host tests that drive them —
    # same rule as O8/Q/R above, and the reason the coverage check below now
    # exists: these eight were added to the guard in #77 and not to this
    # list, so W1–W6 failed on the copy while passing on the real tree.
    # W6 also greps the payload's release hook in env_service.c — it was read
    # by the guard but missing here, so the baseline aborted with W6 on any
    # faithful copy (found while adding clause P, 2026-11-25).
    kernel/env_service.c
    kernel/env_payload.h
    kernel/env_payload.c
    kernel/env_ckpt.h
    kernel/env_ckpt.c
    user/proto/src/env_proto.rs
    user/init/src/env_manager.rs
    tests/env_payload_host_test.c
    tests/env_ckpt_host_test.c
    # P2/P13 (increment 29, the return trip) read the census artifact by
    # path, so the seeded copy needs it exactly as the guard does.
    tools/linux_rt_sigreturn_census.txt
    # Z6 (increment 30, the thread-exit glue) reads the robust-list census,
    # the thread probe's fixture and its LIVE check, same rule as above.
    tools/linux_robust_list_census.txt
    user/sidecar/fixtures/e7_thread_probe.S
    tests/linux_thread_probe_check.sh
    # AJ (increment 49) reads the no-vDSO probe, module, check and the two
    # host tests that pin AT_SYSINFO_EHDR's absence.
    user/sidecar/src/e7_vdso_probe.rs
    user/sidecar/fixtures/e7_vdso_probe.S
    tests/linux_vdso_probe_check.sh
    tests/linux_initial_stack_host_test.c
    # AM (increment 52, epoll event source + blocking wait) reads these.
    user/sidecar/src/e7_epoll_probe.rs
    user/sidecar/fixtures/e7_epoll_probe.S
    tests/linux_epoll_probe_check.sh
    tools/linux_syscall_census_novdso.txt
    # AF/AG (increments 45-46) read the ABI-rows live probe/check and the VFS
    # socket-name/errno sources; they were missing from this seed.
    user/sidecar/fixtures/e7_abi_rows_probe.S
    tests/linux_abi_rows_probe_check.sh
    user/vfs/src/vfs.rs
    user/vfs/src/errno.rs
    user/proto/src/sockops.rs
    # Z8 (increment 30b, the clear on every death) reads both death-arm
    # fixtures, the module that spawns them and their LIVE check.
    user/sidecar/fixtures/e7_thread_fault_probe.S
    user/sidecar/fixtures/e7_thread_groupexit_probe.S
    user/sidecar/src/e7_thread_death.rs
    tests/linux_thread_death_check.sh
    # Z8 also greps the module DECLARATION and both spawn sites by literal
    # path, which the declared-path coverage check cannot see: without these
    # two the baseline aborted with Z8 on any faithful copy.
    user/sidecar/src/lib.rs
    # AK (increment 50) reads the Makefile's arm64 target, the arm64 smoke
    # kernel sources and the arm64 scope check script; they were missing
    # from this seed.
    Makefile
    kernel/kernel_arm64.c
    arch/arm64/boot_arm64.S
    arch/arm64/gic.c
    arch/arm64/gic.h
    arch/arm64/mmu.c
    arch/arm64/mmu.h
    arch/arm64/uart_pl011.c
    arch/arm64/uart_pl011.h
    arch/arm64/linker_arm64.ld
    user/Cargo.toml
    tests/linux_arm64_scope_check.sh
    .github/workflows/ci.yml
    # AL (increment 51) reads the futex table/allowlist, its host test and the
    # live probe/check; they were missing from this seed.
    kernel/linux_futex.h
    kernel/linux_futex.c
    tests/linux_futex_host_test.c
    user/sidecar/fixtures/e7_futex_probe.S
    tests/linux_futex_probe_check.sh
)

for f in "${FILES[@]}" "$GUARD"; do
    [ -f "$f" ] || { echo "ABORT: $f missing." >&2; exit 2; }
done

# ─── The seed covers every file the GUARD reads ────────────────────────────
# A seeded copy is only faithful if it carries the inputs every clause reads,
# and this list is maintained by hand while the guard's reads are not: W1–W6
# went into the guard in #77 and not into FILES, so all six ran against a copy
# with the file absent. grep on a missing file is a non-zero exit, so six
# clauses failed on the COPY while passing on the real tree, and the baseline
# aborted with the reason truncated to its first five lines. The guard
# declares every file it reads as a plain `NAME=path` line at the head of its
# section (ROOT is the sole assignment that is not a path), so the seed can be
# held to that declaration instead of to a second hand-kept list. A read added
# to the guard without a line above now fails BY NAME, before any tooth runs.
unseeded=""
seeded=" ${FILES[*]} "
for p in $(grep -E '^[A-Z][A-Z0-9_]*=[a-z]' "$GUARD" | cut -d= -f2); do
    # A case glob over the joined list, for the same pipefail reason as
    # tooth() below: `printf | grep -q` can take SIGPIPE and report a seeded
    # path as unseeded, which would abort this smoke for the wrong cause.
    case "$seeded" in
        *" $p "*) ;;
        *) unseeded="$unseeded $p" ;;
    esac
done
if [ -n "$unseeded" ]; then
    echo "ABORT: the seed does not carry every file the guard reads:$unseeded" >&2
    echo "       Add them to FILES above: a clause whose input the copy lacks" >&2
    echo "       fails on the copy and passes on the real tree — which is how" >&2
    echo "       W1–W6 went unnoticed until CI ran this smoke." >&2
    exit 2
fi

W="$(mktemp -d)" || { echo "ABORT: mktemp failed." >&2; exit 2; }
cleanup() { rm -rf "$W"; return 0; }
trap cleanup EXIT

seed() {
    local d="$1" f
    rm -rf "$d"
    for f in "${FILES[@]}"; do
        mkdir -p "$d/$(dirname "$f")"
        cp "$f" "$d/$f" || return 1
    done
    return 0
}

run_guard() { LINUX_PERSONALITY_CHECK_ROOT="$1" bash "$GUARD" 2>&1; }

pass=0
fail=0

# tooth <name> <clause> <description> <dir> — the guard must exit 1 and the
# output must name <clause>. Anything else is a smoke failure: a guard that
# stays green under its own mutation is the vacuous pass this file exists to
# refuse.
tooth() {
    local name="$1" clause="$2" desc="$3" d="$4" out rc named=0
    # VACUITY GUARD. A sed whose pattern stopped matching leaves the copy
    # pristine; the guard then passes and this tooth reports "did not bite",
    # pointing at the guard when the drift was in the mutation. Prove the
    # mutation landed before the guard is asked to react to it.
    if diff -r "$W/base" "$d" >/dev/null 2>&1; then
        echo "TOOTH FAIL $name — mutation did not apply: the seeded copy is byte-identical to the baseline, so this tooth would assert against a pristine tree"
        fail=$((fail+1))
        return
    fi
    out="$(run_guard "$d")"; rc=$?
    # The verdict is a CASE, not `printf | grep -q`. This file runs under
    # `set -o pipefail`, and grep -q exits at its FIRST match, so the printf
    # feeding it can take SIGPIPE and the pipeline reports 141 — the tooth is
    # then scored un-bitten although the guard named the clause. It is not
    # theoretical: a full runner pass reported capture-removed (C) and
    # fd-copy-user-check-gone (M4) as "rc=1, clause named 1 time(s)" and
    # failed them, while both passed when run alone. A case glob reads the
    # text bash already holds, so there is no writer to kill.
    case "$out" in
        *"FAIL: $clause."*) named=1 ;;
    esac
    if [ "$rc" -eq 1 ] && [ "$named" -eq 1 ]; then
        echo "TOOTH OK   $name — guard exited 1 naming $clause"
        pass=$((pass+1))
    else
        echo "TOOTH FAIL $name — guard rc=$rc (want 1), clause '$clause' $(printf '%s\n' "$out" | grep -c "FAIL: $clause\.") time(s)"
        printf '%s\n' "$out" | grep "FAIL:" | head -4 | sed 's/^/           /'
        fail=$((fail+1))
    fi
}

echo "linux_personality_check_smoke — teeth for the E7 increment-2 wiring"
echo "and increment-3 delivery guard, §5.3's one-MSR seam (clause set L),"
echo "increment 5's fd-class byte crossing (clause set M), increment 6's"
echo "mem-class budget span (clause set N), and increment 7's image class —"
echo "the ONE ELF mapper, the §5.2 stack and its environment-crossing"
echo "record (clause set O, including O6/O7)"
echo "and increment 10's signal seam (clause set R) — the three-number"
echo "answers, the plan's first-trap refusals and the SignalKill delivery"
echo "and increments 23–24's input class (clause set S) — buffered"
echo "console reads, the parked read, poll's rewritten array and its"
echo "timed wakeup"
echo "and increment 12's reply payload (clause set T) — the copy-IN's"
echo "first-trap destination plan, the deliver's three shapes, the"
echo "two-phase writable copy and the stage's four-place lifecycle"
echo "and increment 16's anonymous-map seam (clause set V) — the"
echo "first-trap ladder, the verdict's two-cursor re-check, the FIXED"
echo "replace's frame return and invlpg, and the fixture's map block"
echo "and increment 26's signal frame (clause P) — the rt_sigframe the"
echo "guest's libc reads, its compiler-pinned offsets, the altstack and"
echo "mask rules, and the dispatch that is deliberately still absent"
echo "and increment 25's munmap seam (clause set X) — the first-trap"
echo "range refusal, the verdict's page walk and frame return, the"
echo "sidecar's below-break twin, and the probe's E7MEM-MUNMAP-OK proof"
echo "and §10.15's soft-protected mprotect (clause set Y) — the"
echo "frame-preserving transition, the deliberate live fault, and its"
echo "success/denial markers"
echo "========================================================================"
echo

# ─── Baseline: the unmutated copy passes (vacuity control) ────────────────
seed "$W/base"
if out="$(run_guard "$W/base")" && [ $? -eq 0 ]; then
    echo "ok:   baseline — the seeded copy passes the guard unmutated"
else
    echo "ABORT: baseline — the seeded copy does not pass the guard unmutated:"
    printf '%s\n' "$out" | grep "FAIL:" | head -5 | sed 's/^/       /'
    exit 2
fi
echo

# ─── Teeth ────────────────────────────────────────────────────────────────

# C: the capture store deleted — "dead code" is how a six-instruction
# sequence disappears; the arguments are then destroyed before C reads them.
seed "$W/t1"
sed -i '/mov \[gs:0x50\], rdi/d' "$W/t1/arch/x86/syscall.asm"
tooth capture-removed C "one of the six argument captures is deleted" "$W/t1"

# C: a capture redirected onto a FROZEN syscall_regs offset — the desync
# static assert B1 cannot catch because it lives in the asm.
seed "$W/t2"
sed -i 's/mov \[gs:0x78\], r9/mov [gs:0x48], r9/' "$W/t2/arch/x86/syscall.asm"
tooth capture-wrong-offset C "a capture store lands on syscall_regs' frozen [gs:0x48]" "$W/t2"

# B1: the static assert deleted — a C-side reorder would then be silent.
seed "$W/t3"
sed -i '/offsetof(struct PerCPUData, linux_args) == 0x50/d' "$W/t3/arch/x86/user_paging.h"
tooth static-assert-dropped B1 "the linux_args frozen-offset assert is gone" "$W/t3"

# D: the predicate inverted to SLS — §10.3's decisive tooth at source
# level: SLS tasks would take the Linux branch and Linux tasks the chains.
seed "$W/t4"
sed -i 's/linux_personality_intercepts(cur->personality)/linux_personality_intercepts(PROC_PERSONALITY_SLS)/' "$W/t4/kernel/syscall_dispatch.c"
tooth gate-inverted D "the branch now claims SLS tasks instead of Linux ones" "$W/t4"

# D: the branch deleted outright — the number collision unguarded.
seed "$W/t5"
sed -i 's/if (cur \&\& linux_personality_intercepts(cur->personality)) {/if (0) {/' "$W/t5/kernel/syscall_dispatch.c"
tooth branch-removed D "the personality branch is dead-coded away" "$W/t5"

# F1: the spawn syscall passes SLS — a Linux-named spawn creating a plain
# SLS task; the mismatch would be silent until the task's first trap.
seed "$W/t6"
python3 - "$W/t6/kernel/cap.c" <<'PY'
import sys
p = sys.argv[1]
s = open(p, encoding='utf-8').read()
old = "                                  &ch_r, req->target_partition,\n                                  PROC_PERSONALITY_LINUX);"
new = "                                  &ch_r, req->target_partition,\n                                  PROC_PERSONALITY_SLS);"
assert old in s, "anchor not found"
open(p, 'w', encoding='utf-8', newline='').write(s.replace(old, new, 1))
PY
tooth spawn-personality-dropped F1 "sys_sls_linux_spawn now passes PROC_PERSONALITY_SLS" "$W/t6"

# E: the slot reset deleted — the next occupant inherits a personality.
seed "$W/t7"
sed -i '/pd->personality = PROC_PERSONALITY_SLS;/d' "$W/t7/kernel/process.c"
tooth clear-dropped E "the reused-slot personality reset is gone" "$W/t7"

# F2: the E2 authority gate neutralised — any process could spawn tasks.
seed "$W/t8"
sed -i 's/if (!parent->sidecar_authority) {/if (0) {/' "$W/t8/kernel/cap.c"
tooth authority-gate-off F2 "the sidecar_authority gate is neutralised" "$W/t8"

# ─── Increment-3 teeth (§3.3 steps 5-7) ─────────────────────────────────

# I1: the post deleted — the task parks for a reply nobody will ever be
# asked for; the park machinery stays healthy, so nothing else notices.
seed "$W/t9"
sed -i '/r = cap_send_msg(pid, ch_w, msg, msg_len, NULL, 0, 0, 0);/d' "$W/t9/kernel/chan.c"
tooth forward-post-removed I1 "the post before the park is deleted" "$W/t9"

# I2: the arm never set — cap_maybe_handoff then does a send-handoff whose
# sysret returns to ring-3 MID-forward with its hardcoded rax=0.
seed "$W/t10"
sed -i '/cur->park_syscall = SYS_LINUX_TRAP_RESUME;/d' "$W/t10/kernel/syscall_dispatch.c"
tooth forward-arm-missing I2 "the arm-before-post stamp is gone" "$W/t10"

# I3: the in-flight check inverted — now a stray ring-3 trap wearing the
# resume number takes the reply arm, and an armed forward misses its resume.
seed "$W/t11"
sed -i 's/if (!linux_forward_resume_is_live(/if (linux_forward_resume_is_live(/' "$W/t11/kernel/syscall_dispatch.c"
tooth resume-gate-inverted I3 "the resume arm no longer checks the in-flight state" "$W/t11"

# J1: the reply status returned raw — the sidecar's CAP_ENOSYS (-10) lands
# in rax as a CAP code no errno can produce (§5.7).
seed "$W/t12"
sed -i 's/return (uint64_t)(int64_t)linux_errno_from_cap(req->status);/return req->status;/' "$W/t12/kernel/linux_abi.c"
tooth reply-status-unmapped J1 "apply_reply no longer maps the status through §5.7" "$W/t12"

# J2: the echo check dead-coded — "no answer that was not an answer" is
# the whole of §5.7 one level up.
seed "$W/t13"
sed -i 's/if (req->num != expect)/if (0)/' "$W/t13/kernel/linux_abi.c"
tooth echo-check-dropped J2 "the num-echo refusal is gone from apply_reply" "$W/t13"

# K: the service call unhooked — requests stay queued while their task
# parks forever, and the wait set never learns to wake the sidecar.
#
# The call gained a fourth argument (the SocketOps client M1's network
# bridge needs) after this tooth was written, so its pattern must be kept
# in step with the source: a mutation that never happened reads exactly
# like one that happened and was caught, and only this tooth's verdict
# distinguishes them. It and three others (M6, O7, T5) had gone stale this
# way against earlier source changes, unseen because the baseline aborted
# before any tooth could run.
seed "$W/t14"
sed -i 's/crate::linux::service(\&RealKernel, \&booted\.console, vfs, net);//' "$W/t14/user/sidecar/src/entry.rs"
tooth service-unhooked K "the entry loop no longer services the Linux children" "$W/t14"

# K1: the default arm becomes a silent success — §11 Q5's forbidden answer
# to an unimplemented syscall.
seed "$W/t15"
sed -i 's/_ => Answer::Reply(0, E_NOSYS)/_ => Answer::Reply(0, STATUS_OK)/' "$W/t15/user/sidecar/src/linux.rs"
tooth default-arm-success K1 "the default arm now fakes a success instead of refusing ENOSYS" "$W/t15"

# K2: the wire size drifts one byte — the compile-time assert is the last
# thing between a layout change and an eternity of -EPROTO.
seed "$W/t16"
sed -i 's/pub const LINUX_SYSCALL_REQ_BYTES: usize = 72;/pub const LINUX_SYSCALL_REQ_BYTES: usize = 71;/' "$W/t16/user/sidecar/src/linux.rs"
tooth wire-size-drift K2 "the 72-byte pin moved to 71" "$W/t16"

# K3: the num echo never written — the kernel compares the echo against the
# first trap's number and would refuse every reply -EPROTO.
seed "$W/t17"
sed -i 's/payload\[0\.\.8\]\.copy_from_slice(\&num\.to_le_bytes());//' "$W/t17/user/sidecar/src/linux.rs"
tooth reply-missing-num-echo K3 "the reply no longer fills the echoed num field" "$W/t17"

echo
# ─── Restore check: the real tree was never touched ───────────────────────
if out="$(LINUX_PERSONALITY_CHECK_ROOT= bash "$GUARD")" && [ $? -eq 0 ]; then
    echo "RESTORE OK — the REAL tree still passes the guard (every mutation lived in a copy)"
    pass=$((pass+1))
else
    echo "RESTORE FAIL — the real tree no longer passes the guard:"
    printf '%s\n' "$out" | grep "FAIL:" | head -5 | sed 's/^/           /'
    fail=$((fail+1))
fi

# ─── §5.3 teeth (the plan's increment 4: the one-MSR seam) ──────────────

# L: the writer's body gutted — a user_write_fs_base that writes nothing is
# the worst form of this bug: every caller looks correct, the MSR never moves.
seed "$W/t18"
sed -i 's/    wrmsr(MSR_FS_BASE, base);//' "$W/t18/arch/x86/user_paging.c"
tooth fs-writer-gutted L "user_write_fs_base no longer writes MSR_FS_BASE" "$W/t18"

# L1: the gate's zeroing dropped — the invariant then starts FALSE and every
# later switch-in merely happens to overwrite firmware's leftover value.
seed "$W/t19"
sed -i 's/    wrmsr(MSR_FS_BASE, 0);//' "$W/t19/arch/x86/user_paging.c"
tooth fs-baseline-gone L1 "gate init no longer zeroes MSR_FS_BASE" "$W/t19"

# L2: the slot-reuse clear deleted — the reused slot hands the next occupant
# its predecessor's TLS base, live in the MSR, from its very first schedule.
seed "$W/t20"
sed -i '/pd->fs_base = 0;/d' "$W/t20/kernel/process.c"
tooth fs-clear-dropped L2 "the reused-slot fs_base reset is gone" "$W/t20"

# L3: the switch-in write deleted — two Linux tasks running back to back
# silently share the first one's TLS base, with nothing observable at all.
seed "$W/t21"
sed -i '/user_write_fs_base(next->fs_base);/d' "$W/t21/kernel/process.c"
tooth fs-switch-unloaded L3 "the switch-in no longer loads the incoming task's FSBASE" "$W/t21"

# L4: the apply write gutted — the grant is decided, the reply accepted, and
# the task returns to a base that never moved: a silent lie to ring-3.
seed "$W/t22"
sed -i 's/ *user_write_fs_base(cur->fs_base);//' "$W/t22/kernel/syscall_dispatch.c"
tooth fs-apply-missing L4 "the granted SET_FS no longer writes the MSR at the reply" "$W/t22"

# L5: the predicate's cmd word dropped — now ANY arch_prctl (GET_FS, SET_GS,
# an unknown cmd) stages a write of args[1], and the apply turns a GET into
# a SET the sidecar never granted.
seed "$W/t23"
sed -i 's/return num == LINUX_ARCH_PRCTL && cmd == LINUX_ARCH_SET_FS;/return num == LINUX_ARCH_PRCTL;/' "$W/t23/kernel/linux_abi.c"
tooth fs-predicate-loosened L5 "the stage/apply predicate ignores the cmd word" "$W/t23"

# L6: the sidecar's canonical bound widened to "any u64" — the grant then
# waves through exactly the values the kernel's re-check exists to refuse,
# and -EINVAL becomes unreachable from the policy side.
seed "$W/t24"
sed -i 's/(0x1002, a) if a <= 0x0000_7FFF_FFFF_FFFF => {/(0x1002, a) if a <= 0xFFFF_FFFF_FFFF_FFFF => {/' "$W/t24/user/sidecar/src/linux.rs"
tooth fs-sidecar-bound-loosened L6 "the sidecar's FS-base bound admits every u64" "$W/t24"

# ─── Increment-5 teeth (the fd class: the kernel copy, the fd table) ──────

# M1: the chunk grown past the channel's payload bound — the crossing dies
# at post time for big writes only, while every small-write clause stays green.
seed "$W/t25"
sed -i 's/#define LINUX_FD_WRITE_CHUNK  *[0-9]*u/#define LINUX_FD_WRITE_CHUNK  8192u/' "$W/t25/kernel/linux_abi.h"
tooth fd-chunk-oversized M1 "the write chunk exceeds the channel payload bound" "$W/t25"

# M2: the copy never attached — the header then describes bytes that are
# not in the message, and the sidecar's invariant check (rightly) refuses
# every write as malformed.
seed "$W/t26"
sed -i '/linux_user_copy_out(fwd +/d' "$W/t26/kernel/syscall_dispatch.c"
tooth fd-copy-detached M2 "the copy call is gone — no bytes ever attach" "$W/t26"

# M2: the clamp dropped from the description — header, payload and the rax
# the task will read become three different truths. The clamp is WRITE-only
# (S1), so match the current predicate; the old `if (plan.len)` form is a
# no-op on today's source.
seed "$W/t27"
sed -i 's/if (num == LINUX_WRITE && plan.len) largs\[2\] = plan.len;//' "$W/t27/kernel/syscall_dispatch.c"
tooth fd-clamp-dropped M2 "args[2] no longer carries the clamp" "$W/t27"

# M3: the send hard-codes 72 — the attached bytes exist everywhere in the
# tree except the one call that crosses the channel.
seed "$W/t28"
sed -i 's/r = cap_send_msg(pid, ch_w, msg, msg_len, NULL, 0, 0, 0);/r = cap_send_msg(pid, ch_w, msg, 72, NULL, 0, 0, 0);/' "$W/t28/kernel/chan.c"
tooth fd-send-drops-bytes M3 "the post sends only the header, dropping the payload" "$W/t28"

# M4: the USER check deleted — the copy then reads any present page the
# walk reaches, which is the whole security boundary of the crossing.
seed "$W/t29"
sed -i '/!(e & LAB_PTE_USER)/d' "$W/t29/kernel/linux_abi.c"
tooth fd-copy-user-check-gone M4 "the walker no longer requires USER at every level" "$W/t29"

# M5: the EBADF constant drifted — every unknown-descriptor refusal would
# reach the task as a different errno than the policy meant (§5.7).
seed "$W/t30"
sed -i 's/const E_BADF: i32 = -2;/const E_BADF: i32 = -1;/' "$W/t30/user/sidecar/src/linux.rs"
tooth fd-ebadf-drifted M5 "the sidecar's E_BADF no longer pins CAP_EBADF (-2)" "$W/t30"

# M6: the payload invariant neutralised — bytes that are not the ones the
# task wrote (or a count that disagrees with the header) would be performed
# on the console without a check.
#
# The single `!= expected` test became the range arm (a path number carries
# two strings' bytes, so the bound is lo..hi); this mutation dead-codes THAT
# check, which is the same "cannot happen" edit the tooth has always made.
seed "$W/t31"
sed -i 's/if rr.len < lo || rr.len > hi {/if false {/' "$W/t31/user/sidecar/src/linux.rs"
tooth fd-payload-check-off M6 "the request-length invariant is dead-coded" "$W/t31"

# ─── Increment-6 teeth (the mem class: the budget span, the W^X refusal) ──

# N1: the group's destroy loses the break — a reused slot's group keeps
# its predecessor's brk_cur, and the next occupant's first granted growth
# maps pages at a break nobody asked for.
seed "$W/t32"
sed -i '/g->brk_cur = 0;/d' "$W/t32/kernel/linux_thread.c"
tooth mem-clear-dropped N1 "the reused-slot brk state reset is gone" "$W/t32"

# N2: the stamp made unconditional — every SLS sidecar (init, DM, every
# driver) is handed a Linux heap span, and the span no longer follows the
# manifest that declared it.
seed "$W/t33"
python3 - "$W/t33/kernel/cap.c" <<'PY'
import sys
p = sys.argv[1]
s = open(p, encoding='utf-8').read()
old = "    if (personality == PROC_PERSONALITY_LINUX) {\n        group_heap_base"
new = "    if (1) {   /* SLS slots get a Linux span too */\n        group_heap_base"
assert old in s, "anchor not found"
open(p, 'w', encoding='utf-8', newline='').write(s.replace(old, new, 1))
PY
tooth mem-span-unconditional N2 "the span stamp is no longer keyed on the LINUX personality" "$W/t33"

# N3: the kernel's first-trap W|X refusal dead-coded at its policy
# predicate — now only the sidecar's arm refuses, and one Rust edit away
# from W|X pages.
seed "$W/t34"
sed -i 's/if (linux_mprotect_refuses_wx(req->prot)) return -LINUX_EPERM;/if (0) return -LINUX_EPERM;/' "$W/t34/kernel/linux_abi.c"
tooth wx-firsttrap-off N3 "the dispatcher's first-trap W|X refusal is dead-coded" "$W/t34"

# N3: the sidecar's twin dead-coded — now only the kernel's plan refuses.
seed "$W/t35"
sed -i 's/if prot & 0x2 != 0 && prot & 0x4 != 0 {/if false {/' "$W/t35/user/sidecar/src/linux.rs"
tooth wx-sidecar-off N3 "the sidecar's W|X arm is dead-coded" "$W/t35"

# N4: the verdict's malformed branch dead-coded — a grant that escaped the
# span or echoed the wrong value would still be mapped.
seed "$W/t36"
sed -i 's/if (v.malformed) {/if (0) {/' "$W/t36/kernel/syscall_dispatch.c"
tooth brk-malformed-off N4 "the verdict's malformed branch is dead-coded" "$W/t36"

# N5: the un-partitioned allocator swapped in — brk pages bypass the
# frame quota entirely, the very ceiling §5.4 rests on.
seed "$W/t37"
sed -i 's/void \*frame = allocate_physical_ram_frame_for_partition(cur->partition_id);/void *frame = allocate_physical_ram_frame();/' "$W/t37/kernel/syscall_dispatch.c"
tooth mem-uncharged-frames N5 "brk frames no longer come from the partition-charged allocator" "$W/t37"

# N5: the zero-fill dropped — the pool recycles frames across tasks and
# partitions, so a fresh heap page would carry its last tenant's bytes.
seed "$W/t38"
sed -i '/w\[zi\] = 0;/d' "$W/t38/kernel/syscall_dispatch.c"
tooth mem-unzeroed-frames N5 "brk frames are no longer zero-filled before the task can read them" "$W/t38"

# N6: the unwind's read-back deleted — a frame-exhausted grant leaks every
# frame it already mapped, and nobody can say which they were.
seed "$W/t39"
sed -i '/f = linux_user_page_frame(/d' "$W/t39/kernel/syscall_dispatch.c"
tooth mem-unwind-gone N6 "the mid-batch unwind no longer reads the frames back" "$W/t39"

# N7: the refusal shape lies — an ENOSYS where Linux returns the CURRENT
# break: every libc's brk wrapper reads the return against its request.
seed "$W/t40"
sed -i 's/Answer::Reply(brk.cur, STATUS_OK)/Answer::Reply(0, E_NOSYS)/' "$W/t40/user/sidecar/src/linux.rs"
tooth brk-refusal-errno N7 "the brk refusal answers an errno instead of the unchanged break" "$W/t40"

# N8: the probe's positive marker deleted — the mem block would still run
# but prove nothing on serial, which is exactly the vacuity the marker
# discipline exists to refuse.
seed "$W/t41"
sed -i '/E7MEM-BRK-OK/d' "$W/t41/user/sidecar/fixtures/e7_linux_probe.S"
tooth mem-probe-marker-gone N8 "the probe's mem-block positive marker is gone" "$W/t41"

# ─── Increment-7 teeth (the image class: the ONE ELF mapper, the §5.2 stack) ──

# O1: the ET_EXEC gate inverted — every real candidate IS ET_EXEC, so the
# inverted gate refuses the only images the mapper exists for and admits
# the ET_DYN it must never bias (§5.1).
seed "$W/t42"
sed -i 's/if (ehdr->e_type != ELF_ET_EXEC) {/if (ehdr->e_type == ELF_ET_EXEC) {/' "$W/t42/kernel/elf64_load.c"
tooth elf-gate-inverted O1 "the ET_EXEC gate is inverted (ET_EXEC refused, everything else admitted)" "$W/t42"

# O2: the magic dispatch deleted — every ELF falls into the flat mapper
# and enters at base+offset while its segments sit at their linked vaddrs.
seed "$W/t43"
sed -i '/image_is_elf = elf_blob_has_magic(/d' "$W/t43/kernel/cap.c"
tooth elf-dispatch-gone O2 "the create's magic dispatch is gone" "$W/t43"

# O3a: region_vaddr pointed at the HOST/phys address of the stack region —
# every pointer in the image and the returned %rsp become physical
# addresses, which a libc dereferences in its OWN space and faults on.
# (The live bug increment 7's measurement caught; the cap host test pins
# the fixed form.)
seed "$W/t44"
sed -i 's/sp.region_vaddr = stack_base;/sp.region_vaddr = linux_stack_phys;/' "$W/t44/kernel/cap.c"
tooth stack-image-phys-pointers O3 "the stack image's pointers are no longer child vaddrs" "$W/t44"

# O3b: the image's region grown back over the BIB's top page — step 9's
# unconditional BIB write then clobbers the strings/auxv the builder just
# wrote, and the child reads its own argc as the BIB magic.
seed "$W/t45"
sed -i 's/(size_t)stk_pages \* 4096 - 4096, &sp)/(size_t)stk_pages * 4096, \&sp)/' "$W/t45/kernel/cap.c"
tooth stack-image-bib-clobber O3 "the §5.2 image no longer stops below the BIB page" "$W/t45"

# O4: the entropy gate dead-coded — a zero-filled AT_RANDOM ships silently
# and every canary seeded from it is worth nothing.
seed "$W/t46"
sed -i 's/if (entropy_get(rnd, sizeof rnd) != ENTROPY_OK) {/if (0) {/' "$W/t46/kernel/cap.c"
tooth stack-image-no-entropy O4 "the AT_RANDOM entropy gate is dead-coded" "$W/t46"

# O5: the candidate's spawn arm deleted — the boot measures only the flat
# mapper again and every §5.1/§5.2 clause stays argued, not observed.
seed "$W/t47"
sed -i '/crate::e7_candidate::spawn(/d' "$W/t47/user/sidecar/src/entry.rs"
tooth candidate-spawn-gone O5 "the census candidate's spawn arm is gone" "$W/t47"

# O1b: the mapper routed back through user_map_page — a low-linked
# segment's leaf is written through the shared kernel identity map's
# huge-page entry and the child's first instruction fetch #PFs (the live
# finding of increment 7's first census boot: rip=0x400000, error 0x15,
# [LOADER] claiming R-X).
seed "$W/t48"
sed -i 's/cap_arch_map_page((uint64_t)(uintptr_t)pml4,/user_map_page(pml4,/' "$W/t48/kernel/elf64_load.c"
tooth elf-unsafe-walk O1 "the ELF mapper routes its segments through user_map_page (the unsafe walk)" "$W/t48"

# ─── O6/O7 teeth (§5.2's environment-crossing record, ARGENV) ───────────────

# t49 (O6): the site's envp consult deleted — the record parses and is
# then IGNORED, and every Linux child silently gets the empty environment
# again while argc (the only thing the other clauses read) looks right.
seed "$W/t49"
sed -i '/for (uint32_t i = 0; i < m.envc; i++)/d' "$W/t49/kernel/cap.c"
sed -i '/envp\[m.envc\] = 0;/d' "$W/t49/kernel/cap.c"
tooth envp-consult-gone O6 "the §5.2 site no longer consults the ARGENV record's envp" "$W/t49"

# t50 (O6): the parse's exact-consumption refusal neutralised — a record
# with bytes trailing its strings would be silently accepted (and, with
# the other refusals edited the same way, truncated lists would read as
# success — the failure mode refusing-by-name exists to end).
seed "$W/t50"
sed -i 's/if (q != rp + rlen) return CAP_EINVAL;/if (0) {}/' "$W/t50/kernel/cap.c"
tooth argenv-parse-loosened O6 "the ARGENV parse no longer refuses trailing bytes" "$W/t50"

# t51 (O7): the firstuser's record dropped — the designated first user
# (the only child that READS its environment) would cross with none, and
# the boot would read green because argc is still { name } either way.
#
# The firstuser's argv moved from the literal { USER_NAME } to the gate's own
# command line, so the mutation follows `argv`: what the tooth breaks is the
# record crossing, not any one spelling of who the first user is.
seed "$W/t51"
sed -i 's/argenv: Some(ArgEnv::new(argv, LINUX_DEFAULT_ENV)),/argenv: None,/' "$W/t51/user/sidecar/src/e7_firstuser.rs"
tooth firstuser-argenv-gone O7 "the firstuser no longer crosses the ARGENV record" "$W/t51"

# t52 (O7): the shared default-environment list renamed out from under
# the spawn sites — the two halves of the twin would drift apart, which
# is why the list is ONE constant rather than three inline copies.
seed "$W/t52"
sed -i 's/pub const LINUX_DEFAULT_ENV/pub const XENV/' "$W/t52/user/sidecar/src/linux.rs"
tooth env-list-gone O7 "the shared LINUX_DEFAULT_ENV list is gone from linux.rs" "$W/t52"

# ─── O8 teeth (increment 8, step 1: a PT_LOAD that starts MID-PAGE) ────────

# t53: the page anchor pointed back at the SEGMENT's start — the exact
# assumption that killed the first user (§10.13's step-0 diagnosis): every
# byte of a mid-page segment lands (p_vaddr & 0xFFF) early in vaddr space,
# .init_array reads back 0x28, and the child dies at rip=0x28 before main.
seed "$W/t53"
sed -i 's/uint64_t page_base = s->p_vaddr & ~(uint64_t)4095u;/uint64_t page_base = s->p_vaddr;/' "$W/t53/kernel/elf64_load.c"
tooth elf-midpage-shift O8 "the mapper anchors at the SEGMENT start again, so a mid-page LOAD lands (p_vaddr \& 0xFFF) bytes early" "$W/t53"

# t54: the shared-page refusal dead-coded — a second LOAD covering a page
# the first already owns maps the one frame twice, silently discarding the
# first segment's bytes and its permissions.
seed "$W/t54"
sed -i 's/if (a_lo < b_hi && b_lo < a_hi) {/if (0) {}/' "$W/t54/kernel/elf64_load.c"
tooth elf-shared-page-no-refusal O8 "two LOADs sharing a page are no longer refused by name" "$W/t54"

# ─── Q teeth (the SSE gate: CR4.OSFXSR, its order, and the vector-7 chain) ─

# t70: the BSP call deleted — the gate exists, is compiled, is host-tested,
# and runs on NOBODY: every ring-3 SSE instruction is #UD again (the
# measured musl-abort pxor death) while every other clause stays green.
seed "$W/t70"
sed -i '/^    fpu_enable_sse();$/d' "$W/t70/kernel/kernel.c"
tooth sse-gate-never-called Q1 "kernel.c no longer calls fpu_enable_sse() before the trap gate opens ring 3" "$W/t70"

# t71: the OSFXSR bit moved one position — CR4 gains bit 8 (reserved!) and
# never gains bit 9, so SSE stays #UD; a wrong bit is exactly the class of
# error a comment cannot catch, which is why the host test pins the SDM's
# own numbers and this clause pins the name.
seed "$W/t71"
sed -i '0,/(1ull << 9)/s//(1ull << 8)/' "$W/t71/arch/x86/fpu_enable.h"
tooth sse-osfxsr-bit-moved Q1 "CR4.OSFXSR is no longer bit 9" "$W/t71"

# t72: the CPUID refusal neutralised — the CR4 write now happens on any CPU
# regardless of SSE support; on one without SSE the write #GPs and the
# machine triple-faults under -no-reboot with no trace at all.
seed "$W/t72"
sed -i 's/if (!fpu_cpuid_has_sse(edx)) {/if (0) {}/' "$W/t72/arch/x86/lazy_fpu.c"
tooth sse-cpuid-refusal-gone Q2 "the SSE gate no longer refuses by name on a CPU without SSE" "$W/t72"

# t73: the ldmxcsr deleted — the x87 core is initialised but MXCSR keeps
# whatever garbage it powers up with, so the "all exceptions masked"
# invariant the runtime assumes is not actually established.
seed "$W/t73"
sed -i '/__asm__ volatile("ldmxcsr/d' "$W/t73/arch/x86/lazy_fpu.c"
tooth sse-mxcsr-unloaded Q2 "the gate no longer loads the masked-reset MXCSR after fninit" "$W/t73"

# t74: the vector-7 gate pointed at the wrong stub — a #NM (reachable the
# moment anyone arms CR0.TS) lands on a stub that does not handle it: the
# same silent-triple-fault class under -no-reboot that made the #UD
# diagnosis possible only by luck of the general handler existing.
seed "$W/t74"
sed -i 's/(uint64_t)isr7_stub/(uint64_t)isr9_stub/' "$W/t74/arch/x86/idt.c"
tooth sse-nm-gate-misrouted Q3 "vector 7 no longer routes to isr7_stub" "$W/t74"

# t75: a call site for the dormant lazy switch appears — CR0.TS would now
# arm on every switch-in while the handler's xsave needs CR4.OSXSAVE,
# which the gate deliberately never sets: the first #NM would #UD inside
# its own handler, and the doc's 'XMM is not switched per task' claim
# stops being true without anything reddening.
seed "$W/t75"
printf '\nvoid sse_smoke_t75(void);
void sse_smoke_t75(void) { extern void perform_lazy_context_switch(void*, void*); perform_lazy_context_switch(0, 0); }
' >> "$W/t75/kernel/process.c"
tooth sse-lazy-woken Q4 "a .c file now calls perform_lazy_context_switch() (the lazy path is no longer dormant)" "$W/t75"

# ─── R: the signal seam (§10.13's step 2) ──────────────────────────────

# t76: the sigsetsize refusal silenced — a caller claiming a 4-byte sigset
# would have its bytes silently reinterpreted as an 8-byte mask, and the
# host test's literal -EINVAL check would catch it too, but the GUARD must
# be the thing that reddens at source level.
seed "$W/t76"
sed -i 's/p.refuse = -LINUX_EINVAL;/p.refuse = 0;/' "$W/t76/kernel/linux_abi.c"
tooth sigplan-einval-refusal-gone R1 "the plan's sigsetsize refusal no longer refuses" "$W/t76"

# t77: the dispatch's first-trap return deleted — the refusal is still
# computed, but the request now posts anyway: the sidecar answers a call
# whose kernel half already decided it could not be served.
seed "$W/t77"
sed -i '/return (uint64_t)(int64_t)splan.refuse;/d' "$W/t77/kernel/syscall_dispatch.c"
tooth sigplan-refusal-returns-late R2 "the dispatch no longer returns the plan's refusal from the first trap" "$W/t77"

# t78: the tkill arm renamed away — the number the firstuser's raise()
# takes (tkill, 200) falls to the default ENOSYS arm, so SIGABRT never
# terminates and abort() walks into its hlt: the exact boot death this
# seam exists to end, back by name.
seed "$W/t78"
sed -i 's/LINUX_TKILL => {/LINUX_TKILL_NEVER => {/' "$W/t78/user/sidecar/src/linux.rs"
tooth tkill-arm-gone R4 "the sidecar no longer answers tkill (200)" "$W/t78"

# t79: the terminate arm answers success — the silent lie of this whole
# clause set: raise(SIGABRT) returns 0, abort() believes the signal was
# delivered, and the task keeps running instead of being reaped.
seed "$W/t79"
sed -i 's/ACT_TERMINATE => Answer::SignalKill(no),/ACT_TERMINATE => Answer::Reply(0, STATUS_OK),/' "$W/t79/user/sidecar/src/linux.rs"
tooth terminate-answers-success R4 "a default-terminate signal no longer converges on SignalKill" "$W/t79"

# t80: the handler install's RECORD deleted — the arm still answers
# success but stores nothing, so a later oldact reports a default the
# caller never installed while the install claimed to land.
seed "$W/t80"
sed -i 's|sig\.act\[args\[0\] as usize\] = act;|/* handler install not recorded */|' "$W/t80/user/sidecar/src/linux.rs"
tooth handler-install-not-recorded R5 "a handler install is no longer recorded (oldact would return a default it never installed)" "$W/t80"

# t81: tkill's tid scope deleted — any sender may signal any tid through
# this arm, silently re-targeted instead of answered ESRCH.
seed "$W/t81"
sed -i 's/if sig.tid == 0 || args\[0\] as u32 != sig.tid as u32 {/if false {/' "$W/t81/user/sidecar/src/linux.rs"
tooth tkill-tid-scope-gone R5 "tkill no longer requires the tid to be this task's own set_tid_address echo" "$W/t81"

# t82: rt_sigprocmask out of the class table — its payload never crosses
# (the dispatch's plan branch keys off LSC_SIG) while the census row still
# shows the number as served.
seed "$W/t82"
sed -i 's/{  14, LSC_SIG,/{  14, LSC_MEM,/' "$W/t82/kernel/linux_abi.c"
tooth sigprocmask-class-dropped R3 "rt_sigprocmask is no longer classed LSC_SIG" "$W/t82"

# t83: the plan's host-test section deleted — the pure half would then be
# argued from the guard's greps alone, every branch reachable only at boot.
seed "$W/t83"
sed -i '/linux_sig_copy_plan(/d' "$W/t83/tests/linux_personality_host_test.c"
tooth sigplan-unhosttested R6 "the host test no longer drives linux_sig_copy_plan" "$W/t83"

# ─── S teeth (increment 24: poll's readiness and timed wakeups) ────────────

# t84: the write plan's array length zeroed — the kernel copies no pollfd
# array to the sidecar, so every scan sees an empty snapshot and revents
# can only be invented or left alone.
seed "$W/t84"
sed -i 's/p.len = (uint32_t)(nfds \* LINUX_POLLFD_BYTES);/p.len = 0;/' "$W/t84/kernel/linux_abi.c"
tooth poll-array-not-carried S "the poll IN plan no longer carries the caller's array" "$W/t84"

# t85: the clamp made unconditional — poll's args[2] is its timeout, so
# the array's byte length overwrites it and a five-second poll returns on
# 24 ms (three fds) instead of the timeout it asked for.
seed "$W/t85"
sed -i 's/if (num == LINUX_WRITE && plan.len) largs\[2\] = plan.len;/if (plan.len) largs[2] = plan.len;/' "$W/t85/kernel/syscall_dispatch.c"
tooth poll-timeout-clamped-away S1 "the write clamp overwrites poll's timeout word" "$W/t85"

# t86: the sidecar arm renamed away — poll falls to the default ENOSYS
# while the kernel's two plans stay green; the firstuser's line returns.
seed "$W/t86"
sed -i 's/LINUX_POLL => poll_answer(fds, net, console, payload, args, now_ns,/LINUX_POLLX => poll_answer(fds, net, console, payload, args, now_ns,/' "$W/t86/user/sidecar/src/linux.rs"
tooth poll-arm-gone S2 "the sidecar no longer routes poll (7) to its scanner" "$W/t86"

# t87: the wait answered 0 at once — a timed poll returns immediately
# with nothing ready, exactly the lie the pending state exists to avoid.
seed "$W/t87"
sed -i 's/Answer::PollWait(arr, len, poll_deadline(now_ns, timeout_ms))/Answer::Reply(0, STATUS_OK)/' "$W/t87/user/sidecar/src/linux.rs"
tooth poll-wait-granted S2 "a timed poll answers 0 immediately instead of parking" "$W/t87"

# t88: the blocking read back to EAGAIN — a console read with no input
# returns an error instead of waiting for the next typed byte.
seed "$W/t88"
sed -i 's/return Answer::ReadWait(want);/return Answer::Reply(0, E_AGAIN);/' "$W/t88/user/sidecar/src/linux.rs"
tooth console-read-eagain S2 "a console read no longer parks for input" "$W/t88"

# t89: the deadline made eternal — a parked poll's expiry test always
# false, so a five-second wait parks until some unrelated channel wakes
# the loop (and answers nothing when it does).
seed "$W/t89"
sed -i 's/deadline != 0 && now_ns >= deadline/false/' "$W/t89/user/sidecar/src/linux.rs"
tooth poll-deadline-never-expires S2 "a parked poll's timeout can never fire" "$W/t89"

# t121: the entry loop's deadline dropped — the parked sidecar waits on
# channel events alone, so a timed poll's wake is decided by unrelated
# traffic instead of its own timeout.
seed "$W/t121"
sed -i 's/let mut timeout = crate::linux::next_wait_ns(&RealKernel);/let mut timeout = TIMEOUT_NONE;/' "$W/t121/user/sidecar/src/entry.rs"
tooth poll-deadline-not-waited S3 "the quiesce park no longer carries poll's deadline" "$W/t121"

# t122: the reply plan's host-test lines deleted — the OUT crossing
# would then be argued from the guard's greps alone, its dst/len/kind
# reachable only at boot (t83's rule, one seam along).
seed "$W/t122"
sed -i '/linux_fd_reply_plan(LINUX_POLL/d' "$W/t122/tests/linux_personality_host_test.c"
tooth poll-outplan-unhosttested S4 "the host test no longer drives poll's reply plan" "$W/t122"

# ─── T: the reply payload's copy-IN (increment 12, §10.13's step 3) ────────

# t90: the reply plan's first-trap refusal deleted — a destination ring 3
# could not write would post anyway, and the deliver's copy would land
# bytes at a span nothing validated (T1's own refusal-by-name rule).
seed "$W/t90"
sed -i '/return (uint64_t)(int64_t)rp.refuse;/d' "$W/t90/kernel/syscall_dispatch.c"
tooth reply-plan-refusal-gone T1 "the dispatch computes the destination plan but can no longer refuse it" "$W/t90"

# t91: the stage never set — every reply payload then arrives for a
# number with "no reply plan" and is refused, so the out-pointer the
# caller passed keeps its stack garbage (the silent lie, by refusal).
seed "$W/t91"
sed -i '/cur->reply_stage_valid = 1;/d' "$W/t91/kernel/syscall_dispatch.c"
tooth reply-stage-never-set T1 "the destination is validated but never staged for the deliver" "$W/t91"

# t92: the deliver's consume deleted — the stage survives the apply, so
# the NEXT reply payload aims at a destination already used (and a
# refusal path leaves it armed for a request that never made it).
seed "$W/t92"
sed -i '/pd->reply_stage_valid = 0;/d' "$W/t92/kernel/chan.c"
tooth reply-stage-never-consumed T2 "the deliver reads the stage but never clears it" "$W/t92"

# t93: the slot-reuse clear deleted — "dead code" is how a reused task
# slot inherits its predecessor's destination, and the next reply
# payload writes into the successor's address space.
seed "$W/t93"
sed -i '/pd->reply_stage_valid = 0;/d' "$W/t93/kernel/process.c"
tooth reply-stage-slotreuse-clear-gone T2 "a reused slot keeps the dead task's staged destination" "$W/t93"

# t94: the staged clamp dropped from the shape gate — a payload larger
# than the first trap allowed would pass shape validation and be copied.
seed "$W/t94"
sed -i 's/!staged || n > slen/!staged/' "$W/t94/kernel/chan.c"
tooth deliver-clamp-gone T3 "the deliver accepts a payload beyond the staged clamp" "$W/t94"

# t95: the writable check deleted — "readable is enough" is how the
# sidecar starts laundering writes through pages the child could not
# write itself (the IN direction's whole new security property).
seed "$W/t95"
sed -i '/if (require_rw && !(e & LAB_PTE_RW)) return -LINUX_EFAULT;/d' "$W/t95/kernel/linux_abi.c"
tooth copyin-writable-check-gone T4 "the copy-IN writes wherever the chain is present+user, read-only or not" "$W/t95"

# t96: the sidecar's bound inverted — ReplyBytes would send whatever it
# likes, and only the kernel's staged clamp would still be holding the
# line (one end load-bearing, which is exactly what T5 forbids).
#
# The sidecar's two conditions became one predicate (payload_bound, the
# per-number clamp) plus the byte-availability test; the mutation disables
# that pair, which is the same "send whatever was staged" defect.
seed "$W/t96"
sed -i 's/if !payload_bound(num, &args, len) || len > bytes.len() {/if false {/' "$W/t96/user/sidecar/src/linux.rs"
tooth reply-bytes-unbounded T5 "the sidecar sends a payload no out-pointer asked for (or the wrong size)" "$W/t96"

# t97: the payload never sent — an arm answers ReplyBytes and service
# drops the bytes into a plain header, so the deliver sees a SUCCESS with
# an owed payload and refuses -EPROTO (the caller's error instead of its
# old disposition).
seed "$W/t97"
sed -i '/reply_bytes(k, ch_w, rr.tag, num, ret, &bytes\[\.\.len\]);/d' "$W/t97/user/sidecar/src/linux.rs"
tooth reply-payload-never-sent T5 "service() accepts the payload answer and replies a bare 72-byte header" "$W/t97"

# t98: the copy-IN's host-test section deleted — the two-phase order and
# the writable boundary would then be argued from these greps alone,
# every branch reachable only at boot (t83/t89's rule, third seam along).
seed "$W/t98"
sed -i '/linux_fd_reply_plan(/d; /linux_user_copy_in(/d; /linux_reply_shape_ok(/d' "$W/t98/tests/linux_personality_host_test.c"
tooth copyin-unhosttested T6 "the host test no longer drives the reply plan, the copy or the shape predicate" "$W/t98"

# t99: the retired out-pointer ENOSYS re-added to the sig plan — R1's
# negation half: the refusal increment 12 removed must STAY removed, or
# the reply payload is double-trapped and never staged.
seed "$W/t99"
sed -i '/p.refuse = -LINUX_EFAULT;/a\    p.refuse = -LINUX_ENOSYS;' "$W/t99/kernel/linux_abi.c"
tooth retired-oldact-enosys-back R1 "the out-pointer ENOSYS the copy-IN retired reappears in the sig plan" "$W/t99"

# t100: the six-register restore deleted — syscall_return_path hands
# ring-3 kernel scratch in rdi/rsi/rdx/r10/r8/r9 on every syscall: the
# 0x8054bdf wall (musl's `act` in r8 read at 0x88(r8)) back by name.
seed "$W/t100"
sed -i -E '/mov +(rdi|rsi|rdx|r10|r8|r9), +\[gs:0x(50|58|60|68|70|78)\]/d' "$W/t100/arch/x86/syscall.asm"
tooth arg-regs-never-restored U "the return path gives back kernel scratch instead of the caller's registers" "$W/t100"

# t101: the capture half deleted — park_ctx keeps the pushed set but
# not the argument registers, so every resume restores words some later
# trap on that core wrote.
seed "$W/t101"
sed -i '/movq %%gs:0x50, %%rax/d' "$W/t101/kernel/process.c"
tooth park-loses-arg-regs U2 "proc_capture_entry_regs no longer snapshots the argument registers" "$W/t101"

# t102: the resume re-stamp's load deleted — the resume never runs the
# entry stub, so [gs:0x50..] still holds the LAST entry's values and
# the sysret returns them (the store alone ships whatever rax held).
seed "$W/t102"
sed -i '/movq 72(%1), %%rax/d' "$W/t102/kernel/process.c"
tooth resume-restamps-nothing U3 "a resume restores from a block nobody re-stamped" "$W/t102"

# t103: the struct field dropped — the capture has nowhere to put the
# registers and the resume's byte reads walk past the struct.
seed "$W/t103"
sed -i '/uint64_t linux_args\[6\];/d' "$W/t103/kernel/process.h"
tooth parkctx-argfield-gone U4 "CapParkCtx no longer carries the argument registers" "$W/t103"

# t104: the host-test pins deleted — the 72(%1)/112(%1) offsets the
# resume asm indexes by would then be argued from greps alone.
seed "$W/t104"
sed -i '/offsetof(struct CapParkCtx, linux_args) == 72/d' "$W/t104/tests/cap_create_sidecar_host_test.c"
sed -i '/sizeof(struct CapParkCtx) == 120/d' "$W/t104/tests/cap_create_sidecar_host_test.c"
tooth parkctx-layout-unpinned U5 "nothing pins where the resume asm thinks the registers are" "$W/t104"

# t105: the restore written through RAX — the one register the round
# trip must not put back: ring-3 would read a capture word as the
# syscall's result (and the word, not the errno, decides the caller's
# branch).
seed "$W/t105"
sed -i '/mov  rsi, \[gs:0x58\]/a\    mov  rax, [gs:0x58]' "$W/t105/arch/x86/syscall.asm"
tooth restore-clobbers-rax U1 "the return path overwrites the syscall result on its way back" "$W/t105"

# t106: the signal numbers pulled off both attribution lines — tkill's
# pending ask and the killing delivery go back to printing a constant,
# so WHICH signal is again reconstructed from which arms ran instead of
# read off the line that proves it (increment 14's whole addition).
seed "$W/t106"
sed -i 's/fmt_sig_line(&mut ex, b" ok sig=", signo/fmt_sig_line(&mut ex, b" ok sig=", 0/' "$W/t106/user/sidecar/src/linux.rs"
sed -i 's/fmt_sig_line(&mut ex, b" sig=", kill_sig/fmt_sig_line(&mut ex, b" sig=", 0/' "$W/t106/user/sidecar/src/linux.rs"
tooth signal-number-not-logged R7 "neither line carries the signal number anymore" "$W/t106"

# t107: the abort-proof instrument stripped both halves — the excerpt
# clamped to nothing and the mmap request dropped from the refusal line,
# so the alloc-failure text goes back to a merged drain and the refusal
# back to a bare number (the chain becomes an inference).
seed "$W/t107"
sed -i 's/\.take(24)/.take(0)/' "$W/t107/user/sidecar/src/linux.rs"
sed -i 's/b"ENOSYS mmap(len="/b"ENOSYS "/' "$W/t107/user/sidecar/src/linux.rs"
tooth abort-evidence-stripped R8 "neither the written bytes nor the mmap request ride their lines" "$W/t107"

# ─── V teeth (increment 16: the anonymous-map seam) ───────────────────────

# t108: the first-trap ladder call deleted — "the sidecar already
# refuses these" is how a W|X, file-backed or out-of-span map starts
# POSTING: every request forwards, and the only wall left answers after
# the park instead of the first trap refusing before any channel.
seed "$W/t108"
sed -i '/mref = linux_mem_mmap_refusal(&mreq,/d' "$W/t108/kernel/syscall_dispatch.c"
tooth mmap-ladder-not-first-trap V1 "the dispatcher no longer consults the refusal ladder before any post" "$W/t108"

# t109: the staged request cut back to the old one word — the verdict
# would then re-check a grant against len/prot/flags the FIRST trap
# never saw (the brk rule that makes a reply mean anything).
seed "$W/t109"
sed -i '/cur->mem_stage_a3    = largs\[3\];/d' "$W/t109/kernel/syscall_dispatch.c"
tooth mmap-stage-truncated V1 "the four-word stage carries only part of the ask" "$W/t109"

# t110: the verdict handed the span's limit where the cursor belongs —
# a forged grant above the cursor now re-checks against a bound that
# never moved, so the two cursors' convergence is argued from prose.
seed "$W/t110"
sed -i 's/^                                    linux_group_mmap_top(cur), &mreq, rax);$/                                    linux_group_heap_limit(cur), \&mreq, rax);/' "$W/t110/kernel/syscall_dispatch.c"
tooth mmap-verdict-loses-cursor V2 "the verdict is called without the map cursor" "$W/t110"

# t111: the replace's invlpg deleted — "the task is parked anyway" is
# the wrong-but-plausible story: ring-3 HAS run on the page the guard
# replaces, and the stale translation is the one this tree caches.
seed "$W/t111"
sed -i '/user_invlpg(va);/d' "$W/t111/kernel/syscall_dispatch.c"
tooth mmap-replace-no-invlpg V3 "the replace path no longer shoots the stale translation down" "$W/t111"

# t112: the replace walk gated off — a FIXED guard then maps over the
# brk heap's live frame without reading it back: the frame leaks (the
# partition pays for a page nobody owns) and the bytes under the guard
# stay mapped for whoever reads them through the old translation.
seed "$W/t112"
sed -i 's/if (v.replace)/if (0)/g' "$W/t112/kernel/syscall_dispatch.c"
tooth mmap-replace-gated-off V3 "the replace walk never runs — a FIXED map silently overlays a live frame" "$W/t112"

# t113: the cursor never born at the create — brk's min() then sees a
# zero cursor (the span's own limit stands), but every non-FIXED arena
# re-checks above a cursor that is 0 and maps nothing: the allocator's
# wall returns as -ENOMEM from a kernel that forgot to birth its state.
seed "$W/t113"
sed -i 's/g->mmap_top = heap_limit;/g->mmap_top = 0;/' "$W/t113/kernel/linux_thread.c"
tooth mmap-cursor-never-born V4 "the create no longer births the map cursor at the span's top" "$W/t113"

# t114: the slot-reuse clear deleted — "dead code" is how a reused
# task slot inherits its predecessor's cursor, and the next child's
# arena lands where the last occupant's map still lives.
seed "$W/t114"
sed -i '/g->mmap_top = 0;/d' "$W/t114/kernel/linux_thread.c"
tooth mmap-cursor-slotreuse-clear-gone V4 "a reused slot keeps the dead task's map cursor" "$W/t114"

# t115: the arm renamed away — the measured allocator's two requests
# fall to the default ENOSYS arm (the increment-15 wall, back by name)
# while every other V clause stays exactly as wired.
seed "$W/t115"
sed -i 's/^        9 => {$/        900 => {/' "$W/t115/user/sidecar/src/linux.rs"
tooth mmap-arm-gone V5 "the sidecar no longer answers mmap (9)" "$W/t115"

# t116: brk's cap dropped — the ledger grants a growth to the span's
# limit over an arena the cursor already handed out: a re-map leaks the
# arena's frame and zeroes its bytes, which is the two-cursor rule's
# whole reason to exist.
seed "$W/t116"
sed -i 's/if want > brk.cur && want <= brk.mtop {/if want > brk.cur \&\& want <= brk.limit {/' "$W/t116/user/sidecar/src/linux.rs"
tooth brk-cap-dropped V5 "brk's ceiling is the span again, not the map cursor" "$W/t116"

# t117: the host-test section deleted — the ladder's branches, the
# verdict's forged-grant arms and the brk cap would then be argued from
# these greps alone, every one reachable only at boot (t83's rule).
seed "$W/t117"
sed -i '/linux_mem_mmap_/d' "$W/t117/tests/linux_personality_host_test.c"
tooth mmap-unhosttested V6 "the host test no longer drives the ladder, the verdict or the brk cap" "$W/t117"

# t118: the fixture's map block deleted — the seam would have no
# on-target proof: a regression would read as a quiet run with the
# probe's brk block still green beside it.
seed "$W/t118"
sed -i '/^\.Lmmap:/,/^\.Lmem_bad:/{/^\.Lmem_bad:/!d}' "$W/t118/user/sidecar/fixtures/e7_linux_probe.S"
tooth mmap-fixture-block-gone V7 "the probe no longer carries the E7MEM-MMAP block" "$W/t118"

# t119: the granted address stripped from the answer line — the run's
# proof that the arena landed inside its span goes back to a
# reconstruction from which arms ran (increment 14/15's rule).
seed "$W/t119"
sed -i 's/ ok mmap -> 0x/ ok mmap ->/' "$W/t119/user/sidecar/src/linux.rs"
tooth mmap-grant-address-not-logged V8 "a granted map's answer line no longer carries the address" "$W/t119"

# t120: the mmap else re-hung one level deep — inside the brk verdict's
# map-pages arm instead of at the snum level. It COMPILES (both forms
# are valid C) and is unreachable for LINUX_MMAP: the allocator's arena
# grant returns an address with nothing mapped, and the first write
# faults (the measured failure this pin was written from).
seed "$W/t120"
sed -i 's/^                        } else if (snum == LINUX_MMAP) {/                            } else if (snum == LINUX_MMAP) {/' "$W/t120/kernel/syscall_dispatch.c"
tooth mmap-apply-unreachable V2 "the mmap apply is chained inside the brk verdict's arm — unreachable for LINUX_MMAP" "$W/t120"

# ─── X teeth (increment 25: munmap's range seam) ───────────────────────────

# t123: the first trap's call deleted — the shape check would be gone
# while the staging below still compiles as a comma expression and the
# request posts to a sidecar that cannot see the kernel's span.
seed "$W/t123"
sed -i '/mref = linux_mem_munmap_refusal(&mreq,/d' "$W/t123/kernel/syscall_dispatch.c"
tooth munmap-first-trap-gone X1 "the kernel no longer refuses a malformed munmap before the post" "$W/t123"

# t124: the reply's verdict call deleted — the apply's page walk would
# run on an uninitialized verdict (or not at all), and the kernel would
# have no re-check of the sidecar's success against its own span.
seed "$W/t124"
sed -i '/v = linux_mem_munmap_verdict(/d' "$W/t124/kernel/syscall_dispatch.c"
tooth munmap-verdict-gone X2 "the reply no longer re-checks the success against the kernel's span" "$W/t124"

# t125: the sidecar arm renamed away — munmap falls to the default
# ENOSYS while the kernel's first trap stays green, the increment-15
# wall back by name for the one syscall this increment lands.
seed "$W/t125"
sed -i 's/^        11 => {$/        1100 => {/' "$W/t125/user/sidecar/src/linux.rs"
tooth munmap-arm-gone X3 "the sidecar no longer answers munmap (11)" "$W/t125"

# t126: the host-test section deleted — the refusal's branches and the
# verdict's total-on-any-input rule would be argued from these greps
# alone, every one reachable only at boot (t83/t117's rule).
seed "$W/t126"
sed -i '/linux_mem_munmap_/d' "$W/t126/tests/linux_personality_host_test.c"
tooth munmap-unhosttested X4 "the host test no longer drives munmap's refusal or verdict" "$W/t126"

# t127: the probe's positive marker deleted — the seam would have no
# on-target proof: a regression would read as a quiet run with the map
# block still green beside it.
seed "$W/t127"
sed -i '/E7MEM-MUNMAP-OK/d' "$W/t127/user/sidecar/fixtures/e7_linux_probe.S"
tooth munmap-fixture-marker-gone X5 "the probe no longer carries the E7MEM-MUNMAP-OK proof" "$W/t127"

# t128: the granted range stripped from the answer line — the run's
# proof that the unmap named a real range goes back to a reconstruction
# from which arms ran (increment 14/15's rule).
seed "$W/t128"
sed -i 's/ ok munmap addr=0x//' "$W/t128/user/sidecar/src/linux.rs"
tooth munmap-range-not-logged X6 "a granted munmap's answer line no longer carries the range" "$W/t128"

# ─── Y teeth (§10.15: the soft-protected mprotect transition) ──────────────

# t132: the positive marker deleted — the probe would still fault, but no
# line would prove the mprotect returned 0 and the marker write completed
# BEFORE the access. The fault alone cannot distinguish that from a task
# that was killed on the mprotect reply.
seed "$W/t132"
sed -i '/E7MEM-SOFT-OK/d' "$W/t132/user/sidecar/fixtures/e7_linux_probe.S"
tooth soft-probe-marker-gone Y6 "the probe no longer carries the E7MEM-SOFT-OK proof" "$W/t132"

# t133: the success path no longer reaches the soft case — the probe would
# pass the whole map block and exit, so the live boot would be green while
# never exercising the transition at all.
seed "$W/t133"
sed -i '/jmp     .Lsoft/d' "$W/t133/user/sidecar/fixtures/e7_linux_probe.S"
tooth soft-probe-unreached Y6 "the probe's success path no longer jumps to the soft case" "$W/t133"

# t134: the apply's user_protect_page call deleted — the verdict would still
# name a page range, and the kernel would log 'soft-protected' without ever
# changing a PTE. The frame-preserving helper is the mechanism half.
seed "$W/t134"
sed -i '/user_protect_page(pml4, va,/,+2d' "$W/t134/kernel/syscall_dispatch.c"
tooth soft-apply-call-gone Y2 "the reply no longer calls user_protect_page" "$W/t134"

# t135: the asm number chain claims 131 again. This is the exact wall the
# first live firstuser guard run hit: sigaltstack became an SLS svc_crash,
# std's old stack_t stayed zeroed, and the guard-page mmap+mprotect never
# issued. R9 must red by name even though every live line it does not read
# would look untouched.
seed "$W/t135"
sed -i '/je  .do_sls_svc_list/a\    cmp rax, 131\n    je  .do_sls_svc_crash' "$W/t135/arch/x86/syscall.asm"
tooth sigaltstack-asm-hijack R9 "the asm number chain claims 131 again" "$W/t135"

# ─── Z teeth (TG-1 I2: the kernel-local clone) ──────────────────────────────

# t136: VM dropped from the mandatory Go mask — the planner would accept a
# "thread" whose address space the group still shares, the exact semantic lie
# the six-flag requirement exists to prevent.
seed "$W/t136"
sed -i 's/#define LINUX_CLONE_GO_FLAGS (LINUX_CLONE_VM | LINUX_CLONE_FS |/#define LINUX_CLONE_GO_FLAGS (LINUX_CLONE_FS |/' "$W/t136/kernel/linux_thread.h"
tooth clone-go-mask-loses-vm Z1 "the mandatory clone mask no longer carries CLONE_VM" "$W/t136"

# t137: the unknown-bit refusal disabled — vfork/parent/namespace/clear-TID
# would all reach the group path as if they were the Go shape.
seed "$W/t137"
sed -i 's/if (flags & ~LINUX_CLONE_ALLOWED) return -LINUX_EINVAL;/if (0) return -LINUX_EINVAL;/' "$W/t137/kernel/linux_thread.c"
tooth clone-unknown-flags-allowed Z1 "the planner no longer refuses flags outside the Go mask" "$W/t137"

# t138: rsi no longer carries the child stack — the Go wrapper's first
# post-syscall instruction would move a zero (or parent) value into SP.
seed "$W/t138"
sed -i '/ctx->rsi   = child_stack;/d' "$W/t138/kernel/linux_thread.c"
tooth clone-context-rsi-dropped Z2 "the child context no longer names its stack in rsi" "$W/t138"

# t139: the child gets a zero cr3 instead of the group's root — a private
# address space in every way that matters, with no page-table clone to own.
seed "$W/t139"
sed -i 's/child->cr3          = g->cr3;/child->cr3          = 0;/' "$W/t139/kernel/process.c"
tooth clone-cr3-not-shared Z4 "the clone descriptor no longer points at the group's cr3" "$W/t139"

# t140: the group join deleted — the descriptor would run with no tid/tgid,
# no group index, and no admission count; cap/page teardown could never find
# it as a member.
seed "$W/t140"
sed -i '/linux_group_join_thread(g, child)/d' "$W/t140/kernel/process.c"
tooth clone-group-join-dropped Z4 "the new descriptor never joins the caller's group" "$W/t140"

# t141: clone reclassified as an fd row — the dispatcher would describe and
# post it to the sidecar, which has no clone arm or per-thread row, instead
# of running the kernel-local branch.
seed "$W/t141"
sed -i 's/{  56, LSC_THREAD, 0 }/{  56, LSC_FD, 0 }/' "$W/t141/kernel/linux_abi.c"
tooth clone-table-row-misclassified Z3 "clone is no longer LSC_THREAD" "$W/t141"

# t142: the kernel-local branch gated off — clone falls through to the
# generic describe/post/park path and never returns a child TID.
seed "$W/t142"
sed -i 's/if (num == LINUX_CLONE) {/if (0) {/' "$W/t142/kernel/syscall_dispatch.c"
tooth clone-branch-gated-off Z3 "the first-trap clone branch never runs" "$W/t142"

# ─── W teeth (increment 20: the checkpoint compatibility cases) ────────────

# t129: the v2 replay label renamed away — the guard's W6 greps are what
# require the compatibility case to stay in the host test; without this
# tooth, deleting it would leave every source clause green.
seed "$W/t129"
# Retargeted 2026-11-25: the payload moved to the v5 task stride and the old
# "V2: a soft-free v2 payload replays every page" label no longer exists, so
# this sed had stopped matching and the tooth reported "mutation did not
# apply" — invisible until the baseline's W6 seed gap was fixed and the teeth
# could run at all. The v4-stride refusal W6 actually greps is the case that
# must stay.
sed -i 's/"V4: a v4 blob is refused by format before any pour (the v5 task stride is not its stride)"/"V4: stride case removed"/' "$W/t129/tests/env_payload_host_test.c"
tooth payload-v4-stride-case-gone W6 "the v4-stride refusal case label is gone" "$W/t129"

# t130: the soft-permission refusal label renamed away — the corrupt
# permission case is the other half of the compatibility contract, and its
# disappearance must red W6 rather than leave only the happy-path replay.
seed "$W/t130"
sed -i 's/"SOFT+USER: the restore refuses the contradictory permission before a byte moves"/"SOFT+USER: case removed"/' "$W/t130/tests/env_payload_host_test.c"
tooth payload-soft-perm-case-gone W6 "the corrupt soft-permission case label is gone" "$W/t130"

# t131: ONLY the CHECK lines that assert the refusal operand are stripped;
# the case labels and their message strings remain. A W6 that greps only
# prose stays green, while the test could be rewritten to accept a torn
# index CRC. W6's three-occurrence count must red instead.
seed "$W/t131"
sed -i '/CHECK(env_payload_last_refusal()\.a == 8,/d' "$W/t131/tests/env_payload_host_test.c"
tooth payload-perm-refusal-operands-unasserted W6 "the a=8 assertion lines are gone but their labels and messages remain" "$W/t131"

# t132: an offset nudged to a plausible neighbour. 296 is where the sigset
# sits INSIDE the ucontext; the frame needs 304. P must name it.
seed "$W/t132"
sed -i 's/^#define LINUX_SIGFRAME_SIGMASK   304u$/#define LINUX_SIGFRAME_SIGMASK   296u/' "$W/t132/kernel/linux_abi.h"
tooth sigframe-sigmask-offset-edited P "the frame's sigset offset is the ucontext-relative 296 instead of the frame's 304" "$W/t132"

# t133: the assert that pins rip to greg 16 is deleted. The remaining eleven
# still satisfy the count, so only P1's specific line can redden — which is
# the point of asserting the line and not just a tally.
seed "$W/t133"
sed -i '/offsetof(struct LinuxSigContextMirror, rip) == 128/,+1d' "$W/t133/kernel/linux_abi.c"
tooth sigframe-rip-assert-dropped P1 "the rip-at-128 static assert is gone while the rest of the layout still compiles" "$W/t133"

# t134: the entry-shape case is stripped from the host test (its message line
# stays). A P3 that only greps prose stays green while nothing asserts that a
# handler is entered with rsp % 16 == 8.
seed "$W/t134"
sed -i '/CHECK((entry.r\[LINUX_SIGREG_RSP\] & 0xFu) == 8u,/d' "$W/t134/tests/linux_sigframe_host_test.c"
tooth sigframe-entry-align-case-gone P3 "the rsp%16==8 assertion line is gone but its message remains" "$W/t134"

# t135: a dispatch for rt_sigreturn smuggled in before its census run. P4's
# absence clause is the only thing that can notice — the frame still builds.
seed "$W/t135"
printf '/* rt_sigreturn would be handled here (LINUX_RT_SIGRETURN) */\n' >> "$W/t135/kernel/syscall_dispatch.c"
# P2 is the clause that catches this (the census-absence assertion); P4 stays
# green because no delivery FUNCTION appeared, only a mention of the number.
tooth sigframe-dispatch-smuggled P2 "the dispatcher mentions rt_sigreturn before any census row exists" "$W/t135"

# ─── P teeth (increment 27: the delivery) ───────────────────────────────────

# t143: the EINTR code remapped onto EAGAIN's number. Everything still
# compiles, the park still wakes, and the caller retries a would-block it
# should have waited on — the exact confusion the separate code exists to
# prevent. Only P5's two-language check can name it.
seed "$W/t143"
sed -i 's/const E_INTR: i32 = -33;/const E_INTR: i32 = -3;/' "$W/t143/user/sidecar/src/linux.rs"
tooth park-wake-eagain-code P5 "the park's wake replies with EAGAIN's code" "$W/t143"

# t144: the map row deleted. The sidecar keeps answering CAP_EINTR, but §5.7
# has no case for it, so the code falls through the default arm and reaches
# the task as EIO — a read that fails for the wrong reason and is never
# retried.
seed "$W/t144"
sed -i '/case CAP_EINTR:                  return -LINUX_EINTR;/d' "$W/t144/kernel/linux_abi.c"
tooth park-wake-map-row-gone P5 "CAP_EINTR no longer maps to -EINTR" "$W/t144"

# t145: SIGSEGV nudged to the neighbouring number in the si_addr table. The
# frame still builds, the handler still runs, and the crash report names an
# address that belongs to no fault at all.
seed "$W/t145"
sed -i 's/^    case 11u:/    case 9u:/' "$W/t145/kernel/linux_abi.c"
tooth si-addr-segv-case-gone P7 "SIGSEGV is no longer the CR2 case" "$W/t145"

# t146: the exact-length refusal loosened to a prefix. A 79-byte answer now
# decodes into a struct whose last word is whatever was in the buffer — a
# handler and restorer the sidecar never named.
seed "$W/t146"
sed -i 's/    if (len != LINUX_SIGDELIVER_BYTES) return -LINUX_EINVAL;/    if (0) return -LINUX_EINVAL;/' "$W/t146/kernel/linux_abi.c"
tooth deliver-req-prefix-accepted P6 "the delivery request accepts a short answer" "$W/t146"

# t147: the validated copy replaced by a second writer. The frame still lands
# on the stack (in a boot it may even look right) and every protection check
# the copy exists for is skipped — P4's "exactly one write path" is the only
# clause that can see it.
seed "$W/t147"
sed -i 's/linux_user_copy_in(frame, root, entry_local.r\[LINUX_SIGREG_RSP\],/user_frame_store(frame, root, entry_local.r[LINUX_SIGREG_RSP],/' "$W/t147/kernel/linux_abi.c"
tooth deliver-second-writer P4 "a second writer appeared beside the validated copy" "$W/t147"

# t148: the bytes-unchanged sentinel deleted. The refusal still happens and
# still returns -EFAULT; what is no longer proven is that NOTHING was
# written — which is the property that keeps a signal off a read-only stack
# from being kernel-authored corruption.
seed "$W/t148"
sed -i '/CHECK(clean,/d' "$W/t148/tests/linux_sigdeliver_host_test.c"
tooth deliver-unwritten-assert-gone P8 "the guest's stack is no longer proven untouched" "$W/t148"

# ─── P9–P11 teeth (increment 28: the delivery wired up) ────────────────────

# t149: the plan's bound narrowed by one word — the kernel would refuse the
# sidecar's 80-byte answer as "beyond the staged clamp" and a handler-
# disposition tkill would come back -EPROTO to a task that never asked for
# a protocol.
seed "$W/t149"
sed -i 's/        p.len  = LINUX_SIGDELIVER_BYTES;/        p.len  = 72u;/' "$W/t149/kernel/linux_abi.c"
tooth sigframe-plan-bound-narrowed P9 "the tkill plan no longer accepts 80 bytes" "$W/t149"

# t150: the sidecar goes back to record-only — the handler exists, the frame
# exists, and the task hears ENOSYS. The one shape a boot would show as
# "signals still don't work" with no kernel-side culprit at all.
seed "$W/t150"
sed -i 's/Answer::SignalFrame/Answer::SignalReplies/g' "$W/t150/user/sidecar/src/linux.rs"
tooth sigframe-sidecar-record-only-again P9 "the tkill arm stopped emitting the delivery" "$W/t150"

# t151: the install nudged one word — rsp lands where rbp is, so the handler
# is entered with a kernel pointer for a stack. The frame is written, the
# mask is right, and the first store in the handler faults.
seed "$W/t151"
sed -i 's/    w\[8\]  = entry->r\[LINUX_SIGREG_RSP\];/    w[7]  = entry->r[LINUX_SIGREG_RSP];/' "$W/t151/kernel/linux_abi.c"
tooth sigframe-install-rsp-nudged P10 "the entry install puts rsp in the wrong word" "$W/t151"

# t152: chan.c stops handing the payload to the reply arm. The bytes arrive,
# the shape checks pass, and the 80-byte request falls through to the RAW
# copy path — aimed at address 0.
seed "$W/t152"
sed -i '/linux_sig_reply_apply(pd, pay, n);/d' "$W/t152/kernel/chan.c"
tooth sigframe-chan-branch-gone P9 "chan.c no longer routes the delivery request" "$W/t152"

# t153: the handler's own marker removed from the probe. The delivery still
# happens and the kernel still prints its line — what is gone is the only
# evidence written BY the code that ran, so a boot that entered the handler
# with a broken context would look identical from the kernel side.
seed "$W/t153"
sed -i '/SIGHAND-OK/d' "$W/t153/user/sidecar/fixtures/e7_linux_probe.S"
tooth sigframe-probe-marker-gone P12 "the probe no longer carries the handler's marker" "$W/t153"

# t154: the censused row deleted from the table. The host test that asserts
# the classification and the census artifact both still say the number is
# classified, so the copy now contradicts itself — the shape that fails if a
# reader ever "tidies" a row whose trace they do not know about.
seed "$W/t154"
sed -i '/{  15, LSC_SIG,    0 },/d' "$W/t154/kernel/linux_abi.c"
tooth sigframe-census-row-gone P13 "the table no longer carries the traced row" "$W/t154"

# t155: the return trip's frame read replaced by nothing. The restore still
# exists and still prints its line — what is gone is the only validated read,
# which is the difference between an -EFAULT and a ring-0 fault on a frame the
# task itself can forge.
seed "$W/t155"
sed -i '/linux_user_copy_out(frame, pd->cr3, pd->linux_sig_frame_rsp,/d' "$W/t155/kernel/process.c"
tooth sigframe-return-read-gone P14 "the return trip no longer reads through the validated copy" "$W/t155"

# t156: RAX dropped from the bridge. A delivery wants 0 there and a return
# wants the interrupted value, so a hardcoded zero makes every handler return
# look like a successful syscall with a value the caller never produced.
seed "$W/t156"
sed -i '/w\[15\] = entry->r\[LINUX_SIGREG_RAX\];/d' "$W/t156/kernel/linux_abi.c"
tooth sigframe-rax-word-gone P15 "the park bridge no longer carries the sysret's RAX" "$W/t156"

# t157: the sidecar's return arm stops restoring its mask. The kernel's half
# still runs, so the boot looks fine and a SECOND raise pends forever — the
# divergence between the two masks, made single-sided.
seed "$W/t157"
sed -i '/sig.mask = sig.saved_mask;/d' "$W/t157/user/sidecar/src/linux.rs"
tooth sigframe-return-mask-gone P14 "the sidecar's return arm no longer restores its mask" "$W/t157"

# t158: the gate dropped from chan.c, leaving the old "not -EPROTO" shape —
# the frame is restored on ANY reply that applied, so a 15 the sidecar refused
# (no handler entered) returns the task into a context whose mask was never
# unwound and the errno it should have heard is discarded. The kernel still
# compiles and the boot still returns, which is why only the gate clause sees
# it.
seed "$W/t158"
sed -i 's/!linux_sig_return_reply_ok(expect_num, rax,/0 \&\& linux_sig_return_reply_ok(LINUX_READ, rax,/' "$W/t158/kernel/chan.c"
tooth sigframe-return-gate-gone P16 "the return trip restores without asking the sidecar's own answer" "$W/t158"

# t159: the live refusal's errno widened to "any error" — the probe now accepts
# -1 as readily as -EINVAL for a 15 with no handler entered. Nothing about the
# boot changes (the marker still prints, the frame is still untouched), which
# is exactly why the check has to name the number: a gate that surfaced some
# other refusal would pass a boot that only looked for "it returned".
seed "$W/t159"
sed -i 's/cmp     \$-22, %rax/cmp     $-1, %rax/' "$W/t159/user/sidecar/fixtures/e7_linux_probe.S"
tooth sigret-nohand-errno-unnamed P17 "the live refusal no longer pins -EINVAL" "$W/t159"

# t160: the robust walk marks EVERY word it sees, dropping the owner check.
# A mutex owned by a live sibling would be handed FUTEX_OWNER_DIED, so the
# next owner takes over a lock nobody released — the one rule that keeps the
# walk from being "write a number into every entry the task named".
seed "$W/t160"
sed -i 's/    if ((word \& LINUX_FUTEX_TID_MASK) != (tid \& LINUX_FUTEX_TID_MASK)) return 0;/    if (0) return 0;/' "$W/t160/kernel/linux_thread.c"
tooth robust-owner-check-gone Z6 "the robust walk no longer checks that the dead thread owned the word" "$W/t160"

# t161: the group-teardown glue call deleted, leaving only the descriptor
# funnel. A thread that faults or exits with its group would then never clear
# its TID word and its joiner would park forever — the exact shape Z7 exists
# to forbid, and silent on every path the exit(60) live arm exercises.
seed "$W/t161"
sed -i '/^        linux_thread_exit_glue(pd);$/d' "$W/t161/kernel/process.c"
tooth group-teardown-clear-gone Z7 "the group teardown no longer runs the exit glue" "$W/t161"

# t162: the group's waiters are forgotten BEFORE the glue loop, which is the
# ordering the whole I5b live arm rests on — a forgotten waiter cannot be
# woken, so the clear would find nobody and the joiner would stay parked. The
# words still get cleared, so no other clause sees it.
seed "$W/t162"
awk '/^static void linux_group_release_all/ { inb = 1 }
     inb && /^    for \(int i = 0; i < PROC_MAX; i\+\+\) \{/ && !done {
         print "    linux_futex_forget_group(g->group_id);"; done = 1 }
     { print }' "$W/t162/kernel/process.c" > "$W/t162/kernel/process.c.new" &&
    mv "$W/t162/kernel/process.c.new" "$W/t162/kernel/process.c"
tooth forget-before-glue Z8 "the teardown forgets the group's waiters before the glue can wake them" "$W/t162"

# t163: the fault path stops asking the delivery plan. CR2 is still captured,
# the stub still saves a full frame, and every other delivery still works — a
# handler installed for a FAULT simply never runs, which is the pre-increment
# symptom with the capture half already present (and the reason AA pins the
# call, not just the function's existence).
seed "$W/t163"
sed -i 's/linux_fault_sig_plan(&fcur->linux_fault_act\[fi\],/linux_fault_sig_unasked(\&fcur->linux_fault_act[fi],/' "$W/t163/kernel/stubs.c"
tooth fault-delivery-unasked AA "the #PF path stopped asking for a delivery" "$W/t163"

# t164: a fault delivery that never marks itself as the TRAP's. The frame is
# built, installed and entered exactly as before — so increment 31's arm stays
# green — but the return gate needs that flag, and without it the sidecar's
# truthful EINVAL is the last word on a handler that is trying to return.
seed "$W/t164"
sed -i '/fcur->linux_sig_fault_active = 1;/d' "$W/t164/kernel/stubs.c"
tooth fault-return-unflagged AB "a fault delivery stopped marking itself as the trap's" "$W/t164"

# t165: the return reads the frame at park_ctx.user_rsp again — the address
# the tkill path happened to have, and the fault path never does.
seed "$W/t165"
sed -i 's/linux_user_copy_out(frame, pd->cr3, pd->linux_sig_frame_rsp,/linux_user_copy_out(frame, pd->cr3, pd->park_ctx.user_rsp,/' "$W/t165/kernel/process.c"
tooth fault-return-parkctx AB "the return went back to reading the frame at park_ctx" "$W/t165"

# t166: the live arm's handler stops returning (it argues with the frame
# instead of using it), so nothing exercises the trip the clause describes.
seed "$W/t166"
sed -i 's/^    ret .*$/    jmp     .Lbad/' "$W/t166/user/sidecar/fixtures/e7_fault_return_probe.S"
tooth fault-return-no-ret AB "the handler no longer returns through its restorer" "$W/t166"

# t167: the kernel answers 14 inside the window but never commits the
# result, so the handler's mask stops being the mask's state — the query
# reads right once and every BLOCK/UNBLOCK after it computes on a stale base.
seed "$W/t167"
sed -i '/cur->linux_sig_mask = new_mask;/d' "$W/t167/kernel/syscall_dispatch.c"
tooth fault-mask-uncommitted AC "the kernel answered 14 without committing the mask" "$W/t167"

# t168: the gate stops asking whether the frame came from the TRAP, so the
# tkill path's rt_sigprocmask — whose mask the sidecar moved before it
# answered, and whose frame it entered — is answered by the kernel instead.
seed "$W/t168"
sed -i 's/int owned = linux_sig_mask_fault_owned(/int owned = 1 || linux_sig_mask_fault_owned(/' "$W/t168/kernel/syscall_dispatch.c"
tooth fault-mask-gate-too-wide AC "the kernel claimed a sidecar-delivered handler's mask" "$W/t168"

# t169: the probe is never tagged, so the forward stays the child's own call
# and the sidecar answers it as the ordinary arm does — the reveal the window
# owes never runs, and the pending bit waits for after the return.
seed "$W/t169"
sed -i '/largs\[5\] = LINUX_SIG_REVEAL_TAG;/d' "$W/t169/kernel/syscall_dispatch.c"
tooth fault-reveal-untagged AD "the reveal probe stopped being tagged" "$W/t169"

# t170: the sidecar stops recognising the probe, so the tagged request falls
# through to the ordinary arm — which parses it as a QUERY (no set, no oldset)
# and answers 0 without a single reveal.
seed "$W/t170"
sed -i 's/if args\[5\] == SIG_MASK_REVEAL_TAG {/if false {/' "$W/t170/user/sidecar/src/linux.rs"
tooth fault-reveal-arm-gone AD "the sidecar stopped recognising the reveal probe" "$W/t170"

# t171: the kernel commits the staged mask whatever the sidecar answered, so a
# refused reveal moves the mask it was asked to keep still.
seed "$W/t171"
sed -i 's/if (rax == 0) pd->linux_sig_mask = nm;/pd->linux_sig_mask = nm;/' "$W/t171/kernel/chan.c"
tooth fault-reveal-blind-commit AD "the kernel committed the mask without the sidecar's consent" "$W/t171"

# t172: the closure fires for ANY active frame instead of only the TRAP's,
# so a tkill-delivered handler — whose mask window the sidecar owns and whose
# frame the sidecar entered — loses its frame at the first 14 made above it.
seed "$W/t172"
sed -i 's/if (cur->linux_sig_fault_active \&\&/if (1 \&\&/' "$W/t172/kernel/syscall_dispatch.c"
tooth fault-abandon-gate-too-wide AE "the abandoned-frame check stopped asking whether the frame was the trap's" "$W/t172"

# t173: the window closes without putting the mask back to the number both
# ends agree on, so the task keeps running under the dead handler's set while
# the sidecar holds the pre-delivery one — the divergence, made quiet.
seed "$W/t173"
sed -i '/cur->linux_sig_mask         = agreed;/d' "$W/t173/kernel/syscall_dispatch.c"
tooth fault-abandon-keeps-divergent-mask AE "the closure dropped the frame but kept the dead handler's mask" "$W/t173"

# t174: the live arm's handler stops leaving the frame — it falls through to the
# after-jump code with rsp still inside it, so the 14 arrives inside the window
# and nothing on the machine ever exercises the abandonment the clause names.
seed "$W/t174"
sed -i '/mov     0(%r12), %rsp/d' "$W/t174/user/sidecar/fixtures/e7_fault_abandon_probe.S"
tooth fault-abandon-no-jump AE "the abandoning arm stopped popping rsp above its frame" "$W/t174"

# t175: the sidecar stops spawning the arm, so the closure is never reached on
# a boot even though every line it is built from is still there.
seed "$W/t175"
sed -i '/crate::e7_thread_death::spawn_fault_abandon(/d' "$W/t175/user/sidecar/src/entry.rs"
tooth fault-abandon-unspawned AE "the sidecar stopped spawning the abandoning arm" "$W/t175"

# t176: the arm64 smoke kernel's source list gains the Linux ABI shim — the
# exact "ARM64 userspace is built now" change the increment-50 policy says is
# H2 item #1's work, not an arm64-elf edit.
seed "$W/t176"
sed -i 's#^AR_C_SRC    = kernel/kernel_arm64.c#AR_C_SRC    = kernel/linux_abi.c kernel/kernel_arm64.c#' "$W/t176/Makefile"
tooth arm64-linux-abi AK "the arm64 smoke kernel now compiles the Linux ABI shim" "$W/t176"

# t177: the bitset wake stops intersecting its bitset and takes every waiter,
# so WAIT_BITSET's filter is lost and a mismatched wake would resume the parent.
seed "$W/t177"
sed -i '/if ((linux_futex_table\[i\]\.bitset & bitset) == 0) continue;/d' "$W/t177/kernel/linux_futex.c"
tooth futex-bitset-ignored AL "the bitset wake no longer filters by intersecting bitset" "$W/t177"

# t178: epoll_pwait stops returning the parking EpollWait answer, so a blocking
# wait is answered immediately (or refused) instead of parking with a deadline.
seed "$W/t178"
sed -i '/Answer::EpollWait(args\[0\], maxev,/d' "$W/t178/user/sidecar/src/linux.rs"
tooth epoll-wait-unparked AM "epoll_pwait no longer parks a blocking wait" "$W/t178"

# t179: epoll_ctl stops asking the VFS whether a file descriptor is
# pollable, so pipe/socketpair fds are refused EPERM and epoll cannot watch
# them even though the scan still has its readiness arm.
seed "$W/t179"
sed -i '/FD_KIND_FILE => is_pollable(target.vfs_fd),/d' "$W/t179/user/sidecar/src/linux.rs"
tooth epoll-vfs-unwatched AN "epoll_ctl no longer asks the VFS whether an fd is pollable" "$W/t179"

# t180: epoll_pwait stops remembering the pre-call signal mask, so a
# temporary sigmask is never restored on return and the task keeps the
# wrong mask after the wait.
seed "$W/t180"
sed -i '/old_sigmask = Some(sig.mask);/d' "$W/t180/user/sidecar/src/linux.rs"
tooth epoll-sigmask-unrestored AO "epoll_pwait no longer remembers the pre-call mask to restore" "$W/t180"

# t181: the futex allowlist stops serving REQUEUE_PRIVATE, so condvar-style
# requeue is refused ENOSYS even though the table still has the move pass.
seed "$W/t181"
sed -i '/case LINUX_FUTEX_OP_REQUEUE | LINUX_FUTEX_PRIVATE_FLAG:/d' "$W/t181/kernel/linux_futex.c"
tooth futex-requeue-refused AP "the futex allowlist no longer serves REQUEUE_PRIVATE" "$W/t181"

# t182: the futex allowlist stops serving WAKE_OP_PRIVATE, so condvar-style
# two-word wake is refused ENOSYS even though the word evaluator is present.
seed "$W/t182"
sed -i '/case LINUX_FUTEX_OP_WAKE_OP | LINUX_FUTEX_PRIVATE_FLAG:/d' "$W/t182/kernel/linux_futex.c"
tooth futex-wake-op-refused AQ "the futex allowlist no longer serves WAKE_OP_PRIVATE" "$W/t182"

# t183: the futex allowlist stops serving LOCK_PI_PRIVATE, so PI mutex
# locking is refused ENOSYS even though the handoff helpers are present.
seed "$W/t183"
sed -i '/case LINUX_FUTEX_OP_LOCK_PI | LINUX_FUTEX_PRIVATE_FLAG:/d' "$W/t183/kernel/linux_futex.c"
tooth futex-lock-pi-refused AR "the futex allowlist no longer serves LOCK_PI_PRIVATE" "$W/t183"

# t184: the exit glue stops calling the PI owner-death handoff, so a dying
# PI owner never passes its word to the parked waiter with OWNER_DIED.
seed "$W/t184"
sed -i '/^    linux_futex_pi_owner_died(pd);$/d' "$W/t184/kernel/process.c"
tooth futex-pi-owner-death-unhandled AS "exit glue no longer calls linux_futex_pi_owner_died" "$W/t184"

# t185: ARCH_GET_FS's kernel-local predicate stops matching, so the syscall
# falls through to the sidecar's ENOSYS and the probe never gets its base back.
seed "$W/t185"
sed -i 's/cmd == LINUX_ARCH_GET_FS;/cmd == 0xDEAD;/' "$W/t185/kernel/linux_abi.c"
tooth arch-prctl-get-fs-refused AT "GET_FS predicate no longer matches 0x1003" "$W/t185"

# t186: the sidecar's TIOCGWINSZ number is wrong, so ioctl's request stops
# matching the served winsize shape and the probe's ioctl call gets EINVAL.
seed "$W/t186"
sed -i 's/const LINUX_TIOCGWINSZ: u64 = 0x5413;/const LINUX_TIOCGWINSZ: u64 = 0xDEAD;/' "$W/t186/user/sidecar/src/linux.rs"
tooth ioctl-tiocgwinsz-number AU "the sidecar TIOCGWINSZ number no longer matches 0x5413" "$W/t186"

# t187: the writev table row is dropped from the kernel table. The number is
# then UNKNOWN in the dispatcher while the host tests still compile, so the
# only thing that can name the lost seam is clause AV — the writev wiring's
# source guard tooth.
seed "$W/t187"
sed -i '/{  20, LSC_FD,     0 }/d' "$W/t187/kernel/linux_abi.c"
tooth writev-table-row-gone AV "the writev table row was removed" "$W/t187"

# t188: the asm number chain claims 115 (getgroups) again. The exact wall the
# live id guard run hit: getgroups became an SLS grant and crashed the kernel
# on the guest pointer. R10 must red by name even though the sidecar arm and
# SLS dispatcher arm are still present.
seed "$W/t188"
sed -i '/je  .do_sls_role_set/a\    cmp rax, 115\n    je  .do_sls_grant' "$W/t188/arch/x86/syscall.asm"
tooth getgroups-asm-hijack R10 "the asm number chain claims 115 again" "$W/t188"

echo
echo "linux_personality_check_smoke: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
