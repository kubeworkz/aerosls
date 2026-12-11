#!/usr/bin/env bash
# tools/wasm_sidecar_check.sh — build the WebAssembly sidecar image and
# require it to link the way the kernel's loader assumes.
#
# ─── Why this exists ──────────────────────────────────────────────────────
# `user/wasm` is the interpreter-only wasmi sidecar (`docs/` polyglot design,
# and the crate's own header). It is NOT in `sidecars.cpio`: that archive packs
# six binaries, and a seventh is a manifest/ABI change, not a build knob. So
# no shipped target builds it — and an image nothing builds rots. `wasmi`
# moves, the linker script moves, the crt0 changes, and the first person to
# need the runtime meets a wall of errors instead of a working image. This
# script is the build: it cross-compiles the image and then refuses it unless
# the linked ELF still has the shape the kernel's loader assumes.
#
# ─── What "linked right" means, and why each half is checked ──────────────
#   * entry point at address 0 — `kernel/loader.c` returns `e_entry` and the
#     create path jumps to it; every sidecar links its crt0 at 0, and an image
#     whose entry moved would be jumped to at the wrong address.
#   * `_start` DEFINED at 0 — the entry number can be 0 while the symbol that
#     is supposed to live there has been garbage-collected and some other
#     function happens to sit first. Checking the symbol's own value and that
#     its section is not UND (undefined) makes the two halves one fact.
#   * no `PT_INTERP` — the image is a flat binary loaded at its base, not a
#     program a dynamic loader runs. An interpreter segment means the link
#     picked up a host-shaped program, which the kernel cannot start.
# It does NOT check behaviour: whether `[wasm] PASS` prints on a boot needs
# the image in the archive and a manifest, and neither exists yet.
#
# ─── Exit ─────────────────────────────────────────────────────────────────
#   0  the image built and links at entry 0 with `_start` there, no PT_INTERP
#   1  the image built but does not have that shape
#   2  the build failed, or a tool the check needs is missing
#
# Usage: bash tools/wasm_sidecar_check.sh
# Env:   CARGO               cargo binary (default: cargo)
#        WASM_SIDECAR_ELF    image to check (default: the workspace's release
#                            path for x86_64-unknown-none)
set -u
cd "$(dirname "$0")/.." || exit 2

CARGO="${CARGO:-cargo}"
ELF="${WASM_SIDECAR_ELF:-user/target/x86_64-unknown-none/release/wasm}"

command -v "$CARGO" >/dev/null 2>&1 || {
    echo "ABORT: $CARGO not found — this check builds the image it checks." >&2
    exit 2
}
command -v readelf >/dev/null 2>&1 || {
    echo "ABORT: readelf not found (binutils) — the entry/symbol/segment checks need it." >&2
    exit 2
}

echo "wasm_sidecar_check: building $ELF"
"$CARGO" build --quiet --manifest-path user/Cargo.toml -p aerosls-wasm \
    --features target --target x86_64-unknown-none --release --bin wasm || {
    echo "FAIL: the WebAssembly sidecar image did not build for x86_64-unknown-none." >&2
    echo "      The crate cannot be left broken: nothing else in the tree builds it, so" >&2
    echo "      a compile error here ships as a runtime that does not exist." >&2
    exit 2
}

[ -s "$ELF" ] || {
    echo "FAIL: $ELF is missing or empty after a successful build — the binary name or" >&2
    echo "      the target directory moved; update this script and the Makefile's" >&2
    echo "      wasm-sidecar target together." >&2
    exit 2
}

bad=0

# ── 1. the ELF's entry number is 0 ────────────────────────────────────────
entry="$(readelf -h "$ELF" 2>/dev/null | sed -n 's/^ *Entry point address: *//p')"
case "$entry" in
    0x0|0X0|0) ;;
    *)
        echo "FAIL: the image's ELF entry is '${entry:-<unreadable>}', not 0 — the create" >&2
        echo "      path jumps to entry, and every sidecar links crt0 at 0." >&2
        bad=1
        ;;
esac

# ── 2. _start is DEFINED and its value is 0 ───────────────────────────────
# readelf -s fields: Num: Value Size Type Bind Vis Ndx Name. Value is field 2,
# Ndx is field 7 (field numbers differ under `-W` padding, so split on runs of
# spaces rather than columns).
start_line="$(readelf -sW "$ELF" 2>/dev/null | awk '$8 == "_start" { print; exit }')"
if [ -z "$start_line" ]; then
    echo "FAIL: no _start symbol in the image — wasm.ld's KEEP(.text._start) is gone, so" >&2
    echo "      the crt0 is not at the head of the image." >&2
    bad=1
else
    start_val="$(printf '%s\n' "$start_line" | awk '{ print $2 }')"
    start_ndx="$(printf '%s\n' "$start_line" | awk '{ print $7 }')"
    case "$start_val" in
        0000000000000000|0x0|0) ;;
        *) echo "FAIL: _start sits at '$start_val', not 0 — the entry stub has moved off the" >&2
           echo "      image's first bytes." >&2
           bad=1 ;;
    esac
    if [ "$start_ndx" = "UND" ]; then
        echo "FAIL: _start is UNDEFINED in the image, so the entry number is not backed by" >&2
        echo "      the crt0 the linker script is supposed to keep." >&2
        bad=1
    fi
fi

# ── 3. no PT_INTERP (this is a flat image, not a dynamic program) ─────────
if readelf -lW "$ELF" 2>/dev/null | grep -qw INTERP; then
    echo "FAIL: the image has a PT_INTERP segment — it was linked as a program a dynamic" >&2
    echo "      loader runs, not as a flat sidecar the kernel maps at its base." >&2
    bad=1
fi

size="$(wc -c < "$ELF" | tr -d ' ')"
if [ "$bad" -ne 0 ]; then
    echo "wasm_sidecar_check: the WebAssembly sidecar image does not link the way the kernel" >&2
    echo "loads it (entry ${entry:-?}, $size bytes)." >&2
    exit 1
fi

echo "ok: the WebAssembly sidecar image links at entry 0 (crt0 _start at 0, no PT_INTERP, $size bytes, wasmi interpreter only)"
exit 0
