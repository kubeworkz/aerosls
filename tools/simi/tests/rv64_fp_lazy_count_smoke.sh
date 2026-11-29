#!/usr/bin/env bash
# tools/simi/tests/rv64_fp_lazy_count_smoke.sh — teeth for the three-task FP
# ready-queue demo's lazy-save count (Design B part 3, the 2ms-cadence demo).
#
# ─── Why this exists ───────────────────────────────────────────────────────
# The demo used to pin its lazy-save delta to RV_TASK_COUNT*RV_TASK_SLICES
# (15), which is not the number of saves a host actually owes: a tick that
# lands mid-work keeps FS dirty (its slice-start fadd runs without trapping)
# and a rotation into a task still spinning arms nothing yet, so a starved
# runner saved 14 with 15 preemptions and failed a healthy kernel. The demo
# now counts ARMED SLICE STARTS (each slice whose first fadd begins with
# sstatus.FS=Off) and requires the delta to equal that count exactly. This
# smoke proves the new tooth can fail, the repo's rule for every guard:
#   * tooth 0 (sanity): the CLEAN kernel boots green on BOTH paths — "ready
#     queue: ALL PASS" with saves == armed — so the teeth below are
#     meaningful.
#   * tooth 1 (one save LOST): make the trap handler skip exactly one
#     lazy-save count (the first one the demo takes). The armed count is
#     untouched, so the delta must come out ONE SHORT and the demo's own
#     line — and the ready-queue verdict the CI greps — must go red.
#   * tooth 2 (one save DOUBLED): count the same save twice. The delta is
#     then ONE OVER the armed count and the same line must go red the other
#     way. A tooth that only caught under-counts would let a re-trap (the
#     spurious 11th lazy-save this demo's history is about) through.
#
# ─── Both boot paths, because the CI greps both ────────────────────────────
# The kernel has two boot paths from the same sources: the S-mode build
# (sls_riscv_kernel.elf, under OpenSBI, powers off via SBI_SRST) and the
# bare-metal M-mode build (sls_riscv_kernel_m.elf, `-bios none`, a direct
# payload that HALTs — no firmware to power the machine off, so QEMU has to be
# stopped and the CI accepts rc=124). The riscv-guards job greps the same demo
# line on both legs, so
# teeth 0/1/2 (and the restore leg) each build both ELFs, boot both, and
# require the same verdict on each: a mutation that only reddened the S-mode
# leg would leave the M-mode guard unproven. Every M-mode leg also requires
# the halt's own `[SYSCALL] SYS_SLS_EXIT, code=42` report (which the CI greps
# too), so a log truncated before/after the demo cannot be read as a red line
# — "no line because the boot died" is reported as exactly that.
#
# The M-mode boots do not sit out the CI's full 60s deadline four times (that
# was ~4 min of the job): the smoke watches the serial log and stops QEMU as
# soon as the halt report is on disk — the same stop the CI's `timeout` makes,
# just not waited for — and reports 124 for it, so the accepted result stays
# "rc=124" and the halt marker is still required. A boot that dies on its own
# is never mistaken for that stop: it reports the rc it really exited with, at
# once, together with the log tail.
#
# Both mutations are inserted into arch/riscv/trap_riscv.c at the single
# `g_fp_lazy_count++` the lazy-save branch has (that file is compiled into
# both builds). The smoke asserts the mutation APPLIED (the injected marker
# is in the file) before it believes a red line, so a pattern that drifts out
# of the source fails as a stale tooth instead of passing because nothing
# changed. The skip is aimed at the 4th save — the smoke's three round-trip
# saves come first on BOTH paths (the CI total check is 3 + the demo's count
# on each leg), so the demo's first save is the 4th. If that ordering ever
# changes the mutation lands outside the demo, the line stays green, and
# tooth 1/2 fail loudly with "the mutation no longer lands inside the demo"
# for the same reason.
#
# Deliberately NOT globbed by tests/run_guard_smokes.sh (needs the
# riscv64-unknown-elf toolchain AND qemu-system-riscv64): the riscv-guards
# CI job runs it from the existing FP-teeth step.
#
# Exit: 0 if all teeth fired, 1 otherwise, 2 if a required tool is missing.
set -u
cd "$(dirname "$0")/../../.."   # repo root

for t in riscv64-unknown-elf-gcc qemu-system-riscv64; do
    command -v "$t" >/dev/null 2>&1 || {
        echo "ABORT: $t not found — run on a host with the riscv64 toolchain + qemu (CI riscv-guards job)." >&2
        exit 2
    }
