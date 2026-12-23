#!/usr/bin/env bash
# tests/kernel_stack_size_smoke.sh — proves the kernel-stack-size guard's teeth
# bite, by planting the two failures it exists to catch and asserting the
# guard exits 1 naming each one, then restoring the tree and proving the guard
# passes again.
#
#   1. HEADER-SHRINK: KERNEL_STACK_PAGES lowered from 4u to 2u in
#      kernel/kernel_stack.h. The guard must fail on the floor check.
#   2. LITERAL-STACK: a new kernel/zz_stack_size_tooth.c declares a literal
#      8 KiB kernel stack array. The guard must fail and name that file.
#
# ─── Why this exists ───────────────────────────────────────────────────────
# The guard's floor and literal-array scan were proven once, by inspection
# and the audit. A regression that made the guard blind — a broken sed parse,
# a dropped scan, a pattern that no longer matches the real declaration —
# would pass every push unnoticed. This smoke is the other half.
#
# ─── Why it is smoke.sh, not *_check.sh ────────────────────────────────────
# It mutates tracked source (the header) on purpose and needs no build, so it
# runs in tests/run_source_smokes.sh (CI verify) rather than the guard gate.
# The trap restores the header and removes the tooth on any exit.
#
# Exit: 0 if both teeth bit and the restore is clean, 1 otherwise.
set -u
cd "$(dirname "$0")/.."   # repo root
guard=tests/kernel_stack_size_check.sh
HDR=kernel/kernel_stack.h
TOOTH=kernel/zz_stack_size_tooth.c
BAK="$(mktemp)"
fails=0

cleanup() {
    [ -f "$BAK" ] && cp -p "$BAK" "$HDR"
    rm -f "$BAK" "$TOOTH"
}
trap cleanup EXIT

# Preserve the header mtime across backup and restore: the stale-binary guard
# treats a tracked source newer than my_sls_kernel.bin as a stale build.
cp -p "$HDR" "$BAK"

# ─── Tooth 1: lower the shared floor below 4 frames ────────────────────────
sed -i 's/^#define KERNEL_STACK_PAGES 4u/#define KERNEL_STACK_PAGES 2u/' "$HDR"
if cmp -s "$HDR" "$BAK"; then
    echo "TOOTH FAIL header-shrink — the mutation did not apply (header text changed?)"
    cp -p "$BAK" "$HDR"
    fails=$((fails + 1))
else
    out="$(bash "$guard" 2>&1)"
    rc=$?
    cp -p "$BAK" "$HDR"
    if [ "$rc" -eq 1 ] && printf '%s' "$out" | grep -qF "KERNEL_STACK_PAGES is '2'"; then
        echo "TOOTH OK   header-shrink — guard failed on KERNEL_STACK_PAGES=2"
    else
        echo "TOOTH FAIL header-shrink — guard rc=$rc, expected failure naming KERNEL_STACK_PAGES=2"
        printf '%s\n' "$out" | sed 's/^/           /'
        fails=$((fails + 1))
    fi
fi

# ─── Tooth 2: a literal-sized kernel stack array ───────────────────────────
printf 'static unsigned char zz_trap_stack[8192];\n' > "$TOOTH"
out="$(bash "$guard" 2>&1)"
rc=$?
rm -f "$TOOTH"
if [ "$rc" -eq 1 ] && printf '%s' "$out" | grep -qF "$TOOTH"; then
    echo "TOOTH OK   literal stack array — guard failed and named $TOOTH"
else
    echo "TOOTH FAIL literal stack array — guard rc=$rc, expected failure naming $TOOTH"
    printf '%s\n' "$out" | sed 's/^/           /'
    fails=$((fails + 1))
fi

# ─── Restore check — the genuine tree still passes ─────────────────────────
out="$(bash "$guard" 2>&1)"
if [ $? -eq 0 ]; then
    echo "RESTORE OK — tree clean after teeth, guard passes"
else
    echo "RESTORE FAIL — guard failed on the clean tree:"
    printf '%s\n' "$out" | sed 's/^/           /'
    fails=$((fails + 1))
fi

echo "kernel_stack_size_smoke: done, $fails teeth failed"
[ "$fails" -eq 0 ]
