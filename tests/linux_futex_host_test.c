/*
 * linux_futex_host_test.c — E7 TG-1 increment I3: private futex wait/wake.
 *
 * What this proves without a boot, a descriptor or a page table:
 *   - the served op set is WAIT/WAKE and WAIT_BITSET/WAKE_BITSET with the
 *     optional PRIVATE bit (WAIT_BITSET also accepts CLOCK_REALTIME);
 *     requeue, PI commands and CLOCK_REALTIME on any other op are refused
 *     ENOSYS by name rather than degraded to a nearby op;
 *   - a relative timespec becomes an ABSOLUTE tick deadline, rounding UP
 *     (never early), clamping at a day, and refusing a bad nsec; an absolute
 *     WAIT_BITSET timespec is converted against the monotonic or realtime
 *     gate-epoch base with the same validation;
 *   - bitset waiters wake only when the wake bitset intersects their stored
 *     bitset, while WAIT/WAKE remain match-any;
 *   - a record is keyed by (group_id, uaddr): two processes that map the same
 *     virtual address never wake each other, and a wake takes at most the
 *     requested count;
 *   - enqueue refuses a full table without changing it, a duplicate tid
 *     replaces its record, and cancel removes exactly one tid;
 *   - expiry takes only finite waiters whose deadline has passed, never a
 *     forever waiter;
 *   - teardown's forget_group drops one group's records and nobody else's;
 *   - futex (202) is LSC_FUTEX in the real ABI table and its name is "futex".
 *
 * Build and run:
 *   gcc -std=c11 -Wall -Wextra -I . -I kernel \
 *       -o /tmp/linux_futex_host_test \
 *       tests/linux_futex_host_test.c kernel/linux_futex.c kernel/linux_abi.c
 *   /tmp/linux_futex_host_test
 *
 * The privileged halves live in process.c (the park/resume switch) and
 * syscall_dispatch.c (the ABI parse and the cr3 read); they are pinned by
 * their source guards and the live probe, not reachable here.
 */
#include <stdio.h>
#include <string.h>
#include <stdint.h>

#include "kernel/linux_futex.h"
#include "kernel/linux_abi.h"

static int checks_passed = 0;
static int checks_failed = 0;
#define CHECK(cond, msg) do { \
    if (!(cond)) { printf("FAIL: %s\n", msg); checks_failed++; } \
    else         { printf("ok:   %s\n", msg); checks_passed++; } \
} while (0)

#define TICK_NS 10000000ull   /* KERNEL_TICK_NS: 100 Hz */