done

KERNEL_S=sls_riscv_kernel.elf    # S-mode: OpenSBI, SBI_SRST poweroff
KERNEL_M=sls_riscv_kernel_m.elf  # bare-metal M-mode: `-bios none`, halts
TRAP=arch/riscv/trap_riscv.c     # the one `g_fp_lazy_count++` the teeth mutate
TMP=/tmp/rv64_fp_lazy_count_smoke
mkdir -p "$TMP"

# The bare-metal M-mode boot's LAST write: the kernel reports the exit syscall
# and halts (no firmware to power off). It doubles as this smoke's cutoff —
# once it is on disk, everything the boot printed before it, the demo line
# included, is already there.
HALT_MARK='[SYSCALL] SYS_SLS_EXIT, code=42'

# The smoke edits a kernel source in place; save it and guarantee the
# restore even if the script dies mid-run (the explicit restore step below
# also re-asserts it). No git dependency: the backup travels with the script
# across WSL/Git Bash/CI alike.
cp "$TRAP" "$TMP/save_trap_riscv.c"
QPID=''   # the live M-mode QEMU, so an interrupted run does not leave it behind
trap 'if [ -n "${QPID:-}" ]; then kill "$QPID" 2>/dev/null; fi; cp "$TMP/save_trap_riscv.c" "$TRAP" 2>/dev/null || true' EXIT

pass=0
fail=0

echo "RV64 FP lazy-save count smoke (S-mode + bare-metal M-mode)"
echo "=========================================================="
echo

# Prints "lazy-saves during demo: <saves> (armed <armed>) <verdict>" for the
# demo's own line, or nothing.
demo_line() {
    grep -aoE 'lazy-saves during demo: [0-9]+ \(armed [0-9]+\) (PASS|FAIL)' "$1" 2>/dev/null | tail -1
}

# Fills SAVES / ARMED / VERDICT from the demo line in $1; fails if absent.
parse_demo() {
    local line
    SAVES=''; ARMED=''; VERDICT=''
    line="$(demo_line "$1")"
    [ -n "$line" ] || return 1
    SAVES=$(printf '%s' "$line"  | sed -E 's/.*demo: ([0-9]+).*/\1/')
    ARMED=$(printf '%s' "$line"  | sed -E 's/.*armed ([0-9]+)\).*/\1/')
    VERDICT=$(printf '%s' "$line" | sed -E 's/.*(PASS|FAIL)$/\1/')
}

# Builds BOTH boot-path ELFs from the (possibly mutated) sources in one make
# pass; leaves its log at $TMP/make.log.
build_kernels() {
    make "$KERNEL_S" "$KERNEL_M" >"$TMP/make.log" 2>&1
}

# The boot reached its end on that leg. On the M-mode leg the demo runs, then
# the kernel reports the exit syscall and HALTs (no firmware to power off), so
# that report is the marker — the CI greps it too. The S-mode leg's end is its
# rc=0 SBI_SRST poweroff, which boot_leg already checked.
boot_reached_end() {
    [ "$1" = m ] || return 0
    grep -aqF "$HALT_MARK" "$TMP/boot_m.log"
}

# True while the background QEMU is still RUNNING. `kill -0` alone is not
# enough: a child that has exited but not yet been reaped still answers it, so
# a boot that crashed at startup looked alive, the loop ran out the whole 60s
# deadline, and the crash was reported as the deliberate stop. A finished child
# drops out of `jobs -r`, so the pair separates "still running" from "already
# gone" in one poll — and `wait` afterwards still yields the status it exited
# with.
qemu_running() {
    kill -0 "$QPID" 2>/dev/null && jobs -rp | grep -qx "$QPID"
}

