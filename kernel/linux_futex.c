/*
 * linux_futex.c — E7 TG-1 increment I3: the private futex wait table.
 *
 * The contract is in linux_futex.h. Two properties are load-bearing here:
 *
 *   1. THE KEY IS (group_id, uaddr). A wake must reach the sibling that waits
 *      on the same word of the same process, and must never reach another
 *      process that happens to map a page at the same virtual address. The
 *      group id — not the tid — is the process half of the key; that is what
 *      the design's "per-thread key" tooth reddens.
 *
 *   2. CHECK, ENQUEUE AND BLOCK ARE ONE WINDOW. This module only does the
 *      enqueue; the caller (process.c) does it inside the same trap, with
 *      interrupts off, and only then switches away. So a wake either sees the
 *      record (and the waiter is already committed to parking) or runs before
 *      the enqueue (and the waiter's own value re-check makes it return
 *      EAGAIN). There is no lost-wakeup window for this module to close, and
 *      nothing here takes a lock.
 *
 * The table is a plain fixed array like proc_table and linux_group_table. No
 * allocation, no list links: a waiter record is one slot, and expiry/wake walk
 * the same sixteen slots the scheduler already walks.
 */

#include "linux_futex.h"
#include "linux_abi.h"   /* LINUX_EINVAL / LINUX_ENOSYS / LINUX_ENOMEM */

struct LinuxFutexWaiter linux_futex_table[LINUX_FUTEX_WAITERS];

void linux_futex_init(void) {
    for (uint32_t i = 0; i < LINUX_FUTEX_WAITERS; i++) {
        linux_futex_table[i].used = 0;
        linux_futex_table[i].group_id = 0;
        linux_futex_table[i].tid = 0;
        linux_futex_table[i].uaddr = 0;
        linux_futex_table[i].deadline = 0;
        linux_futex_table[i].bitset = 0;
        linux_futex_table[i].pi = 0;
    }
}

int linux_futex_op_supported(uint32_t op) {
    switch (op) {
    case LINUX_FUTEX_OP_WAIT:
    case LINUX_FUTEX_OP_WAIT | LINUX_FUTEX_PRIVATE_FLAG:
    case LINUX_FUTEX_OP_WAKE:
    case LINUX_FUTEX_OP_WAKE | LINUX_FUTEX_PRIVATE_FLAG:
    case LINUX_FUTEX_OP_WAIT_BITSET:
    case LINUX_FUTEX_OP_WAIT_BITSET | LINUX_FUTEX_PRIVATE_FLAG:
    case LINUX_FUTEX_OP_WAIT_BITSET | LINUX_FUTEX_CLOCK_REALTIME:
    case LINUX_FUTEX_OP_WAIT_BITSET | LINUX_FUTEX_PRIVATE_FLAG |
         LINUX_FUTEX_CLOCK_REALTIME:
    case LINUX_FUTEX_OP_WAKE_BITSET:
    case LINUX_FUTEX_OP_WAKE_BITSET | LINUX_FUTEX_PRIVATE_FLAG:
    case LINUX_FUTEX_OP_REQUEUE:
    case LINUX_FUTEX_OP_REQUEUE | LINUX_FUTEX_PRIVATE_FLAG:
    case LINUX_FUTEX_OP_CMP_REQUEUE:
    case LINUX_FUTEX_OP_CMP_REQUEUE | LINUX_FUTEX_PRIVATE_FLAG:
    case LINUX_FUTEX_OP_WAKE_OP:
    case LINUX_FUTEX_OP_WAKE_OP | LINUX_FUTEX_PRIVATE_FLAG:
    case LINUX_FUTEX_OP_LOCK_PI:
    case LINUX_FUTEX_OP_LOCK_PI | LINUX_FUTEX_PRIVATE_FLAG:
    case LINUX_FUTEX_OP_UNLOCK_PI:
    case LINUX_FUTEX_OP_UNLOCK_PI | LINUX_FUTEX_PRIVATE_FLAG:
    case LINUX_FUTEX_OP_TRYLOCK_PI:
    case LINUX_FUTEX_OP_TRYLOCK_PI | LINUX_FUTEX_PRIVATE_FLAG:
        return 0;
    default:
        /* Every other word: FUTEX_FD, FUTEX_CMP_REQUEUE_PI, FUTEX_WAIT_REQUEUE_PI,
         * LOCK_PI2, CLOCK_REALTIME on a non-WAIT_BITSET op, and any op with
         * an unknown flag bit. Refused by name rather than degraded to
         * WAIT/WAKE, because each promises state this kernel does not hold. */
        return -LINUX_ENOSYS;
    }
}

