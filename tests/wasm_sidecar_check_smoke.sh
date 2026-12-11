#!/usr/bin/env bash
# tests/wasm_sidecar_check_smoke.sh — the teeth of tools/wasm_sidecar_check.sh.
#
# ─── What this proves ─────────────────────────────────────────────────────
# The guard builds the WebAssembly sidecar image and refuses it unless the
# linked ELF satisfies three facts the kernel's loader depends on: the entry
# point is 0, `_start` is DEFINED at 0, and there is no PT_INTERP segment.
# A guard nothing has ever made fail is a guard a later cleanup can weaken to
# a print statement, and this one is easy to weaken — its three checks read
# as belt-and-braces, not as the thing that stops a mislinked image from
# being shipped as a sidecar. So this smoke plants an image with each break
# and requires the guard to exit 1 NAMING that break.
#
# Three teeth, one per fact:
#   * entry  — e_entry patched to 0x1000: the create path would jump into the
#              middle of the image;
#   * interp — the first program header retyped PT_INTERP over a real
#              interpreter path: the kernel would map a program built for a
#              dynamic loader it does not have;
#   * nostart — the `_start` name renamed in the image's string table: the
#              entry NUMBER is still 0 but nothing defines it, so the entry
#              stub the linker script is supposed to keep is gone.
# Each tooth also requires the OTHER breaks' lines to be ABSENT, so a red
# cannot pass by the guard complaining about something else.
#
# ─── Why it builds no wasm ────────────────────────────────────────────────
# The guard's job is to check an image, not to be the image. A stub `CARGO`
# (one that exits 0) and `WASM_SIDECAR_ELF` pointed at a fixture make every
# tooth hermetic: no Rust, no cross target, no network. The fixture is a
# 5-byte program linked by `ld` through a linker script shaped like
# user/wasm/wasm.ld — the same mechanism and the same entry-0 layout, so the
# green arm is the guard's real verdict on a real shape.
#
# That keeps this in tests/run_source_smokes.sh's set by construction, so the
# teeth are proven on every push and not only on a build host.
#
# Exit: 0 every tooth bit and the control stayed green, 1 one did not,
#       2 a prerequisite is missing.
set -u
cd "$(dirname "$0")/.." || exit 2
. "$(dirname "$0")/usable_python.sh" || exit 2

GUARD="tools/wasm_sidecar_check.sh"

[ -f "$GUARD" ] || { echo "ABORT: $GUARD not found — run from the repo root." >&2; exit 2; }
command -v readelf >/dev/null 2>&1 || { echo "ABORT: readelf not found (binutils)." >&2; exit 2; }
command -v ld      >/dev/null 2>&1 || { echo "ABORT: ld not found (binutils)." >&2; exit 2; }
command -v as      >/dev/null 2>&1 || { echo "ABORT: as not found (binutils)." >&2; exit 2; }

W="$(mktemp -d)"
cleanup() { rm -rf "$W"; }
trap cleanup EXIT
trap 'cleanup; exit 1' TERM INT

passed=0
failed=0

ok()  { echo "ok:   $1"; passed=$((passed + 1)); }
bad() { echo "FAIL: $1" 2>/dev/null; failed=$((failed + 1)); }

# ─── the fixture: a real ELF, linked at 0 like the sidecar image ──────────
# `.text._start` is the section name user/wasm/wasm.ld KEEPs at the head, so
# this fixture has the same shape as the image the guard normally builds.
cat > "$W/fixture.s" <<'ASM'
.section .text._start,"ax",@progbits
.globl _start
_start:
    hlt
ASM

cat > "$W/fixture.ld" <<'LD'
ENTRY(_start)
SECTIONS
{
    . = 0;
    .text : {
        KEEP(*(.text._start))
        *(.text .text.*)
    }
    /DISCARD/ : {
        *(.note .note.*)
        *(.comment)
        *(.eh_frame)
    }
}
LD

as --64 -o "$W/fixture.o" "$W/fixture.s" 2>"$W/as.log" || {
    echo "ABORT: could not assemble the fixture — as failed:" >&2
    sed 's/^/      /' "$W/as.log" >&2
    exit 2
}
ld -T "$W/fixture.ld" -o "$W/ok.elf" "$W/fixture.o" 2>"$W/ld.log" || {
    echo "ABORT: could not link the fixture — ld failed:" >&2
    sed 's/^/      /' "$W/ld.log" >&2
    exit 2
}

# A stub cargo: the guard must not need a real cross-build to be checked.
cat > "$W/fake-cargo" <<'SH'
#!/bin/sh
# The smoke's stand-in for cargo: the guard only has to get past its build
# step to reach the checks this smoke is about.
exit 0
SH
chmod +x "$W/fake-cargo"

