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
#   * tooth 0 (sanity): the CLEAN kernel boots green — "ready queue: ALL
#     PASS" with saves == armed — so the teeth below are meaningful.
#   * tooth 1 (one save LOST): make the trap handler skip exactly one
#     lazy-save count (the first one the demo takes). The armed count is
#     untouched, so the delta must come out ONE SHORT and the demo's own
#     line — and the ready-queue verdict the CI greps — must go red.
#   * tooth 2 (one save DOUBLED): count the same save twice. The delta is
#     then ONE OVER the armed count and the same line must go red the other
#     way. A tooth that only caught under-counts would let a re-trap (the
#     spurious 11th lazy-save this demo's history is about) through.
#
# Both mutations are inserted into arch/riscv/trap_riscv.c at the single
# `g_fp_lazy_count++` the lazy-save branch has; the smoke asserts the
# mutation APPLIED (the injected marker is in the file) before it believes a
# red line, so a pattern that drifts out of the source fails as a stale
# tooth instead of passing because nothing changed. The skip is aimed at the
# 4th save — the smoke's three round-trip saves come first, so the demo's
# first save is the 4th. If that ordering ever changes the mutation lands
# outside the demo, the line stays green, and tooth 1/2 fail loudly with
# "the mutation no longer lands inside the demo" for the same reason.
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

KERNEL=sls_riscv_kernel.elf      # the S-mode build: the demo runs on it too
TRAP=arch/riscv/trap_riscv.c     # the one `g_fp_lazy_count++` the teeth mutate
TMP=/tmp/rv64_fp_lazy_count_smoke
mkdir -p "$TMP"
LOG="$TMP/boot.log"

# The smoke edits a kernel source in place; save it and guarantee the
# restore even if the script dies mid-run (the explicit restore step below
# also re-asserts it). No git dependency: the backup travels with the script
# across WSL/Git Bash/CI alike.
cp "$TRAP" "$TMP/save_trap_riscv.c"
trap 'cp "$TMP/save_trap_riscv.c" "$TRAP" 2>/dev/null || true' EXIT

pass=0
fail=0

echo "RV64 FP lazy-save count smoke"
echo "============================"
echo

# Prints "<saves> <armed> <verdict>" for the demo's own line, or nothing.
demo_line() {
    grep -aoE 'lazy-saves during demo: [0-9]+ \(armed [0-9]+\) (PASS|FAIL)' "$1" 2>/dev/null | tail -1
}
fields() {   # $1 = demo line -> "saves armed verdict"
    printf '%s' "$1" | sed -E 's/.*demo: ([0-9]+) \(armed ([0-9]+)\) (PASS|FAIL).*/\1 \2 \3/'
}

# Builds the S-mode kernel and boots it (it powers the machine off via
# SBI_SRST, rc=0), leaving the log at $LOG. The FIRST boot of a session can
# be slow on a loaded host (cold page cache, WSL still warming), and a sanity
# leg that timed out would read exactly like a broken guard — so a boot is
# retried once, and every failure prints its make/qemu return code and the
# log tail instead of a bare "did not build or boot".
build_and_boot() {
    make "$KERNEL" >"$TMP/make.log" 2>&1
    mrc=$?
    if [ "$mrc" -ne 0 ]; then
        echo "  build failed — make $KERNEL exited $mrc (last lines below)" >&2
        tail -5 "$TMP/make.log" >&2
        return 1
    fi
    attempt=1
    while [ "$attempt" -le 2 ]; do
        rm -f "$LOG"
        timeout 60 qemu-system-riscv64 -M virt -bios default -kernel "$KERNEL" \
            -m 1G -smp 4 -display none -serial "file:$LOG" -no-reboot >/dev/null 2>&1
        rc=$?
        [ "$rc" -eq 0 ] && return 0
        echo "  boot attempt $attempt exited rc=$rc (a kernel that powered off via SBI_SRST returns 0)" >&2
        attempt=$((attempt + 1))
    done
    tail -6 "$LOG" >&2
    return 1
}

# ── tooth 0: the CLEAN kernel's demo is green and its numbers agree —
# ── the sanity leg that makes the two mutations below meaningful.
echo "tooth 0: the clean kernel's demo is green with saves == armed"
if build_and_boot; then
    line="$(demo_line "$LOG")"
    read -r saves armed verdict <<EOF
$(fields "$line")
EOF
    if [ "$verdict" = "PASS" ] && [ "${saves:-x}" = "${armed:-y}" ] \
       && grep -aq '\[TASK\] ready queue: ALL PASS' "$LOG"; then
        echo "  PASS  clean: saves=$saves armed=$armed, ready queue ALL PASS"
        pass=$((pass + 1))
    else
        echo "  FAIL  clean kernel is not green (saves=${saves:-?} armed=${armed:-?} verdict=${verdict:-?}) — the tooth would be meaningless"
        grep -a 'fp_save rows\|ready queue' "$LOG" | tail -2 >&2
        fail=$((fail + 1))
    fi
