#!/usr/bin/env bash
# app_bundle_admit_check_smoke.sh — the teeth behind A2's refusal skeleton.
#
# Each clause of tests/app_bundle_admit_check.sh is a claim. A claim without a
# tooth is a sentence, so this script mutates ONE thing in a throwaway copy per
# tooth and requires the check to go RED, then requires it GREEN on the
# untouched copy. Every tooth names the claim it removes.
#
# The copy is deliberately narrow: the check reads the Makefile, the gate, the
# record layer, its own host test and the bundle tool that writes the gate's
# input — nothing else. Copying the whole tree
# (with the ISOs and archives) took minutes on this host and proved nothing
# extra.
#
# Usage: bash tests/app_bundle_admit_check_smoke.sh
# Exit: 0 every tooth bit and the tree is green, 1 one did not, 2 cannot run.
set -u

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
W="$(mktemp -d "${TMPDIR:-/tmp}/app_bundle_admit_smoke.XXXXXX")" || exit 2
trap 'rm -rf "$W"' EXIT

copy_tree() {
    rm -rf "$W/t"
    mkdir -p "$W/t/tests" "$W/t/drivers" "$W/t/kernel" "$W/t/tools"
    cp -a "$ROOT/Makefile" "$W/t/Makefile" || return 1
    cp -a "$ROOT"/kernel/*.c "$ROOT"/kernel/*.h "$W/t/kernel/" 2>/dev/null
    cp -a "$ROOT/tools/app_bundle.py" "$W/t/tools/" || return 1
    cp -a "$ROOT/tests/app_bundle_admit_host_test.c" \
          "$ROOT/tests/partition_host_stubs.h" \
          "$ROOT/tests/app_bundle_admit_check.sh" "$W/t/tests/" || return 1
    return 0
}

# run_check <dir>: runs the check in that copy, leaves output in $W/out.log
run_check() {
    ( cd "$1" && bash tests/app_bundle_admit_check.sh ) >"$W/out.log" 2>&1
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

# ── 1. Placement: drop the base check ────────────────────────────────────
copy_tree
sed -i 's|^        if (rec->regions\[i\].base != in->landed_base\[i\])|        if (0)|' \
    "$W/t/kernel/app_bundle_admit.c"
tooth "the placement base check is deleted" "C. could not locate the three checks"

# ── 2. Crash path: env_ckpt stops refusing a bundle record ───────────────
copy_tree
sed -i 's|if (rec->flags & ENV_CKPT_FLAG_FROM_BUNDLE)  return ENV_CKPT_REFUSE_BUNDLE;|if (0) return ENV_CKPT_REFUSE_BUNDLE;|' \
    "$W/t/kernel/env_ckpt.c"
tooth "env_ckpt_restore_admissible() stops refusing bundle records" \
      "does not refuse a bundle-marked record"

# ── 3. The known-flags mask forgets the bundle mark ──────────────────────
copy_tree
# Rewrite the two-line mask into a valid one-line mask WITHOUT the bundle
# mark (breaking the syntax instead would prove only that the compiler
# notices, which is not the claim).
sed -i 's|^    if (rec->flags & ~(.*$|    if (rec->flags \& ~(ENV_CKPT_FLAG_QUIESCED \| ENV_CKPT_FLAG_PARTITION_PAUSED))|' \
    "$W/t/kernel/env_ckpt.c"
sed -i '/^[[:space:]]*ENV_CKPT_FLAG_FROM_BUNDLE))/d' \
    "$W/t/kernel/env_ckpt.c"
tooth "the known-flags mask no longer names the bundle mark" \
      "known-flags mask does not name: ENV_CKPT_FLAG_FROM_BUNDLE"

# ── 4. The unit is not built ─────────────────────────────────────────────
copy_tree
sed -i '/kernel\/app_bundle_admit\.c/d' "$W/t/Makefile"
tooth "the Makefile stops building the gate" "not in the Makefile's X86_C_SRC"

# ── 5. The host test stops being given the tool's record ─────────────────
# This is the tooth for the change itself: without the extracted record the
# test has no input, and it must refuse rather than fall back to a record it
# built in C. (The substitute path is a directory, so the read cannot succeed
# by accident.)
copy_tree
sed -i 's|/out/record.bin||' "$W/t/tests/app_bundle_admit_check.sh"
tooth "the host test is no longer handed the tool's record" "cannot read a"

if [ "$fail" -ne 0 ]; then
    echo "FAIL: A2's refusal skeleton has a tooth that does not bite"
    exit 1
fi
echo "PASS: every tooth bites, and the untouched tree is green"
exit 0
