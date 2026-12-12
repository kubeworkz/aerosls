#!/usr/bin/env bash
# build_app_hello.sh — reproduce fixtures/app_hello.elf from
# fixtures/app_hello.S. The committed .elf is this script's byte-exact
# output (run from this directory):
#
#   bash build_app_hello.sh && cmp app_hello.elf <committed>.elf
#
# The flags are build_candidate.sh's, for the same reasons: -no-pie -static
# makes it ET_EXEC (the kernel's ELF mapper accepts linked vaddrs only),
# --build-id=none keeps gcc's note out of the way of -Ttext, and -e _start
# is the entry e_entry records.
set -eu
cd "$(dirname "$0")"
gcc -nostdlib -static -no-pie -Wl,--build-id=none -Wl,-Ttext=0x400000 -Wl,-e,_start \
    -o app_hello.elf app_hello.S
echo "built: app_hello.elf ($(wc -c < app_hello.elf) bytes)"
