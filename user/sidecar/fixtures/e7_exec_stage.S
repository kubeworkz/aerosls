/* e7_exec_stage.S — P1-E live execve probe, second stage ELF.
 *
 * ET_EXEC at 0x400000. At entry it reads the initial stack the kernel built:
 * argc must be 3, argv[1] "alpha", argv[2] "beta", and envp must contain
 * E7_EXEC_KEY=value42 and E7_EXEC_TWO=two. It prints E7EX-STAGE-OK and exits
 * with status 7, or prints E7EX-STAGE-BAD and exits with status 9.
 */
    .text
    .globl _start
_start:
    mov     (%rsp), %r12              /* argc */
    lea     8(%rsp), %r13             /* argv */
    lea     8(%r13,%r12,8), %r14      /* envp = argv + argc + 1 */

    cmp     $3, %r12
    jne     .Lbad
    mov     8(%r13), %rdi
    lea     .Lalpha(%rip), %rsi
    call    .Lstrcmp
    test    %eax, %eax
    jnz     .Lbad
    mov     16(%r13), %rdi
    lea     .Lbeta(%rip), %rsi
    call    .Lstrcmp
    test    %eax, %eax
    jnz     .Lbad

    /* [rsp]=read buf, [rsp+8]=sigset, [rsp+16..48)=old sigaction,
     * [rsp+48..56)=old mask. */
    sub     $80, %rsp

    /* read(3, rsp, 1) must return -EBADF: the O_CLOEXEC file closed. */
    mov     $0, %eax
    mov     $3, %edi
    mov     %rsp, %rsi
    mov     $1, %edx
    syscall
    cmp     $-9, %rax
    jne     .Lbad
    mov     $1, %eax
    mov     $1, %edi
    lea     .Lclo_ok(%rip), %rsi
    mov     $.Lclo_ok_len, %edx
    syscall

    /* rt_sigaction(SIGUSR1, NULL, oldact, 8) must report handler 0. */
    mov     $13, %eax
    mov     $10, %edi
    xor     %esi, %esi
    lea     16(%rsp), %rdx
    mov     $8, %r10d
    syscall
    test    %rax, %rax
    jnz     .Lbad
    mov     16(%rsp), %rax
    or      24(%rsp), %rax
    or      32(%rsp), %rax
    or      40(%rsp), %rax
    test    %rax, %rax
    jnz     .Lbad
    mov     $1, %eax
    mov     $1, %edi
    lea     .Lsig_ok(%rip), %rsi
    mov     $.Lsig_ok_len, %edx
    syscall

    /* rt_sigaction(SIGUSR2, NULL, oldact, 8) must report SIG_IGN (1). */
    mov     $13, %eax
    mov     $12, %edi
    xor     %esi, %esi
    lea     16(%rsp), %rdx
    mov     $8, %r10d
    syscall
    test    %rax, %rax
    jnz     .Lbad
    mov     16(%rsp), %rax
    cmp     $1, %rax
    jne     .Lbad
    mov     $1, %eax
    mov     $1, %edi
    lea     .Lign_ok(%rip), %rsi
    mov     $.Lign_ok_len, %edx
    syscall

    /* Query the mask with SIG_BLOCK and an empty set: bit 19 must still be
     * set. */
    movq    $0, 8(%rsp)
    mov     $14, %eax
    xor     %edi, %edi
    lea     8(%rsp), %rsi
    lea     48(%rsp), %rdx
    mov     $8, %r10d
    syscall
    test    %rax, %rax
    jnz     .Lbad
    testq   $524288, 48(%rsp)
    jz      .Lbad
    mov     $1, %eax
    mov     $1, %edi
    lea     .Lmask_ok(%rip), %rsi
    mov     $.Lmask_ok_len, %edx
    syscall

    /* Unblocking the pending default-stop SIGTSTP must be refused -ENOSYS:
     * a pending signal that did not survive exec would let this succeed. */
    movq    $524288, 8(%rsp)
    mov     $14, %eax
    mov     $1, %edi                  /* SIG_UNBLOCK */
    lea     8(%rsp), %rsi
    xor     %edx, %edx
    mov     $8, %r10d
    syscall
    cmp     $-38, %rax
    jne     .Lbad
    mov     $1, %eax
    mov     $1, %edi
    lea     .Lpend_ok(%rip), %rsi
    mov     $.Lpend_ok_len, %edx
    syscall

    xor     %ebx, %ebx                /* bit 0 key1, bit 1 key2 */
    mov     %r14, %r15
.Lenv:
    mov     (%r15), %rdi
    test    %rdi, %rdi
    jz      .Lenv_done
    lea     .Lenvkey(%rip), %rsi
    call    .Lstrcmp
    test    %eax, %eax
    jnz     .Lenv_two
    or      $1, %ebx
.Lenv_two:
    mov     (%r15), %rdi
    lea     .Lenvtwo(%rip), %rsi
    call    .Lstrcmp
    test    %eax, %eax
    jnz     .Lenv_next
    or      $2, %ebx
.Lenv_next:
    add     $8, %r15
    jmp     .Lenv

.Lenv_done:
    cmp     $3, %ebx
    jne     .Lbad
    mov     $1, %eax
    mov     $1, %edi
    lea     .Lok(%rip), %rsi
    mov     $.Lok_len, %edx
    syscall
    mov     $231, %eax                /* exit_group(7) */
    mov     $7, %edi
    syscall

.Lbad:
    mov     $1, %eax
    mov     $1, %edi
    lea     .Lbad_msg(%rip), %rsi
    mov     $.Lbad_msg_len, %edx
    syscall
    mov     $231, %eax
    mov     $9, %edi
    syscall

/* strcmp(rdi, rsi): eax = 0 equal, 1 different; preserves rbx/r12-r15. */
.Lstrcmp:
    movzbl  (%rdi), %eax
    movzbl  (%rsi), %edx
    cmp     %edx, %eax
    jne     .Lne
    test    %eax, %eax
    jz      .Leq
    inc     %rdi
    inc     %rsi
    jmp     .Lstrcmp
.Lne:
    mov     $1, %eax
    ret
.Leq:
    xor     %eax, %eax
    ret

.Lclo_ok:      .ascii "E7EX-CLOEXEC-OK\n"
.Lclo_ok_len   = . - .Lclo_ok
.Lsig_ok:      .ascii "E7EX-SIG-OK\n"
.Lsig_ok_len   = . - .Lsig_ok
.Lign_ok:      .ascii "E7EX-IGN-OK\n"
.Lign_ok_len   = . - .Lign_ok
.Lmask_ok:     .ascii "E7EX-MASK-OK\n"
.Lmask_ok_len  = . - .Lmask_ok
.Lpend_ok:     .ascii "E7EX-PEND-OK\n"
.Lpend_ok_len  = . - .Lpend_ok
.Lok:          .ascii "E7EX-STAGE-OK\n"
.Lok_len       = . - .Lok
.Lbad_msg:     .ascii "E7EX-STAGE-BAD\n"
.Lbad_msg_len  = . - .Lbad_msg
.Lalpha:       .asciz "alpha"
.Lbeta:        .asciz "beta"
.Lenvkey:      .asciz "E7_EXEC_KEY=value42"
.Lenvtwo:      .asciz "E7_EXEC_TWO=two"
