#!/usr/bin/env bash
# tests/kernel_stack_size_check.sh — every kernel stack is at least
# KERNEL_STACK_PAGES frames (16 KiB) and uses the shared geometry.
#
# ─── The bug this exists to catch ──────────────────────────────────────────
# The per-process syscall stack was 2 frames (8 KiB) and overflowed on the
# signal-delivery path: the 952-byte signal frame plus FXSAVE staging wrote
# the x87 control word into the adjacent physical frame (a live PML4).
# Increasing the per-process stack to 4 frames fixed the crash, but the tree
# still carried other stacks at 4 KiB or 8 KiB:
#
#   arch/x86/user_paging.c   kernel_syscall_stack   (was 8 KiB)
#   arch/x86/gdt.c           interruption_stack     (was 4 KiB)
#   kernel/kernel_riscv.c    g_hart0_trap_stack     (was 8 KiB)
#   arch/riscv/context_riscv.h RvTask.stack         (was 4 KiB)
#   kernel/smp.c             AP bring-up stack      (was 4 KiB)
#
# All of them now use kernel/kernel_stack.h's KERNEL_STACK_PAGES /
# KERNEL_STACK_BYTES. This guard makes the floor enforced rather than
# aspirational: lowering the shared constant, adding a literal-sized kernel
# stack array, or shrinking a known stack or boot stack fails here.
#
# It also asserts the signal and exec paths keep their large buffers at the
# measured sizes: the signal frame and FXSAVE staging fit in a quarter of the
# stack, and exec's path/argv/envp buffers stay static (off the syscall
# stack).
#
# Runs under tests/run_checks.sh (the tests/*_check.sh glob) and therefore in
# CI's guard step and deploy.sh's guard gate. Source-only: needs only the
# tree, so it never skips. Its teeth are proved by
# tests/kernel_stack_size_smoke.sh.
#
# Exit: 0 pass, 1 fail (never 2 — there is nothing a prerequisite could miss).
set -u
cd "$(dirname "$0")/.."   # repo root, so the relative paths resolve

pass=0; fail=0
ok()  { echo "ok:   $1"; pass=$((pass + 1)); }
bad() { echo "FAIL: $1"; fail=$((fail + 1)); }

HDR=kernel/kernel_stack.h
if [ ! -f "$HDR" ]; then
    bad "$HDR is missing — the shared kernel-stack geometry header is the floor this guard reads"
    echo
    echo "---- passed=$pass failed=$fail"
    exit 1
fi

# ─── 1. the shared floor ────────────────────────────────────────────────────
pages="$(sed -n 's/^#define[[:space:]]\{1,\}KERNEL_STACK_PAGES[[:space:]]\{1,\}\([0-9][0-9]*\)u\{0,1\}.*/\1/p' "$HDR" | head -n1)"
if [ -z "$pages" ] || [ "$pages" -lt 4 ]; then
    bad "KERNEL_STACK_PAGES is '${pages:-missing}' — must be at least 4 frames (16 KiB); the 8 KiB syscall stack overflowed on the signal path"
else
    ok "KERNEL_STACK_PAGES=$pages (at least 4 frames / 16 KiB)"
fi
min_frames="${pages:-4}"
[ "$min_frames" -lt 4 ] && min_frames=4
min_bytes=$((min_frames * 4096))

if grep -qE '^#define[[:space:]]+KERNEL_STACK_BYTES[[:space:]]+\(KERNEL_STACK_PAGES[[:space:]]*\*[[:space:]]*4096u\)' "$HDR"; then
    ok "KERNEL_STACK_BYTES is derived from KERNEL_STACK_PAGES (not a separate literal)"
else
    bad "KERNEL_STACK_BYTES must be derived as (KERNEL_STACK_PAGES * 4096u) in $HDR"
fi

# ─── 2. the per-process syscall stack aliases the shared floor ──────────────
if grep -qE '^#define[[:space:]]+PROC_SYSCALL_STACK_PAGES[[:space:]]+KERNEL_STACK_PAGES' kernel/process.h &&
   grep -qE '^#define[[:space:]]+PROC_SYSCALL_STACK_BYTES[[:space:]]+\(\(uint64_t\)KERNEL_STACK_BYTES\)' kernel/process.h; then
    ok "per-process syscall stack aliases KERNEL_STACK_PAGES / KERNEL_STACK_BYTES"