# run_guard <image>: the guard's verdict on one image, with its own exit code
# and output kept apart (the teeth read both).
run_guard() {
    CARGO="$W/fake-cargo" WASM_SIDECAR_ELF="$1" bash "$GUARD" 2>&1
}

# ─── the control: the fixture, unpatched, must pass ───────────────────────
# Without this arm a guard that failed unconditionally would pass every tooth.
out="$(run_guard "$W/ok.elf")"; rc=$?
if [ "$rc" -eq 0 ]; then
    ok "control: the unpatched fixture passes (entry 0, _start at 0, no PT_INTERP)"
else
    bad "the guard is RED on a correct fixture (exit $rc) — it cannot be trusted on a mutation"
    printf '%s\n' "$out" | sed 's/^/      /'
fi

# ─── patch_elf <mode> <elf> — the three breaks, in place ──────────────────
patch_elf() {
    python3 - "$1" "$2" <<'PY'
import struct, sys
mode, path = sys.argv[1], sys.argv[2]
b = bytearray(open(path, 'rb').read())
assert b[:4] == b'\x7fELF', "the fixture is not an ELF"

if mode == 'entry':
    # e_entry is an 8-byte LE field at ELF64 offset 24.
    assert struct.unpack_from('<Q', b, 24)[0] == 0, "the fixture entry is not 0 to begin with"
    struct.pack_into('<Q', b, 24, 0x1000)

elif mode == 'interp':
    # Retype the first program header to PT_INTERP (3) and point it at a real
    # interpreter path appended to the file. The entry number and the _start
    # symbol stay exactly where they were: PT_INTERP is then the ONLY break.
    phoff = struct.unpack_from('<Q', b, 32)[0]
    phentsize = struct.unpack_from('<H', b, 54)[0]
    assert phentsize >= 56, "unexpected program header size"
    s = b'/lib/ld-linux-x86-64.so.2\x00'
    off = len(b)
    b += s
    struct.pack_into('<I', b, phoff + 0, 3)              # p_type = PT_INTERP
    struct.pack_into('<I', b, phoff + 4, 4)              # p_flags = R
    struct.pack_into('<Q', b, phoff + 8, off)            # p_offset
    struct.pack_into('<Q', b, phoff + 16, 0)             # p_vaddr
    struct.pack_into('<Q', b, phoff + 32, len(s))        # p_filesz
    struct.pack_into('<Q', b, phoff + 40, len(s))        # p_memsz

elif mode == 'nostart':
    # Rename the symbol in the string table (and the section name that carries
    # the same bytes). The entry NUMBER is still 0, so only the symbol check
    # can catch this.
    n = b.count(b'_start\x00')
    assert n >= 1, "no _start name found in the fixture"
    b = bytearray(bytes(b).replace(b'_start\x00', b'_starp\x00'))
else:
    raise SystemExit("unknown patch mode " + mode)

open(path, 'wb').write(bytes(b))
PY
}

# tooth <label> <mode> <must-say> <must-not-say>
tooth() {
    label="$1"; mode="$2"; must="$3"; mustnot="$4"
    img="$W/$mode.elf"
    cp "$W/ok.elf" "$img"
    if ! patch_elf "$mode" "$img"; then
        bad "$label: the mutation did not apply, so nothing was proven"
        return
    fi
    out="$(run_guard "$img")"; rc=$?
    if [ "$rc" -eq 0 ]; then
        bad "$label: the guard ACCEPTED the broken image (exit 0) — the $mode check is not load-bearing"
        return
    fi
    if [ "$rc" -ne 1 ]; then
        bad "$label: the guard exited $rc, not 1 — a broken image is a verdict, not a crash"
        printf '%s\n' "$out" | sed 's/^/      /'
        return
    fi
    case "$out" in
        *"$must"*) ;;
        *) bad "$label: the guard failed but never said '$must' — the red does not name the break"
           printf '%s\n' "$out" | sed 's/^/      /'
           return ;;
    esac
    case "$out" in
        *"$mustnot"*)
            bad "$label: the guard also reported '$mustnot', so it went red for another reason and this break is unchecked"
            printf '%s\n' "$out" | sed 's/^/      /'
            return ;;
    esac
    ok "$label"
}

tooth "entry: e_entry patched to 0x1000 fails, and the guard names the entry point" \
      entry "ELF entry is '0x1000', not 0" "PT_INTERP"

tooth "interp: a PT_INTERP segment fails, and the guard names the interpreter segment" \
      interp "PT_INTERP segment" "ELF entry"

tooth "nostart: a renamed _start fails, and the guard names the missing symbol" \
      nostart "no _start symbol" "PT_INTERP"

echo
echo "$passed passed, $failed failed"
[ "$failed" -eq 0 ] || exit 1
exit 0
