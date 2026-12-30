/* e7_futex_probe.S — E7 TG-1 increment I3's native futex probe.
 *
 * Freestanding, one .text section, _start at file offset 0 (the flat mapper
 * enters at image_entry = 0, like e7_thread_probe.S).
 *
 * The probe exercises G1.4 on a real boot:
 *   - brk(0)/brk(base+0x2000) maps the shared word page and the child's stack;
 *   - clone(56) with Go's thread shape creates one sibling in the group;
 *   - the parent FUTEX_WAIT_PRIVATE (202, op 128) on a zero word parks;
 *   - the child sets the word and FUTEX_WAKE_PRIVATE (129) returns 1, so the
 *     parent's wait returns 0 — a real block, not a busy loop;
 *   - the parent's second wait on a word nobody writes, with a 20 ms relative
 *     timespec, returns -ETIMEDOUT (110) through the timer tick;
 *   - increment 51: WAIT_BITSET rejects bitset 0 (EINVAL), an absolute
 *     monotonic past timeout and a CLOCK_REALTIME past timeout both return
 *     ETIMEDOUT without parking; then a FUTEX_WAIT_BITSET_PRIVATE (bitset
 *     0x2) parks while the child's mismatched WAKE_BITSET_PRIVATE (bitset
 *     0x1) returns 0, and the matching WAKE_BITSET_PRIVATE (bitset 0x2)
 *     returns 1 and wakes the parent with 0;
 *   - the child observes the parent's stop flag and exit(60)s; the parent's
 *     exit_group(231) tears the group down once.
 *
 * ─── Why the child loops ──────────────────────────────────────────────────
 * A single set-then-wake would be racy: the timer can preempt the parent
 * between clone's return and its first futex_wait, letting the child's wake
 * run with no waiter. So the child is a WAKER LOOP (set gate, wake, reset,
 * short delay) and the parent retries an EAGAIN wait. Every round where the
 * parent is parked produces a real wake=1; a round that misses is harmless
 * because the parent's value re-check answers EAGAIN and it waits again. The
 * parent is parked most of the time, which is also what lets the timeout
 * phase block: the child stays runnable throughout.
 *
 * The child makes NO forwarded syscall: gettid/futex/exit are kernel-local,
 * and v1's channel owner is the group leader, so a child's write would park
 * it and wake the leader. All child-to-parent evidence travels through the
 * group's shared page.
 *
 * ─── Why these waits are not spin counts (2026-12-01) ─────────────────────
 * A spin count's length is the machine's, not the exchange's: the same
 * 0x2000000 iterations are ~5 timer ticks under `-accel kvm` and ~225 under
 * `-accel tcg`, so one constant meant "nearly give up at once" on one
 * accelerator and "wait several seconds" on the other, and a machine faster
 * or slower than the one the constant was tuned on could turn a working
 * exchange into E7FX-FAIL. So neither wait below carries a deadline that the
 * fixture invented:
 *   - the parent's waits for the child's published woke and seen words have
 *     NO iteration deadline. tests/linux_futex_probe_check.sh polls 300 s for
 *     E7FX-OK and then kills the VM, so an exchange that truly stalls is that
 *     named failure, not a verdict from a count;
 *   - the post-exchange settle is a 100 ms relative FUTEX_WAIT (a wall-clock
 *     grace the timer tick services at the same length under either
 *     accelerator) instead of a 0x4000000 spin.
 * E7FX-FAIL therefore means a refusal or a mismatch — clone refused, a wrong
 * gettid, a wait that did not return 0, a timeout that was not ETIMEDOUT —
 * never "this machine is not the one the constant was tuned for".
 *
 * Serial markers (the positive evidence):
 *   E7FX-START        the program ran and cloned
 *   E7FX-WAIT-OK      the parent's wait returned 0 with a published wake=1
 *   E7FX-TIMEOUT-OK   the parent's relative timeout returned ETIMEDOUT
 *   E7FX-BITSET-TIMEOUT-OK  WAIT_BITSET's EINVAL and past-absolute checks passed
 *   E7FX-BITSET-OK    WAIT_BITSET parked, mismatch wake returned 0, matching woke it
 *   E7FX-REQUEUE-OK   CMP_REQUEUE mismatch EAGAIN, a parked waiter requeued and woken
 *   E7FX-WAKE-OP-OK   WAKE_OP woke a parked waiter and updated the second word
 *   E7FX-PI-OK        LOCK_PI/UNLOCK_PI/TRYLOCK_PI acquired, blocked, handed off
 *   E7FX-OWNER-DIED-OK  a dying PI owner handed the word to its waiter with OWNER_DIED
 *   E7FX-GETFS-OK     arch_prctl(ARCH_GET_FS) returned the set base and refused NULL
 *   E7FX-WINSZ-OK     ioctl(TIOCGWINSZ) returned a zeroed winsize and refused an unserved request
 *   E7FX-OK           the whole exchange completed
 * Any failure prints E7FX-FAIL and hangs; tests/linux_futex_probe_check.sh
 * asserts the positives, the absence of the failure, one clone line, a parked
 * wait, a woken=1 line, the child's thread exit and exactly one group
 * teardown for this probe's group.
 *
 * Build (build_futex_probe.sh; the committed .flat is its byte-exact output):
 *   gcc -nostdlib -static -no-pie -Wl,-Ttext=0x1000 -Wl,-e,_start \
 *       -o /tmp/e7_futex_probe.elf e7_futex_probe.S
 *   objcopy -O binary -j .text /tmp/e7_futex_probe.elf e7_futex_probe.flat
 *
 * Shared page layout (base in r12):
 *   0x00 u32 gate        child: 1 before each wake, 0 after
 *   0x04 u32 woke        child: 1 once a wake returned 1
 *   0x08 u32 stop        parent: 1 when the exchange is done
 *   0x0c u32 seen        child: 1 after it observes stop
 *   0x10 u32 wait_ret    parent: phase-1 futex_wait result (debug)
 *   0x18 u64 child_tid   child: its own gettid (the shared write)
 *   0x20 u32 gate2       the never-written word the timeout waits on
 *   0x28 timespec        {sec = 0, nsec = 20000000}: 20 ms = 2 ticks, for
 *                        phase 2; the settle below rewrites nsec to 100 ms
 *   0x38 u64 rounds      child: per-round delay counter
 *   0x40 u32 bs_start    parent: 1 requests the child's bitset wake phase
 *   0x44 u32 bs_done     child: 1 after the round that woke (or failed)
 *   0x48 u32 bs_bad      child: 1 when a wake returned an unexpected value
 *   0x4c u32 bs_mismatch_ret  child: result of the mismatched-bitset wake
 *   0x50 u32 bs_woke     child: 1 when the matching bitset wake returned 1
 *   0x54 u32 bs_word     never-written word the bitset wait parks on
 *   0x58 timespec        scratch {sec, nsec} for the absolute-past checks
 *   0x68 u32 rq_start    parent: 1 requests the child's requeue phase
 *   0x6c u32 rq_src      requeue source word the child waits on
 *   0x70 u32 rq_dst      requeue destination word
 *   0x74 u32 rq_done     child: 1 after the requeued wait returned 0
 *   0x78 u32 wo_start    parent: 1 requests the child's WAKE_OP phase
 *   0x7c u32 wo_src      WAKE_OP's first wake word the child waits on
 *   0x80 u32 wo_dst      WAKE_OP's read-modify-write second word
 *   0x84 u32 wo_done     child: 1 after the WAKE_OP woke its wait
 *   0x88 u32 pi_start    parent: 1 requests the child's PI phase
 *   0x8c u32 pi_ready    child: 1 before it calls LOCK_PI on pi_word
 *   0x90 u32 pi_done     child: 1 after lock+unlock succeed, 2 on a bad result
 *   0x94 u32 pi_word     the PI futex word: owner TID + WAITERS bit
 *   0x98 u32 od_start    parent: 1 requests the child's owner-death phase
 *   0x9c u32 od_ready    child: 1 after LOCK_PI, 2 on a bad result
 *   0xa0 u32 od_gate     unused gate word (kept for the old wait slot)
 *   0xa4 u32 od_word     the PI word whose owner (the child) dies
 */

    .text
    .globl _start
