#!/usr/bin/env bash
# runtime/python/build.sh — build the static CPython image the Linux ABI shim
# can start (docs/AeroSLS-Linux-ABI-Shim-Design-v0.1.md §5.1).
#
# ─── What this is for ──────────────────────────────────────────────────────
# AeroSLS starts a static `ET_EXEC` and nothing else: no PT_INTERP, no ld.so, no
# dlopen (§5.1, D3). Every Python that most hosts install is the opposite of
# that — a dynamically linked `ET_DYN` that loads its C extensions as shared
# objects. So the runtime has to be BUILT to the contract rather than found.
#
# What this produces, and what it deliberately leaves out:
#   * CPython, statically linked against musl, non-PIE (`ET_EXEC`), because the
#     kernel's ELF loader does no relocation and has no interpreter segment.
#   * `--disable-shared`, so libpython is inside the binary.
#   * built-in and static C modules only. No pip, no venv, no shared extension
#     modules: `dlopen` does not exist in this ABI (W^X, no dynamic linking), so
#     anything that needs a `.so` at runtime is out of scope until the ABI
#     changes. `--without-ensurepip` is what keeps pip from pointing users at a
#     wall.
#   * the standard library as ordinary files under `prefix/lib`, not frozen.
#     The E7 image contract has no opinion about files beside the binary; the
#     tenant's bundle is where they travel.
#
# ─── Two arenas, and why the build needs the larger one ───────────────────
# `musl-mallocng-aerosls.patch` moves mallocng's group spans into a static
# .bss arena, because the guest cannot back a fresh mmap or a break change
# with memory. A freed group span is not reused there: musl's own unmapping
# is what the guest cannot do, and a returned span was measured to corrupt
# the heap. The build runs whole interpreters as tools — `_freeze_module`
# and deepfreeze — and those churn through many group spans, so they need
# much more arena than the guest does. Both guest sizes come from a measured
# real start-up on the host: musl arena 1,052,672 bytes and pymalloc pool
# 1,064,960 bytes at exit, each rounded up to 1.25 MiB in its patch default.
# This script builds the toolchain and the tools with 512 MiB and 64 MiB for
# the tool run (steps 1 and 2), then rebuilds musl and obmalloc.o from the
# same patched sources with the patch defaults and relinks only `python`
# (step 3), so the shipped binary carries the guest pools. Nothing here
# edits a patch.
#
# A second guest-only change is `cpython-obmalloc-aerosls.patch`: pymalloc's
# 1 MiB arenas come from a static .bss pool instead of mmap, because the
# child's map span is 15 MiB and start-up needs more arenas than that. Both
# patches are the source of the shipped binary.
#
# ─── Network, and why that is stated up front ──────────────────────────────
# This downloads musl and the CPython source. It is a HOST build step, run by a
# person, not by CI: there is no vendored CPython in this tree and no intention
# of adding ~30 MB of source to it. A no-network run with both archives already
# in `$W/dl` works, which is what an offline repeat needs.
#
# ─── Where the output lands, and the WSL trap ──────────────────────────────
# Default `build/python` (untracked, gitignored like the rest of `build/`). On
# this project's WSL host `/mnt/c` is a 9p mount and a CPython build there is
# slow; `PYTHON_BUILD_DIR=$HOME/py_spike python` is the fast path. The path is
# an environment override rather than a hard-coded space so the census can keep
# naming a repo-relative binary.
#
# Usage: bash runtime/python/build.sh
# Env:   PYTHON_VERSION     CPython release (default 3.12.7)
#        PYTHON_BUILD_DIR   work + install root (default build/python)
#        JOBS               make -j (default 2: the build host has 6 GiB)
#        BUILD_ARENA_MIB    .bss musl arena for the build-time tools (512)
#        BUILD_POOL_MIB     .bss pymalloc pool for the build-time tools (64)
#
# Exit: 0 built, 1 the build failed, 2 a tool is missing or a download failed.
set -euo pipefail
cd "$(dirname "$0")/../.." || exit 2

