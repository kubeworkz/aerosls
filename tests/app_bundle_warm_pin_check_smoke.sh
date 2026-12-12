#!/usr/bin/env bash
# tests/app_bundle_warm_pin_check_smoke.sh — the TEETH for
# tests/app_bundle_warm_pin_check.sh.
#
#   bash tests/app_bundle_warm_pin_check_smoke.sh
#
# A guard that has never been seen to fail is a guard nobody can trust. Each
# tooth breaks ONE way the two sides of A2's warm-install request can drift in a
# throwaway copy of the tree, and requires the guard to (a) exit 1 and (b) name
# THAT clause. The names are what matters: a guard that reddens on everything,
# or on the wrong clause, would pass a tooth that only checked the exit code.
#
# The teeth:
#   A. a missing half is an ABORT (exit 2), never a pass;
#   B. the C size stops being compile-time-checked;
#   C. Rust gains a field the kernel does not have;
#   D. one Rust field widens, moving every field after it;
#   E. BOTH sides gain the same field — they agree with each other and not
#      with the pinned 112/96/104;
#   F. the kernel stops writing one OUT field;
#   H. the warm create starts attaching a store again — the claim that init's
#      request comes from a create that leaves the store to the install;
# and the vacuity control: the untouched tree is green.
#
# Hermetic seam: the guard takes an optional repository root. This smoke seeds
# only the files the guard reads, mutates one, and runs the real guard there.
#
# Exit: 0 every tooth bit, 1 a tooth did not.
set -u
cd "$(dirname "$0")/.." || exit 2
ROOT="$(pwd)"
GUARD="$ROOT/tests/app_bundle_warm_pin_check.sh"

[ -f "$GUARD" ] || { echo "ABORT: $GUARD not found — run from the repo root." >&2; exit 2; }

W="$(mktemp -d)"
cleanup() { rm -rf "$W"; }
trap cleanup EXIT
trap 'cleanup; exit 1' TERM INT

SEED_FILES=(
    kernel/app_bundle_entry.h
    kernel/app_bundle_entry.c
    kernel/syscall_dispatch.c
    kernel/env_ckpt.h
    user/proto/src/kabi.rs
    user/init/src/app_warm.rs
    user/init/src/env_manager.rs
)

seed() {   # seed <dir>
    rm -rf "$1"
    mkdir -p "$1/kernel" "$1/user/proto/src" "$1/user/init/src"
    local f
    for f in "${SEED_FILES[@]}"; do
        cp "$ROOT/$f" "$1/$f" || return 1
    done
    return 0
}

passed=0
failed=0
tooth() {   # tooth <name> <expected-clause> <dir>
    local name="$1" clause="$2" dir="$3" out rc
    if [ ! -d "$W/_ref" ]; then
        seed "$W/_ref" || { echo "ABORT: could not seed the reference tree" >&2; exit 2; }
    fi
    if diff -r "$W/_ref" "$dir" >/dev/null 2>&1; then
        echo "FAIL: $name — mutation did not apply: the seeded copy is byte-identical to the reference"
        failed=$((failed + 1))
        return
    fi
    out="$(bash "$GUARD" "$dir" 2>&1)"; rc=$?
    if [ "$rc" -eq 1 ] && printf '%s\n' "$out" | grep -q "^FAIL: ${clause}\."; then
        echo "ok:   $name bites (guard exits 1 naming '$clause')"
        passed=$((passed + 1))
    else
        echo "FAIL: $name did NOT bite — exit $rc, expected 1 with 'FAIL: $clause.'"
        printf '%s\n' "$out" | sed 's/^/      /'
        failed=$((failed + 1))
    fi
}

echo "app_bundle_warm_pin_check_smoke — teeth for the C/Rust warm-install pin"
echo "======================================================================"
echo

# ── A. A missing half aborts ──────────────────────────────────────────────
seed "$W/a"; rm -f "$W/a/user/proto/src/kabi.rs"
out="$(bash "$GUARD" "$W/a" 2>&1)"; rc=$?
if [ "$rc" -eq 2 ] && printf '%s\n' "$out" | grep -q "^ABORT:"; then
    echo "ok:   A. a missing kabi.rs aborts (exit 2) instead of reporting the sides in step"
    passed=$((passed + 1))
else
    echo "FAIL: A. a missing file did not abort (exit $rc)"; printf '%s\n' "$out" | sed 's/^/      /'
    failed=$((failed + 1))
fi

# ── B. The size stops being compile-time-checked ──────────────────────────
seed "$W/b"
sed -i '/_Static_assert(sizeof(struct SLSAppWarmInstallRequest) == 112,/,+1d' \
    "$W/b/kernel/app_bundle_entry.h"
tooth "B. the struct-size _Static_assert removed" "B" "$W/b"

# ── C. A field on one side only ───────────────────────────────────────────
seed "$W/c"
sed -i 's/^    pub out_sequence: u64,$/    pub out_sequence: u64,\n    pub extra: u32,/' \
    "$W/c/user/proto/src/kabi.rs"
tooth "C. Rust gains a field the kernel's struct does not have" "C" "$W/c"

# ── D. A type widens on one side ──────────────────────────────────────────
seed "$W/d"
sed -i 's/^    pub n_regions: u32,$/    pub n_regions: u64,/' "$W/d/user/proto/src/kabi.rs"
tooth "D. one Rust field widened, moving every field after it" "D" "$W/d"

# ── E. Both sides move together, past the pinned layout ───────────────────
seed "$W/e"
python3 - "$W/e" <<'PY'
import sys
root = sys.argv[1]
c = root + "/kernel/app_bundle_entry.h"
s = open(c).read()
s = s.replace("    uint64_t out_sequence;    /* the sequence the stored record carries */\n",
              "    uint64_t out_sequence;    /* the sequence the stored record carries */\n"
              "    uint32_t extra;\n")
open(c, "w").write(s)
r = root + "/user/proto/src/kabi.rs"
s = open(r).read()
s = s.replace("    pub out_sequence: u64,\n",
              "    pub out_sequence: u64,\n    pub extra: u32,\n", 1)
open(r, "w").write(s)
PY
tooth "E. both sides gain the same field, so they agree with each other and not with 112/96/104" "E" "$W/e"

# ── F. The kernel stops writing one OUT field ─────────────────────────────
seed "$W/f"
sed -i 's/req->out_slot/req->in_slot/' \
    "$W/f/kernel/app_bundle_entry.c"
tooth "F. the verb stops writing the claimed slot into the caller's struct" "F" "$W/f"

# ── H. The warm create attaches a store again ─────────────────────────────
seed "$W/h"
sed -i 's/create_environment_mode(k, partition, index, images, false)/create_environment_mode(k, partition, index, images, true)/' \
    "$W/h/user/init/src/env_manager.rs"
tooth "H. the warm create starts attaching a store the install has to claim" "H" "$W/h"

# ── The vacuity control ───────────────────────────────────────────────────
out="$(bash "$GUARD" "$ROOT" 2>&1)"; rc=$?
if [ "$rc" -eq 0 ]; then
    echo "ok:   control. the untouched tree passes ($(printf '%s\n' "$out" | grep -c '^ok:' ) clauses green)"
    passed=$((passed + 1))
else
    echo "FAIL: control. the untouched tree does NOT pass"
    printf '%s\n' "$out" | sed 's/^/      /'
    failed=$((failed + 1))
fi

echo
echo "$passed passed, $failed failed"
[ "$failed" -eq 0 ]
