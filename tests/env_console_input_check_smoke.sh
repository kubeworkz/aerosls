#!/usr/bin/env bash
# tests/env_console_input_check_smoke.sh — proves tests/env_console_input_check.sh
# has teeth: when a fixture applet is missing, or when console input is not
# JSON-unescaped, the guard must FAIL (not pass quietly), and the unmodified
# guard must pass on the real unified boot.
#
# ─── Why this exists ───────────────────────────────────────────────────────
# The guard has two kinds of claims: the fixture and APPLETS list carry the
# eight added applets, and JSON-escaped text reaches BusyBox ash unchanged.
# Each can go vacuous in its own way:
#
#   1. TOOTH (missing fixture applet) — a temporary tree holds the guard and
#      the real console_shell.rs and builder, but the fixture path is a stub
#      that supports every added applet except awk. The guard's host applet
#      run must fail with rc=1 and name the applet failure. This is the
#      fixture-side tooth: an applet dropped from the binary is caught even
#      when the APPLETS list still names it.
#
#   2. TOOTH (input not unescaped) — ECI_TOOTH=no-unescape runs the real boot
#      but sends the raw JSON escape text, which is what the old json_str()
#      path handed to the shell (\\n and \" and \\\\). The sed double-quote
#      case and the literal-quote/backslash case must fail, and the literal
#      backslash-n check must fire, so the guard exits 1 for the right reason.
#
#   3. RESTORE — the guard unmodified on the unified boot must pass (rc=0), so
#      this smoke also proves the guard is not failing everything.
#
# Needs Linux x86_64 (for the host fixture applet arm), the built ISO and
# QEMU. It is on run_source_smokes.sh's build-needed exclusion list and runs
# on a build host via run_guard_smokes.sh (and in CI's kernel-guards job).
#
# Exit: 0 when both teeth fired and the real input still passed, 1 otherwise,
# 2 on a missing prerequisite.
set -u

cd "$(dirname "$0")/.."   # repo root

[ -f sls_operating_system.iso ] || {
    echo "ABORT: sls_operating_system.iso missing — build it with: make x86-iso" >&2
    exit 2
}
command -v qemu-system-x86_64 >/dev/null 2>&1 || {
    echo "ABORT: qemu-system-x86_64 not installed" >&2
    exit 2
}
command -v python3 >/dev/null 2>&1 || {
    echo "ABORT: python3 not installed" >&2
    exit 2
}
[ "$(uname -s)" = Linux ] && [ "$(uname -m)" = x86_64 ] || {
    echo "ABORT: this smoke needs Linux x86_64 for the fixture applet arm" >&2
    exit 2
}

W="$(mktemp -d "${TMPDIR:-/tmp}/eci_smoke.XXXXXX")"
cleanup() { rm -rf "$W"; }
trap cleanup EXIT
trap 'cleanup; exit 1' TERM INT

fails=0

# ── Arm 1: a fixture missing an applet must fail the source half ───────────
echo "TOOTH  env_console_input_check.sh with a fixture stub missing awk"
ROOT="$W/missing_awk"
mkdir -p "$ROOT/tests" "$ROOT/user/sidecar/src" "$ROOT/user/sidecar/fixtures"
cp tests/env_console_input_check.sh "$ROOT/tests/"
cp user/sidecar/src/console_shell.rs "$ROOT/user/sidecar/src/"
cp user/sidecar/fixtures/build_busybox_minimal.sh "$ROOT/user/sidecar/fixtures/"
cat > "$ROOT/user/sidecar/fixtures/busybox_minimal.elf" <<'STUB'
#!/bin/sh
case "$(basename "$0")" in
  grep) exec grep "$@" ;;
  sed)  exec sed "$@" ;;
  awk)  exit 127 ;;
  sort) exec sort "$@" ;;
  cut)  exec cut "$@" ;;
  tr)   exec tr "$@" ;;
  uniq) exec uniq "$@" ;;
  tee)  exec tee "$@" ;;
  *)    exit 127 ;;
esac
STUB
out="$(ECI_ISO=/nonexistent/does-not-exist.iso bash "$ROOT/tests/env_console_input_check.sh" 2>&1)"
rc=$?
if [ "$rc" -eq 1 ] && printf '%s' "$out" | grep -qF "fixture failed a host applet run"; then
    echo "TOOTH OK   guard failed (rc=1) on the missing fixture applet"
else
    echo "TOOTH FAIL guard rc=$rc on a fixture missing awk, expected 1 with the host applet failure" >&2
    printf '%s\n' "$out" | tail -25 | sed 's/^/           /' >&2
    fails=$((fails + 1))
fi

# ── Arm 2: input that is not JSON-unescaped must fail the live cases ───────
echo "TOOTH  env_console_input_check.sh with ECI_TOOTH=no-unescape"
out="$(ECI_TOOTH=no-unescape ECI_CASE_WAIT_S=5 bash tests/env_console_input_check.sh 2>&1)"
rc=$?
needle1="JSON double quotes through sed did not print"
needle2="literal backslash-n appeared in console output"
if [ "$rc" -eq 1 ] && printf '%s' "$out" | grep -qF "$needle1" && \
   printf '%s' "$out" | grep -qF "$needle2"; then
    echo "TOOTH OK   guard failed (rc=1) on unescaped console input"
else
    echo "TOOTH FAIL guard rc=$rc with ECI_TOOTH=no-unescape, expected 1 naming '$needle1' and '$needle2'" >&2
    printf '%s\n' "$out" | tail -30 | sed 's/^/           /' >&2
    fails=$((fails + 1))
fi

# ── RESTORE: the real input must still pass ────────────────────────────────
echo "RESTORE env_console_input_check.sh on the unified boot"
out="$(bash tests/env_console_input_check.sh 2>&1)"
rc=$?
if [ "$rc" -eq 0 ]; then
    echo "RESTORE OK guard passed on the unified boot"
else
    echo "RESTORE FAIL guard rc=$rc on the unified boot, expected 0" >&2
    printf '%s\n' "$out" | tail -30 | sed 's/^/           /' >&2
    fails=$((fails + 1))
fi

[ "$fails" -eq 0 ] || { echo "FAIL  $fails tooth/restore assertion(s) failed" >&2; exit 1; }
echo "OK: the console input guard reddens on a missing fixture applet and on unescaped input, and passes when the input works (teeth proven)"
exit 0