# Absolute repo root: a later step cds into the source tree, and the patches
# are named by their repo-relative path.
REPO=$(pwd -P)
V=${PYTHON_VERSION:-3.12.7}
W=${PYTHON_BUILD_DIR:-build/python}
JOBS=${JOBS:-2}
MUSL_V=1.2.5
# Step 1 and step 3 differ only in this number; see "Two arenas" above.
BUILD_ARENA_MIB=${BUILD_ARENA_MIB:-512}
BUILD_ARENA=$((BUILD_ARENA_MIB*1024*1024))
# Both pools have a smaller GUEST size in their patch. Measured on the host
# for a real start-up (`-S -c "print(1)"`): musl arena 1,052,672 bytes and
# pymalloc pool 1,064,960 bytes in use at exit. Each patch default is 1.25 MiB
# (the measurement rounded up to the next 256 KiB). The build-time tools run
# whole interpreters and need far more: deepfreeze used about 9 MiB of pool
# before a 32 MiB musl arena filled.
BUILD_POOL_MIB=${BUILD_POOL_MIB:-64}
BUILD_POOL=$((BUILD_POOL_MIB*1024*1024))

for t in gcc make curl tar; do
    command -v "$t" >/dev/null || {
        echo "ABORT: $t is missing — this script builds a compiler target and a source tree." >&2
        exit 2
    }
done

mkdir -p "$W/dl" "$W/src"

# ─── 1. A musl toolchain ───────────────────────────────────────────────────
# Built here rather than installed, so this works on a host with no root and no
# musl packages. `musl-gcc` from Debian's musl-tools is NOT usable: its
# `-print-multiarch` still says `x86_64-linux-gnu`, and CPython's configure
# refuses the resulting triplet ("internal configure error for the platform
# triplet") — measured, on this host. A musl built from source reports no
# multiarch at all, which is the condition that check wants.
MUSL_PREFIX="$W/toolchain"
MUSL_SRC="$W/src/musl-$MUSL_V"
# Step 3 rebuilds this same toolchain with the guest arena, so a later run
# finds a musl that is too small for the build-time tools. The marker names
# the arena the installed libc.a was built with; a mismatch means step 1
# must rebuild it, or step 2's tools would run on guest-size memory.
MUSL_MARK="$MUSL_PREFIX/.aosl-arena-bytes"
if [ ! -x "$MUSL_PREFIX/bin/musl-gcc" ] \
    || [ "$(cat "$MUSL_MARK" 2>/dev/null)" != "$BUILD_ARENA" ]; then
    tgz="$W/dl/musl-$MUSL_V.tar.gz"
    [ -f "$tgz" ] || curl -fsSL -o "$tgz" "https://musl.libc.org/releases/musl-$MUSL_V.tar.gz" || {
        echo "FAIL: could not download musl $MUSL_V" >&2; exit 2; }
    [ -d "$MUSL_SRC" ] || tar xf "$tgz" -C "$W/src"
    # AeroSLS E7 (§5.4): mallocng reserves its meta area with PROT_NONE and
    # then mprotect(RW). The shim's PROT_NONE map backs no frame, so the
    # mprotect is refused (absent page) and the first malloc returns NULL.
    # The patch maps the meta area READ|WRITE up front and skips the
    # mprotect. Reproduced on every rebuild; measured on the boot image.
    # A tree that already carries the patch is not patched twice.
    if ! grep -q 'aosl_arena_alloc' "$MUSL_SRC/src/malloc/mallocng/malloc.c"; then
        patch -p1 -d "$MUSL_SRC" < runtime/python/musl-mallocng-aerosls.patch || {
            echo "FAIL: the mallocng patch did not apply" >&2; exit 1; }
    fi
    (
        cd "$MUSL_SRC"
        make clean > /dev/null 2>&1 || true
        ./configure --prefix="$MUSL_PREFIX" --disable-shared
        # The larger arena is for the tools this script runs in step 2, not
        # for the guest binary; step 3 builds the guest arena in the source
        # tree without this override.
        make -j"$JOBS" CFLAGS="-DAOSL_ARENA_BYTES=$BUILD_ARENA"
        make install
    ) || { echo "FAIL: the musl toolchain build failed" >&2; exit 1; }
    printf '%s\n' "$BUILD_ARENA" > "$MUSL_MARK"
