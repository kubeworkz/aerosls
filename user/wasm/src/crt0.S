// AeroSLS WebAssembly sidecar crt0 (wasm.wasm.0) — x86-64 entry stub,
// the same shape as the e1000 driver's and the network sidecar's.
//
// The kernel jumps to `_start` with a pointer to the Boot Info Block in rdi
// (the synthetic ring3_ctx frame fills rdi, kernel/cap.c step 9).
// Steps:
//   1. save the BIB pointer before touching anything else
//   2. switch to this sidecar's own boot stack (128 KiB in .bss: wasmi
//      recurses per wasm call frame, so it needs more than a driver does)
//   3. hand the BIB to `rust_entry` (never returns)
//
// Included via global_asm!(include_str!("crt0.S"), options(att_syntax)) in
// entry.rs and placed at address 0 by wasm.ld.

.section .text._start,"ax",@progbits
.globl _start
_start:
    mov   %rdi, %r13                  // 1. save BootInfo pointer
    lea   boot_stack_top(%rip), %rsp  // 2. own stack
    mov   %r13, %rdi                  // 3. first arg to rust_entry
    call  rust_entry                  // 4. never returns

.section .bss
.balign 4096
boot_stack:
    .skip 131072
boot_stack_top:
