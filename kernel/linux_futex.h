#ifndef LINUX_FUTEX_H
#define LINUX_FUTEX_H

/*
 * linux_futex.h — E7 TG-1 increment I3: private futex wait/wake.
 *
 * The design is docs/AeroSLS-E7-Thread-Group-Gate-v0.1.md §4.4. A futex is
 * kernel-local because the sidecar owns no page table: the word the caller
 * waits on lives in the group's address space, and only the kernel can read
 * it without copying the page. The kernel also owns the scheduler, so the
 * waiter's block and the waker's runnable flip are its state transitions.
 *
 * ─── The table ────────────────────────────────────────────────────────────
 * One fixed array keyed by (group_id, user_vaddr). A record names the waiting
 * descriptor by its tid, the 32-bit word's virtual address, and an ABSOLUTE
 * tick deadline (0 = forever). Group id, not tid, is the key's group half:
 * two threads of one process share the word, and a private futex in process A
 * must never be visible to process B even at the same virtual address. That
 * property is the design's named tooth ("make futex use a per-thread key").
 *
 * The table is sized PROC_MAX (16): at most one descriptor per process-table
 * slot can be blocked, because a blocked thread is not running to call wait
 * again. linux_futex.c re-states the number rather than including process.h
 * so the module stays host-testable with no descriptor table at all.
 *
 * ─── What is pure, and why ────────────────────────────────────────────────
 * Everything in this header is table/word arithmetic: no page-table walk, no
 * descriptor, no scheduler. That is deliberate. tests/linux_futex_host_test.c
 * drives the lost-wake, group-key, count, deadline and expiry rules without a
 * boot; process.c owns the two privileged halves (reading the word through
 * the caller's cr3, and rebuilding the waiter's ring-3 frame), and
 * syscall_dispatch.c owns the ABI parsing.
 *
 * ─── The served set (increment 51) ────────────────────────────────────────
 * FUTEX_WAIT/FUTEX_WAKE and FUTEX_WAIT_BITSET/FUTEX_WAKE_BITSET, with the
 * optional PRIVATE flag; WAIT_BITSET also accepts CLOCK_REALTIME. WAIT/WAKE
 * take a RELATIVE timeout; WAIT_BITSET takes an ABSOLUTE one. WAIT/WAKE are
 * bitset match-any (0xFFFFFFFF). Increment 55 adds FUTEX_REQUEUE and
 * FUTEX_CMP_REQUEUE (private keys only in effect): they wake up to nr_wake
 * waiters and move up to nr_requeue remaining waiters from uaddr to uaddr2.
 * Increment 56 adds FUTEX_WAKE_OP: one atomic read-modify-write on uaddr2,
 * then up to nr_wake waiters on uaddr and, when the old value satisfies the
 * comparison, up to nr_wake2 waiters on uaddr2. Increment 57 adds FUTEX_LOCK_PI,
 * FUTEX_UNLOCK_PI and FUTEX_TRYLOCK_PI: the user word holds the owner TID, a
 * contended LOCK_PI parks in the table with the pi flag, and UNLOCK_PI hands
 * the word straight to the oldest PI waiter (or writes 0). Increment 58 adds
 * owner-death handoff: on thread exit a contended PI word is handed to the
 * oldest PI waiter with OWNER_DIED set, and LOCK_PI recovers a word whose
 * owner tid no longer names a live task. Robust-list ownership and
 * process-shared futexes are refused ENOSYS by name rather than silently
 * treated as their nearest relative.
 */

#include <stdint.h>

/* The syscall number (x86-64). */
#define LINUX_FUTEX           202u

/* futex_op's command word and the served commands. */
#define LINUX_FUTEX_OP_WAIT         0u
#define LINUX_FUTEX_OP_WAKE         1u
#define LINUX_FUTEX_OP_REQUEUE      3u
#define LINUX_FUTEX_OP_CMP_REQUEUE  4u
#define LINUX_FUTEX_OP_WAKE_OP      5u
#define LINUX_FUTEX_OP_LOCK_PI      6u
#define LINUX_FUTEX_OP_UNLOCK_PI    7u
#define LINUX_FUTEX_OP_TRYLOCK_PI   8u
#define LINUX_FUTEX_OP_WAIT_BITSET  9u
#define LINUX_FUTEX_OP_WAKE_BITSET  10u
#define LINUX_FUTEX_OP_MASK         0x7Fu
#define LINUX_FUTEX_PRIVATE_FLAG    128u
#define LINUX_FUTEX_CLOCK_REALTIME  256u
#define LINUX_FUTEX_BITSET_MATCH_ANY 0xFFFFFFFFu

/* FUTEX_WAKE_OP's val3 encoding: op[31:28] cmp[27:24] oparg[23:12] cmparg[11:0].
 * The op may OR LINUX_FUTEX_OP_OPARG_SHIFT to use (1 << oparg) as its operand. */