int linux_futex_deadline(uint64_t sec, uint64_t nsec, uint64_t now,
                         uint64_t tick_ns, uint64_t* out) {
    uint64_t ns;
    uint64_t ticks;

    if (!out || tick_ns == 0) return -LINUX_EINVAL;
    if (nsec >= 1000000000ull) return -LINUX_EINVAL;   /* Linux's own EINVAL */
    if (sec > LINUX_FUTEX_MAX_SECONDS) sec = LINUX_FUTEX_MAX_SECONDS;

    /* sec is clamped first, so this cannot overflow: 86400 * 1e9 + 1e9 fits
     * comfortably in 64 bits. */
    ns = sec * 1000000000ull + nsec;
    /* Round UP: a wait must never end before the caller's deadline. */
    ticks = (ns + tick_ns - 1) / tick_ns;
    *out = now + ticks;
    return 0;
}

int linux_futex_deadline_abs(uint64_t sec, uint64_t nsec, uint64_t now,
                             uint64_t tick_ns, int realtime, uint64_t* out) {
    uint64_t mono_ns;
    uint64_t ticks;

    if (!out || tick_ns == 0) return -LINUX_EINVAL;
    if (nsec >= 1000000000ull) return -LINUX_EINVAL;
    if (realtime) {
        if (sec < LINUX_FUTEX_GATE_EPOCH_SECS) {
            mono_ns = 0;                 /* before the gate epoch: already past */
        } else {
            uint64_t rel = sec - LINUX_FUTEX_GATE_EPOCH_SECS;
            if (rel > LINUX_FUTEX_MAX_SECONDS) rel = LINUX_FUTEX_MAX_SECONDS;
            mono_ns = rel * 1000000000ull + nsec;
        }
    } else {
        if (sec > LINUX_FUTEX_MAX_SECONDS) sec = LINUX_FUTEX_MAX_SECONDS;
        mono_ns = sec * 1000000000ull + nsec;
    }
    ticks = (mono_ns + tick_ns - 1) / tick_ns;
    *out = ticks;
    (void)now;   /* the caller compares the absolute result with its now */
    return 0;
}

int linux_futex_wait_enqueue_bitset(uint32_t group_id, uint64_t uaddr,
                                    uint32_t tid, uint64_t deadline,
                                    uint32_t bitset) {
    int slot = -1;

    if (group_id == 0 || tid == 0 || bitset == 0) return -LINUX_EINVAL;

    /* A tid that is already waiting updates ITS record: one descriptor has
     * one parked syscall, so two records for one tid would be state no resume
     * could resolve. */
    for (uint32_t i = 0; i < LINUX_FUTEX_WAITERS; i++) {
        if (linux_futex_table[i].used && linux_futex_table[i].tid == tid) {
            slot = (int)i;
            break;
        }
    }
    if (slot < 0) {
        for (uint32_t i = 0; i < LINUX_FUTEX_WAITERS; i++) {
            if (!linux_futex_table[i].used) {
                slot = (int)i;
                break;
            }
        }
    }
    if (slot < 0) return -LINUX_ENOMEM;

    linux_futex_table[slot].used = 1;
    linux_futex_table[slot].group_id = group_id;
    linux_futex_table[slot].tid = tid;
    linux_futex_table[slot].uaddr = uaddr;
    linux_futex_table[slot].deadline = deadline;
    linux_futex_table[slot].bitset = bitset;
    linux_futex_table[slot].pi = 0;
    return 0;
}

int linux_futex_pi_enqueue(uint32_t group_id, uint64_t uaddr, uint32_t tid,
                           uint64_t deadline) {
    int rc = linux_futex_wait_enqueue_bitset(group_id, uaddr, tid, deadline,
                                             LINUX_FUTEX_BITSET_MATCH_ANY);
    if (rc != 0) return rc;
    for (uint32_t i = 0; i < LINUX_FUTEX_WAITERS; i++) {
        if (linux_futex_table[i].used && linux_futex_table[i].tid == tid) {
            linux_futex_table[i].pi = 1;
            break;
        }
    }
    return 0;
}

int linux_futex_pi_collect(uint32_t group_id, uint64_t uaddr,
                           uint32_t* out_tid) {
    if (!out_tid) return -LINUX_EINVAL;
    for (uint32_t i = 0; i < LINUX_FUTEX_WAITERS; i++) {
        if (!linux_futex_table[i].used) continue;
        if (!linux_futex_table[i].pi) continue;
        if (linux_futex_table[i].group_id != group_id) continue;
        if (linux_futex_table[i].uaddr != uaddr) continue;
        *out_tid = linux_futex_table[i].tid;
        linux_futex_table[i].used = 0;
        linux_futex_table[i].pi = 0;
        linux_futex_table[i].group_id = 0;
        linux_futex_table[i].tid = 0;
        linux_futex_table[i].uaddr = 0;
        linux_futex_table[i].deadline = 0;
        linux_futex_table[i].bitset = 0;
        return 1;
    }
    return 0;
}

