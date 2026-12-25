/* e7_openat_probe.S — E7 TG-1 increment I4's native openat probe.
 *
 * Freestanding, one .text section, _start at file offset 0 (the flat mapper
 * enters at image_entry = 0, like e7_thread_probe.S).
 *
 * The probe exercises I4 on a real boot: the CLONED SIBLING — not the group
 * leader — forwards the syscall. That is the case the per-thread pair exists
 * for (E7 P1-A): the child's clone mints its OWN channel pair and the sidecar
 * registers it, so the child's request, its park and its reply all belong to
 * the child — nothing of the leader's is borrowed and nothing serializes on it.
 *
 *   - brk(0)/brk(base+0x2000) maps the shared word page and the child stack;
 *   - clone(56) with Go's thread shape creates one sibling (the group);
 *   - the parent does NOT forward anything; it watches the shared page;
 *     its wait has NO spin-count deadline (2026-12-01): the loop's rate is
 *     the machine's, not the exchange's. A 0x4000000 bound is ~450 ticks
 *     under `-accel tcg` but ~10 under `-accel kvm` — shorter than the
 *     child's first forwarded openat's round trip, so the parent printed
 *     E7OA-FAIL, and then its own E7OA-FAIL write could only land after the
 *     child's forward did, i.e. AFTER the openat succeeded. A bound in
 *     iterations cannot separate "the child is broken" from "this machine
 *     is slower/faster than the bound was calibrated for", so the wait is
 *     bounded by the harness instead (tests/linux_openat_probe_check.sh
 *     polls 300 s for E7OA-OK, then kills the VM): E7OA-FAIL now means a
 *     refusal or a mismatch, never "slower than the fixture's tuning";
 *   - the child gettid(186)s (kernel-local), then openat(257,
 *     AT_FDCWD, "/", O_RDONLY|O_DIRECTORY, 0) — a really forwarded, really
 *     measured path open. It publishes the fd and close(3)s it, a second
 *     forward from the same sibling, and publishes close's 0;
 *   - the post-exchange settle (2026-12-01) is a 100 ms relative FUTEX_WAIT
 *     on a word nobody writes, not a 0x2000000 spin: the spin's length is the
 *     machine's (~2 s under `-accel tcg`, ~50 ms under `-accel kvm`), so one
 *     constant paced a different machine every boot. The 100 ms is a clock the
 *     timer tick services at the same length under either accelerator, and it
 *     only has to outlast the child's exit(60), whose arrival the at_exit word
 *     already pins;
 *   - the child exit(60)s (thread-local); the parent's exit_group(231) tears
 *     the group down once.
 *
 * Both replies are applied to the child: open must return fd >= 3 and close
 * must return 0, so a wake delivered to the leader (or a reply applied to the
 * wrong descriptor) fails the probe.
 *
 * Serial markers (the positive evidence):
 *   E7OA-START      the program ran and cloned
 *   E7OA-OPEN-OK    the sibling's openat returned a real fd
 *   E7OA-CLOSE-OK   the sibling's close(that fd) returned 0
 *   E7OA-OK         the whole exchange completed
 * Any failure prints E7OA-FAIL and hangs; tests/linux_openat_probe_check.sh
 * asserts the positives, the absence of the failure, the sidecar's
 * `pair registered` line for the CHILD's TID (P1-A: the child forwarded on
 * its OWN pair, not the group's), the child's thread exit and exactly one
 * group teardown.
 *
 * Build (build_openat_probe.sh; the committed .flat is its byte-exact output):
 *   gcc -nostdlib -static -no-pie -Wl,-Ttext=0x1000 -Wl,-e,_start \
 *       -o /tmp/e7_openat_probe.elf e7_openat_probe.S
 *   objcopy -O binary -j .text /tmp/e7_openat_probe.elf e7_openat_probe.flat
 *
 * Shared page layout (base in r12):
 *   0x00 u32 done        child: 1 both syscalls returned, 2 openat failed,
 *                        3 close failed
 *   0x08 u64 fd          child: openat's return (signed)
 *   0x10 u64 close_ret   child: close's return (signed)
 *   0x18 u64 child_tid   child: its own gettid
 *   0x20 u64 settle      the settle's futex word: never written, stays 0
 *   0x28 u64 at_exit     child: 1 once its last forward is done, written
 *                        immediately before exit(60); the parent waits for
 *                        it so the settle below paces ONE syscall, not the
 *                        whole exchange
 *   0x30 timespec        the settle's {sec = 0, nsec = 100000000}
 */

    .text
    .globl _start