_start:
    /* G1.1: the start marker before any thread work. */
    lea     .Lstart(%rip), %rsi
    mov     $1, %edi
    mov     $.Lstart_end-.Lstart, %edx
    mov     $1, %eax
    syscall

    /* Two pages: the shared words, then the child's user stack. */
    xor     %rdi, %rdi
    mov     $12, %eax                 /* brk(0) */
    syscall
    test    %rax, %rax
    jz      .Lfail
    test    $0xfff, %rax
    jnz     .Lfail
    mov     %rax, %r12                /* r12 = heap base */
    lea     0x2000(%r12), %r13
    mov     %r13, %rdi
    mov     $12, %eax                 /* brk(base + 0x2000) */
    syscall
    cmp     %r13, %rax
    jne     .Lfail

    /* clone(flags, child_stack, 0, 0, tls): the measured Go shape. */
    mov     $0x000D0F00, %edi
    lea     0x2000(%r12), %rsi
    xor     %edx, %edx
    xor     %r10d, %r10d
    lea     _start(%rip), %r8
    mov     $56, %eax
    syscall
    test    %rax, %rax
    js      .Lfail                    /* clone refused */
    jz      .Lchild                   /* child's clone return is 0 */

    /* ── parent ──────────────────────────────────────────────────────── */
    mov     %rax, %r14                /* r14 = child tid from clone */
    xor     %r15d, %r15d              /* r15 = wait attempts */
.Lwait_retry:
    mov     %r12, %rdi                /* uaddr = gate */
    mov     $128, %esi                /* FUTEX_WAIT_PRIVATE */
    xor     %edx, %edx                /* expected value 0 */
    xor     %r10d, %r10d              /* no timeout */
    mov     $202, %eax
    syscall
    test    %rax, %rax
    jz      .Lwaited                  /* 0: the child's wake reached us */
    cmp     $-11, %rax                /* EAGAIN: the gate changed first */
    jne     .Lfail
    inc     %r15
    cmp     $1000000, %r15
    jb      .Lwait_retry
    jmp     .Lfail

