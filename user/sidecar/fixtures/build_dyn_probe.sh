#!/usr/bin/env bash
# build_dyn_probe.sh — reproduce fixtures/e7_dyn_main.elf,
# fixtures/e7_dyn_ldso.elf and fixtures/e7_dyn_lib.elf from their .c sources.
# The packed main + interpreter is larger than the old 3900-byte inline
# reply cap: the sidecar stages it in the arena and sends a descriptor
# (LINUX_EXEC_IMAGE_CAP 512 KiB). lib.so is loaded by file-backed mmap.
set -eu
cd "$(dirname "$0")"
DYN_CFLAGS="-nostdlib -ffreestanding -fPIC -fno-stack-protector \
    -fno-asynchronous-unwind-tables -fno-unwind-tables -fno-builtin \
    -fno-ident -Os -ffunction-sections -fdata-sections -fcf-protection=none \
    -falign-functions=1 -falign-jumps=1 -falign-loops=1"
gcc $DYN_CFLAGS -pie \
    -Wl,--dynamic-linker=/tmp/e7-dyn/ld.so -Wl,-e,_start \
    -Wl,--build-id=none -Wl,-z,noexecstack -Wl,--gc-sections \
    -Wl,-z,noseparate-code -o e7_dyn_main.elf e7_dyn_main.c
gcc $DYN_CFLAGS -shared -Wl,-e,_start -Wl,--hash-style=sysv \
    -Wl,--build-id=none -Wl,-z,noexecstack -Wl,--gc-sections \
    -Wl,-z,noseparate-code -o e7_dyn_ldso.elf e7_dyn_ldso.c
gcc $DYN_CFLAGS -shared -Wl,--hash-style=sysv \
    -Wl,--build-id=none -Wl,-z,noexecstack -Wl,--gc-sections \
    -Wl,-z,noseparate-code -o e7_dyn_lib.elf e7_dyn_lib.c
wc -c e7_dyn_main.elf e7_dyn_ldso.elf e7_dyn_lib.elf
readelf -lW e7_dyn_main.elf | sed -n '1,20p'
readelf -lW e7_dyn_ldso.elf | sed -n '1,16p'