fi
# ─── 1b. A CC wrapper that hides the host's multiarch ──────────────────────
# CPython's configure takes the platform triplet from its preprocessor check
# (x86_64-linux-musl here, correctly) and the multiarch directory from
# `$CC --print-multiarch`, which musl-gcc answers "x86_64-linux-gnu" because it
# is the host gcc with a musl spec. configure then refuses to continue: "internal
# configure error for the platform triplet". There is no configure flag for it in
# 3.12 — the value is assigned unconditionally — so the wrapper answers nothing,
# and configure fills multiarch in from the triplet. Measured, twice: the first
# two attempts died on exactly this line.
CC_MUSL="$MUSL_PREFIX/bin/musl-cc"
cat > "$CC_MUSL" <<EOF
#!/bin/sh
# Generated by runtime/python/build.sh: musl-gcc with no host multiarch.
for a in "\$@"; do
    case "\$a" in --print-multiarch|-print-multiarch) exit 0 ;; esac
done
exec "$MUSL_PREFIX/bin/musl-gcc" "\$@"
EOF
chmod +x "$CC_MUSL"

# ─── 2. CPython, configured for a static non-PIE image ─────────────────────
tgz="$W/dl/Python-$V.tgz"
[ -f "$tgz" ] || curl -fsSL -o "$tgz" "https://www.python.org/ftp/python/$V/Python-$V.tgz" || {
    echo "FAIL: could not download CPython $V" >&2; exit 2; }
if [ ! -d "$W/src/Python-$V" ]; then
    tar xf "$tgz" -C "$W/src"
    # AeroSLS E7: pymalloc's 1 MiB arenas come from a static .bss pool, not
    # from mmap. The guest cannot back a fresh map with frames, and the child's
    # map span is 15 MiB, so start-up ran out of arenas. Freed arenas go on a
    # free list, so the pool holds the peak working set. The pool's size is
    # the patch default (guest) or $BUILD_POOL for the tools; the kernel maps
    # every .bss page to a frame at load, so the guest cannot carry a large
    # one. See runtime/python/cpython-obmalloc-aerosls.patch.
    patch -p1 -d "$W/src/Python-$V" \
        < runtime/python/cpython-obmalloc-aerosls.patch || {
        echo "FAIL: the obmalloc patch did not apply" >&2; exit 1; }
fi

cd "$W/src/Python-$V"
export CC="$CC_MUSL"
# -fno-PIE is what keeps the link ET_EXEC; the musl target alone does not pin
# it (the Rust candidate failed this same way, and needed its own config).
export CFLAGS="-O2 -fno-PIE -DAOSL_ARENA_POOL_BYTES=$BUILD_POOL"
export LDFLAGS="-static"
# PKG_CONFIG=false: configure's external-library probes (zlib, bzip2, lzma,
# libffi, expat, uuid, ssl) find the HOST's glibc .pc files and then compile
# against the musl headers, which have none of those. That mismatch is not
# theoretical: it is what stopped this build at `Modules/binascii.o` with
# `zlib.h: No such file or directory` — zlib was "found" by pkg-config and
# never by the compiler. With pkg-config off, every probe compiles against musl
# and answers honestly, which is also the only set of C modules this ABI can
# load: dlopen does not exist (D3).
# MODULE_BUILDTYPE=static: --disable-shared only makes libpython a .a. The
# stdlib extension modules are still built as shared objects by default, and
# this ABI cannot load one — `import math` answered "Dynamic loading not
# supported" from a binary that looked finished (measured). The build type is
# an environment variable in configure.ac (`MODULE_BUILDTYPE=${MODULE_BUILDTYPE:-
# shared}`), so it is set here rather than patched into Setup.stdlib.
# Both guest sizes are compiled into one object or one library, and step 3
# leaves them in place: the musl arena in the toolchain's libc.a (swapped back
# after step 3's link) and pymalloc's pool in Objects/obmalloc.o. The tools
# need the BUILD sizes, so a stale guest pool makes deepfreeze die with
# MemoryError (measured). Drop the binaries and that one object; make then
# relinks them and recompiles obmalloc.o with the configure CFLAGS.
rm -f python Programs/_bootstrap_python Programs/_freeze_module \
    Objects/obmalloc.o