int linux_futex_wait_enqueue(uint32_t group_id, uint64_t uaddr, uint32_t tid,
                             uint64_t deadline) {
    return linux_futex_wait_enqueue_bitset(group_id, uaddr, tid, deadline,
                                           LINUX_FUTEX_BITSET_MATCH_ANY);
}

int linux_futex_wait_cancel(uint32_t tid) {
    if (tid == 0) return 0;
    for (uint32_t i = 0; i < LINUX_FUTEX_WAITERS; i++) {
        if (!linux_futex_table[i].used) continue;
        if (linux_futex_table[i].tid != tid) continue;
        linux_futex_table[i].used = 0;
        linux_futex_table[i].group_id = 0;
        linux_futex_table[i].tid = 0;
        linux_futex_table[i].uaddr = 0;
        linux_futex_table[i].deadline = 0;
        linux_futex_table[i].bitset = 0;
        linux_futex_table[i].pi = 0;
        return 1;
    }
    return 0;
}

int linux_futex_wake_op_word(uint32_t* word, uint32_t val3, int* out_wake2) {
    uint32_t op, cmp, oparg, cmparg, old, nw;
    int cmp_ok;

    if (!word || !out_wake2) return -LINUX_EINVAL;
    old = *word;
    op = (val3 >> 28) & 0xFu;
    cmp = (val3 >> 24) & 0xFu;
    oparg = (val3 >> 12) & 0xFFFu;
    cmparg = val3 & 0xFFFu;

    if (op & LINUX_FUTEX_OP_OPARG_SHIFT) {
        if (oparg > 31u) return -LINUX_EINVAL;
        oparg = 1u << oparg;
    }

    switch (op & 7u) {
    case LINUX_FUTEX_OP_SET:  nw = oparg; break;
    case LINUX_FUTEX_OP_ADD:  nw = old + oparg; break;
    case LINUX_FUTEX_OP_OR:   nw = old | oparg; break;
    case LINUX_FUTEX_OP_ANDN: nw = old & ~oparg; break;
    case LINUX_FUTEX_OP_XOR:  nw = old ^ oparg; break;
    default: return -LINUX_EINVAL;
    }

    switch (cmp) {
    case LINUX_FUTEX_OP_CMP_EQ: cmp_ok = (old == cmparg); break;
    case LINUX_FUTEX_OP_CMP_NE: cmp_ok = (old != cmparg); break;
    case LINUX_FUTEX_OP_CMP_LT: cmp_ok = ((int32_t)old < (int32_t)cmparg); break;
    case LINUX_FUTEX_OP_CMP_LE: cmp_ok = ((int32_t)old <= (int32_t)cmparg); break;
    case LINUX_FUTEX_OP_CMP_GT: cmp_ok = ((int32_t)old > (int32_t)cmparg); break;
    case LINUX_FUTEX_OP_CMP_GE: cmp_ok = ((int32_t)old >= (int32_t)cmparg); break;
    default: return -LINUX_EINVAL;
    }

    *word = nw;
    *out_wake2 = cmp_ok ? 1 : 0;
    return 0;
}

int linux_futex_wake_collect_bitset(uint32_t group_id, uint64_t uaddr,
                                    uint32_t count, uint32_t bitset,
                                    uint32_t* out_tids, uint32_t max) {
    uint32_t taken = 0;

    if (!out_tids || max == 0 || count == 0 || group_id == 0 || bitset == 0)
        return 0;

    for (uint32_t i = 0; i < LINUX_FUTEX_WAITERS && taken < count && taken < max; i++) {
        if (!linux_futex_table[i].used) continue;
        if (linux_futex_table[i].pi) continue;
        if (linux_futex_table[i].group_id != group_id) continue;
        if (linux_futex_table[i].uaddr != uaddr) continue;
        if ((linux_futex_table[i].bitset & bitset) == 0) continue;
        out_tids[taken++] = linux_futex_table[i].tid;
        linux_futex_table[i].used = 0;
        linux_futex_table[i].group_id = 0;
        linux_futex_table[i].tid = 0;
        linux_futex_table[i].uaddr = 0;
        linux_futex_table[i].deadline = 0;
        linux_futex_table[i].bitset = 0;
        linux_futex_table[i].pi = 0;
    }
    return (int)taken;
}

int linux_futex_wake_collect(uint32_t group_id, uint64_t uaddr, uint32_t count,
                             uint32_t* out_tids, uint32_t max) {
    return linux_futex_wake_collect_bitset(group_id, uaddr, count,
                                           LINUX_FUTEX_BITSET_MATCH_ANY,
                                           out_tids, max);
}