.Lwaited:
    movl    %eax, 0x10(%r12)          /* wait_ret, for the log's truth */

    /* The waker publishes woke=1 after its wake returns, even if the timer
     * preempted it at the syscall. No iteration deadline: the store is the
     * event, and the harness bounds the boot (see the header). */
.Lwoke_wait:
    cmpl    $1, 4(%r12)
    jne     .Lwoke_wait
.Lwoke_ok:
    mov     0x18(%r12), %rbx          /* child-published gettid */
    cmp     %r14, %rbx                /* equals the clone's return tid */
    jne     .Lfail

    lea     .Lwait_ok(%rip), %rsi
    mov     $1, %edi
    mov     $.Lwait_ok_end-.Lwait_ok, %edx
    mov     $1, %eax
    syscall

    /* Phase 2: a relative timeout on a word nobody writes. The child keeps
     * running, so the parent may park; the timer tick must resume it. */
    movq    $0, 0x28(%r12)            /* ts.tv_sec  = 0 */
    movq    $20000000, 0x30(%r12)     /* ts.tv_nsec = 20 ms */
    lea     0x20(%r12), %rdi          /* uaddr = gate2 (stays 0) */
    mov     $128, %esi
    xor     %edx, %edx
    lea     0x28(%r12), %r10
    mov     $202, %eax
    syscall
    cmp     $-110, %rax               /* -ETIMEDOUT */
    jne     .Lfail

    lea     .Ltimeout_ok(%rip), %rsi
    mov     $1, %edi
    mov     $.Ltimeout_ok_end-.Ltimeout_ok, %edx
    mov     $1, %eax
    syscall

    /* ── Phase 3 (increment 51): WAIT_BITSET/WAKE_BITSET ───────────────
     * Each check below uses bs_word (0x54), which stays 0. */
    /* 3a: bitset 0 is EINVAL, even with an already-past timeout. */
    movq    $0, 0x58(%r12)
    movq    $1, 0x60(%r12)            /* absolute {0, 1} == past */
    lea     0x54(%r12), %rdi
    mov     $137, %esi                /* WAIT_BITSET_PRIVATE */
    xor     %edx, %edx
    lea     0x58(%r12), %r10
    xor     %r8d, %r8d
    xor     %r9d, %r9d                /* bitset 0 */
    mov     $202, %eax
    syscall
    cmp     $-22, %rax                /* -EINVAL */
    jne     .Lfail

    /* 3b: absolute CLOCK_MONOTONIC {0, 1} is already past: ETIMEDOUT. */
    lea     0x54(%r12), %rdi
    mov     $137, %esi
    xor     %edx, %edx
    lea     0x58(%r12), %r10
    xor     %r8d, %r8d
    mov     $1, %r9d
    mov     $202, %eax
    syscall
    cmp     $-110, %rax               /* -ETIMEDOUT */
    jne     .Lfail

    /* 3c: CLOCK_REALTIME before the gate epoch is also already past. */
    movq    $1767743999, 0x58(%r12)   /* GATE_EPOCH_SECS - 1 */
    movq    $0, 0x60(%r12)
    lea     0x54(%r12), %rdi
    mov     $393, %esi                /* WAIT_BITSET_PRIVATE|CLOCK_REALTIME */
    xor     %edx, %edx
    lea     0x58(%r12), %r10
    xor     %r8d, %r8d
    mov     $1, %r9d
    mov     $202, %eax
    syscall
    cmp     $-110, %rax
    jne     .Lfail

    lea     .Lbs_timeout_ok(%rip), %rsi
    mov     $1, %edi
    mov     $.Lbs_timeout_ok_end-.Lbs_timeout_ok, %edx
    mov     $1, %eax
    syscall

    /* 3d: park on WAIT_BITSET_PRIVATE bitset 0x2 with no timeout. The
     * child's mismatched bitset 0x1 wake must return 0 and leave the parent
     * parked; its matching bitset 0x2 wake returns 1 and resumes the parent
     * with 0. The shared handshake records both results before the parent
     * reads them. */
    movl    $1, 0x40(%r12)            /* bs_start = 1 */
.Lbswait_retry:
    lea     0x54(%r12), %rdi
    mov     $137, %esi                /* WAIT_BITSET_PRIVATE */
    xor     %edx, %edx                /* expected 0 */
    xor     %r10d, %r10d              /* no timeout */
    xor     %r8d, %r8d
    mov     $2, %r9d                  /* bitset 0x2 */
    mov     $202, %eax
    syscall
    test    %rax, %rax
    jz      .Lbs_woke
    cmp     $-11, %rax                /* EAGAIN: retry */
    jne     .Lfail
    jmp     .Lbswait_retry
