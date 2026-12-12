#!/usr/bin/env bash
# tests/init_host_warm_tests_smoke.sh — proves the init HOST test binary
# actually RUNS the four A2 warm-install tests that A2 left behind.
#
#   bash tests/init_host_warm_tests_smoke.sh
#
# ─── Why this exists ───────────────────────────────────────────────────────
# The warm-install step added four tests: two for the caller
# (user/init/src/app_warm.rs) and two for the manager's create-then-install
# (user/init/src/env_manager.rs). They passed once, by hand. But the host test
# binary has already failed to reach them once: building with the `target`
# feature pulled in entry's target-only #[global_allocator], and the binary
# aborted at startup with an allocation failure before a single test ran. A
# `cargo test` exit code of 0 would not prove anything there either — an
# emptied run is green. So this smoke asserts the RUN ITSELF: a non-zero
# `running N tests`, and each of the four tests printed as `... ok`.
#
# ─── The teeth ─────────────────────────────────────────────────────────────
# A checker that has never been seen to fail proves nothing. So the same check
# runs against three negative inputs:
#   A. the binary reports `running 0 tests` — the allocator/fork regression;
#   B. one warm test is missing from the run — a feature gate hid it;
#   C. a REAL run of the real binary with a filter that matches nothing, so
#      the empty-output case is seen on cargo's own output, not a hand edit.
# and the vacuity control: the untouched run is green.
#
# The crate is a workspace member under user/; run cargo from there.
#
# Exit: 0 the four tests ran and every tooth bit, 1 a tooth did not, 2 cannot
# run (no cargo, no crate).
set -u
cd "$(dirname "$0")/.." || exit 2
ROOT="$(pwd)"

[ -f "$ROOT/user/init/Cargo.toml" ] || {
    echo "ABORT: user/init/Cargo.toml not found — run from the repo root." >&2
    exit 2
}
command -v cargo >/dev/null 2>&1 || {
    echo "ABORT: cargo is not on PATH; the init host tests need it." >&2
    exit 2
}

TESTS=(
    app_warm::tests::the_request_is_the_created_environment_field_for_field
    app_warm::tests::a_refusal_is_the_kernel_code_and_no_slot
    env_manager::tests::warm_install_creates_then_installs_and_keeps_the_environment
    env_manager::tests::warm_install_refusal_ends_the_environment_it_created
)

W="$(mktemp -d)" || { echo "ABORT: cannot create a temp dir" >&2; exit 2; }
trap 'rm -rf "$W"' EXIT

# check_ran <log> — 0 only if the binary says it ran a non-zero number of
# tests and every named warm test is printed as passing.
check_ran() {
    local log="$1" total t
    total="$(sed -n 's/^running \([0-9][0-9]*\) tests\?$/\1/p' "$log" | head -1)"
    if [ -z "$total" ] || [ "$total" -eq 0 ]; then
        echo "  the test binary reported no test run (total='${total:-none}')"
        return 1
    fi
    for t in "${TESTS[@]}"; do
        if ! grep -qF "test $t ... ok" "$log"; then
            echo "  $t did not run"
            return 1
        fi
    done
    echo "  the binary ran $total tests, including all four warm-install tests"
    return 0
}

passed=0
failed=0
tooth() {   # tooth <name> <log> <expected-substring>
    local name="$1" log="$2" want="$3" out
    if out="$(check_ran "$log" 2>&1)"; then
        echo "FAIL: $name — the check stayed green on a bad run"
        failed=$((failed + 1))
    elif printf '%s\n' "$out" | grep -qF -- "$want"; then
        echo "ok:   $name bites ($want)"
        passed=$((passed + 1))
    else
        echo "FAIL: $name bit, but not for the named reason (wanted: $want)"
        printf '%s\n' "$out" | sed 's/^/      /'
        failed=$((failed + 1))
    fi
}

echo "init_host_warm_tests_smoke — the four A2 warm-install tests in the init host binary"
echo "==================================================================================="
echo

# ── The real run ──────────────────────────────────────────────────────────
real="$W/real.log"
( cd "$ROOT/user" && cargo test -p aerosls-init ) >"$real" 2>&1
rc=$?
if [ "$rc" -ne 0 ]; then
    echo "FAIL: cargo test -p aerosls-init exited $rc"
    tail -20 "$real" | sed 's/^/      /'
    echo
    echo "0 passed, 1 failed"
    exit 1
fi

if check_ran "$real"; then
    echo "ok:   control. the untouched init host test binary runs all four warm tests"
    passed=$((passed + 1))
else
    echo "FAIL: control. the init host test binary did NOT run all four warm tests"
    check_ran "$real" | sed 's/^/      /'
    failed=$((failed + 1))
fi

# ── A. The binary starts but runs nothing ─────────────────────────────────
a="$W/a.log"
sed 's/^running [0-9][0-9]* tests\?$/running 0 tests/' "$real" >"$a"
tooth "A. an empty run (\`running 0 tests\`) is refused" "$a" "reported no test run"

# ── B. One warm test is hidden from the run ───────────────────────────────
b="$W/b.log"
grep -vF "test ${TESTS[0]} ... ok" "$real" >"$b"
tooth "B. a hidden warm test is named, not counted green" "$b" "${TESTS[0]} did not run"

# ── C. A real empty run, on cargo's own output ────────────────────────────
c="$W/c.log"
( cd "$ROOT/user" && cargo test -p aerosls-init -- --exact no_such_test_name ) >"$c" 2>&1
crc=$?
if [ "$crc" -ne 0 ]; then
    echo "FAIL: C. the empty-run probe exited $crc — expected cargo to succeed with 0 tests"
    tail -10 "$c" | sed 's/^/      /'
    failed=$((failed + 1))
else
    tooth "C. a real run filtered to nothing is refused" "$c" "reported no test run"
fi

echo
echo "$passed passed, $failed failed"
[ "$failed" -eq 0 ]