PKG_CONFIG=false MODULE_BUILDTYPE=static ./configure \
    --prefix="$W/prefix" \
    --disable-shared \
    --without-ensurepip \
    --disable-test-modules \
    --with-system-ffi=no \
    --with-system-expat=no \
    > "$W/configure.log" 2>&1 || {
        echo "FAIL: configure failed — see $W/configure.log" >&2; exit 1; }
# SHAREDMODS=: after MODULE_BUILDTYPE=static, the only shared modules in
# Setup.stdlib are `xxlimited` and `xxlimited_35`, which it marks as "must be
# built as shared modules", and --disable-test-modules does not drop them.
# A shared object cannot be made against this static, non-PIC musl libc: the
# link stops with "relocation R_X86_64_32 against __stack_chk_guard can not be
# used when making a shared object" (measured, on this tree). Nothing in this
# ABI can load a .so (D3), so both are left out of the build rather than
# linked; `make install` then has no missing .so to stat.
make -j"$JOBS" SHAREDMODS= > "$W/make.log" 2>&1 || {
    echo "FAIL: build failed — see $W/make.log" >&2; exit 1; }

# Install BEFORE the guest relink: `make install` runs the interpreter itself
# (sysconfig, the shared-module check), and the guest-sized arenas are too
# small for that work. Step 3 then swaps in the guest arena for the artifact.
# SHAREDMODS= again, for the same two modules: the variable is text in the
# Makefile, so it is passed to every make call that would build or install
# them. Nothing in this tree can import a .so anyway, and the templates test
# a C API, not a workload.
make install SHAREDMODS= > "$W/install.log" 2>&1 || {
    echo "FAIL: install failed — see $W/install.log" >&2; exit 1; }

# ─── 2b. Record the interpreter's own link command, once ───────────────────
# Step 3 must relink `python` with the guest pools without letting make build
# anything else: the freeze tools and the frozen modules cannot run on
# guest-size arenas (measured: MemoryError at Python/frozen_modules/abc.h).
# So ask make NOW, while the tree is complete and every other target is up to
# date, what it would do to build the one missing target. A dry run in that
# state prints the link command and nothing else; anything else means the
# tree is not up to date, and the script stops rather than linking whatever
# the log happened to say last.
LINK_FILE="$W/link-python.cmd"
(
    cd "$W/src/Python-$V"
    rm -f python
    make -n python > "$LINK_FILE" 2>&1
) || { echo "FAIL: could not ask make for the python link command" >&2; exit 1; }
link_cmd=$(grep -v '^[[:space:]]*rm -f' "$LINK_FILE" | grep '[^[:space:]]' || true)
link_lines=$(printf '%s\n' "$link_cmd" | grep -c '[^[:space:]]' || true)
[ "$link_lines" = 1 ] || {
    echo "FAIL: $LINK_FILE holds $link_lines commands, not one — the tree is not" >&2
    echo "      up to date, so the link cannot be taken from it. First lines:" >&2
    sed -n '1,4p' "$LINK_FILE" >&2
    exit 1; }
case "$link_cmd" in
    *' -o python '*|*' -o python') ;;
    *) echo "FAIL: the recorded command does not link python: $LINK_FILE" >&2; exit 1; ;;
esac
case "$link_cmd" in
    *' -c '*|*_freeze_module*)
        echo "FAIL: the recorded command compiles or relinks a tool: $LINK_FILE" >&2
        exit 1; ;;
esac
sh -n -c "$link_cmd" 2>/dev/null || {
    echo "FAIL: the recorded command is not a valid shell command" >&2; exit 1; }
# Every object it names must exist, so a moved or deleted .o is caught here.
for o in $link_cmd; do
    case "$o" in
        *.o) [ -f "$W/src/Python-$V/$o" ] || {
            echo "FAIL: the link command names a missing object: $o" >&2; exit 1; } ;;
    esac
done

