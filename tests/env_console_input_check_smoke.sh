#!/usr/bin/env bash
# tests/env_console_input_check_smoke.sh — proves tests/env_console_input_check.sh
# has teeth: when a fixture applet is missing, or when the kernel console route
# uses the old json_str() path that does not decode JSON escapes, the guard must
# FAIL (not pass quietly), and the unmodified guard must pass on the real boot.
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
#   2. TOOTH (real ISO with old json_str route) — the smoke backs up net/http.c
#      and net/http.x86.o, changes the console POST call from json_str_unescape()
#      to json_str() (the exact old behavior), and builds a real ISO from that
#      source into a temp path. It then runs the guard with ECI_ISO pointing at
#      that mutant ISO. The sed double-quote case and the literal backslash-n
#      check must fail, so the guard exits 1 against a real kernel with the
#      old parser. The source and object are restored after the build; the
#      tracked sls_operating_system.iso is never overwritten.
#
#   3. RESTORE — the guard unmodified against the real ISO must pass (rc=0), so
#      this smoke also proves the guard is not failing everything.
#
# Needs Linux x86_64 (for the host fixture applet arm), make + the kernel
# build toolchain (grub-mkrescue), the built ISO and QEMU. It is on
# run_source_smokes.sh's build-needed exclusion list and runs on a build host
# via run_guard_smokes.sh (and in CI's kernel-guards job).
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
command -v make >/dev/null 2>&1 || {
    echo "ABORT: make not installed" >&2
    exit 2
}
[ "$(uname -s)" = Linux ] && [ "$(uname -m)" = x86_64 ] || {
    echo "ABORT: this smoke needs Linux x86_64 for the fixture applet arm" >&2
    exit 2
}

W="$(mktemp -d "${TMPDIR:-/tmp}/eci_smoke.XXXXXX")"
HTTP_SRC=net/http.c
HTTP_OBJ=net/http.x86.o
HTTP_ORIG="$W/http.c.orig"
HTTP_OBJ_ORIG="$W/http.x86.o.orig"
MUTATED=0
cleanup() {
    if [ "$MUTATED" = 1 ]; then
        [ -f "$HTTP_ORIG" ] && cp -p "$HTTP_ORIG" "$HTTP_SRC"
        if [ -f "$HTTP_OBJ_ORIG" ]; then
            cp -p "$HTTP_OBJ_ORIG" "$HTTP_OBJ"
        else
            rm -f "$HTTP_OBJ"
        fi
        MUTATED=0
    fi
    rm -rf "$W"
}
trap cleanup EXIT
trap 'cleanup; exit 1' TERM INT

# Match the toolchain the job used: host gcc/ld when x86_64-elf-gcc is absent.
MAKE_ARGS=()
if ! command -v x86_64-elf-gcc >/dev/null 2>&1 && command -v gcc >/dev/null 2>&1 && \
   command -v ld >/dev/null 2>&1; then
    MAKE_ARGS=(X86_CC=gcc X86_LD=ld)
fi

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

# ── Arm 2: a real ISO with the old json_str() route must fail the guard ─────
echo "TOOTH  env_console_input_check.sh against a mutant ISO using json_str()"

cp -p "$HTTP_SRC" "$HTTP_ORIG"
if [ -f "$HTTP_OBJ" ]; then cp -p "$HTTP_OBJ" "$HTTP_OBJ_ORIG"; fi
MUTATED=1

if python3 - "$HTTP_SRC" <<'PY'
import sys
p = sys.argv[1]
s = open(p).read()
old = '    json_str_unescape(body, "input", input, (int)sizeof(input));'
new = '    json_str(body, "input", input, (int)sizeof(input));'
if s.count(old) != 1:
    sys.exit("expected exactly one console json_str_unescape() call, found %d" % s.count(old))
open(p, "w").write(s.replace(old, new))
PY
then
    MUTANT_ISO="$W/eci_mutant.iso"
    # grub.cfg loads /boot/my_sls_kernel.bin, so keep that basename in a
    # temp directory instead of naming the kernel file after the temp path.
    mkdir -p "$W/mutant_build"
    if make -j"${JOBS:-$(nproc)}" "${MAKE_ARGS[@]}" \
            X86_BIN="$W/mutant_build/my_sls_kernel.bin" X86_ISO="$MUTANT_ISO" x86-iso \
            > "$W/make_mutant.log" 2>&1; then
        cp -p "$HTTP_ORIG" "$HTTP_SRC"
        if [ -f "$HTTP_OBJ_ORIG" ]; then cp -p "$HTTP_OBJ_ORIG" "$HTTP_OBJ"; else rm -f "$HTTP_OBJ"; fi
        MUTATED=0

        out="$(ECI_ISO="$MUTANT_ISO" ECI_CASE_WAIT_S=5 bash tests/env_console_input_check.sh 2>&1)"
        rc=$?
        needle1="JSON double quotes through sed did not print"
        needle2="literal backslash-n appeared in console output"
        if [ "$rc" -eq 1 ] && printf '%s' "$out" | grep -qF "$needle1" && \
           printf '%s' "$out" | grep -qF "$needle2"; then
            echo "TOOTH OK   guard failed (rc=1) against the real old-json_str ISO"
        else
            echo "TOOTH FAIL guard rc=$rc against the mutant ISO, expected 1 naming '$needle1' and '$needle2'" >&2
            printf '%s\n' "$out" | tail -30 | sed 's/^/           /' >&2
            fails=$((fails + 1))
        fi
    else
        echo "TOOTH FAIL mutant ISO build failed:" >&2
        tail -30 "$W/make_mutant.log" | sed 's/^/           /' >&2
        fails=$((fails + 1))
    fi
else
    echo "TOOTH FAIL could not apply the json_str() mutation to $HTTP_SRC:" >&2
    printf '%s\n' "$out" | sed 's/^/           /' >&2
    fails=$((fails + 1))
fi
# Always leave the source tree as it was before the mutant build.
if [ "$MUTATED" = 1 ]; then
    cp -p "$HTTP_ORIG" "$HTTP_SRC"
    if [ -f "$HTTP_OBJ_ORIG" ]; then cp -p "$HTTP_OBJ_ORIG" "$HTTP_OBJ"; else rm -f "$HTTP_OBJ"; fi
    MUTATED=0
fi

# ── RESTORE: the real input must still pass ────────────────────────────────
echo "RESTORE env_console_input_check.sh on the real ISO"
out="$(bash tests/env_console_input_check.sh 2>&1)"
rc=$?
if [ "$rc" -eq 0 ]; then
    echo "RESTORE OK guard passed on the real ISO"
else
    echo "RESTORE FAIL guard rc=$rc on the real ISO, expected 0" >&2
    printf '%s\n' "$out" | tail -30 | sed 's/^/           /' >&2
    fails=$((fails + 1))
fi

[ "$fails" -eq 0 ] || { echo "FAIL  $fails tooth/restore assertion(s) failed" >&2; exit 1; }
echo "OK: the console input guard reddens on a missing fixture applet and on a real ISO with the old json_str() route, and passes on the fixed ISO (teeth proven)"
exit 0