.Lbs_woke:
.Lbs_done_wait:
    cmpl    $1, 0x44(%r12)            /* bs_done? */
    jne     .Lbs_done_wait
    cmpl    $0, 0x48(%r12)            /* no unexpected wake result */
    jne     .Lfail
    cmpl    $0, 0x4c(%r12)            /* mismatch wake returned 0 */
    jne     .Lfail
    cmpl    $1, 0x50(%r12)            /* matching wake returned 1 */
    jne     .Lfail
    movl    $0, 0x40(%r12)            /* release the child */

    lea     .Lbitset_ok(%rip), %rsi
    mov     $1, %edi
    mov     $.Lbitset_ok_end-.Lbitset_ok, %edx
    mov     $1, %eax
    syscall

    /* ── Phase 4 (increment 55): REQUEUE/CMP_REQUEUE ─────────────────── */
    movl    $1, 0x68(%r12)            /* rq_start = 1 */
    /* CMP_REQUEUE_PRIVATE(0x6c -> 0x70) with expected word 1 on a word that
     * is 0 must answer -EAGAIN before waking or moving anyone. */
    lea     0x6c(%r12), %rdi
    mov     $132, %esi                /* CMP_REQUEUE_PRIVATE */
    mov     $1, %edx                  /* expected value 1 (word is 0) */
    xor     %r10d, %r10d              /* nr_wake 0 */
    lea     0x70(%r12), %r8           /* uaddr2 */
    mov     $1, %r9d                  /* nr_requeue 1 */
    mov     $202, %eax
    syscall
    cmp     $-11, %rax                /* -EAGAIN */
    jne     .Lfail
.Lrq_retry:
    /* CMP_REQUEUE_PRIVATE(expected 0, nr_wake 0, nr_requeue 1): returns 1
     * once the child is parked on 0x6c and has been moved to 0x70. */
    lea     0x6c(%r12), %rdi
    mov     $132, %esi
    xor     %edx, %edx
    xor     %r10d, %r10d
    lea     0x70(%r12), %r8
    mov     $1, %r9d
    mov     $202, %eax
    syscall
    cmp     $1, %rax
    je      .Lrq_requeued
    test    %rax, %rax
    jz      .Lrq_retry
    jmp     .Lfail
.Lrq_requeued:
    /* Wake the requeued waiter on the DESTINATION word: it must return 1. */
    lea     0x70(%r12), %rdi
    mov     $129, %esi                /* WAKE_PRIVATE */
    mov     $1, %edx
    mov     $202, %eax
    syscall
    cmp     $1, %rax
    jne     .Lfail
.Lrq_done_wait:
    cmpl    $1, 0x74(%r12)            /* rq_done? */
    jne     .Lrq_done_wait
    /* FUTEX_REQUEUE_PRIVATE (3) on an empty word with 0/0 returns 0. */
    lea     0x70(%r12), %rdi
    mov     $131, %esi                /* REQUEUE_PRIVATE */
    xor     %edx, %edx                /* nr_wake 0 */
    xor     %r10d, %r10d              /* nr_requeue 0 */
    lea     0x6c(%r12), %r8
    mov     $202, %eax
    syscall
    test    %rax, %rax
    jnz     .Lfail
    movl    $0, 0x68(%r12)            /* release the child */
    lea     .Lrequeue_ok(%rip), %rsi
    mov     $1, %edi
    mov     $.Lrequeue_ok_end-.Lrequeue_ok, %edx
    mov     $1, %eax
    syscall

    /* ── Phase 5 (increment 56): WAKE_OP ──────────────────────────────── */
    movl    $0, 0x7c(%r12)            /* wo_src = 0 */
    movl    $10, 0x80(%r12)           /* wo_dst = 10 */
    movl    $0, 0x84(%r12)            /* wo_done = 0 */
    movl    $1, 0x78(%r12)            /* wo_start = 1 */
.Lwo_retry:
    /* WAKE_OP_PRIVATE: atomic ADD 1 on wo_dst, wake up to 1 waiter on
     * wo_src, and up to nr_wake2=0 on wo_dst. Retry until the child's park
     * is found; each attempt advances wo_dst by one. */
    lea     0x7c(%r12), %rdi
    mov     $133, %esi                /* WAKE_OP_PRIVATE */
    mov     $1, %edx                  /* nr_wake on wo_src */
    xor     %r10d, %r10d              /* nr_wake2 */
    lea     0x80(%r12), %r8           /* uaddr2 = wo_dst */
    mov     $0x10001000, %r9d         /* ADD 1, CMP_EQ 0 */
    mov     $202, %eax
    syscall
    cmp     $1, %rax
    je      .Lwo_woken
    test    %rax, %rax
    jz      .Lwo_retry
    jmp     .Lfail
.Lwo_woken:
    /* An empty-source WAKE_OP sets wo_dst to 77 (SET 77), wakes nobody. */
    lea     0x7c(%r12), %rdi
    mov     $133, %esi
    xor     %edx, %edx                /* nr_wake 0 */
    xor     %r10d, %r10d              /* nr_wake2 0 */
    lea     0x80(%r12), %r8
    mov     $0x0004D000, %r9d         /* SET 77, CMP_EQ 0 */
    mov     $202, %eax
    syscall
    test    %rax, %rax
    jnz     .Lfail
    cmpl    $77, 0x80(%r12)
    jne     .Lfail
