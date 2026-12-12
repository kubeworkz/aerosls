#!/usr/bin/env bash
# tools/python_image_check.sh — the §5.1 image contract, on the built CPython.
#
# ─── Why this exists ──────────────────────────────────────────────────────
# runtime/python/build.sh is a long, network-touching build whose output is
# decided by configure flags and by what the linker does with them. Every one of
# those decisions can silently drift: `--disable-shared` can be dropped, a
# `-static` LDFLAGS can be lost when someone changes CFLAGS, a host libc can
# sneak in through pkg-config. The result still RUNS on the build host — it just
# cannot run under the ABI shim, which is where it was meant to go. So the build
# is not done until the image is measured, and this is that measurement.
#
# Checks, and the failure each one prevents:
#   * ET_EXEC, not ET_DYN. A PIE image needs a load bias and self-relocation;
#     the kernel's ELF64 loader does neither (§5.1).
#   * no PT_INTERP. An interpreter segment means ld.so, which the shim refuses
#     up front (D3).
#   * no DT_NEEDED. A static image has no dependencies by definition; a
#     DT_NEEDED entry means "static" was only partly true.
#   * it actually interprets: `-c 'print()'` prints, from a non-PIE static
#     image. This is the only behavioural check here. Whether it starts under
#     the SHIM is a different measurement (the live gate), and this script does
#     not claim it.
#
# Exit: 0 contract holds and the image runs, 1 the image breaks it,
#       2 a tool is missing or the image has not been built.
#
# Usage: bash tools/python_image_check.sh
# Env:   PYTHON_BIN  image to check (default build/python/prefix/bin/python3.12)
set -u
cd "$(dirname "$0")/.." || exit 2

BIN="${PYTHON_BIN:-build/python/prefix/bin/python3.12}"

command -v readelf >/dev/null 2>&1 || {
    echo "ABORT: readelf not found (binutils) — the ELF checks need it." >&2
    exit 2
}
[ -f "$BIN" ] || {
    echo "ABORT: $BIN does not exist — run 'bash runtime/python/build.sh' first." >&2
    exit 2
}

type="$(readelf -h "$BIN" | sed -n 's/ *Type: *//p')"
case "$type" in
    EXEC*) : ;;
    DYN*)  echo "FAIL: $BIN is ET_DYN (PIE) — §5.1 needs ET_EXEC; a PIE image needs"
           echo "      a load bias and self-relocation the kernel loader does not do."
           exit 1 ;;
    *)     echo "FAIL: $BIN has ELF type '$type'; expected EXEC."; exit 1 ;;
esac

interp="$(readelf -l "$BIN" | grep -c 'INTERP' || true)"
if [ "$interp" -ne 0 ]; then
    echo "FAIL: $BIN has a PT_INTERP segment — it is dynamically linked, and the"
    echo "      shim refuses PT_INTERP up front (D3)."
    exit 1
fi

needed="$(readelf -d "$BIN" 2>/dev/null | grep -c '(NEEDED)' || true)"
if [ "$needed" -ne 0 ]; then
    echo "FAIL: $BIN has $needed DT_NEEDED entries — not statically linked."
    exit 1
fi

out="$("$BIN" -c 'print("python-image-ok")' 2>&1)"
if [ "$out" != "python-image-ok" ]; then
    echo "FAIL: $BIN did not interpret '-c print(...)': ${out:-<no output>}"
    exit 1
fi

size="$(du -h "$BIN" | cut -f1)"
echo "python image: ok — $type, static, no PT_INTERP, no DT_NEEDED, $size, runs -c print"
