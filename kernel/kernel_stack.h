#ifndef KERNEL_STACK_H
#define KERNEL_STACK_H

/*
 * Shared kernel stack geometry for every path that runs on a kernel stack
 * (per-process syscall stack, static boot syscall stack, TSS interruption
 * stack, RISC-V trap/task stacks, AP bring-up stack).
 *
 * 4 frames = 16 KiB. The old 8 KiB per-process syscall stack overflowed on
 * the signal-delivery path: linux_sig_deliver() holds a 952-byte frame and
 * sig_fpstate_save() stages a 512-byte FXSAVE area, and the whole syscall
 * chain used about 8.3 KiB, writing the x87 control word into the adjacent
 * physical frame (a live PML4). Do not shrink below 4 pages without
 * re-measuring that path.
 *
 * Measured x86-64 -O2 stack frames relevant to that budget (gcc
 * -fstack-usage, 2026-12-23):
 *   linux_sig_deliver        1408   (includes the 952-byte signal frame)
 *   linux_sig_frame_build      48
 *   sig_fpstate_save          536
 *   linux_sig_reply_prepare   432
 *   handle_page_fault        1376
 *   linux_fault_sig_plan      440
 *   linux_sig_return_apply   1120   (includes a second 952-byte frame)
 *   sig_fpstate_restore      1072
 *   linux_exec_apply          400   (path/argv/envp buffers are static)
 *   elf64_map_image           192
 *   linux_initial_stack_build  72
 */
#define KERNEL_STACK_PAGES 4u
#define KERNEL_STACK_BYTES (KERNEL_STACK_PAGES * 4096u)

/* Compile-time floor: 4 frames. */
_Static_assert(KERNEL_STACK_PAGES >= 4u,
               "kernel stacks must be at least 4 frames (16 KiB): the signal path overflowed an 8 KiB stack");

#endif /* KERNEL_STACK_H */