.Lwo_done_wait:
    cmpl    $1, 0x84(%r12)
    jne     .Lwo_done_wait
    movl    $0, 0x78(%r12)            /* release the child */
    lea     .Lwakeop_ok(%rip), %rsi
    mov     $1, %edi
    mov     $.Lwakeop_ok_end-.Lwakeop_ok, %edx
    mov     $1, %eax
    syscall

    /* ── Phase 6 (increment 57): LOCK_PI / UNLOCK_PI / TRYLOCK_PI ────── */
    movl    $0, 0x88(%r12)            /* pi_start = 0 */
    movl    $0, 0x8c(%r12)            /* pi_ready = 0 */
    movl    $0, 0x90(%r12)            /* pi_done = 0 */
    movl    $0, 0x94(%r12)            /* pi_word = unlocked */
    lea     0x94(%r12), %rdi
    mov     $134, %esi                /* LOCK_PI_PRIVATE */
    xor     %edx, %edx
    xor     %r10d, %r10d
    xor     %r8d, %r8d
    xor     %r9d, %r9d
    mov     $202, %eax
    syscall
    test    %rax, %rax
    jnz     .Lfail
    cmpl    $0, 0x94(%r12)
    je      .Lfail                    /* owner TID must be in the word */
    /* Re-locking from the owner is EDEADLK (-35). */
    lea     0x94(%r12), %rdi
    mov     $134, %esi
    xor     %edx, %edx
    xor     %r10d, %r10d
    xor     %r8d, %r8d
    xor     %r9d, %r9d
    mov     $202, %eax
    syscall
    cmp     $-35, %rax
    jne     .Lfail
    movl    $1, 0x88(%r12)            /* ask the child to contend */
.Lpi_ready_wait:
    cmpl    $1, 0x8c(%r12)
    jne     .Lpi_ready_wait
    /* Let the child run and park in LOCK_PI: a 100 ms relative wait on the
     * never-written gate2 is a wall-clock grace, not a spin count. */
    movq    $100000000, 0x30(%r12)
    lea     0x20(%r12), %rdi
    mov     $128, %esi                /* WAIT_PRIVATE */
    xor     %edx, %edx
    lea     0x28(%r12), %r10
    mov     $202, %eax
    syscall
    lea     0x94(%r12), %rdi
    mov     $135, %esi                /* UNLOCK_PI_PRIVATE: hand off */
    xor     %edx, %edx
    xor     %r10d, %r10d
    xor     %r8d, %r8d
    xor     %r9d, %r9d
    mov     $202, %eax
    syscall
    test    %rax, %rax
    jnz     .Lfail
.Lpi_done_wait:
    cmpl    $1, 0x90(%r12)
    je      .Lpi_child_done
    cmpl    $2, 0x90(%r12)
    je      .Lfail
    jmp     .Lpi_done_wait
.Lpi_child_done:
    cmpl    $0, 0x94(%r12)
    jne     .Lfail                    /* the child unlocked the word */
    lea     0x94(%r12), %rdi
    mov     $136, %esi                /* TRYLOCK_PI_PRIVATE */
    xor     %edx, %edx
    xor     %r10d, %r10d
    xor     %r8d, %r8d
    xor     %r9d, %r9d
    mov     $202, %eax
    syscall
    test    %rax, %rax
    jnz     .Lfail
    cmpl    $0, 0x94(%r12)
    je      .Lfail
    lea     0x94(%r12), %rdi
    mov     $135, %esi                /* UNLOCK_PI_PRIVATE */
    xor     %edx, %edx
    xor     %r10d, %r10d
    xor     %r8d, %r8d
    xor     %r9d, %r9d
    mov     $202, %eax
    syscall
    test    %rax, %rax
    jnz     .Lfail
    movl    $0, 0x88(%r12)            /* release the child */
    lea     .Lpi_ok(%rip), %rsi
    mov     $1, %edi
    mov     $.Lpi_ok_end-.Lpi_ok, %edx
    mov     $1, %eax
    syscall

    /* ── Phase 7 (increment 58): PI owner-death handoff ──────────────── */
    movl    $0, 0x9c(%r12)            /* od_ready = 0 */
    movl    $0, 0xa0(%r12)            /* od_gate = 0 */
    movl    $0, 0xa4(%r12)            /* od_word = 0 */
    movl    $1, 0x98(%r12)            /* od_start = 1 */
.Lod_ready_wait:
    cmpl    $1, 0x9c(%r12)
    je      .Lod_ready
    cmpl    $2, 0x9c(%r12)
    je      .Lfail
    jmp     .Lod_ready_wait
