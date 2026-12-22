#!/usr/bin/env bash
# build_epoll_probe.sh — reproduce fixtures/e7_epoll_probe.flat from
# fixtures/e7_epoll_probe.S (run from this directory):
#
#   bash build_epoll_probe.sh && cmp e7_epoll_probe.flat <committed>.flat
set -eu
cd "$(dirname "$0")"
gcc -nostdlib -static -no-pie -Wl,-Ttext=0x1000 -Wl,-e,_start \
    -o /tmp/e7_epoll_probe.elf e7_epoll_probe.S
objcopy -O binary -j .text /tmp/e7_epoll_probe.elf e7_epoll_probe.flat
echo "built: e7_epoll_probe.flat ($(wc -c < e7_epoll_probe.flat) bytes)"