int linux_futex_requeue_collect(uint32_t group_id, uint64_t uaddr,
                                uint64_t uaddr2, uint32_t nr_wake,
                                uint32_t nr_requeue, uint32_t* out_tids,
                                uint32_t max, uint32_t* out_requeued) {
    uint32_t woken = 0, requeued = 0;

    if (!out_requeued) return -LINUX_EINVAL;
    *out_requeued = 0;
    if (group_id == 0) return 0;
    if (!out_tids || max == 0) nr_wake = 0;

    /* Pass 1: wake up to nr_wake waiters of the source key, oldest first,
     * clearing their records exactly as linux_futex_wake_collect does. */
    for (uint32_t i = 0; i < LINUX_FUTEX_WAITERS && woken < nr_wake; i++) {
        if (!linux_futex_table[i].used) continue;
        if (linux_futex_table[i].pi) continue;
        if (linux_futex_table[i].group_id != group_id) continue;
        if (linux_futex_table[i].uaddr != uaddr) continue;
        if (woken < max) out_tids[woken] = linux_futex_table[i].tid;
        woken++;
        linux_futex_table[i].used = 0;
        linux_futex_table[i].group_id = 0;
        linux_futex_table[i].tid = 0;
        linux_futex_table[i].uaddr = 0;
        linux_futex_table[i].deadline = 0;
        linux_futex_table[i].bitset = 0;
        linux_futex_table[i].pi = 0;
    }

    /* Pass 2: move up to nr_requeue remaining waiters of the source key to
     * uaddr2; their tid, deadline and bitset travel unchanged. */
    for (uint32_t i = 0; i < LINUX_FUTEX_WAITERS && requeued < nr_requeue; i++) {
        if (!linux_futex_table[i].used) continue;
        if (linux_futex_table[i].pi) continue;
        if (linux_futex_table[i].group_id != group_id) continue;
        if (linux_futex_table[i].uaddr != uaddr) continue;
        linux_futex_table[i].uaddr = uaddr2;
        requeued++;
    }
    *out_requeued = requeued;
    return (int)woken;
}

int linux_futex_expire(uint64_t now, uint32_t* out_tids, uint32_t max) {
    uint32_t taken = 0;

    if (!out_tids || max == 0) return 0;

    for (uint32_t i = 0; i < LINUX_FUTEX_WAITERS && taken < max; i++) {
        if (!linux_futex_table[i].used) continue;
        if (linux_futex_table[i].deadline == 0) continue;   /* forever */
        if (now < linux_futex_table[i].deadline) continue;
        out_tids[taken++] = linux_futex_table[i].tid;
        linux_futex_table[i].used = 0;
        linux_futex_table[i].group_id = 0;
        linux_futex_table[i].tid = 0;
        linux_futex_table[i].uaddr = 0;
        linux_futex_table[i].deadline = 0;
        linux_futex_table[i].bitset = 0;
        linux_futex_table[i].pi = 0;
    }
    return (int)taken;
}

int linux_futex_forget_group(uint32_t group_id) {
    int removed = 0;

    if (group_id == 0) return 0;
    for (uint32_t i = 0; i < LINUX_FUTEX_WAITERS; i++) {
        if (!linux_futex_table[i].used) continue;
        if (linux_futex_table[i].group_id != group_id) continue;
        linux_futex_table[i].used = 0;
        linux_futex_table[i].group_id = 0;
        linux_futex_table[i].tid = 0;
        linux_futex_table[i].uaddr = 0;
        linux_futex_table[i].deadline = 0;
        linux_futex_table[i].bitset = 0;
        linux_futex_table[i].pi = 0;
        removed++;
    }
    return removed;
}

int linux_futex_pending(uint32_t group_id, uint64_t uaddr) {
    int n = 0;

    if (group_id == 0) return 0;
    for (uint32_t i = 0; i < LINUX_FUTEX_WAITERS; i++) {
        if (!linux_futex_table[i].used) continue;
        if (linux_futex_table[i].group_id != group_id) continue;
        if (linux_futex_table[i].uaddr != uaddr) continue;
        n++;
    }
    return n;
}

int linux_futex_waiter_info(uint32_t tid, struct LinuxFutexWaitInfo* out) {
    if (!out || tid == 0) return 0;
    for (uint32_t i = 0; i < LINUX_FUTEX_WAITERS; i++) {
        if (!linux_futex_table[i].used) continue;
        if (linux_futex_table[i].tid != tid) continue;
        out->group_id = linux_futex_table[i].group_id;
        out->tid      = linux_futex_table[i].tid;
        out->uaddr    = linux_futex_table[i].uaddr;
        out->deadline = linux_futex_table[i].deadline;
        out->bitset   = linux_futex_table[i].bitset;
        out->pi       = linux_futex_table[i].pi;
        return 1;
    }
    return 0;
}

uint32_t linux_futex_free_slots(void) {
    uint32_t n = 0;
    for (uint32_t i = 0; i < LINUX_FUTEX_WAITERS; i++)
        if (!linux_futex_table[i].used) n++;
    return n;
}