#define LINUX_FUTEX_OP_SET          0u
#define LINUX_FUTEX_OP_ADD          1u
#define LINUX_FUTEX_OP_OR           2u
#define LINUX_FUTEX_OP_ANDN         3u
#define LINUX_FUTEX_OP_XOR          4u
#define LINUX_FUTEX_OP_OPARG_SHIFT  8u
#define LINUX_FUTEX_OP_CMP_EQ       0u
#define LINUX_FUTEX_OP_CMP_NE       1u
#define LINUX_FUTEX_OP_CMP_LT       2u
#define LINUX_FUTEX_OP_CMP_LE       3u
#define LINUX_FUTEX_OP_CMP_GT       4u
#define LINUX_FUTEX_OP_CMP_GE       5u

/* PI futex word bits. The low 30 bits carry the owner TID (0 = unlocked). */
#define LINUX_FUTEX_TID_MASK        0x3FFFFFFFu
#define LINUX_FUTEX_WAITERS_BIT     0x80000000u
#define LINUX_FUTEX_OWNER_DIED_BIT  0x40000000u

/* The pinned realtime gate epoch (the sidecar's GATE_EPOCH_SECS).
 * CLOCK_REALTIME absolute timeouts are offset from this epoch, the same base
 * clock_gettime(CLOCK_REALTIME) reports. */
#define LINUX_FUTEX_GATE_EPOCH_SECS 1767744000ull

/* The waiter table. One blocked descriptor per process-table slot. */
#define LINUX_FUTEX_WAITERS   16u

/* A relative timeout beyond a day is clamped here, not refused: Linux accepts
 * any timespec, and a tenant that asks for a week is not making a malformed
 * request — this kernel's tick counter is the thing that would have to hold
 * it, so the wait simply ends at the bound. Named, so the clamp is not a
 * silent 64-bit overflow. */
#define LINUX_FUTEX_MAX_SECONDS 86400ull

/* The futex resume sentinel: park_syscall's value while a descriptor is
 * blocked in futex_wait. Its own value (not SYS_LINUX_TRAP_RESUME) because the
 * resume does NOT re-run the trap: the waiter already read the word, compared
 * it and enqueued, and the waker's answer is delivered straight into rax. */
#define SYS_LINUX_FUTEX_RESUME 0x4C465846u   /* "LFXF" */

struct LinuxFutexWaiter {
    uint8_t  used;
    uint8_t  pi;         /* 1 for a LOCK_PI waiter (owner handoff, not wake) */
    uint8_t  _pad[2];
    uint32_t group_id;
    uint32_t tid;
    uint32_t bitset;     /* WAIT/WAKE use MATCH_ANY; bitset ops store val3 */
    uint64_t uaddr;
    uint64_t deadline;   /* absolute kernel ticks; 0 = wait forever */
};

extern struct LinuxFutexWaiter linux_futex_table[LINUX_FUTEX_WAITERS];

/* Zero every slot. process_init() calls it beside linux_groups_init(); the
 * host test calls it directly. */
void linux_futex_init(void);

/* 0 for the served words (WAIT/WAKE and WAIT_BITSET/WAKE_BITSET, with or
 * without PRIVATE; WAIT_BITSET also with CLOCK_REALTIME), else -LINUX_ENOSYS.
 * Total over every uint32_t: every other word — including CLOCK_REALTIME on
 * a non-WAIT_BITSET op, requeue or a PI command — is refused by name, never
 * mapped onto a nearby op. */
int linux_futex_op_supported(uint32_t op);

/* A relative timespec (sec, nsec) to an ABSOLUTE tick deadline. Pure, with
 * tick_ns passed in so the kernel's KERNEL_TICK_NS and the host test's value
 * are the same function with different inputs.
 *
 * Returns 0 with *out = now + ceil(seconds*1e9 + nsec / tick_ns), or
 * -LINUX_EINVAL for nsec >= 1e9, a NULL out, or tick_ns == 0. sec beyond
 * LINUX_FUTEX_MAX_SECONDS clamps (see above). A zero timespec yields
 * *out == now: the caller turns that into ETIMEDOUT before parking, exactly
 * as Linux does. */
int linux_futex_deadline(uint64_t sec, uint64_t nsec, uint64_t now,
                         uint64_t tick_ns, uint64_t* out);

/* An ABSOLUTE timespec (WAIT_BITSET's shape) to an ABSOLUTE tick deadline.
 * For CLOCK_MONOTONIC the timespec is nanoseconds since boot; for
 * CLOCK_REALTIME it is folded onto the pinned gate epoch first. Same
 * validation, rounding UP and day clamp as the relative form. The result is
 * an absolute tick count: the caller compares it with `now` and returns
 * ETIMEDOUT when it is already past (never parks on an expired deadline). */
int linux_futex_deadline_abs(uint64_t sec, uint64_t nsec, uint64_t now,
                             uint64_t tick_ns, int realtime, uint64_t* out);