# Boots the bare-metal M-mode kernel and STOPS it at its halt report instead of
# waiting out the CI's 60s deadline: the marker is the boot's last write, so
# everything before it is already on disk when it appears, and stopping there
# captures exactly what the CI's `timeout 60` kill would. Sets BOOT_RC: 124 for
# that stop (the CI-accepted result, now produced deliberately), qemu's own
# status when it exited by itself — so a startup crash reports its real rc at
# once, with the caller's log tail, instead of masquerading as the stop. A boot
# that is alive but never reaches the halt still runs to the 60s deadline and
# is stopped the same way; its missing marker is what the teeth then report.
boot_m() {
    local log="$1" deadline
    qemu-system-riscv64 -M virt -bios none -kernel "$KERNEL_M" \
        -m 4G -smp 4 -display none -serial "file:$log" -no-reboot >/dev/null 2>&1 &
    QPID=$!
    deadline=$((SECONDS + 60))
    while [ "$SECONDS" -lt "$deadline" ] && qemu_running; do
        grep -aqF "$HALT_MARK" "$log" 2>/dev/null && break
        sleep 0.2
    done
    if qemu_running; then
        kill -TERM "$QPID" 2>/dev/null
        wait "$QPID" 2>/dev/null
        QPID=''
        BOOT_RC=124
        return 0
    fi
    # It stopped on its own (a crash, or an exit without firmware): report the
    # status it really exited with rather than the stop we did not make.
    wait "$QPID" 2>/dev/null
    BOOT_RC=$?
    QPID=''
    return 0
}

# Boots one leg: s (S-mode, must power off rc=0) or m (bare-metal, stopped at
# its halt report as rc=124 — exactly the CI expectation; rc=0 there means it
# exited without firmware, which CI also treats as a failure). Log at
# $TMP/boot_<mode>.log. The FIRST boot of a session can be
# slow on a loaded host (cold page cache, WSL still warming), and a sanity leg
# that timed out would read exactly like a broken guard — so a boot is retried
# once, and every failure prints the return code meaning instead of a bare
# "did not build or boot".
boot_leg() {
    local mode="$1" log="$TMP/boot_$1.log" attempt=1 rc
    while [ "$attempt" -le 2 ]; do
        rm -f "$log"
        if [ "$mode" = s ]; then
            timeout 60 qemu-system-riscv64 -M virt -bios default -kernel "$KERNEL_S" \
                -m 1G -smp 4 -display none -serial "file:$log" -no-reboot >/dev/null 2>&1
            rc=$?
            [ "$rc" -eq 0 ] && return 0
            echo "  boot (S-mode) attempt $attempt exited rc=$rc (a kernel that powered off via SBI_SRST returns 0)" >&2
        else
            boot_m "$log"
            rc=$BOOT_RC
            [ "$rc" -eq 124 ] && return 0
            echo "  boot (M-mode) attempt $attempt exited rc=$rc on its own before its halt — a crash, not the deliberate stop (rc=124 is the stop; rc=0 means it exited without firmware)" >&2
        fi
        attempt=$((attempt + 1))
    done
    tail -6 "$log" >&2
    return 1
}

# Rebuilds, boots BOTH legs, and runs checker <mode> [want] on each; the pass
# is only awarded if both legs agree. Prints one line per leg.
run_legs() {
    local checker="$1" want="${2:-}" mode ok=1
    if ! build_kernels; then
        echo "  FAIL  the kernels did not build — make exited $? (last lines below)"
        tail -5 "$TMP/make.log" >&2
        return 1
    fi
    for mode in s m; do
        if boot_leg "$mode"; then
            # shellcheck disable=SC2086 # want is an optional numeric argument
            "$checker" "$mode" $want || ok=0
        else
            echo "  FAIL  $mode: the kernel did not build or boot (see the diagnostics above)"
            ok=0
        fi
    done
    return $((1 - ok))
}

# Clean leg: green demo line, saves == armed, ready queue ALL PASS, and the log
# proves the boot actually got to and past the demo.
check_clean() {
    local mode="$1" log="$TMP/boot_$1.log"
    if ! parse_demo "$log"; then
        echo "  FAIL  $mode: no lazy-save demo line — the boot did not reach the demo"
        grep -a '\[TASK\] three-task\|ready queue' "$log" | tail -2 >&2
        return 1
    fi
    if [ "$VERDICT" = PASS ] && [ "$SAVES" = "$ARMED" ] \
       && grep -aq '\[TASK\] ready queue: ALL PASS' "$log" \
       && boot_reached_end "$mode"; then
        echo "  PASS  $mode: saves=$SAVES armed=$ARMED, ready queue ALL PASS"
        return 0
    fi
    echo "  FAIL  $mode: the clean kernel is not green (saves=$SAVES armed=$ARMED verdict=$VERDICT) — this leg's tooth would be meaningless"
    grep -a 'fp_save rows\|ready queue\|SYS_SLS_EXIT' "$log" | tail -3 >&2
    return 1
}