else
    bad "kernel/process.h must define PROC_SYSCALL_STACK_PAGES as KERNEL_STACK_PAGES and PROC_SYSCALL_STACK_BYTES as ((uint64_t)KERNEL_STACK_BYTES)"
fi

# ─── 3. every fixed kernel stack uses KERNEL_STACK_BYTES ────────────────────
check_decl() {
    local file="$1" desc="$2" pattern="$3"
    if [ ! -f "$file" ]; then
        bad "$desc: $file is missing"
        return
    fi
    if grep -qE "$pattern" "$file"; then
        ok "$desc uses KERNEL_STACK_BYTES ($file)"
    else
        bad "$desc must declare its stack with KERNEL_STACK_BYTES ($file)"
    fi
}

check_decl arch/x86/user_paging.c "x86 static syscall stack" \
    '^[[:space:]]*static[[:space:]]+uint8_t[[:space:]]+kernel_syscall_stack\[KERNEL_STACK_BYTES\]'
check_decl arch/x86/gdt.c "x86 TSS interruption stack" \
    '^[[:space:]]*static[[:space:]]+uint8_t[[:space:]]+interruption_stack\[KERNEL_STACK_BYTES\]'
check_decl kernel/kernel_riscv.c "RISC-V hart-0 trap stack" \
    '^[[:space:]]*static[[:space:]]+uint8_t[[:space:]]+g_hart0_trap_stack\[KERNEL_STACK_BYTES\]'
check_decl arch/riscv/context_riscv.h "RISC-V task stack" \
    '^[[:space:]]*uint8_t[[:space:]]+stack\[KERNEL_STACK_BYTES\]'

if grep -qF 'interruption_stack[sizeof(interruption_stack) - 8]' arch/x86/gdt.c; then
    ok "TSS interruption stack top is derived from sizeof, not a stale 4095 offset"
else
    bad "arch/x86/gdt.c must set tss.rsp0 from interruption_stack[sizeof(interruption_stack) - 8]"
fi

if grep -qF 'allocate_contiguous_frames_for_partition(' kernel/smp.c &&
   grep -qF 'PARTITION_SYSTEM, KERNEL_STACK_PAGES, 1' kernel/smp.c &&
   grep -qF 'ap_stack + KERNEL_STACK_BYTES' kernel/smp.c; then
    ok "SMP AP stack allocates KERNEL_STACK_PAGES contiguous frames and tops at KERNEL_STACK_BYTES"
else
    bad "kernel/smp.c must allocate the AP stack with allocate_contiguous_frames_for_partition(PARTITION_SYSTEM, KERNEL_STACK_PAGES, 1) and set 0x07030 to ap_stack + KERNEL_STACK_BYTES"
fi

# No literal-sized kernel stack array may exist in the x86/RISC-V kernel tree.
# (arch/arm64/mmu.c's g_user_stack is a user-mode stack, not a kernel stack.)
literal_hits="$(grep -rnE -I --include='*.c' --include='*.h' \
    '(^|[[:space:]])(static[[:space:]]+)?(const[[:space:]]+)?(uint8_t|char|unsigned char|uint64_t|uint32_t|int)[[:space:]]+[A-Za-z_][A-Za-z0-9_]*[Ss]tack[A-Za-z0-9_]*[[:space:]]*\[[0-9xX]+' \
    kernel arch/x86 arch/riscv 2>/dev/null || true)"
if [ -n "$literal_hits" ]; then
    bad "literal-sized kernel stack array found (use KERNEL_STACK_BYTES):"
    printf '%s\n' "$literal_hits" | sed 's/^/      /'
else
    ok "no literal-sized kernel stack arrays in kernel/, arch/x86/ or arch/riscv/"
fi

# ─── 4. boot stacks are at least the shared floor too ───────────────────────
x86_pages="$(sed -n 's/^stack_bottom:[[:space:]]*resb[[:space:]]*4096[[:space:]]*\*[[:space:]]*\([0-9][0-9]*\).*/\1/p' arch/x86/boot.asm | head -n1)"
if [ -n "$x86_pages" ] && [ "$x86_pages" -ge "$min_frames" ]; then
    ok "x86 bootstrap stack is $x86_pages frames (at least $min_frames)"
else
    bad "arch/x86/boot.asm stack_bottom resb must be at least 4096 * $min_frames (got '${x86_pages:-missing}')"
fi