# ─── 3. The guest arenas, and the relink that puts them in the interpreter ─
# Everything so far carries the build-time sizes ($BUILD_ARENA and
# $BUILD_POOL), which the freeze tools need. The guest cannot back that much
# .bss with frames, so both sides are rebuilt from the SAME patched sources
# with the patch defaults, and only `python` is relinked. Every other object
# file stays, so no CPython source is compiled twice and the shipped binary
# comes from the two patches alone.
# The guest arena is built into the source tree's libc.a only. The installed
# toolchain keeps its build-size libc.a, because the build tools need it: a
# swapped-in guest libc.a made deepfreeze die with MemoryError. So the guest
# libc.a is put in place for the one relink and taken out again after it. A
# `make install` here would replace the specs and headers as well; the link
# needs none of them.
(
    cd "$MUSL_SRC"
    make clean > /dev/null 2>&1 || true
    ./configure --prefix="$MUSL_PREFIX" --disable-shared \
        > "$W/configure-musl-guest.log" 2>&1
    make -j"$JOBS" > "$W/make-musl-guest.log" 2>&1
) || { echo "FAIL: musl rebuild with the guest arena failed" >&2; exit 1; }
cp "$MUSL_PREFIX/lib/libc.a" "$W/libc-build-arena.a"
cp "$MUSL_SRC/lib/libc.a" "$MUSL_PREFIX/lib/libc.a"
# The guest pool size lives in the patch, so read it from there rather than
# repeating the number: configure baked -DAOSL_ARENA_POOL_BYTES=$BUILD_POOL
# into the tree's CFLAGS, and the only way to undo that for one object is to
# give the define again, later on the command line.
GUEST_POOL=$(grep -m1 '^+#define AOSL_ARENA_POOL_BYTES' \
    "$REPO/runtime/python/cpython-obmalloc-aerosls.patch" \
    | sed 's/^+#define AOSL_ARENA_POOL_BYTES //')
[ -n "$GUEST_POOL" ] || {
    echo "FAIL: no AOSL_ARENA_POOL_BYTES default in the obmalloc patch" >&2; exit 1; }
# The patch writes it as (1280*1024); the shell evaluates that to plain bytes,
# because an unquoted `(` in a compile command is a syntax error for sh.
GUEST_POOL=$((GUEST_POOL))
(
    cd "$W/src/Python-$V"
    # The pool size is a compile-time constant: obmalloc.o is the one object
    # that carries it, so it alone is rebuilt without the build-time define.
    rm -f Objects/obmalloc.o python
    make -j"$JOBS" Objects/obmalloc.o \
        CFLAGS="-O2 -fno-PIE -DAOSL_ARENA_POOL_BYTES=$GUEST_POOL" \
        >> "$W/make-guest-pool.log" 2>&1
    sh -c "$link_cmd" >> "$W/link-python.log" 2>&1
) || { cp "$W/libc-build-arena.a" "$MUSL_PREFIX/lib/libc.a"
       echo "FAIL: could not relink python against the guest arenas" >&2; exit 1; }
cp "$W/libc-build-arena.a" "$MUSL_PREFIX/lib/libc.a"
# A relink that silently kept the build-time arena would look fine and then
# fail on the guest, so the .bss size is checked here.
# Both pools are the measured guest sizes here, so the whole .bss is a few
# MiB; the build-time sizes would be 512 MiB and 64 MiB. 8 MiB is the line
# between them, with room for the rest of CPython's .bss.
bss=$(size "$W/src/Python-$V/python" | awk 'NR==2{print $3}')
[ "${bss:-0}" -lt $((8*1024*1024)) ] || {
    echo "FAIL: python .bss is ${bss:-?} bytes — a build-time pool is still in it" >&2
    exit 1; }
# The shipped artifact: the untracked copy the image build embeds.
ABI=$(echo "$V" | cut -d. -f1,2)
strip -o "$W/python$ABI.stripped" "$W/src/Python-$V/python" || {
    echo "FAIL: could not write $W/python$ABI.stripped" >&2; exit 1; }

echo "built $W/prefix/bin/python$V"
echo "stripped $W/python$ABI.stripped (.bss ${bss:-?} bytes, guest arena)"
echo "next: bash tools/python_image_check.sh"