# Mutant leg: want=-1 (one save lost) or +1 (one doubled). The demo line must
# go FAIL with saves == armed+want, the ready-queue verdict must go red, and
# the boot must still reach its end (a boot that died early is not a tooth).
check_mutant() {
    local mode="$1" want="$2" log expected
    log="$TMP/boot_$mode.log"
    if ! parse_demo "$log"; then
        echo "  FAIL  $mode: the mutant printed no lazy-save demo line — the boot did not reach the demo"
        grep -a '\[TASK\] three-task\|ready queue' "$log" | tail -2 >&2
        return 1
    fi
    expected=$((ARMED + want))
    if [ "$VERDICT" = FAIL ] && [ "$SAVES" -eq "$expected" ] \
       && grep -aq '\[TASK\] ready queue: FAIL' "$log" \
       && boot_reached_end "$mode"; then
        if [ "$want" -lt 0 ]; then
            echo "  PASS  $mode: lost save caught: saves=$SAVES armed=$ARMED (one short), ready queue FAIL"
        else
            echo "  PASS  $mode: doubled save caught: saves=$SAVES armed=$ARMED (one over), ready queue FAIL"
        fi
        return 0
    fi
    if [ "$VERDICT" = PASS ] && [ "$SAVES" = "$ARMED" ]; then
        echo "  FAIL  $mode: the mutation no longer lands inside the demo (green line) — stale tooth, re-aim the skip"
        return 1
    fi
    echo "  FAIL  $mode: the mutation was not caught as expected (saves=$SAVES armed=$ARMED verdict=$VERDICT, wanted saves=$expected FAIL)"
    grep -a 'fp_save rows\|ready queue\|SYS_SLS_EXIT' "$log" | tail -3 >&2
    return 1
}

# ── tooth 0: the CLEAN kernel's demo is green on both paths and its numbers
# ── agree — the sanity leg that makes the two mutations below meaningful.
echo "tooth 0: the clean kernel's demo is green with saves == armed on both boot paths"
if run_legs check_clean; then
    pass=$((pass + 1))
else
    fail=$((fail + 1))
fi
echo

# ── tooth 1: ONE SAVE LOST. Skip the count for the demo's first save (the
# ── 4th overall: the FP smoke's three come first). The armed counter still
# ── records that slice, so the delta is one SHORT of what the demo owes.
echo "tooth 1: a lost lazy-save turns the demo's line red on both boot paths (delta one short)"
sed -i 's/^            g_fp_lazy_count++;$/            { static int fp_save_teeth; if (++fp_save_teeth != 4) g_fp_lazy_count++; }/' "$TRAP"
if ! grep -q 'fp_save_teeth' "$TRAP"; then
    echo "  FAIL  the lost-save mutation did not apply — the 'g_fp_lazy_count++;' anchor moved. Fix the pattern."
    fail=$((fail + 1))
elif run_legs check_mutant -1; then
    pass=$((pass + 1))
else
    fail=$((fail + 1))
fi
echo

# ── tooth 2: ONE SAVE DOUBLED. Count the same save twice: the delta is one
# ── OVER the armed count, the mirror image of tooth 1 (this is the
# ── spurious-re-trap class the demo's history is about).
echo "tooth 2: a doubled lazy-save turns the demo's line red on both boot paths (delta one over)"
cp "$TMP/save_trap_riscv.c" "$TRAP"
sed -i 's/^            g_fp_lazy_count++;$/            { static int fp_save_teeth; g_fp_lazy_count++; if (++fp_save_teeth == 4) g_fp_lazy_count++; }/' "$TRAP"
if ! grep -q 'fp_save_teeth' "$TRAP"; then
    echo "  FAIL  the doubled-save mutation did not apply — the 'g_fp_lazy_count++;' anchor moved. Fix the pattern."
    fail=$((fail + 1))
elif run_legs check_mutant 1; then
    pass=$((pass + 1))
else
    fail=$((fail + 1))
fi
echo

# ── restore: revert the mutant and rebuild, so the tree and the on-disk ELFs
# ── are clean again (the EXIT trap also restores the source).
echo "restore: revert the mutant, rebuild both ELFs and re-boot both paths"
if cp "$TMP/save_trap_riscv.c" "$TRAP" && ! grep -q 'fp_save_teeth' "$TRAP"; then
    if run_legs check_clean; then
        echo "  PASS  restored tree is clean and green on both paths again"
        pass=$((pass + 1))
    else
        fail=$((fail + 1))
    fi
else
    echo "  FAIL  restore failed — the tree is still dirty"
    fail=$((fail + 1))
fi
echo

echo "$pass passed, $fail failed"
[ "$fail" -eq 0 ]
