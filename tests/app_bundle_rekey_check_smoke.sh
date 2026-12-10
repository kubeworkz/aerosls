#!/usr/bin/env bash
# app_bundle_rekey_check_smoke.sh — the teeth behind A2's re-key.
#
# Each clause of tests/app_bundle_rekey_check.sh is a claim. A claim without a
# tooth is a sentence, so this script mutates ONE thing in a throwaway copy per
# tooth and requires the check to go RED, then requires it GREEN on the
# untouched copy. Every tooth names the claim it removes.
#
# The copy is deliberately narrow: the check reads the Makefile, the re-key,
# the admission gate, the record layer, its own host test and the bundle tool
# that writes the gate's input — nothing else.
#
# Usage: bash tests/app_bundle_rekey_check_smoke.sh
# Exit: 0 every tooth bit and the tree is green, 1 one did not, 2 cannot run.
set -u

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
W="$(mktemp -d "${TMPDIR:-/tmp}/app_bundle_rekey_smoke.XXXXXX")" || exit 2
trap 'rm -rf "$W"' EXIT

copy_tree() {
    rm -rf "$W/t"
    mkdir -p "$W/t/tests" "$W/t/drivers" "$W/t/kernel" "$W/t/tools"
    cp -a "$ROOT/Makefile" "$W/t/Makefile" || return 1
    cp -a "$ROOT"/kernel/*.c "$ROOT"/kernel/*.h "$W/t/kernel/" 2>/dev/null
    cp -a "$ROOT/tools/app_bundle.py" "$W/t/tools/" || return 1
    cp -a "$ROOT/tests/app_bundle_rekey_host_test.c" \
          "$ROOT/tests/partition_host_stubs.h" \
          "$ROOT/tests/app_bundle_rekey_check.sh" "$W/t/tests/" || return 1
    return 0
}

# run_check <dir>: runs the check in that copy, leaves output in $W/out.log
run_check() {
    ( cd "$1" && bash tests/app_bundle_rekey_check.sh ) >"$W/out.log" 2>&1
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

# ── 1. The bundle mark is no longer stamped ──────────────────────────────
copy_tree
sed -i 's#fresh_rec.flags |= ENV_CKPT_FLAG_FROM_BUNDLE;#fresh_rec.flags = ENV_CKPT_FLAG_QUIESCED;#' \
    "$W/t/kernel/app_bundle_rekey.c"
tooth "the re-key stops stamping the bundle mark" \
      "carries the bundle mark"

# ── 2. The extent stops being checked against the capture ────────────────
copy_tree
sed -i '/if (rk_overlaps(fresh->state_lba/,+3d' \
    "$W/t/kernel/app_bundle_rekey.c"
tooth "the re-key stops refusing an extent that overlaps the captured range" \
      "extent overlaps the capture — expected"

# ── 3. The duplicate-channel rule becomes dead ───────────────────────────
copy_tree
sed -i 's#if (fresh->chans\[j\] == fresh->chans\[i\])#if (0)#' \
    "$W/t/kernel/app_bundle_rekey.c"
tooth "the re-key stops refusing a duplicated channel" \
      "channel duplicated — expected"

# ── 4. The gate is no longer consulted ───────────────────────────────────
copy_tree
sed -i 's#if (rc != AB_ADMIT_OK) {#if (0) {#' \
    "$W/t/kernel/app_bundle_rekey.c"
tooth "the re-key stops asking the admission gate" \
      "refused by the GATE"

if [ "$fail" -ne 0 ]; then
    echo "FAIL: A2's re-key has a tooth that does not bite"
    exit 1
fi
echo "PASS: every tooth bites, and the untouched tree is green"
exit 0
