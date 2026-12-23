#!/usr/bin/env bash
# build_dyn_probe.sh — reproduce fixtures/e7_dyn_main.elf,
# fixtures/e7_std_main.elf, fixtures/e7_dyn_ldso.elf,
# fixtures/e7_dyn_lib.elf and fixtures/e7_dyn_libgnu.elf from their .c
# sources.
# The packed main + interpreter is larger than the old 3900-byte inline
# reply cap: the sidecar stages it in the arena and sends a descriptor
# (LINUX_EXEC_IMAGE_CAP 1 MiB). lib.so is loaded by file-backed mmap.
# libgnu.so uses GNU hash, a DT_RUNPATH search path and separate-code
# PT_LOAD segments so the loader covers the real musl behaviors.
set -eu
cd "$(dirname "$0")"
DYN_CFLAGS="-nostdlib -ffreestanding -fPIC -fno-stack-protector \
    -fno-asynchronous-unwind-tables -fno-unwind-tables -fno-builtin \
    -fno-ident -Os -ffunction-sections -fdata-sections -fcf-protection=none \
    -falign-functions=1 -falign-jumps=1 -falign-loops=1"
gcc $DYN_CFLAGS -shared -Wl,-e,_start -Wl,--hash-style=sysv \
    -Wl,--build-id=none -Wl,-z,noexecstack -Wl,--gc-sections \
    -Wl,-z,noseparate-code -o e7_dyn_ldso.elf e7_dyn_ldso.c
gcc $DYN_CFLAGS -shared -Wl,--hash-style=sysv \
    -Wl,--build-id=none -Wl,-z,noexecstack -Wl,--gc-sections \
    -Wl,-z,noseparate-code -o e7_dyn_lib.elf e7_dyn_lib.c
gcc $DYN_CFLAGS -shared -Wl,-soname,libgnu.so -Wl,--hash-style=gnu \
    -Wl,--build-id=none -Wl,-z,noexecstack -Wl,--gc-sections \
    -Wl,-z,separate-code -o e7_dyn_libgnu.elf e7_dyn_libgnu.c
gcc $DYN_CFLAGS -pie \
    -Wl,--dynamic-linker=/tmp/e7-dyn/ld.so -Wl,-e,_start \
    -Wl,--build-id=none -Wl,-z,noexecstack -Wl,--gc-sections \
    -Wl,-z,noseparate-code -Wl,--no-as-needed \
    -Wl,--enable-new-dtags -Wl,-rpath,/tmp/e7-dyn/lib2 \
    -o e7_dyn_main.elf e7_dyn_main.c e7_dyn_libgnu.elf
gcc $DYN_CFLAGS -pie \
    -Wl,--dynamic-linker=/lib/ld-musl-x86_64.so.1 -Wl,-e,_start \
    -Wl,--build-id=none -Wl,-z,noexecstack -Wl,--gc-sections \
    -Wl,-z,noseparate-code -Wl,--no-as-needed \
    -Wl,--enable-new-dtags -Wl,-rpath,/tmp/e7-dyn/lib2 \
    -o e7_std_main.elf e7_std_main.c e7_dyn_libgnu.elf
wc -c e7_dyn_main.elf e7_std_main.elf e7_dyn_ldso.elf e7_dyn_lib.elf e7_dyn_libgnu.elf
readelf -lW e7_dyn_main.elf | sed -n '1,20p'
readelf -dW e7_dyn_main.elf | grep -E 'NEEDED|RUNPATH|RPATH'
readelf -lW e7_std_main.elf | grep -A1 INTERP
readelf -lW e7_dyn_libgnu.elf | sed -n '1,24p'
readelf -dW e7_dyn_libgnu.elf | grep -E 'GNU_HASH|HASH'