/* Enqueue one waiter. A duplicate tid REPLACES its record (a descriptor can
 * have only one parked syscall; the update keeps the table a function of the
 * live state). Returns 0, -LINUX_EINVAL for a zero group or tid, or
 * -LINUX_ENOMEM when every slot is taken. A deadline of 0 means forever. */
int linux_futex_wait_enqueue(uint32_t group_id, uint64_t uaddr, uint32_t tid,
                             uint64_t deadline);

/* The bitset form: WAIT/WAKE use LINUX_FUTEX_BITSET_MATCH_ANY, a bitset op
 * stores its val3 and only a wake whose bitset intersects it can take it. */
int linux_futex_wait_enqueue_bitset(uint32_t group_id, uint64_t uaddr,
                                    uint32_t tid, uint64_t deadline,
                                    uint32_t bitset);

/* Enqueue a PI lock waiter: bitset match-any, pi=1 so normal wake/requeue
 * skip it and only UNLOCK_PI's handoff (or expiry) takes it. A duplicate tid
 * replaces its record. */
int linux_futex_pi_enqueue(uint32_t group_id, uint64_t uaddr, uint32_t tid,
                           uint64_t deadline);

/* UNLOCK_PI's handoff: take the oldest PI waiter of (group_id, uaddr) into
 * *out_tid and remove it. Returns 1 when one was taken, 0 when none exists,
 * or -LINUX_EINVAL for a NULL out_tid. */
int linux_futex_pi_collect(uint32_t group_id, uint64_t uaddr,
                           uint32_t* out_tid);

/* Remove one tid's record. Returns 1 when it was waiting, 0 otherwise. */
int linux_futex_wait_cancel(uint32_t tid);

/* Take up to `count` waiters of (group_id, uaddr), oldest slot first, into
 * out_tids (capacity max). Returns how many records were removed and written
 * — the waiter-side waker decides how many of those tids still resolve to a
 * live descriptor. */
int linux_futex_wake_collect(uint32_t group_id, uint64_t uaddr, uint32_t count,
                             uint32_t* out_tids, uint32_t max);

/* REQUEUE/CMP_REQUEUE: take up to nr_wake waiters of (group_id, uaddr) into
 * out_tids (removed, oldest slot first), then move up to nr_requeue remaining
 * waiters of that key to uaddr2, keeping their tid, deadline and bitset.
 * Writes the requeued count to *out_requeued and returns the woken count. */
int linux_futex_requeue_collect(uint32_t group_id, uint64_t uaddr,
                                uint64_t uaddr2, uint32_t nr_wake,
                                uint32_t nr_requeue, uint32_t* out_tids,
                                uint32_t max, uint32_t* out_requeued);

/* WAKE_OP's word half: `*word` is the current uaddr2 value. Apply val3's
 * op to it in place, set *out_wake2 to 1 when val3's comparison holds on
 * the OLD value (0 when it does not), and return 0. A bad op, cmp, shift
 * count or NULL argument returns -LINUX_EINVAL and leaves *word unchanged. */
int linux_futex_wake_op_word(uint32_t* word, uint32_t val3, int* out_wake2);

/* The bitset form: take only waiters whose stored bitset intersects `bitset`
 * (a zero wake bitset matches nobody). */
int linux_futex_wake_collect_bitset(uint32_t group_id, uint64_t uaddr,
                                    uint32_t count, uint32_t bitset,
                                    uint32_t* out_tids, uint32_t max);

/* Take every waiter whose deadline has passed at `now` into out_tids.
 * Forever waiters (deadline 0) are never expired. Returns the count removed
 * and written. */
int linux_futex_expire(uint64_t now, uint32_t* out_tids, uint32_t max);

/* Drop every waiter of a group (the group's teardown owns this). Returns the
 * number removed. */
int linux_futex_forget_group(uint32_t group_id);

/* How many records wait on this exact key. The host test's group/address
 * isolation check and the teardown net read it. */
int linux_futex_pending(uint32_t group_id, uint64_t uaddr);

/* TG-2c: the wait a tid is parked in, if any. Copies the key and the
 * ABSOLUTE tick deadline (0 = forever) so the checkpoint can carry the
 * remaining timeout instead of a boot-local deadline. Returns 1 when found,
 * 0 otherwise. */
struct LinuxFutexWaitInfo {
    uint32_t group_id;
    uint32_t tid;
    uint32_t bitset;
    uint8_t  pi;
    uint64_t uaddr;
    uint64_t deadline;
};
int linux_futex_waiter_info(uint32_t tid, struct LinuxFutexWaitInfo* out);

/* Free waiter slots. The restore checks this before pouring a barrier: a
 * barrier that cannot fit its re-enqueued waits must refuse BEFORE any page
 * moves, not strand the first half in the table. */
uint32_t linux_futex_free_slots(void);

#endif /* LINUX_FUTEX_H */
