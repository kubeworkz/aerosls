#ifndef SYSCALL_DISPATCH_H
#define SYSCALL_DISPATCH_H

#include <stdint.h>

/*
 * Kernel-mode syscall dispatcher.
 *
 * In the current build the shell runs in Ring-0 alongside the kernel, so
 * do_syscall() is a direct C dispatch rather than a hardware 'syscall'
 * instruction.  When a user-space ring-3 process eventually calls syscall(),
 * the assembly stub in arch/x86/syscall.asm routes execution to the same
 * handler functions — the ABI is therefore consistent.
 */
uint64_t do_syscall(uint64_t num, void* arg);

/* Legacy syscall numbers used by the shell (not in object_catalog.h) */
#define SYS_SLS_CHMOD      107
#define SYS_SLS_SET_USER   108

/* E7 increment 24: monotonic nanoseconds since boot, for the sidecar's
 * timed console poll. No capability is involved; this is a clock read. */
#define SYS_SLS_NOW_NS 329

/* Wall clock: Unix seconds from rtc_get_unix(), or 0 when this node has no
 * trusted clock (rtc.h's contract: refuse, never guess). 0 is outside the
 * RTC sanity window, whose floor is the build epoch (2026-01-01), so a real
 * reading can never be 0. */
#define SYS_SLS_WALL_SECS 332

#endif /* SYSCALL_DISPATCH_H */
