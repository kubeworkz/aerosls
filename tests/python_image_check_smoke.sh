#!/usr/bin/env bash
# tests/python_image_check_smoke.sh — proves the §5.1 image checker's teeth bite.
#
# ─── Why this exists ───────────────────────────────────────────────────────
# tools/python_image_check.sh refuses an image that breaks the §5.1 contract:
# ET_DYN (PIE), a PT_INTERP segment, or a DT_NEEDED entry. Each refusal is one
# `exit 1`, and nothing in CI ever makes it fire. A refusal that never fires is
# a refusal that may already be dead: the readelf field name can change, a
# `grep -c` can stop matching, or a check can be moved below the run of the
# image and never reached. The real image is 38 MB and needs the whole network
# build, so this smoke does not use it. It builds four small fixtures with gcc
# and feeds each one to the checker through PYTHON_BIN.
#
#   control    — a static, non-PIE program that prints the magic string. The
#                checker must PASS it. Without this tooth the other three would
#                also be green if the checker simply failed everything.
#   et_dyn     — the control image with e_type rewritten to ET_DYN (3). This is
#                the PIE refusal, and it must be refused BY THE TYPE, so the
#                fixture has no PT_INTERP and no DT_NEEDED to catch it first.
#   interp     — `gcc -no-pie`: ET_EXEC, but with a PT_INTERP segment. This is
#                the ld.so refusal (D3).
#   dt_needed  — the interp fixture with its PT_INTERP program header set to
#                PT_NULL, so the type check passes and the segment check
#                passes. Only the DT_NEEDED check can still see the dependency,
#                which is what makes that check load-bearing rather than
#                decorative.
#
# A tooth counts only if the refusal is the EXPECTED one. A checker that failed
# every fixture would pass a test that only looked at the exit code, so each
# tooth also greps for its own failure line. And each mutation is verified to
# have applied (readelf agrees the fixture changed) before the checker runs, so
# a silently ignored `dd` cannot turn a tooth into a test of an unmodified image.
#
# The fixtures live in mktemp -d and are deleted by the trap. Nothing under the
# tree is written, so this smoke needs no git restore and cannot clobber a
# build. It needs gcc and binutils only.
#
# Exit: 0 if every tooth bit, 1 if any did not, 2 if a prerequisite is missing.
set -u
cd "$(dirname "$0")/.." || exit 1

CHECK=tools/python_image_check.sh
[ -f "$CHECK" ] || { echo "ABORT: $CHECK missing" >&2; exit 2; }
command -v gcc >/dev/null 2>&1 || { echo "ABORT: gcc not found — cannot build the fixtures" >&2; exit 2; }
command -v readelf >/dev/null 2>&1 || { echo "ABORT: readelf not found (binutils)" >&2; exit 2; }

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

fails=0

cat > "$tmp/img.c" <<'EOF'
#include <stdio.h>
int main(void) { puts("python-image-ok"); return 0; }
EOF

if ! gcc -static -no-pie -o "$tmp/good" "$tmp/img.c" >"$tmp/gcc.log" 2>&1; then
    echo "ABORT: gcc could not link a static non-PIE fixture:" >&2
    sed 's/^/       /' "$tmp/gcc.log" >&2
    exit 2
fi
if ! gcc -no-pie -o "$tmp/interp" "$tmp/img.c" >"$tmp/gcc2.log" 2>&1; then
    echo "ABORT: gcc could not link a non-PIE dynamic fixture:" >&2
    sed 's/^/       /' "$tmp/gcc2.log" >&2
    exit 2
fi

type_of() { readelf -h "$1" | sed -n 's/^ *Type: *//p'; }
has_interp() { readelf -l "$1" | grep -c 'INTERP'; }
needed_of() { readelf -d "$1" 2>/dev/null | grep -c '(NEEDED)'; }

