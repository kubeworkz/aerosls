#!/usr/bin/env bash
# app_bundle_entry_check_smoke.sh — the teeth behind A2's kernel entry point.
#
# Each clause of tests/app_bundle_entry_check.sh is a claim. A claim without a
# tooth is a sentence, so this script mutates ONE thing in a throwaway copy per
# tooth and requires the check to go RED, then requires it GREEN on the
# untouched copy. Every tooth names the claim it removes.
#
# Usage: bash tests/app_bundle_entry_check_smoke.sh
# Exit: 0 every tooth bit and the tree is green, 1 one did not, 2 cannot run.
set -u

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
W="$(mktemp -d "${TMPDIR:-/tmp}/app_bundle_entry_smoke.XXXXXX")" || exit 2
trap 'rm -rf "$W"' EXIT

copy_tree() {
    rm -rf "$W/t"
    mkdir -p "$W/t/tests" "$W/t/drivers" "$W/t/kernel" "$W/t/tools"
    cp -a "$ROOT/Makefile" "$W/t/Makefile" || return 1
    cp -a "$ROOT"/kernel/*.c "$ROOT"/kernel/*.h "$W/t/kernel/" 2>/dev/null
    cp -a "$ROOT/tools/app_bundle.py" "$W/t/tools/" || return 1
    cp -a "$ROOT/tests/app_bundle_entry_host_test.c" \
          "$ROOT/tests/partition_host_stubs.h" \
          "$ROOT/tests/app_bundle_entry_check.sh" "$W/t/tests/" || return 1
    return 0
}

run_check() {
    ( cd "$1" && bash tests/app_bundle_entry_check.sh ) >"$W/out.log" 2>&1
}

fail=0
tooth() {   # tooth <name> <expected-substring>
    name="$1"; want="$2"
    if run_check "$W/t"; then
        echo "FAIL: tooth '$name' did not bite — the check stayed green after: $name"
        fail=1
    elif grep -qF -- "$want" "$W/out.log"; then
        echo "ok:   tooth '$name' bites by name: $want"
    else
        echo "FAIL: tooth '$name' bit, but not for the named reason (wanted: $want)"
        sed 's/^/      /' "$W/out.log" | tail -6
        fail=1
    fi
}

copy_tree || { echo "ABORT: could not copy the tree" >&2; exit 2; }

# ── Control: the untouched copy is green ─────────────────────────────────
if run_check "$W/t"; then
    echo "ok:   the untouched copy is green (a tooth below is the only difference)"
else
    echo "ABORT: the untouched copy is already red — the teeth would prove nothing" >&2
    sed 's/^/      /' "$W/out.log" | tail -8
    exit 2
fi

# ── 1. The dispatcher stops routing 331 ──────────────────────────────────
copy_tree
sed -i 's/sys_sls_app_warm_install((struct SLSAppWarmInstallRequest\*)arg)/sys_sls_app_warm_install((struct SLSAppImportRequest*)arg)/' \
    "$W/t/kernel/syscall_dispatch.c"
tooth "the dispatcher casts 331's argument to another struct" \
      "does not route SYS_SLS_APP_WARM_INSTALL"

# ── 2. The sequence comes from the caller's side ─────────────────────────
copy_tree
sed -i 's#ir.local_sequence = checkpoint_last_sequence();#ir.local_sequence = 0ull;#' \
    "$W/t/kernel/app_bundle_entry.c"
tooth "the verb stops taking this boot's sequence from the checkpoint layer" \
      "with this boot's sequence"

# ── 3. The paused-target gate goes ───────────────────────────────────────
copy_tree
sed -i 's#        partition_is_paused(req->partition_id)) {#        0) {#' \
    "$W/t/kernel/app_bundle_entry.c"
tooth "the verb stops refusing a paused target partition" \
      "a paused target partition is refused"

# ── 4. A caller without authority reaches the install ────────────────────
copy_tree
sed -i 's#if (!caller || !caller->sidecar_authority) {#if (0) {#' \
    "$W/t/kernel/app_bundle_entry.c"
tooth "the verb stops requiring sidecar_authority" \
      "without sidecar_authority is refused"

if [ "$fail" -ne 0 ]; then
    echo "FAIL: A2's entry point has a tooth that does not bite"
    exit 1
fi
echo "PASS: every tooth bites, and the untouched tree is green"
exit 0
