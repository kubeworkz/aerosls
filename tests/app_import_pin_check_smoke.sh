#!/usr/bin/env bash
# tests/app_import_pin_check_smoke.sh — the TEETH for
# tests/app_import_pin_check.sh.
#
# ─── What a teeth check is for, and why this one is source-only ────────────
# A guard that has never been seen to fail is a guard nobody can trust, and the
# pin guard's subject is a layout no compiler checks: kernel/cap.h's
# `struct SLSAppImportRequest` and the #[repr(C)] twin init sends from
# user/proto/src/kabi.rs — the struct the kernel WRITES its OUT field into.
#
# Every tooth below breaks ONE way the two sides can drift in a throwaway copy
# of the tree and requires the guard to (a) exit 1 and (b) name THAT invariant.
# Requiring the named clause is the half that matters: a guard that reddens on
# everything, or on the wrong clause, would pass a tooth that only checked the
# exit code.
#
# There are two kinds of tooth here, and the second is the harder one:
#
#   * ONE side drifts (a field, a type, the static assert, a use of the OUT
#     field) — the failure a reader expects; and
#   * BOTH sides move together: a field added to C and to Rust leaves them
#     agreeING with each other and disagreeing with the pinned 64/52, which is
#     the tooth for clause E. Without it, a coherent change would quietly make
#     the boot gate and the docs describe an old layout.
#
# The last tooth is the vacuity control — the guard must be GREEN on the real,
# unmutated tree. Without it, a guard that always failed would pass every other
# tooth in this file.
#
# The hermetic seam is the guard's own optional root argument: the guard
# inspects a repository root, defaulting to its own parent. So this smoke builds
# a minimal root containing exactly the files the guard reads, mutates one
# thing, and runs the real guard against it — no network, no build, no boot.
#
# Exit: 0 every tooth bit, 1 a tooth did not.
set -u
cd "$(dirname "$0")/.." || exit 2
. "$(dirname "$0")/usable_python.sh" || exit 2
ROOT="$(pwd)"
GUARD="$ROOT/tests/app_import_pin_check.sh"

[ -f "$GUARD" ] || { echo "ABORT: $GUARD not found — run from the repo root." >&2; exit 2; }

W="$(mktemp -d)"
cleanup() { rm -rf "$W"; }
trap cleanup EXIT
trap 'cleanup; exit 1' TERM INT

# The files the guard reads, in one list so a tooth can never pass because the
# copy it mutated was missing something the guard needed.
SEED_FILES=(
    kernel/cap.h
    kernel/app_import.c
    kernel/syscall_dispatch.c
    user/proto/src/kabi.rs
    tests/usable_python.sh
)

seed() {   # seed <dir>
    rm -rf "$1"
    mkdir -p "$1/kernel" "$1/user/proto/src" "$1/tests"
    local f
    for f in "${SEED_FILES[@]}"; do
        cp "$ROOT/$f" "$1/$f" || return 1
    done
    return 0
}

passed=0
failed=0
tooth() {   # tooth <name> <expected-clause> <dir>; the mutation has already run
    local name="$1" clause="$2" dir="$3" out rc
    # VACUITY GUARD: a mutation whose pattern stopped matching would leave the
    # copy pristine and this tooth would blame the guard for the miss.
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

echo "app_import_pin_check_smoke — teeth for the C/Rust import-request pin"
echo "===================================================================="
echo

# ── A. A missing half is a refusal to evaluate, not a pass or a failure ────
seed "$W/a"; rm -f "$W/a/user/proto/src/kabi.rs"
out="$(bash "$GUARD" "$W/a" 2>&1)"; rc=$?
if [ "$rc" -eq 2 ] && printf '%s\n' "$out" | grep -q "^ABORT:"; then
    echo "ok:   A. a missing kabi.rs aborts (exit 2) instead of reporting the two sides in step"
    passed=$((passed + 1))
else
    echo "FAIL: A. a missing file did not abort (exit $rc)"; echo "$out" | sed 's/^/      /'
    failed=$((failed + 1))
fi

# ── B. The C size stops being compile-time-checked ────────────────────────
seed "$W/b"
sed -i '/_Static_assert(sizeof(struct SLSAppImportRequest) == 64,/,+1d' "$W/b/kernel/cap.h"
tooth "B. the struct-size _Static_assert removed" "B" "$W/b"

# ── C. A field on one side only ───────────────────────────────────────────
seed "$W/c"
sed -i 's/^        out_extent_len: u32,$/        out_extent_len: u32,\n        extra_len: u32,/' \
    "$W/c/user/proto/src/kabi.rs"
tooth "C. Rust gains a field the kernel's struct does not have" "C" "$W/c"

# ── D. A type widens on one side: the names agree, the offsets do not ─────
seed "$W/d"
sed -i 's/^        extent_index: u32,$/        extent_index: u64,/' "$W/d/user/proto/src/kabi.rs"
tooth "D. one Rust field widened, moving every field after it" "D" "$W/d"

# ── E. BOTH sides move together, past the pinned layout ───────────────────
seed "$W/e"
python3 - "$W/e" <<'PY'
import sys
root = sys.argv[1]
c = root + "/kernel/cap.h"
s = open(c).read()
s = s.replace("    uint32_t out_extent_len;  /* OUT: bytes of extent content staged */\n",
              "    uint32_t out_extent_len;  /* OUT: bytes of extent content staged */\n"
              "    uint32_t extra_len;\n")
open(c, "w").write(s)
r = root + "/user/proto/src/kabi.rs"
s = open(r).read()
s = s.replace("        out_extent_len: u32,\n",
              "        out_extent_len: u32,\n        extra_len: u32,\n", 1)
open(r, "w").write(s)
PY
tooth "E. both sides gain the same field, so they agree with each other and not with 64/52" "E" "$W/e"

# ── F. The OUT field stops being written or stops being read on success ───
seed "$W/f1"
sed -i 's/^    req->out_extent_len = v.extent_len;$/    req->out_extent_len = 0;/' "$W/f1/kernel/app_import.c"
tooth "F. the verb stops writing the staged extent length into the caller's struct" "F" "$W/f1"

seed "$W/f2"
sed -i 's/^            unsafe { \*out_extent_len = req.out_extent_len };$/            unsafe { *out_extent_len = 0 };/' \
    "$W/f2/user/proto/src/kabi.rs"
tooth "F. init stops reading the OUT field back" "F" "$W/f2"

# ── G. The dispatcher stops naming this struct ────────────────────────────
seed "$W/g"
sed -i 's/sys_sls_app_import((struct SLSAppImportRequest\*)arg)/sys_sls_app_import((struct SLSPlacementCanHoldRequest*)arg)/' \
    "$W/g/kernel/syscall_dispatch.c"
tooth "G. the dispatcher casts the argument to a different struct" "G" "$W/g"

# ── The vacuity control ───────────────────────────────────────────────────
out="$(bash "$GUARD" "$ROOT" 2>&1)"; rc=$?
if [ "$rc" -eq 0 ]; then
    echo "ok:   control. the untouched tree passes ($(printf '%s\n' "$out" | grep -c '^ok:' ) clauses green)"
    passed=$((passed + 1))
else
    echo "FAIL: control. the untouched tree does NOT pass — the guard is not measuring what it claims"
    printf '%s\n' "$out" | sed 's/^/      /'
    failed=$((failed + 1))
fi

echo
echo "$passed passed, $failed failed"
[ "$failed" -eq 0 ]
