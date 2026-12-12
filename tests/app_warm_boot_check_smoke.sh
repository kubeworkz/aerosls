#!/usr/bin/env bash
# tests/app_warm_boot_check_smoke.sh — proves tests/app_warm_boot_check.sh can
# FAIL, without needing an ISO, a toolchain or QEMU.
#
#   bash tests/app_warm_boot_check_smoke.sh
#
# ─── What is proved, and what is not ───────────────────────────────────────
# The boot check's verdict is a decision over two serial logs. That half is
# shared by every run, so it can be driven directly: AW_CAL_LOG and
# AW_RUN_LOG make the check skip its builds and boots and judge the given
# logs instead. This smoke plants the two failures the boot check exists to
# catch and requires the check to name each one:
#
#   A. the second boot's create lands at a DIFFERENT placement (the bundle
#      would be refused, so the check must not read that as an install);
#   B. the kernel's `[BUNDLE] installed …` line is dropped (a run where only
#      init claims success must fail — the caller's word is not the proof);
#   C. a refusal line appears next to the success lines (a run cannot both
#      install and refuse);
#   D. the boot had no NVMe I/O queue ('[NVME] MMIO above 4 GiB'), so its
#      store is RAM-backed and a warm install MUST be refused — the check
#      names that precondition instead of reporting a broken install.
#
# and the control: the untouched pair of logs passes.
#
# What this does NOT prove is that a real boot writes those lines — the boot
# check's own phase 1 and phase 2 do that, and its no-launch premise is
# asserted there. This smoke is about the judgement being able to go red, so it
# is source-only and runs on every push (run_source_smokes.sh globs it).
#
# Exit: 0 every tooth bit and the control passed, 1 one did not, 2 cannot run.
set -u
cd "$(dirname "$0")/.." || exit 2

GUARD=tests/app_warm_boot_check.sh
[ -f "$GUARD" ] || { echo "ABORT: $GUARD not found — run from the repo root." >&2; exit 2; }
command -v bash >/dev/null 2>&1 || { echo "ABORT: bash not found" >&2; exit 2; }

W="$(mktemp -d)" || { echo "ABORT: cannot create a temp dir" >&2; exit 2; }
trap 'rm -rf "$W"' EXIT

PLACEMENT="[ENV] regions partition=0 index=3 px_heap=0x12660000 rd_heap=0x1245f000 rd_storage=0x12560000 frames=1024/64/256"

# cal.log — the first boot: no launch, the create logged its placement, and
# the fixture placement was refused.
cat > "$W/cal.good" <<EOF
[APP] import refused: kernel code 16
$PLACEMENT
[BUNDLE] warm install refused: AB_INSTALL_ADMIT (a=1 b=1)
[INIT] warm bundle: install refused (2)
EOF

# run.log — the second boot: same placement, init and the kernel both report
# the install.
cat > "$W/run.good" <<EOF
$PLACEMENT
[INIT] warm bundle: installed into env 1
[BUNDLE] installed partition=0 index=3 env=1 slot=0 seq=0 extent=1114112 sectors=2048
EOF

passed=0
failed=0
tooth() {   # tooth <name> <expected-substring> <cal-log> <run-log>
    local name="$1" want="$2" cal="$3" run="$4" out rc
    out="$(AW_CAL_LOG="$cal" AW_RUN_LOG="$run" bash "$GUARD" 2>&1)"
    rc=$?
    if [ "$rc" -eq 1 ] && printf '%s\n' "$out" | grep -qF -- "$want"; then
        echo "ok:   $name bites (exit 1, names: $want)"
        passed=$((passed + 1))
    else
        echo "FAIL: $name did NOT bite — exit $rc, expected 1 naming '$want'"
        printf '%s\n' "$out" | tail -8 | sed 's/^/      /'
        failed=$((failed + 1))
    fi
}

echo "app_warm_boot_check_smoke — teeth for the warm-install boot check"
echo "================================================================="
echo

# ── Control: the untouched logs pass ──────────────────────────────────────
out="$(AW_CAL_LOG="$W/cal.good" AW_RUN_LOG="$W/run.good" bash "$GUARD" 2>&1)"
rc=$?
if [ "$rc" -eq 0 ]; then
    echo "ok:   control. the untouched logs pass (the teeth below are the only difference)"
    passed=$((passed + 1))
else
    echo "FAIL: control. the untouched logs do NOT pass (exit $rc)"
    printf '%s\n' "$out" | tail -10 | sed 's/^/      /'
    failed=$((failed + 1))
fi

# ── A. The create lands somewhere else on the second boot ─────────────────
sed 's/px_heap=0x12660000/px_heap=0x1266b000/' "$W/run.good" > "$W/run.moved"
tooth "A. a different placement on the second boot" "DIFFERENT placement" \
    "$W/cal.good" "$W/run.moved"

# ── B. The kernel's installed line is dropped ─────────────────────────────
grep -vF "[BUNDLE] installed partition=0 index=3 env=" "$W/run.good" > "$W/run.nokernel"
tooth "B. the kernel's installed line is missing" \
    "the kernel never logged a successful install" "$W/cal.good" "$W/run.nokernel"

# ── C. A refusal sits beside the success lines ────────────────────────────
cp "$W/run.good" "$W/run.refused"
printf '%s\n' "[BUNDLE] warm install refused: AB_INSTALL_ADMIT (a=1 b=1)" >> "$W/run.refused"
tooth "C. a refusal line beside the success lines" "also carries a refusal" \
    "$W/cal.good" "$W/run.refused"

# ── D. The boot had no NVMe I/O queue ─────────────────────────────────────
# A warm bundle names the store's disk extent, so a guest whose NVMe BAR is
# above 4 GiB cannot admit it: the store is RAM-backed and the kernel refuses
# AB_INSTALL_EXTENT. The check must name THAT cause — a report of "init did not
# report the warm bundle installed" would send a reader after A2 instead of
# after the harness that gave the guest no device.
grep -vF "[BUNDLE] installed partition=0 index=3 env=" "$W/run.good" \
    | grep -vF "[INIT] warm bundle: installed into env " > "$W/run.noqueue"
printf '%s\n' \
    "[NVME] MMIO above 4 GiB (0xc000000000) — stream cold start." \
    "[ENV-STORAGE] attach partition=0 index=3 base=0 bytes=1048576 slot=-1 durable=0 charged=0 (no NVMe queue — RAM-backed)" \
    "[BUNDLE] warm install refused: AB_INSTALL_EXTENT (a=0 b=1)" \
    "[INIT] warm bundle: install refused (5)" >> "$W/run.noqueue"
tooth "D. the boot had no NVMe I/O queue" "no NVMe I/O queue" \
    "$W/cal.good" "$W/run.noqueue"

echo
echo "$passed passed, $failed failed"
[ "$failed" -eq 0 ]