else
    echo "  FAIL  the clean kernel did not build or boot (see the diagnostics above)"
    fail=$((fail + 1))
fi
echo

# ── tooth 1: ONE SAVE LOST. Skip the count for the demo's first save (the
# ── 4th overall: the FP smoke's three come first). The armed counter still
# ── records that slice, so the delta is one SHORT of what the demo owes.
echo "tooth 1: a lost lazy-save turns the demo's line red (delta one short)"
sed -i 's/^            g_fp_lazy_count++;$/            { static int fp_save_teeth; if (++fp_save_teeth != 4) g_fp_lazy_count++; }/' "$TRAP"
if ! grep -q 'fp_save_teeth' "$TRAP"; then
    echo "  FAIL  the lost-save mutation did not apply — the 'g_fp_lazy_count++;' anchor moved. Fix the pattern."
    fail=$((fail + 1))
elif build_and_boot; then
    line="$(demo_line "$LOG")"
    read -r saves armed verdict <<EOF
$(fields "$line")
EOF
    if [ "$verdict" = "FAIL" ] && grep -aq '\[TASK\] ready queue: FAIL' "$LOG" \
       && [ -n "${saves:-}" ] && [ "$saves" -eq $((armed - 1)) ]; then
        echo "  PASS  lost save caught: saves=$saves armed=$armed, ready queue FAIL"
        pass=$((pass + 1))
    elif [ "$verdict" = "PASS" ]; then
        echo "  FAIL  the mutation no longer lands inside the demo (green line) — stale tooth, re-aim the skip"
        fail=$((fail + 1))
    else
        echo "  FAIL  a lost save was not caught as such (saves=${saves:-?} armed=${armed:-?} verdict=${verdict:-?})"
        fail=$((fail + 1))
    fi
else
    echo "  FAIL  the lost-save mutant did not build or boot"
    fail=$((fail + 1))
fi
echo

# ── tooth 2: ONE SAVE DOUBLED. Count the same save twice: the delta is one
# ── OVER the armed count, the mirror image of tooth 1 (this is the
# ── spurious-re-trap class the demo's history is about).
echo "tooth 2: a doubled lazy-save turns the demo's line red (delta one over)"
cp "$TMP/save_trap_riscv.c" "$TRAP"
sed -i 's/^            g_fp_lazy_count++;$/            { static int fp_save_teeth; g_fp_lazy_count++; if (++fp_save_teeth == 4) g_fp_lazy_count++; }/' "$TRAP"
if ! grep -q 'fp_save_teeth' "$TRAP"; then
    echo "  FAIL  the doubled-save mutation did not apply — the 'g_fp_lazy_count++;' anchor moved. Fix the pattern."
    fail=$((fail + 1))
elif build_and_boot; then
    line="$(demo_line "$LOG")"
    read -r saves armed verdict <<EOF
$(fields "$line")
EOF
    if [ "$verdict" = "FAIL" ] && grep -aq '\[TASK\] ready queue: FAIL' "$LOG" \
       && [ -n "${saves:-}" ] && [ "$saves" -eq $((armed + 1)) ]; then
        echo "  PASS  doubled save caught: saves=$saves armed=$armed, ready queue FAIL"
        pass=$((pass + 1))
    elif [ "$verdict" = "PASS" ]; then
        echo "  FAIL  the mutation no longer lands inside the demo (green line) — stale tooth, re-aim the skip"
        fail=$((fail + 1))
    else
        echo "  FAIL  a doubled save was not caught as such (saves=${saves:-?} armed=${armed:-?} verdict=${verdict:-?})"
        fail=$((fail + 1))
    fi
else
    echo "  FAIL  the doubled-save mutant did not build or boot"
    fail=$((fail + 1))
fi
echo

# ── restore: revert the mutant and rebuild, so the tree and the on-disk
# ── ELF are clean again (the EXIT trap also restores the source).
echo "restore: revert the mutant and rebuild"
if cp "$TMP/save_trap_riscv.c" "$TRAP" \
   && ! grep -q 'fp_save_teeth' "$TRAP" \
   && build_and_boot; then
    line="$(demo_line "$LOG")"
    read -r saves armed verdict <<EOF
$(fields "$line")
EOF
    if [ "$verdict" = "PASS" ] && [ "${saves:-x}" = "${armed:-y}" ] \
       && grep -aq '\[TASK\] ready queue: ALL PASS' "$LOG"; then
        echo "  PASS  restored tree is clean and green again"
        pass=$((pass + 1))
    else
        echo "  FAIL  restored tree is not green (saves=${saves:-?} armed=${armed:-?} verdict=${verdict:-?})"
        fail=$((fail + 1))
    fi
else
    echo "  FAIL  restore failed — the tree is dirty or the rebuild broke"
    fail=$((fail + 1))
fi
echo

echo "$pass passed, $fail failed"
[ "$fail" -eq 0 ]