# The control must really be the shape the checker accepts, else the "PASS"
# tooth proves nothing about the three refusals.
case "$(type_of "$tmp/good")" in
    EXEC*) : ;;
    *) echo "ABORT: gcc's -static -no-pie output is not ET_EXEC: $(type_of "$tmp/good")" >&2; exit 2 ;;
esac
if [ "$(has_interp "$tmp/good")" -ne 0 ] || [ "$(needed_of "$tmp/good")" -ne 0 ]; then
    echo "ABORT: the -static -no-pie fixture still carries PT_INTERP or DT_NEEDED" >&2
    exit 2
fi

# e_type sits at offset 16 in both ELF classes. ET_DYN is 3.
cp "$tmp/good" "$tmp/pie"
printf '\003\000' | dd of="$tmp/pie" bs=1 seek=16 conv=notrunc status=none
case "$(type_of "$tmp/pie")" in
    DYN*) : ;;
    *) echo "ABORT: the ET_DYN mutation did not apply — readelf still says $(type_of "$tmp/pie")" >&2; exit 2 ;;
esac

# Set the PT_INTERP program header's p_type to PT_NULL (0). ELF64 program
# headers are 56 bytes and p_type is their first 4 bytes.
cp "$tmp/interp" "$tmp/needed"
phoff="$(readelf -h "$tmp/needed" | sed -n 's/^ *Start of program headers: *\([0-9]*\).*/\1/p')"
phnum="$(readelf -h "$tmp/needed" | sed -n 's/^ *Number of program headers: *\([0-9]*\).*/\1/p')"
[ -n "$phoff" ] && [ -n "$phnum" ] || { echo "ABORT: readelf gave no program header offset" >&2; exit 2; }
dropped=0
for ((i = 0; i < phnum; i++)); do
    off=$((phoff + i * 56))
    ptype="$(od -An -tu4 -j "$off" -N4 "$tmp/needed" | tr -d ' \n')"
    if [ "$ptype" = "3" ]; then
        printf '\000\000\000\000' | dd of="$tmp/needed" bs=1 seek="$off" conv=notrunc status=none
        dropped=1
        break
    fi
done
if [ "$dropped" -ne 1 ] || [ "$(has_interp "$tmp/needed")" -ne 0 ] || [ "$(needed_of "$tmp/needed")" -eq 0 ]; then
    echo "ABORT: could not make an ET_EXEC/no-PT_INTERP/DT_NEEDED fixture" >&2
    echo "       action: $(type_of "$tmp/needed"), interp=$(has_interp "$tmp/needed"), needed=$(needed_of "$tmp/needed")" >&2
    exit 2
fi

# tooth <label> <image> <expected-substring> [expects-failure]
tooth() {
    local label="$1" img="$2" expected="$3" rc out
    out="$(PYTHON_BIN="$img" bash "$CHECK" 2>&1)"
    rc=$?
    if [ "$rc" -eq 1 ] && printf '%s' "$out" | grep -qF "$expected"; then
        echo "TOOTH OK   $label — checker failed with: $expected"
    else
        echo "TOOTH FAIL $label — checker rc=$rc, expected failure '$expected'"
        printf '%s\n' "$out" | sed 's/^/           /'
        fails=$((fails + 1))
    fi
}

# The control: the contract holds, so the checker must pass and run the image.
out="$(PYTHON_BIN="$tmp/good" bash "$CHECK" 2>&1)"
if [ $? -eq 0 ] && printf '%s' "$out" | grep -q 'python image: ok'; then
    echo "TOOTH OK   control — a static non-PIE image that prints passes"
else
    echo "TOOTH FAIL control — the checker rejected a conformant image:"
    printf '%s\n' "$out" | sed 's/^/           /'
    fails=$((fails + 1))
fi

tooth "et_dyn"    "$tmp/pie"    "is ET_DYN (PIE)"
tooth "interp"    "$tmp/interp" "has a PT_INTERP segment"
tooth "dt_needed" "$tmp/needed" "DT_NEEDED entries"

echo "python_image_check_smoke: done, $fails teeth failed"
[ "$fails" -eq 0 ]