int main(void) {
    printf("=== linux_futex: E7 TG-1 I3 private wait/wake state ===\n\n");

    linux_futex_init();

    /* ── 1. The op allowlist ─────────────────────────────────────────────── */
    {
        CHECK(linux_futex_op_supported(LINUX_FUTEX_OP_WAIT) == 0 &&
              linux_futex_op_supported(LINUX_FUTEX_OP_WAIT |
                                       LINUX_FUTEX_PRIVATE_FLAG) == 0 &&
              linux_futex_op_supported(LINUX_FUTEX_OP_WAKE) == 0 &&
              linux_futex_op_supported(LINUX_FUTEX_OP_WAKE |
                                       LINUX_FUTEX_PRIVATE_FLAG) == 0,
              "WAIT/WAKE, with or without PRIVATE, are the four served words (the census's 128/129 included)");
        CHECK(linux_futex_op_supported(LINUX_FUTEX_OP_WAIT_BITSET) == 0 &&
              linux_futex_op_supported(LINUX_FUTEX_OP_WAIT_BITSET |
                                       LINUX_FUTEX_PRIVATE_FLAG) == 0 &&
              linux_futex_op_supported(LINUX_FUTEX_OP_WAIT_BITSET |
                                       LINUX_FUTEX_CLOCK_REALTIME) == 0 &&
              linux_futex_op_supported(LINUX_FUTEX_OP_WAIT_BITSET |
                                       LINUX_FUTEX_PRIVATE_FLAG |
                                       LINUX_FUTEX_CLOCK_REALTIME) == 0,
              "WAIT_BITSET (9), private and/or CLOCK_REALTIME, is served");
        CHECK(linux_futex_op_supported(LINUX_FUTEX_OP_WAKE_BITSET) == 0 &&
              linux_futex_op_supported(LINUX_FUTEX_OP_WAKE_BITSET |
                                       LINUX_FUTEX_PRIVATE_FLAG) == 0,
              "WAKE_BITSET (10), with or without PRIVATE, is served");
        CHECK(linux_futex_op_supported(LINUX_FUTEX_OP_REQUEUE) == 0 &&
              linux_futex_op_supported(LINUX_FUTEX_OP_REQUEUE |
                                       LINUX_FUTEX_PRIVATE_FLAG) == 0 &&
              linux_futex_op_supported(LINUX_FUTEX_OP_CMP_REQUEUE) == 0 &&
              linux_futex_op_supported(LINUX_FUTEX_OP_CMP_REQUEUE |
                                       LINUX_FUTEX_PRIVATE_FLAG) == 0,
              "REQUEUE (3) and CMP_REQUEUE (4), with or without PRIVATE, are served");
        CHECK(linux_futex_op_supported(LINUX_FUTEX_OP_WAKE_OP) == 0 &&
              linux_futex_op_supported(LINUX_FUTEX_OP_WAKE_OP |
                                       LINUX_FUTEX_PRIVATE_FLAG) == 0,
              "WAKE_OP (5), with or without PRIVATE, is served");
        CHECK(linux_futex_op_supported(LINUX_FUTEX_OP_LOCK_PI) == 0 &&
              linux_futex_op_supported(LINUX_FUTEX_OP_LOCK_PI |
                                       LINUX_FUTEX_PRIVATE_FLAG) == 0 &&
              linux_futex_op_supported(LINUX_FUTEX_OP_UNLOCK_PI) == 0 &&
              linux_futex_op_supported(LINUX_FUTEX_OP_UNLOCK_PI |
                                       LINUX_FUTEX_PRIVATE_FLAG) == 0 &&
              linux_futex_op_supported(LINUX_FUTEX_OP_TRYLOCK_PI) == 0 &&
              linux_futex_op_supported(LINUX_FUTEX_OP_TRYLOCK_PI |
                                       LINUX_FUTEX_PRIVATE_FLAG) == 0,
              "LOCK_PI (6), UNLOCK_PI (7) and TRYLOCK_PI (8), plain or PRIVATE, are served");
        CHECK(linux_futex_op_supported(2) == -LINUX_ENOSYS &&
              linux_futex_op_supported(11) == -LINUX_ENOSYS &&
              linux_futex_op_supported(13) == -LINUX_ENOSYS,
              "FUTEX_FD, FUTEX_WAIT_REQUEUE_PI and LOCK_PI2 are refused ENOSYS by name");
        CHECK(linux_futex_op_supported(LINUX_FUTEX_OP_WAIT |
                                       LINUX_FUTEX_CLOCK_REALTIME) ==
              -LINUX_ENOSYS &&
              linux_futex_op_supported(LINUX_FUTEX_OP_WAKE_BITSET |
                                       LINUX_FUTEX_CLOCK_REALTIME) ==
              -LINUX_ENOSYS,
              "CLOCK_REALTIME is served only on WAIT_BITSET; every other op refuses it by name");
        CHECK(linux_futex_op_supported(0x40000000u) == -LINUX_ENOSYS,
              "an unknown high flag bit is refused, never masked off");
    }

    /* ── 2. Relative timespec -> absolute deadline ───────────────────────── */
    {
        uint64_t d = 0;
        CHECK(linux_futex_deadline(0, 0, 500, TICK_NS, &d) == 0 && d == 500,
              "a zero timespec yields zero ticks (the caller answers ETIMEDOUT without parking)");
        CHECK(linux_futex_deadline(0, 1, 500, TICK_NS, &d) == 0 && d == 501,
              "one nanosecond rounds UP to one tick (a wait never ends early)");
        CHECK(linux_futex_deadline(0, TICK_NS, 500, TICK_NS, &d) == 0 &&
              d == 501,
              "exactly one tick is one tick");
        CHECK(linux_futex_deadline(0, TICK_NS + 1, 500, TICK_NS, &d) == 0 &&
              d == 502,
              "one tick plus a nanosecond rounds up to two");
        CHECK(linux_futex_deadline(1, 0, 500, TICK_NS, &d) == 0 && d == 600,
              "one second is KERNEL_TICK_HZ ticks");
        CHECK(linux_futex_deadline(1000000000000ull, 0, 500, TICK_NS, &d) ==
              0 && d == 500 + LINUX_FUTEX_MAX_SECONDS * 100ull,
              "an absurd timeout clamps at the day bound instead of overflowing");
        CHECK(linux_futex_deadline(0, 1000000000ull, 500, TICK_NS, &d) ==
              -LINUX_EINVAL,
              "nsec >= 1e9 is Linux's EINVAL");
        CHECK(linux_futex_deadline(0, 0, 500, 0, &d) == -LINUX_EINVAL,
              "a zero tick interval is refused");
        CHECK(linux_futex_deadline(0, 0, 500, TICK_NS, 0) == -LINUX_EINVAL,
              "a NULL output is refused");
    }

    /* ── 2b. Absolute timespec (WAIT_BITSET) -> absolute deadline ────────── */
    {
        uint64_t d = 0;
        const uint64_t E = LINUX_FUTEX_GATE_EPOCH_SECS;
        CHECK(linux_futex_deadline_abs(5, 0, 500, TICK_NS, 0, &d) == 0 &&
              d == 500,
              "monotonic absolute 5 s is absolute tick 500 (not now + 500)");
        CHECK(linux_futex_deadline_abs(0, 1, 500, TICK_NS, 0, &d) == 0 &&
              d == 1,
              "monotonic absolute 1 ns rounds up to tick 1, already past at now=500");
        CHECK(linux_futex_deadline_abs(5, TICK_NS, 500, TICK_NS, 0, &d) == 0 &&
              d == 501,
              "monotonic absolute 5 s + 1 tick rounds up to 501");
        CHECK(linux_futex_deadline_abs(5, 1000000000ull, 500, TICK_NS, 0, &d) ==
              -LINUX_EINVAL,
              "absolute nsec >= 1e9 is refused EINVAL");
        CHECK(linux_futex_deadline_abs(E + 1, 0, 50, TICK_NS, 1, &d) == 0 &&
              d == 100,
              "realtime absolute gate epoch + 1 s is absolute tick 100");
        CHECK(linux_futex_deadline_abs(E - 1, 0, 50, TICK_NS, 1, &d) == 0 &&
              d == 0,
              "realtime absolute before the gate epoch is tick 0 (already past)");
        CHECK(linux_futex_deadline_abs(E, 0, 50, TICK_NS, 1, &d) == 0 && d == 0,
              "realtime absolute at the gate epoch is tick 0 (already past)");
        CHECK(linux_futex_deadline_abs(E + 1000000000000ull, 0, 50, TICK_NS, 1,
                                       &d) == 0 &&
              d == LINUX_FUTEX_MAX_SECONDS * 100ull,
              "an absurd realtime absolute clamps at the day bound");
        CHECK(linux_futex_deadline_abs(1, 0, 50, 0, 0, &d) == -LINUX_EINVAL &&
              linux_futex_deadline_abs(1, 0, 50, TICK_NS, 0, 0) == -LINUX_EINVAL,
              "absolute conversion refuses zero tick_ns and a NULL output");
    }

    /* ── 3. The key is (group_id, uaddr) ─────────────────────────────────── */
    {
        const uint64_t A = 0x0000700000000000ull;
        uint32_t tids[4];
        uint32_t got;

        linux_futex_init();
        CHECK(linux_futex_wait_enqueue(100, A, 101, 550) == 0,
              "a waiter enqueues under its group and address");
        CHECK(linux_futex_pending(100, A) == 1,
              "the record is visible on its own key");
        CHECK(linux_futex_wait_enqueue(200, A, 201, 550) == 0 &&
              linux_futex_pending(200, A) == 1,
              "another process may wait on the same virtual address independently");

        got = (uint32_t)linux_futex_wake_collect(100, A, 1, tids, 4);
        CHECK(got == 1 && tids[0] == 101,
              "a group's wake takes exactly that group's waiter");
        CHECK(linux_futex_pending(100, A) == 0 &&
              linux_futex_pending(200, A) == 1,
              "the other process's waiter is untouched — the key is not the bare address");

        got = (uint32_t)linux_futex_wake_collect(100, A, 1, tids, 4);
        CHECK(got == 0,
              "a wake with no waiter answers 0");

        /* At most `count`, and a different address never matches. */
        CHECK(linux_futex_wait_enqueue(100, A, 102, 550) == 0 &&
              linux_futex_wait_enqueue(100, A, 103, 550) == 0 &&
              linux_futex_wait_enqueue(100, A + 4, 104, 550) == 0,
              "three more waiters enqueue on two adjacent words");
        got = (uint32_t)linux_futex_wake_collect(100, A, 1, tids, 4);
        CHECK(got == 1 && linux_futex_pending(100, A) == 1 &&
              linux_futex_pending(100, A + 4) == 1,
              "a count of one wakes one waiter and leaves the address's other waiter parked");
        got = (uint32_t)linux_futex_wake_collect(100, A, 8, tids, 4);
        CHECK(got == 1 && linux_futex_pending(100, A) == 0 &&
              linux_futex_pending(100, A + 4) == 1,
              "a larger count drains the same word but not a neighbouring one");

        CHECK(linux_futex_wait_cancel(104) == 1 &&
              linux_futex_wait_cancel(104) == 0,
              "cancel removes one tid exactly once (the two at A were already woken)");
        CHECK(linux_futex_pending(200, A) == 1,
              "cancelling a tid leaves another group's waiter on the same address alone");
    }

    /* ── 3b. Bitset waiters wake only on an intersecting bitset ──────────── */
    {
        const uint64_t A = 0x0000700000000800ull;
        uint32_t tids[8];
        int got;
        struct LinuxFutexWaitInfo info;

        linux_futex_init();
        CHECK(linux_futex_wait_enqueue_bitset(600, A, 601, 0, 0x1) == 0 &&
              linux_futex_wait_enqueue_bitset(600, A, 602, 0, 0x2) == 0 &&
              linux_futex_wait_enqueue_bitset(600, A, 603, 0, 0x4) == 0,
              "three bitset waiters coexist on one key");
        CHECK(linux_futex_wake_collect_bitset(600, A, 8, 0x1, tids, 8) == 1 &&
              tids[0] == 601 && linux_futex_pending(600, A) == 2,
              "wake bitset 0x1 takes only the waiter whose bitset intersects it");
        CHECK(linux_futex_wake_collect_bitset(600, A, 8, 0x0, tids, 8) == 0 &&
              linux_futex_pending(600, A) == 2,
              "a zero wake bitset matches nobody");
        got = linux_futex_wake_collect_bitset(600, A, 8, 0x6, tids, 8);
        CHECK(got == 2 && tids[0] == 602 && tids[1] == 603 &&
              linux_futex_pending(600, A) == 0,
              "wake bitset 0x6 takes the two intersecting waiters");
        linux_futex_init();
        CHECK(linux_futex_wait_enqueue_bitset(600, A, 610, 0, 0x1) == 0 &&
              linux_futex_wait_enqueue(600, A, 611, 0) == 0 &&
              linux_futex_wait_enqueue_bitset(600, A, 612, 0, 0x2) == 0,
              "bitset waiters and a WAIT match-any waiter share one key");
        CHECK(linux_futex_wake_collect(600, A, 8, tids, 8) == 3 &&
              tids[0] == 610 && tids[1] == 611 && tids[2] == 612,
              "normal WAKE is match-any and takes WAIT_BITSET waiters too");
        linux_futex_init();
        CHECK(linux_futex_wait_enqueue(600, A, 620, 0) == 0 &&
              linux_futex_wake_collect_bitset(600, A, 8, 0x2, tids, 8) == 1 &&
              tids[0] == 620,
              "a bitset wake also intersects a WAIT match-any waiter");
        CHECK(linux_futex_wait_enqueue_bitset(600, A, 621, 0, 0) ==
              -LINUX_EINVAL,
              "enqueueing a zero bitset is refused EINVAL");
        CHECK(linux_futex_wait_enqueue_bitset(600, A, 622, 70, 0x10) == 0 &&
              linux_futex_waiter_info(622, &info) && info.bitset == 0x10,
              "waiter_info reports the stored bitset");
        CHECK(linux_futex_wake_collect_bitset(600, A, 1, 0x10, tids, 8) == 1 &&
              tids[0] == 622,
              "the stored bitset is the one the wake intersects");
    }

    /* ── 3c. REQUEUE/CMP_REQUEUE move waiters between two words ──────────── */
    {
        const uint64_t A = 0x0000700000002000ull;
        const uint64_t B = 0x0000700000002100ull;
        const uint64_t C = 0x0000700000002200ull;
        uint32_t tids[4];
        uint32_t requeued = 99;
        int got;

        linux_futex_init();
        CHECK(linux_futex_wait_enqueue(700, A, 701, 0) == 0 &&
              linux_futex_wait_enqueue(700, A, 702, 0) == 0 &&
              linux_futex_wait_enqueue(700, A, 703, 0) == 0 &&
              linux_futex_wait_enqueue(800, A, 801, 0) == 0,
              "three waiters on A and another group's waiter on the same address");
        got = linux_futex_requeue_collect(700, A, B, 1, 1, tids, 4, &requeued);
        CHECK(got == 1 && tids[0] == 701 && requeued == 1 &&
              linux_futex_pending(700, A) == 1 &&
              linux_futex_pending(700, B) == 1 &&
              linux_futex_pending(800, A) == 1,
              "REQUEUE wakes the oldest waiter and moves one remaining waiter to B, leaving another group untouched");
        got = linux_futex_requeue_collect(700, A, B, 0, 8, tids, 4, &requeued);
        CHECK(got == 0 && requeued == 1 &&
              linux_futex_pending(700, A) == 0 &&
              linux_futex_pending(700, B) == 2,
              "a second REQUEUE with nr_wake 0 moves the last source waiter");
        got = linux_futex_requeue_collect(700, A, B, 0, 0, tids, 4, &requeued);
        CHECK(got == 0 && requeued == 0 && linux_futex_pending(700, B) == 2,
              "nr_requeue 0 moves nobody and an empty source answers 0");
        CHECK(linux_futex_requeue_collect(700, B, C, 0, 1, tids, 4, NULL) ==
              -LINUX_EINVAL,
              "a NULL out_requeued is refused EINVAL");
        linux_futex_init();
        CHECK(linux_futex_wait_enqueue_bitset(900, A, 901, 0, 0x2) == 0 &&
              linux_futex_requeue_collect(900, A, B, 0, 1, tids, 4,
                                          &requeued) == 0 &&
              requeued == 1 && linux_futex_pending(900, B) == 1,
              "a bitset waiter moves to the new word");
        CHECK(linux_futex_wake_collect_bitset(900, B, 8, 0x1, tids, 4) == 0 &&
              linux_futex_wake_collect_bitset(900, B, 8, 0x2, tids, 4) == 1 &&
              tids[0] == 901,
              "the requeued waiter keeps its bitset: 0x1 does not wake it, 0x2 does");
    }

    /* ── 3d. WAKE_OP word arithmetic and comparison ──────────────────────── */
    {
        uint32_t w;
        int wake2 = 0;

        w = 10;
        CHECK(linux_futex_wake_op_word(&w, (LINUX_FUTEX_OP_ADD << 28) |
                                           (LINUX_FUTEX_OP_CMP_EQ << 24) |
                                           (1u << 12) | 10u, &wake2) == 0 &&
              w == 11 && wake2 == 1,
              "WAKE_OP ADD 1 turns 10 into 11 and CMP_EQ 10 matches on the old value");
        w = 6;
        CHECK(linux_futex_wake_op_word(&w, (LINUX_FUTEX_OP_OR << 28) |
                                           (LINUX_FUTEX_OP_CMP_NE << 24) |
                                           (3u << 12) | 7u, &wake2) == 0 &&
              w == 7 && wake2 == 1,
              "WAKE_OP OR 3 turns 6 into 7 and CMP_NE 7 compares the old value 6");
        w = 0xF;
        CHECK(linux_futex_wake_op_word(&w, (LINUX_FUTEX_OP_ANDN << 28) |
                                           (LINUX_FUTEX_OP_CMP_LT << 24) |
                                           (0xAu << 12) | 0x10u, &wake2) == 0 &&
              w == 0x5 && wake2 == 1,
              "WAKE_OP ANDN 0xa turns 0xf into 5 and CMP_LT 16 matches");
        w = 3;
        CHECK(linux_futex_wake_op_word(&w, (LINUX_FUTEX_OP_XOR << 28) |
                                           (LINUX_FUTEX_OP_CMP_GT << 24) |
                                           (3u << 12) | 2u, &wake2) == 0 &&
              w == 0 && wake2 == 1,
              "WAKE_OP XOR 3 turns 3 into 0 and CMP_GT 2 matches the old value");
        w = 5;
        CHECK(linux_futex_wake_op_word(&w, (LINUX_FUTEX_OP_CMP_GE << 24) |
                                           (77u << 12) | 5u, &wake2) == 0 &&
              w == 77 && wake2 == 1,
              "WAKE_OP SET 77 replaces 5 and CMP_GE 5 matches");
        w = 1;
        CHECK(linux_futex_wake_op_word(&w,
                                       ((LINUX_FUTEX_OP_ADD |
                                         LINUX_FUTEX_OP_OPARG_SHIFT) << 28) |
                                       (LINUX_FUTEX_OP_CMP_LE << 24) |
                                       (3u << 12) | 1u, &wake2) == 0 &&
              w == 9 && wake2 == 1,
              "WAKE_OP OPARG_SHIFT uses (1 << 3) and CMP_LE 1 matches the old value");
        w = 9;
        CHECK(linux_futex_wake_op_word(&w, (LINUX_FUTEX_OP_CMP_LT << 24) |
                                           (9u << 12) | 9u, &wake2) == 0 &&
              w == 9 && wake2 == 0,
              "WAKE_OP CMP_LT is false when the old value equals cmparg");
        w = 9;
        CHECK(linux_futex_wake_op_word(&w, (6u << 28) | (1u << 12), &wake2) ==
              -LINUX_EINVAL && w == 9,
              "an unknown WAKE_OP op is refused EINVAL and leaves the word unchanged");
        w = 9;
        CHECK(linux_futex_wake_op_word(&w, (1u << 28) | (6u << 24), &wake2) ==
              -LINUX_EINVAL && w == 9,
              "an unknown WAKE_OP comparison is refused EINVAL and leaves the word unchanged");
        w = 9;
        CHECK(linux_futex_wake_op_word(&w,
                                       ((LINUX_FUTEX_OP_ADD |
                                         LINUX_FUTEX_OP_OPARG_SHIFT) << 28) |
                                       (32u << 12), &wake2) == -LINUX_EINVAL &&
              w == 9,
              "WAKE_OP OPARG_SHIFT above 31 is refused EINVAL and leaves the word unchanged");
    }

    /* ── 3e. PI waiters: flagged, skipped by plain wake/requeue, handed off ─ */
    {
        const uint64_t A = 0x0000700000003000ull;
        const uint64_t B = 0x0000700000003100ull;
        uint32_t tids[4];
        uint32_t requeued = 99, tid = 0;
        struct LinuxFutexWaitInfo info;

        CHECK(LINUX_FUTEX_TID_MASK == 0x3FFFFFFFu &&
              LINUX_FUTEX_WAITERS_BIT == 0x80000000u &&
              LINUX_FUTEX_OWNER_DIED_BIT == 0x40000000u,
              "PI word masks leave 30 owner bits and keep WAITERS and OWNER_DIED separate");
        linux_futex_init();
        CHECK(linux_futex_pi_enqueue(950, A, 951, 0) == 0 &&
              linux_futex_waiter_info(951, &info) && info.pi == 1 &&
              info.bitset == LINUX_FUTEX_BITSET_MATCH_ANY &&
              linux_futex_pending(950, A) == 1,
              "a PI waiter is stored with pi=1 and match-any bitset");
        CHECK(linux_futex_wake_collect(950, A, 8, tids, 4) == 0 &&
              linux_futex_pending(950, A) == 1,
              "a plain wake skips a PI waiter");
        CHECK(linux_futex_wait_enqueue(950, A, 952, 0) == 0 &&
              linux_futex_requeue_collect(950, A, B, 0, 8, tids, 4,
                                          &requeued) == 0 &&
              requeued == 1 && linux_futex_pending(950, B) == 1 &&
              linux_futex_pending(950, A) == 1,
              "requeue moves the plain waiter and leaves the PI waiter on the source word");
        CHECK(linux_futex_pi_collect(950, A, &tid) == 1 && tid == 951 &&
              linux_futex_pending(950, A) == 0,
              "PI handoff takes the oldest PI waiter off its key");
        CHECK(linux_futex_pi_collect(950, A, &tid) == 0 &&
              linux_futex_pi_collect(950, A, NULL) == -LINUX_EINVAL,
              "PI handoff on an empty key answers 0 and a NULL out-tid is EINVAL");
        linux_futex_init();
        CHECK(linux_futex_pi_enqueue(960, A, 961, 50) == 0 &&
              linux_futex_expire(50, tids, 8) == 1 && tids[0] == 961 &&
              linux_futex_pending(960, A) == 0,
              "a finite PI waiter still expires at its deadline");
    }

    /* ── 4. Duplicate tid replaces, full table refuses ───────────────────── */
    {
        const uint64_t A = 0x0000700000001000ull;

        linux_futex_init();
        CHECK(linux_futex_wait_enqueue(300, A, 301, 700) == 0 &&
              linux_futex_wait_enqueue(300, A + 4, 301, 700) == 0,
              "re-enqueueing the same tid is accepted as an update");
        CHECK(linux_futex_pending(300, A) == 0 &&
              linux_futex_pending(300, A + 4) == 1,
              "the update moves the record instead of leaving a ghost");

        CHECK(linux_futex_wait_cancel(301) == 1,
              "the updated record can be cancelled");
        {
            int all = 1;
            for (uint32_t i = 0; i < LINUX_FUTEX_WAITERS; i++) {
                if (linux_futex_wait_enqueue(300, A + 8 + i * 8u,
                                             400u + i, 700) != 0)
                    all = 0;
            }
            CHECK(all, "the table fills to LINUX_FUTEX_WAITERS records");
        }
        CHECK(linux_futex_wait_enqueue(300, A + 0x100, 999, 700) ==
              -LINUX_ENOMEM,
              "one waiter past the cap is refused ENOMEM");
        CHECK(linux_futex_wait_cancel(400) == 1 &&
              linux_futex_wait_enqueue(300, A + 0x100, 999, 700) == 0,
              "a cancelled slot is reusable");
    }

    /* ── 5. Expiry: finite only, at the deadline, never forever ──────────── */
    {
        const uint64_t A = 0x0000700000002000ull;
        uint32_t tids[8];
        int got;

        linux_futex_init();
        CHECK(linux_futex_wait_enqueue(500, A, 501, 610) == 0 &&
              linux_futex_wait_enqueue(500, A, 502, 0) == 0,
              "a timed waiter and a forever waiter coexist");
        got = linux_futex_expire(609, tids, 8);
        CHECK(got == 0 && linux_futex_pending(500, A) == 2,
              "before the deadline nothing expires");
        got = linux_futex_expire(610, tids, 8);
        CHECK(got == 1 && tids[0] == 501,
              "at the deadline the timed waiter is taken");
        CHECK(linux_futex_pending(500, A) == 1,
              "the forever waiter is still parked (deadline 0 is not 0 ticks)");
        got = linux_futex_expire(100000, tids, 8);
        CHECK(got == 0 && linux_futex_pending(500, A) == 1,
              "no amount of time expires a forever waiter");

        CHECK(linux_futex_forget_group(500) == 1,
              "teardown's forget_group reports what it dropped");
        CHECK(linux_futex_pending(500, A) == 0,
              "and the group has no waiters afterwards");
        CHECK(linux_futex_forget_group(0) == 0 &&
              linux_futex_wait_enqueue(0, A, 1, 5) == -LINUX_EINVAL &&
              linux_futex_wait_enqueue(500, A, 0, 5) == -LINUX_EINVAL,
              "a zero group or tid is refused rather than aliased");
    }

    /* ── 6. The ABI row ──────────────────────────────────────────────────── */
    CHECK(linux_syscall_class(LINUX_FUTEX) == LSC_FUTEX,
          "futex (202) has the LSC_FUTEX class in the real ABI table");
    CHECK(strcmp(linux_syscall_class_name(LSC_FUTEX), "futex") == 0,
          "LSC_FUTEX's class name is \"futex\"");

    printf("\nlinux_futex_host_test: %d passed, %d failed\n",
           checks_passed, checks_failed);
    return checks_failed ? 1 : 0;
}
