#!/usr/bin/env bash
# build_exec_probe.sh — reproduce fixtures/e7_exec_probe.flat and
# fixtures/e7_exec_stage.elf from their .S sources.
set -eu
cd "$(dirname "$0")"
gcc -nostdlib -static -no-pie -Wl,-Ttext=0x1000 -Wl,-e,_start \
    -o /tmp/e7_exec_probe.elf e7_exec_probe.S
objcopy -O binary -j .text /tmp/e7_exec_probe.elf e7_exec_probe.flat
gcc -nostdlib -static -no-pie -fno-asynchronous-unwind-tables \
    -fno-unwind-tables -fno-ident \
    -Wl,--build-id=none -Wl,-z,noexecstack -Wl,-Ttext=0x400000 -Wl,-e,_start \
    -o e7_exec_stage.elf e7_exec_stage.S
wc -c e7_exec_probe.flat e7_exec_stage.elf
readelf -l e7_exec_stage.elf | sed -n '1,30p'
