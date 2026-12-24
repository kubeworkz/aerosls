#!/usr/bin/env bash
# tests/single_vcpu_service_drain_check_smoke.sh — proves the teeth of
# tests/single_vcpu_service_drain_check.sh.
#
# The guard reads a small set of kernel source files. This smoke copies those
# files into a temporary tree, runs the guard on the clean copy (must pass),
# then plants one regression per copy and asserts the guard exits 1 naming the
# missing piece:
#
#   1. remove smp_uniprocessor_tick() from do_syscall() — the single-vCPU
#      service drain is gone again;
#   2. remove proc_kernel_service_enter() from do_syscall() — the drain is no
#      longer bracketed as kernel context;
#   3. remove the g_kernel_service_poll_depth check from
#      process_find_current() — pid-0 service sends can hand off mid-syscall;
#   4. remove console_service_deferred_tick() from smp_uniprocessor_tick() —
#      the deferred console drain no longer runs on one vCPU.
#
# Source-only: needs only bash, sed, cmp and grep. No build and no tracked
# file is modified.
#
# Exit: 0 when every tooth fired and the clean copy passed, 1 otherwise.
set -u
cd "$(dirname "$0")/.."   # repo root

GUARD=tests/single_vcpu_service_drain_check.sh
FILES="kernel/syscall_dispatch.c kernel/process.c kernel/process.h kernel/smp.c kernel/console_service.c"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

fails=0
ok()  { echo "ok:   $1"; }
bad() { echo "FAIL: $1"; fails=$((fails + 1)); }

reset_tree() {
    rm -rf "$TMP/repo"
    for f in $FILES; do
        mkdir -p "$TMP/repo/$(dirname "$f")"
        cp -p "$f" "$TMP/repo/$f"
    done
}

out=""
rc=0
run_guard() {
    out="$(bash "$GUARD" "$TMP/repo" 2>&1)"
    rc=$?
}

# ─── Clean copy still passes ───────────────────────────────────────────────
reset_tree
run_guard
if [ "$rc" -eq 0 ]; then
    ok "clean copy passes the guard"
else
    bad "clean copy failed the guard (rc=$rc)"
    printf '%s\n' "$out" | sed 's/^/      /'
fi

# tooth <name> <file> <sed-expr> <expected-failure-substring>
tooth() {
    local name="$1" file="$2" expr="$3" want="$4"
    reset_tree
    sed -i "$expr" "$TMP/repo/$file"
    if cmp -s "$TMP/repo/$file" "$file"; then
        bad "$name — the mutation did not apply"
        return
    fi
    run_guard
    if [ "$rc" -eq 1 ] && printf '%s' "$out" | grep -qF -- "$want"; then
        ok "$name — guard failed and named '$want'"
    else
        bad "$name — guard rc=$rc, expected failure naming '$want'"
        printf '%s\n' "$out" | sed 's/^/      /'
    fi
}

tooth "drain call removed" \
    kernel/syscall_dispatch.c \
    '/^[[:space:]]*smp_uniprocessor_tick();/d' \
    'smp_uniprocessor_tick()'

tooth "kernel-context bracket removed" \
    kernel/syscall_dispatch.c \
    '/^[[:space:]]*proc_kernel_service_enter();/d' \
    'proc_kernel_service_enter()'

tooth "current-process guard removed" \
    kernel/process.c \
    '/g_kernel_service_poll_depth > 0/d' \
    'g_kernel_service_poll_depth > 0'

tooth "deferred console drain removed" \
    kernel/smp.c \
    '/^[[:space:]]*console_service_deferred_tick();/d' \
    'console_service_deferred_tick()'

echo
echo "single_vcpu_service_drain_check_smoke: done, $fails teeth failed"
[ "$fails" -eq 0 ]