_start:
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
    movq    $0, 0x28(%r12)            /* the child's at_exit word, before it exists */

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

    /* ── parent: no forward at all, just watch the shared page ───────── */
    /* No spin-count deadline: see the header. The harness bounds this wait. */
    mov     %rax, %r14                /* r14 = child tid from clone */
.Lwait_done:
    movl    (%r12), %eax
    test    %eax, %eax
    jz      .Lwait_done

.Lcheck:
    cmpl    $1, %eax
    jne     .Lfail                    /* 2 = openat failed, 3 = close failed */
    mov     0x08(%r12), %rax
    cmp     $3, %rax                  /* a real fd, not 0/1/2 */
    jl      .Lfail
    mov     0x18(%r12), %rbx          /* child-published gettid */
    cmp     %r14, %rbx
    jne     .Lfail

    lea     .Lopen_ok(%rip), %rsi
    mov     $1, %edi
    mov     $.Lopen_ok_end-.Lopen_ok, %edx
    mov     $1, %eax
    syscall

    mov     0x10(%r12), %rax
    test    %rax, %rax
    jnz     .Lfail
    lea     .Lclose_ok(%rip), %rsi
    mov     $1, %edi
    mov     $.Lclose_ok_end-.Lclose_ok, %edx
    mov     $1, %eax
    syscall

    /* Let the child take its exit(60) before exit_group reaps the group (so
     * the live log shows both halves). 0x28 is written by the child once its
     * last forward has returned, so this wait covers one syscall and the
     * grace after it is not a deadline for the exchange. */
.Lsettle_ready:
    cmpq    $0, 0x28(%r12)
    je      .Lsettle_ready
    /* The grace is wall-clock: a 100 ms relative FUTEX_WAIT on 0x20 (never
     * written, still 0) parks the parent and the timer tick resumes it with
     * -ETIMEDOUT. Same length under `-accel kvm` and `-accel tcg`, unlike the
     * 0x2000000 spin this replaces, whose length was the machine's. */
    movq    $0, 0x20(%r12)
    movq    $0, 0x30(%r12)            /* ts.tv_sec  = 0 */
    movq    $100000000, 0x38(%r12)    /* ts.tv_nsec = 100 ms */
    lea     0x20(%r12), %rdi          /* uaddr: never written */
    mov     $128, %esi                /* FUTEX_WAIT_PRIVATE */
    xor     %edx, %edx                /* expected value 0 */
    lea     0x30(%r12), %r10          /* the timespec above */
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
    /* The clone context carries rsi = the child stack (base+0x2000). */
    lea     -0x2000(%rsi), %r12

    mov     $186, %eax                /* gettid */
    syscall
    mov     %rax, 0x18(%r12)

    /* openat(AT_FDCWD, "/", O_RDONLY|O_DIRECTORY, 0): the measured path
     * open, forwarded by the SIBLING. The path is in this image, so it is
     * mapped in the child's address space at the same RIP-relative offset. */
    mov     $257, %eax
    mov     $-100, %rdi               /* AT_FDCWD */
    lea     .Lroot(%rip), %rsi
    mov     $0x10000, %edx            /* O_DIRECTORY */
    xor     %r10d, %r10d              /* mode 0 (no O_CREAT) */
    syscall
    mov     %rax, 0x08(%r12)
    test    %rax, %rax
    js      .Lchild_open_fail

    mov     %rax, %rdi                /* close(that fd): the second forward */
    mov     $3, %eax
    syscall
    mov     %rax, 0x10(%r12)
    test    %rax, %rax
    jnz     .Lchild_close_fail

    movl    $1, (%r12)
    jmp     .Lchild_exit
.Lchild_open_fail:
    movl    $2, (%r12)
    jmp     .Lchild_exit
.Lchild_close_fail:
    movl    $3, (%r12)
.Lchild_exit:
    movq    $1, 0x28(%r12)            /* every forward is done: at exit */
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

.Lroot:
    .asciz  "/"
.Lstart:
    .ascii  "E7OA-START\n"
.Lstart_end:
.Lopen_ok:
    .ascii  "E7OA-OPEN-OK\n"
.Lopen_ok_end:
.Lclose_ok:
    .ascii  "E7OA-CLOSE-OK\n"
.Lclose_ok_end:
.Lok:
    .ascii  "E7OA-OK\n"
.Lok_end:
.Lfail_msg:
    .ascii  "E7OA-FAIL\n"
.Lfail_msg_end:
