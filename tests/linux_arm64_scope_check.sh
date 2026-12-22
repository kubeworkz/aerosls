#!/usr/bin/env bash
# linux_arm64_scope_check.sh — E7 increment 50: ARM64 userspace is not built.
#
# Policy (shim design §4.1/D2, Appendix B row "No ARM64 userspace OS"):
# the Linux ABI shim is x86-64 only. ARM64 builds only the SIMI
# translation-and-scheduling smoke kernel (sls_arm64_kernel.elf): boot,
# GICv2, VMSAv8-64 MMU, PL011 and EL0 SIMI excursions. There is no ARM64
# process table, capability table, ELF loader, sidecar or Linux syscall ABI.
#
# Source half: Makefile's arm64-elf source list is exactly the smoke kernel,
# arch/arm64/ + kernel/kernel_arm64.c carry no Linux ABI/ELF-loader/sidecar
# symbol, there is no arm64 ISO or userspace target, and CI's arm64 job builds
# and boots only sls_arm64_kernel.elf.
#
# Live half: build sls_arm64_kernel.elf, boot it under qemu-system-aarch64
# (-M virt), require the banner, EL1 drop, EL0 SIMI result 42, [M4] issuing
# PSCI SYSTEM_OFF, qemu exit 0, and absence of any [E7] Linux-personality /
# sidecar line — proving this is the only ARM64 target and it has no userspace.
#
# Markers in the serial log:
#   AeroSLS ARM64 Node Kernel Online!
#   [M4] exception level: EL1
#   returned from EL0 -- user result=0x000000000000002a (expected 0x2a = 42)
#   [M4] issuing PSCI SYSTEM_OFF
#   no [E7] line
#
# Usage: bash tests/linux_arm64_scope_check.sh
#   E7ARM_LOG=path  keep the boot serial log there (default /tmp/linux_arm64_scope_boot.log)
#
# GUARD-KIND: runtime (needs the aarch64 cross toolchain + qemu-system-aarch64).
set -uo pipefail
cd "$(dirname "$0")/.." || exit 2

fails=0
ok()  { echo "ok:   $*"; }
bad() { echo "FAIL: $*"; fails=$((fails + 1)); }

src_fails=0
sok()  { echo "ok:   $*"; }
sbad() { echo "FAIL: $*"; src_fails=$((src_fails + 1)); }

# ─── Source half ──────────────────────────────────────────────────────────
arm_src="$(awk '/^AR_C_SRC[[:space:]]*=/{f=1} f{print} f&&!/\\$/{exit}' Makefile)"

grep -qF 'AR_ASM_SRC  = arch/arm64/boot_arm64.S' Makefile \
    && sok "arm64-elf's asm source is arch/arm64/boot_arm64.S" \
    || sbad "Makefile's AR_ASM_SRC is not the arm64 smoke head"

for src in kernel/kernel_arm64.c kernel/simi_arm.c arch/arm64/mmu.c \
           arch/arm64/uart_pl011.c arch/arm64/gic.c; do
    grep -qF "$src" <<< "$arm_src" \
        && sok "AR_C_SRC carries $src" \
        || sbad "AR_C_SRC lost $src"
done

case "$arm_src" in
    *linux_abi*|*user/*|*elf64_load*|*syscall_dispatch*|*process.c*|*sidecar*|*chan.c*)
        sbad "AR_C_SRC names Linux ABI/userspace code — arm64-elf is meant to be the smoke kernel only" ;;
    *)
        sok "AR_C_SRC carries no Linux ABI, ELF loader, sidecar or userspace source" ;;
esac

grep -qF 'AR_ELF      = sls_arm64_kernel.elf' Makefile \
    && sok "arm64-elf links sls_arm64_kernel.elf" \
    || sbad "Makefile's AR_ELF is not sls_arm64_kernel.elf"

if grep -qE 'linux_abi|elf64_load|syscall_dispatch|create_sidecar|user_map_page|linux_personality' \
        arch/arm64/boot_arm64.S arch/arm64/gic.c arch/arm64/mmu.c arch/arm64/uart_pl011.c \
        kernel/kernel_arm64.c; then
    sbad "the ARM64 smoke kernel sources mention Linux ABI, ELF-loader or sidecar code"
else
    sok "the ARM64 smoke kernel sources carry no Linux ABI, ELF-loader or sidecar code"
fi

grep -qF 'AeroSLS ARM64 Node Kernel Online!' kernel/kernel_arm64.c \
    && sok "the arm64 kernel carries its smoke-kernel banner" \
    || sbad "the arm64 kernel lost its smoke-kernel banner"

! grep -qF 'arm64-iso' Makefile \
    && sok "Makefile has no arm64-iso target" \
    || sbad "Makefile gained an arm64-iso target — ARM64 userspace is out of scope by decision"
! grep -qE 'aarch64-(unknown-linux|linux-musl)' Makefile user/Cargo.toml \
    && sok "Makefile and the user Cargo manifest name no aarch64 userspace target" \
    || sbad "an aarch64 userspace target appeared in Makefile or user/Cargo.toml"

grep -qF 'make arm64-elf' .github/workflows/ci.yml \
    && grep -qF 'sls_arm64_kernel.elf' .github/workflows/ci.yml \
    && sok "CI's arm64 job builds and boots sls_arm64_kernel.elf" \
    || sbad "CI no longer builds/boots the arm64 smoke kernel by name"

grep -qF 'AeroSLS ARM64 Node Kernel Online!' tests/linux_arm64_scope_check.sh \
    && grep -qF '[M4] issuing PSCI SYSTEM_OFF' tests/linux_arm64_scope_check.sh \
    && grep -qF '[E7]' tests/linux_arm64_scope_check.sh \
    && sok "this check pins the smoke banner, PSCI shutdown and [E7] absence" \
    || sbad "this check lost one of its serial markers"

[ "$src_fails" -eq 0 ] || { echo "linux_arm64_scope_check: $src_fails source failure(s)"; exit 1; }

# ─── Live half ────────────────────────────────────────────────────────────
for t in aarch64-linux-gnu-gcc aarch64-linux-gnu-ld qemu-system-aarch64; do
    command -v "$t" >/dev/null 2>&1 || {
        echo "ABORT: $t not found — run on a host with the arm64 cross toolchain + qemu (CI arm64-guards job)." >&2
        exit 2
    }
done

if out=$(make arm64-elf 2>&1); then
    ok "make arm64-elf built the smoke kernel"
else
    bad "make arm64-elf failed: $out"
    echo "linux_arm64_scope_check: $fails failure(s)"
    exit 1
fi

W="$(mktemp -d)"
LOG="$W/boot.log"
LOG_OUT="${E7ARM_LOG:-/tmp/linux_arm64_scope_boot.log}"

timeout 60 qemu-system-aarch64 -M virt,virtualization=on -cpu cortex-a53 -m 1G \
    -kernel sls_arm64_kernel.elf -nographic -serial "file:$LOG" -no-reboot \
    >"$W/qemu.out" 2>&1
rc=$?
if [ "$rc" -eq 0 ]; then
    ok "qemu-system-aarch64 exited rc=0 (PSCI SYSTEM_OFF)"
else
    bad "qemu-system-aarch64 exited rc=$rc (want 0)"
fi

for marker in 'AeroSLS ARM64 Node Kernel Online!' \
              '[M4] exception level: EL1' \
              'returned from EL0 -- user result=0x000000000000002a (expected 0x2a = 42)' \
              '[M4] issuing PSCI SYSTEM_OFF'; do
    grep -aqF "$marker" "$LOG" \
        && ok "serial carries: $marker" \
        || bad "serial is missing: $marker"
done

if grep -aqF '[E7]' "$LOG"; then
    bad "serial carries an [E7] Linux-personality/sidecar line — an ARM64 userspace ABI exists"
else
    ok "serial carries no [E7] Linux-personality/sidecar line"
fi

cp "$LOG" "$LOG_OUT" 2>/dev/null && echo "boot log: $LOG_OUT" || true
rm -rf "$W"

if [ "$fails" -eq 0 ]; then
    echo "linux_arm64_scope_check: PASS"
    exit 0
fi
echo "linux_arm64_scope_check: $fails failure(s)"
exit 1