.Lod_ready:
    /* The child owns od_word and waits for the kernel's FUTEX_WAITERS bit.
     * LOCK_PI_PRIVATE sets that bit and parks here; the child then exits(60),
     * and the exit glue hands od_word to this parked waiter with OWNER_DIED. */
    lea     0xa4(%r12), %rdi
    mov     $134, %esi                /* LOCK_PI_PRIVATE */
    xor     %edx, %edx
    xor     %r10d, %r10d
    xor     %r8d, %r8d
    xor     %r9d, %r9d
    mov     $202, %eax
    syscall
    test    %rax, %rax
    jnz     .Lfail
    movl    0xa4(%r12), %eax
    testl   $0x40000000, %eax         /* OWNER_DIED must be visible */
    jz      .Lfail
    andl    $0x3fffffff, %eax
    jz      .Lfail                    /* with this waiter as the new owner */
    lea     0xa4(%r12), %rdi
    mov     $135, %esi                /* UNLOCK_PI_PRIVATE */
    xor     %edx, %edx
    xor     %r10d, %r10d
    xor     %r8d, %r8d
    xor     %r9d, %r9d
    mov     $202, %eax
    syscall
    test    %rax, %rax
    jnz     .Lfail
    cmpl    $0, 0xa4(%r12)
    jne     .Lfail
    lea     .Lownerdied_ok(%rip), %rsi
    mov     $1, %edi
    mov     $.Lownerdied_ok_end-.Lownerdied_ok, %edx
    mov     $1, %eax
    syscall
    /* ── Phase 8 (increment 59): arch_prctl(ARCH_GET_FS) ─────────────── */
    mov     %r12, %rsi                /* set FS to this task's data base */
    mov     $0x1002, %edi             /* ARCH_SET_FS */
    mov     $158, %eax
    syscall
    test    %rax, %rax
    jnz     .Lfail
    sub     $16, %rsp
    movq    $0, (%rsp)
    lea     (%rsp), %rsi
    mov     $0x1003, %edi             /* ARCH_GET_FS */
    mov     $158, %eax
    syscall
    test    %rax, %rax
    jnz     .Lgetfs_bad
    mov     (%rsp), %rax
    cmp     %r12, %rax
    jne     .Lgetfs_bad
    xor     %esi, %esi                /* NULL pointer must be -EFAULT */
    mov     $0x1003, %edi
    mov     $158, %eax
    syscall
    cmp     $-14, %rax
    jne     .Lgetfs_bad
    add     $16, %rsp
    lea     .Lgetfs_ok(%rip), %rsi
    mov     $1, %edi
    mov     $.Lgetfs_ok_end-.Lgetfs_ok, %edx
    mov     $1, %eax
    syscall
    jmp     .Lgetfs_done
.Lgetfs_bad:
    add     $16, %rsp
    jmp     .Lfail
.Lgetfs_done:
    /* ── Phase 9 (increment 60): ioctl(TIOCGWINSZ) on the console ────── */
    sub     $16, %rsp
    movq    $-1, (%rsp)               /* sentinel: the kernel must write 0 */
    mov     $1, %edi                  /* console fd */
    mov     $0x5413, %esi             /* TIOCGWINSZ */
    lea     (%rsp), %rdx
    mov     $16, %eax                 /* ioctl */
    syscall
    test    %rax, %rax
    jnz     .Lwinsz_bad
    cmpq    $0, (%rsp)
    jne     .Lwinsz_bad
    mov     $1, %edi
    mov     $0x5402, %esi             /* unserved request: EINVAL */
    lea     (%rsp), %rdx
    mov     $16, %eax
    syscall
    cmp     $-22, %rax
    jne     .Lwinsz_bad
    add     $16, %rsp
    lea     .Lwinsz_ok(%rip), %rsi
    mov     $1, %edi
    mov     $.Lwinsz_ok_end-.Lwinsz_ok, %edx
    mov     $1, %eax
    syscall
    jmp     .Lwinsz_done
.Lwinsz_bad:
    add     $16, %rsp
    jmp     .Lfail
.Lwinsz_done:
    /* The child already exited: print the final marker and leave. */
    lea     .Lok(%rip), %rsi
    mov     $1, %edi
    mov     $.Lok_end-.Lok, %edx
    mov     $1, %eax
    syscall
    xor     %edi, %edi
    mov     $231, %eax                /* exit_group */
    syscall
    jmp     .Lhang

    /* Let the child observe the stop and take its thread-local exit before
     * exit_group reaps the group (so the live log shows both halves). */
    movl    $1, 8(%r12)               /* stop = 1 */
    /* Also unbounded, for the same reason: the child's observed-stop store
     * is the event, and the harness bounds the wait. */
.Lseen_wait:
    cmpl    $1, 0x0c(%r12)
    jne     .Lseen_wait
.Lseen_ok:
    /* The child's next instruction is exit(60). Let it take that exit before
     * exit_group reaps the group, so the live log shows both halves. A
     * wall-clock grace, not a spin: a 100 ms relative FUTEX_WAIT on gate2
     * (never written, still 0) parks the parent and the timer tick resumes it
     * with -ETIMEDOUT, which is the delay. A count's length is the machine's;
     * this one is 100 ms under `-accel kvm` and under `-accel tcg` alike. */
    movq    $100000000, 0x30(%r12)    /* ts.tv_nsec = 100 ms (tv_sec is 0) */
    lea     0x20(%r12), %rdi          /* uaddr = gate2, still 0 */
    mov     $128, %esi                /* FUTEX_WAIT_PRIVATE */
    xor     %edx, %edx                /* expected value 0 */
    lea     0x28(%r12), %r10          /* the timespec above */
    mov     $202, %eax
    syscall                           /* -ETIMEDOUT: the wait IS the grace */

    lea     .Lok(%rip), %rsi
    mov     $1, %edi
    mov     $.Lok_end-.Lok, %edx
    mov     $1, %eax
    syscall
    xor     %edi, %edi
    mov     $231, %eax                /* exit_group */
    syscall
    jmp     .Lhang

    /* ── child (rax == 0, every other GPR zero) ──────────────────────── */
