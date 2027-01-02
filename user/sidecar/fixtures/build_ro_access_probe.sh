#!/usr/bin/env bash
# build_ro_access_probe.sh — reproduce fixtures/ro_access_probe.elf from
# fixtures/ro_access_probe.S. The committed .elf is this script's output:
#
#   bash build_ro_access_probe.sh
#
# Flags match build_candidate.sh's ELF-shape contract:
#   -Ttext=0x400000   linked vaddr the ELF mapper maps
#   --build-id=none   no note segment colliding with -Ttext
#   -no-pie -static   ET_EXEC, static, no interpreter
set -eu
cd "$(dirname "$0")"
gcc -nostdlib -static -no-pie -Wl,--build-id=none -Wl,-Ttext=0x400000 -Wl,-e,_start \
    -o ro_access_probe.elf ro_access_probe.S
echo "built: ro_access_probe.elf ($(wc -c < ro_access_probe.elf) bytes)"
