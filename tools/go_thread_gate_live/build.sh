#!/usr/bin/env bash
# build.sh — reproduce user/sidecar/fixtures/go_thread_gate_live.elf from this
# directory's source. The committed ELF is this script's output for the pinned
# Go 1.25.1 toolchain (the same toolchain the TG-0 census pins):
#
#   GO=/path/to/go1.25.1/bin/go bash build.sh
#
# CGO is off and the build mode is plain `exe`, so the result is a static,
# non-PIE ET_EXEC — design §5.1's image contract, which the kernel enforces by
# refusing ET_DYN rather than biasing it.
#
# -T=0x10000000 is LOAD-BEARING, not cosmetic. The committed fixture has always
# been linked at text 0x10000000 (entry 0x10074f20); this script is what records
# that after the original build recipe was lost. Measured 2026-12-08: the same
# source with Go's default 0x400000 base boots the Go child to its first
# `arch_prctl` and then faults the kernel (deterministically, two boots), while
# the 0x10000000 build runs the gate green. Keep the base unless the kernel's
# low-vaddr handling is fixed and a live boot proves the default.
set -eu
cd "$(dirname "$0")"
GO="${GO:-go}"

CGO_ENABLED=0 GOOS=linux GOARCH=amd64 "$GO" build \
    -buildmode=exe -trimpath -buildvcs=false -ldflags=-T=0x10000000 \
    -o ../../user/sidecar/fixtures/go_thread_gate_live.elf .

echo "built: user/sidecar/fixtures/go_thread_gate_live.elf ($(wc -c < ../../user/sidecar/fixtures/go_thread_gate_live.elf) bytes)"