rv_pages="$(sed -n 's/^[[:space:]]*\.space[[:space:]]*4096[[:space:]]*\*[[:space:]]*\([0-9][0-9]*\).*/\1/p' arch/riscv/boot_riscv.S | head -n1)"
if [ -n "$rv_pages" ] && [ "$rv_pages" -ge "$min_frames" ]; then
    ok "RISC-V boot stack is $rv_pages frames (at least $min_frames)"
else
    bad "arch/riscv/boot_riscv.S bsp_stack .space must be at least 4096 * $min_frames (got '${rv_pages:-missing}')"
fi

arm_bytes="$(sed -nE 's/^[[:space:]]*\.[[:space:]]+\+=[[:space:]]*([0-9]+);[[:space:]]*$/\1/p' arch/arm64/linker_arm64.ld | sort -nr | head -n1)"
if [ -n "$arm_bytes" ] && [ "$arm_bytes" -ge "$min_bytes" ]; then
    ok "arm64 boot stack is $arm_bytes bytes (at least $min_bytes)"
else
    bad "arch/arm64/linker_arm64.ld stack allocation must be at least $min_bytes bytes (got '${arm_bytes:-missing}')"
fi

# ─── 5. signal and exec paths keep their buffers at the measured sizes ──────
sigframe="$(sed -n 's/^#define[[:space:]]*LINUX_SIGFRAME_SIZE[[:space:]]*\([0-9][0-9]*\)u.*/\1/p' kernel/linux_abi.h | head -n1)"
fpstate="$(sed -n 's/^#define[[:space:]]*LINUX_FPSTATE_BYTES[[:space:]]*\([0-9][0-9]*\)u.*/\1/p' kernel/linux_abi.h | head -n1)"

if grep -qF 'uint8_t frame[LINUX_SIGFRAME_SIZE];' kernel/linux_abi.c &&
   grep -qF 'uint8_t frame[LINUX_SIGFRAME_SIZE];' kernel/process.c; then
    ok "signal delivery and rt_sigreturn frames stay LINUX_SIGFRAME_SIZE on the kernel stack"
else
    bad "signal delivery (kernel/linux_abi.c) and rt_sigreturn (kernel/process.c) must keep uint8_t frame[LINUX_SIGFRAME_SIZE] local"
fi

if grep -qF 'uint8_t raw[LINUX_FPSTATE_BYTES + 16];' kernel/linux_abi.c &&
   [ "$(grep -cF 'uint8_t raw_cur[LINUX_FPSTATE_BYTES + 16];' kernel/linux_abi.c)" -eq 1 ] &&
   [ "$(grep -cF 'uint8_t raw_fx[LINUX_FPSTATE_BYTES + 16];' kernel/linux_abi.c)" -eq 1 ]; then
    ok "FXSAVE staging in sig_fpstate_save/sig_fpstate_restore stays LINUX_FPSTATE_BYTES + 16"
else
    bad "kernel/linux_abi.c must keep the FXSAVE staging buffers as LINUX_FPSTATE_BYTES + 16 (raw, raw_cur, raw_fx)"
fi

if [ -n "$sigframe" ] && [ -n "$fpstate" ]; then
    sig_need=$(( 2 * sigframe + 2 * (fpstate + 16) ))
    sig_budget=$(( min_bytes / 4 ))
    if [ "$sig_need" -le "$sig_budget" ]; then
        ok "signal frame/staging budget $sig_need B fits in 25% of $min_bytes B"
    else
        bad "signal frame/staging budget $sig_need B exceeds 25% of KERNEL_STACK_BYTES ($sig_budget B of $min_bytes B)"
    fi
else
    bad "could not read LINUX_SIGFRAME_SIZE / LINUX_FPSTATE_BYTES from kernel/linux_abi.h"
fi

if grep -qF 'static char g_exec_path[LINUX_PATH_CAP + 1];' kernel/process.c &&
   grep -qF 'static char g_exec_argbuf[EXEC_STR_BYTES];' kernel/process.c &&
   grep -qF 'static char g_exec_envbuf[EXEC_STR_BYTES];' kernel/process.c; then
    ok "exec keeps path/argv/envp buffers static (off the syscall stack)"
else
    bad "kernel/process.c must keep g_exec_path/g_exec_argbuf/g_exec_envbuf static so linux_exec_apply does not hold them on the syscall stack"
fi

echo
echo "---- passed=$pass failed=$fail"
[ "$fail" -eq 0 ]