.Lchild:
    /* The clone context carries rsi = the child stack (base+0x2000): the
     * heap base is one subtraction away. Do not brk(0): the parent already
     * grew the break past the base. */
    lea     -0x2000(%rsi), %r12

    mov     $186, %eax                /* gettid */
    syscall
    mov     %rax, 0x18(%r12)          /* the shared write the parent checks */

.Lloop:
    cmpl    $1, 8(%r12)               /* stop? */
    je      .Lchild_done
    cmpl    $1, 0x40(%r12)            /* bitset phase requested? */
    je      .Lbs_loop
    cmpl    $1, 0x68(%r12)            /* requeue phase requested? */
    je      .Lrq_loop
    cmpl    $1, 0x78(%r12)            /* WAKE_OP phase requested? */
    je      .Lwo_loop
    cmpl    $1, 0x88(%r12)            /* PI phase requested? */
    je      .Lpi_loop
    cmpl    $1, 0x98(%r12)            /* owner-death phase requested? */
    je      .Lod_loop

    movl    $1, (%r12)                /* gate = 1 */
    mov     %r12, %rdi
    mov     $129, %esi                /* FUTEX_WAKE_PRIVATE */
    mov     $1, %edx
    mov     $202, %eax
    syscall
    cmpq    $1, %rax
    jne     .Lchild_reset
    movl    $1, 4(%r12)               /* a real wake: publish it */

.Lchild_reset:
    movl    $0, (%r12)                /* reset for the next round */
    movq    $0, 0x38(%r12)
.Ldelay:
    incq    0x38(%r12)
    cmpq    $0x100000, 0x38(%r12)
    jb      .Ldelay
    jmp     .Lloop

    /* ── bitset wake phase (increment 51) ───────────────────────────────
     * Round: a mismatched bitset 0x1 wake must return 0 (the parent waits
     * with bitset 0x2); a matching bitset 0x2 wake returns 1 once the parent
     * is parked. A missed matching wake retries, the same waker-loop shape
     * as the gate phase. */
.Lbs_loop:
    lea     0x54(%r12), %rdi
    mov     $138, %esi                /* WAKE_BITSET_PRIVATE */
    mov     $1, %edx                  /* count */
    xor     %r10d, %r10d              /* timeout (ignored) */
    xor     %r8d, %r8d                /* uaddr2 (ignored) */
    mov     $1, %r9d                  /* mismatched bitset 0x1 */
    mov     $202, %eax
    syscall
    movl    %eax, 0x4c(%r12)          /* publish mismatch result */
    test    %eax, %eax
    jnz     .Lbs_bad                  /* any non-zero is a mismatch failure */

    lea     0x54(%r12), %rdi
    mov     $138, %esi
    mov     $1, %edx
    xor     %r10d, %r10d
    xor     %r8d, %r8d
    mov     $2, %r9d                  /* matching bitset 0x2 */
    mov     $202, %eax
    syscall
    cmpl    $1, %eax
    jne     .Lbs_delay                /* missed: parent not parked yet, retry */
    movl    $1, 0x50(%r12)            /* bs_woke = 1 */
    movl    $1, 0x44(%r12)            /* bs_done = 1 */
    jmp     .Lbs_hold
.Lbs_bad:
    movl    $1, 0x48(%r12)            /* bs_bad = 1 */
    movl    $1, 0x44(%r12)            /* bs_done = 1 */
.Lbs_hold:
    cmpl    $1, 0x40(%r12)            /* wait for the parent to release */
    je      .Lbs_hold
    movl    $0, 0x44(%r12)
    movl    $0, 0x48(%r12)
    movl    $0, 0x4c(%r12)
    movl    $0, 0x50(%r12)
    jmp     .Lloop
.Lbs_delay:
    movq    $0, 0x38(%r12)
.Lbs_delay_loop:
    incq    0x38(%r12)
    cmpq    $0x100000, 0x38(%r12)
    jb      .Lbs_delay_loop
    jmp     .Lloop

    /* ── requeue phase (increment 55) ───────────────────────────────────
     * Park on rq_src (0x6c); the parent requeues this waiter to rq_dst
     * (0x70) and wakes it there, so the wait returns 0. */
.Lrq_loop:
    lea     0x6c(%r12), %rdi
    mov     $128, %esi                /* WAIT_PRIVATE */
    xor     %edx, %edx                /* expected 0 */
    xor     %r10d, %r10d              /* no timeout */
    mov     $202, %eax
    syscall
    test    %rax, %rax
    jnz     .Lloop                    /* EAGAIN: retry from the loop */
    movl    $1, 0x74(%r12)            /* rq_done = 1 */
.Lrq_hold:
    cmpl    $1, 0x68(%r12)
    je      .Lrq_hold
    movl    $0, 0x74(%r12)
    jmp     .Lloop

    /* ── WAKE_OP phase (increment 56) ─────────────────────────────────── */
.Lwo_loop:
    lea     0x7c(%r12), %rdi
    mov     $128, %esi                /* WAIT_PRIVATE */
    xor     %edx, %edx                /* expected 0 */
    xor     %r10d, %r10d              /* no timeout */
    mov     $202, %eax
    syscall
    test    %rax, %rax
    jnz     .Lloop                    /* EAGAIN: retry from the loop */
    movl    $1, 0x84(%r12)            /* wo_done = 1 */
.Lwo_hold:
    cmpl    $1, 0x78(%r12)
    je      .Lwo_hold
    movl    $0, 0x84(%r12)
    jmp     .Lloop

    /* ── PI phase (increment 57) ──────────────────────────────────────── */
.Lpi_loop:
    movl    $1, 0x8c(%r12)            /* pi_ready = 1 */
    lea     0x94(%r12), %rdi
    mov     $134, %esi                /* LOCK_PI_PRIVATE */
    xor     %edx, %edx
    xor     %r10d, %r10d
    xor     %r8d, %r8d
    xor     %r9d, %r9d
    mov     $202, %eax
    syscall
    test    %rax, %rax
    jz      .Lpi_locked
    movl    $2, 0x90(%r12)
    jmp     .Lpi_hold
.Lpi_locked:
    lea     0x94(%r12), %rdi
    mov     $135, %esi                /* UNLOCK_PI_PRIVATE */
    xor     %edx, %edx
    xor     %r10d, %r10d
    xor     %r8d, %r8d
    xor     %r9d, %r9d
    mov     $202, %eax
    syscall
    test    %rax, %rax
    jz      .Lpi_ok_child
    movl    $2, 0x90(%r12)
    jmp     .Lpi_hold
.Lpi_ok_child:
    movl    $1, 0x90(%r12)            /* pi_done = 1 */
.Lpi_hold:
    cmpl    $1, 0x88(%r12)
    je      .Lpi_hold
    movl    $0, 0x8c(%r12)
    movl    $0, 0x90(%r12)
    jmp     .Lloop

    /* ── PI owner-death phase (increment 58) ──────────────────────────── */
.Lod_loop:
    lea     0xa4(%r12), %rdi
    mov     $134, %esi                /* LOCK_PI_PRIVATE: child owns od_word */
    xor     %edx, %edx
    xor     %r10d, %r10d
    xor     %r8d, %r8d
    xor     %r9d, %r9d
    mov     $202, %eax
    syscall
    test    %rax, %rax
    jz      .Lod_locked
    movl    $2, 0x9c(%r12)
    jmp     .Lod_hold
.Lod_locked:
    movl    $1, 0x9c(%r12)            /* od_ready = 1 */
    /* Do not exit on a timer: wait until the parent's LOCK_PI has set the
     * kernel's FUTEX_WAITERS bit in od_word. On this single CPU the parent
     * cannot yield between setting that bit and parking, so seeing it here
     * proves a waiter is parked and makes the owner-death handoff certain. */
.Lod_wait_parked:
    movl    0xa4(%r12), %eax
    testl   $0x80000000, %eax         /* FUTEX_WAITERS must be visible */
    jz      .Lod_wait_parked
    xor     %edi, %edi
    mov     $60, %eax                 /* exit(60): thread-local death */
    syscall
.Lod_hold:
    cmpl    $1, 0x98(%r12)
    je      .Lod_hold
    jmp     .Lloop

.Lchild_done:
    movl    $1, 0x0c(%r12)            /* seen = 1 */
    xor     %edi, %edi
    mov     $60, %eax                 /* exit: thread-local */
    syscall
    jmp     .Lhang

.Lfail:
    lea     .Lfail_msg(%rip), %rsi
    mov     $1, %edi
    mov     $.Lfail_msg_end-.Lfail_msg, %edx
    mov     $1, %eax
    syscall
    /* Release this process slot: a failed probe that spins here holds a
     * PROC_MAX entry forever and blocks the later fault arms from spawning. */
    mov     $1, %edi
    mov     $231, %eax                /* exit_group(1) */
    syscall
.Lhang:
    jmp     .Lhang

.Lstart:
    .ascii  "E7FX-START\n"
.Lstart_end:
.Lwait_ok:
    .ascii  "E7FX-WAIT-OK\n"
.Lwait_ok_end:
.Ltimeout_ok:
    .ascii  "E7FX-TIMEOUT-OK\n"
.Ltimeout_ok_end:
.Lbs_timeout_ok:
    .ascii  "E7FX-BITSET-TIMEOUT-OK\n"
.Lbs_timeout_ok_end:
.Lbitset_ok:
    .ascii  "E7FX-BITSET-OK\n"
.Lbitset_ok_end:
.Lrequeue_ok:
    .ascii  "E7FX-REQUEUE-OK\n"
.Lrequeue_ok_end:
.Lwakeop_ok:
    .ascii  "E7FX-WAKE-OP-OK\n"
.Lwakeop_ok_end:
.Lpi_ok:
    .ascii  "E7FX-PI-OK\n"
.Lpi_ok_end:
.Lownerdied_ok:
    .ascii  "E7FX-OWNER-DIED-OK\n"
.Lownerdied_ok_end:
.Lgetfs_ok:
    .ascii  "E7FX-GETFS-OK\n"
.Lgetfs_ok_end:
.Lwinsz_ok:
    .ascii  "E7FX-WINSZ-OK\n"
.Lwinsz_ok_end:
.Lok:
    .ascii  "E7FX-OK\n"
.Lok_end:
.Lfail_msg:
    .ascii  "E7FX-FAIL\n"
.Lfail_msg_end:
