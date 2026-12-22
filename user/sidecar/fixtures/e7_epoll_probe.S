/* e7_epoll_probe.S — E7 increments 52-54: epoll eventfd source, blocking
 * wait, widened readiness (unix socketpair, pipe, nested epoll) and a
 * temporary epoll_pwait sigmask with restore.
 *
 * Markers:
 *   E7EP-START        the program ran
 *   E7EP-READY-OK     the ready event carried EPOLLIN and the data word
 *   E7EP-TIMEOUT-OK   the 20 ms empty epoll_pwait returned 0
 *   E7EP-SOCK-OK      the unix socketpair read end was ready in epoll
 *   E7EP-PIPE-OK      the pipe read end was ready in epoll
 *   E7EP-NEST-OK      the nested epoll instance reported the inner readiness
 *   E7EP-SIGMASK-OK   epoll_pwait sigmask: EINVAL size, timed wait, mask restored
 *   E7EP-OK           the exchange completed
 *   E7EP-FAIL         any check failed (must be absent)
 *
 * Build (build_epoll_probe.sh; the committed .flat is its byte-exact output).
 * Stack layout (160 bytes): 0x00 input epoll_event, 0x10 write value,
 * 0x20 output events (4*12), 0x50 read value, 0x60 socketpair fds,
 * 0x70 pipe fds, 0x80 scratch byte, 0x88 sigmask, 0x90 old mask.
 */
    .text
    .globl _start
_start:
    lea     .Lstart(%rip), %rsi
    mov     $1, %edi
    mov     $.Lstart_end-.Lstart, %edx
    mov     $1, %eax
    syscall

    sub     $160, %rsp

    /* epoll_create1(EPOLL_CLOEXEC=0x80000) */
    mov     $0x80000, %edi
    mov     $291, %eax
    syscall
    test    %rax, %rax
    js      .Lfail
    mov     %eax, %r12d

    /* eventfd2(0, EFD_CLOEXEC|EFD_NONBLOCK = 0x80800) */
    xor     %edi, %edi
    mov     $0x80800, %esi
    mov     $290, %eax
    syscall
    test    %rax, %rax
    js      .Lfail
    mov     %eax, %r13d

    /* write value 1 to the eventfd (counter becomes ready) */
    movq    $1, 0x10(%rsp)
    mov     %r13d, %edi
    lea     0x10(%rsp), %rsi
    mov     $8, %edx
    mov     $1, %eax
    syscall
    cmp     $8, %rax
    jne     .Lfail

    /* epoll_ctl(epfd, ADD=1, efd, event{EPOLLIN, data}) */
    movl    $1, 0x00(%rsp)
    movabs  $0x1122334455667788, %rax
    mov     %rax, 0x04(%rsp)
    mov     %r12d, %edi
    mov     $1, %esi
    mov     %r13d, %edx
    lea     0x00(%rsp), %r10
    mov     $233, %eax
    syscall
    test    %rax, %rax
    jnz     .Lfail

    /* epoll_pwait(epfd, out, 4, -1, NULL, 0): one ready event */
    mov     %r12d, %edi
    lea     0x20(%rsp), %rsi
    mov     $4, %edx
    mov     $-1, %r10
    xor     %r8d, %r8d
    xor     %r9d, %r9d
    mov     $281, %eax
    syscall
    cmp     $1, %rax
    jne     .Lfail
    testl   $1, 0x20(%rsp)
    jz      .Lfail
    movabs  $0x1122334455667788, %rax
    cmp     %rax, 0x24(%rsp)
    jne     .Lfail

    lea     .Lready(%rip), %rsi
    mov     $1, %edi
    mov     $.Lready_end-.Lready, %edx
    mov     $1, %eax
    syscall

    /* read(eventfd, &val, 8) drains to 1; the next read is -EAGAIN */
    mov     %r13d, %edi
    lea     0x50(%rsp), %rsi
    mov     $8, %edx
    xor     %eax, %eax
    syscall
    cmp     $8, %rax
    jne     .Lfail
    cmpq    $1, 0x50(%rsp)
    jne     .Lfail
    mov     %r13d, %edi
    lea     0x50(%rsp), %rsi
    mov     $8, %edx
    xor     %eax, %eax
    syscall
    cmp     $-11, %rax
    jne     .Lfail

    /* epoll_pwait with 20 ms timeout and an empty eventfd: parks, returns 0 */
    mov     %r12d, %edi
    lea     0x20(%rsp), %rsi
    mov     $4, %edx
    mov     $20, %r10
    xor     %r8d, %r8d
    xor     %r9d, %r9d
    mov     $281, %eax
    syscall
    test    %rax, %rax
    jnz     .Lfail

    lea     .Ltimeout(%rip), %rsi
    mov     $1, %edi
    mov     $.Ltimeout_end-.Ltimeout, %edx
    mov     $1, %eax
    syscall

    /* socketpair(AF_UNIX=1, SOCK_STREAM=1, 0, sv) */
    mov     $1, %edi
    mov     $1, %esi
    xor     %edx, %edx
    lea     0x60(%rsp), %r10
    mov     $53, %eax
    syscall
    test    %rax, %rax
    jnz     .Lfail

    /* write "Z" to sv[1], so sv[0] is readable */
    movb    $0x5A, 0x80(%rsp)
    mov     0x64(%rsp), %edi
    lea     0x80(%rsp), %rsi
    mov     $1, %edx
    mov     $1, %eax
    syscall
    cmp     $1, %rax
    jne     .Lfail

    /* epoll_ctl(epfd, ADD, sv[0], {EPOLLIN, data}) */
    movl    $1, 0x00(%rsp)
    movabs  $0xA1A2A3A4A5A6A7A8, %rax
    mov     %rax, 0x04(%rsp)
    mov     %r12d, %edi
    mov     $1, %esi
    mov     0x60(%rsp), %edx
    lea     0x00(%rsp), %r10
    mov     $233, %eax
    syscall
    test    %rax, %rax
    jnz     .Lfail

    /* epoll_pwait(epfd, out, 4, 0, NULL, 0): the unix socket is ready */
    mov     %r12d, %edi
    lea     0x20(%rsp), %rsi
    mov     $4, %edx
    xor     %r10d, %r10d
    xor     %r8d, %r8d
    xor     %r9d, %r9d
    mov     $281, %eax
    syscall
    cmp     $1, %rax
    jne     .Lfail
    testl   $1, 0x20(%rsp)
    jz      .Lfail
    movabs  $0xA1A2A3A4A5A6A7A8, %rax
    cmp     %rax, 0x24(%rsp)
    jne     .Lfail

    lea     .Lsock(%rip), %rsi
    mov     $1, %edi
    mov     $.Lsock_end-.Lsock, %edx
    mov     $1, %eax
    syscall

    /* read(sv[0], &scratch, 1) drains the socket to "Z" */
    mov     0x60(%rsp), %edi
    lea     0x80(%rsp), %rsi
    mov     $1, %edx
    xor     %eax, %eax
    syscall
    cmp     $1, %rax
    jne     .Lfail
    cmpb    $0x5A, 0x80(%rsp)
    jne     .Lfail

    /* pipe2(pipefd, 0) */
    lea     0x70(%rsp), %rdi
    xor     %esi, %esi
    mov     $293, %eax
    syscall
    test    %rax, %rax
    jnz     .Lfail

    /* write "P" to pipefd[1], so pipefd[0] is readable */
    movb    $0x50, 0x80(%rsp)
    mov     0x74(%rsp), %edi
    lea     0x80(%rsp), %rsi
    mov     $1, %edx
    mov     $1, %eax
    syscall
    cmp     $1, %rax
    jne     .Lfail

    /* epoll_ctl(epfd, ADD, pipefd[0], {EPOLLIN, data}) */
    movl    $1, 0x00(%rsp)
    movabs  $0xC1C2C3C4C5C6C7C8, %rax
    mov     %rax, 0x04(%rsp)
    mov     %r12d, %edi
    mov     $1, %esi
    mov     0x70(%rsp), %edx
    lea     0x00(%rsp), %r10
    mov     $233, %eax
    syscall
    test    %rax, %rax
    jnz     .Lfail

    /* epoll_pwait(epfd, out, 4, 0, NULL, 0): the pipe read end is ready */
    mov     %r12d, %edi
    lea     0x20(%rsp), %rsi
    mov     $4, %edx
    xor     %r10d, %r10d
    xor     %r8d, %r8d
    xor     %r9d, %r9d
    mov     $281, %eax
    syscall
    cmp     $1, %rax
    jne     .Lfail
    testl   $1, 0x20(%rsp)
    jz      .Lfail
    movabs  $0xC1C2C3C4C5C6C7C8, %rax
    cmp     %rax, 0x24(%rsp)
    jne     .Lfail

    lea     .Lpipe(%rip), %rsi
    mov     $1, %edi
    mov     $.Lpipe_end-.Lpipe, %edx
    mov     $1, %eax
    syscall

    /* epoll_create1(0) -> a second, outer instance */
    xor     %edi, %edi
    mov     $291, %eax
    syscall
    test    %rax, %rax
    js      .Lfail
    mov     %eax, %r14d

    /* epoll_ctl(outer, ADD, epfd, {EPOLLIN, data}) — a nested epoll */
    movl    $1, 0x00(%rsp)
    movabs  $0xB1B2B3B4B5B6B7B8, %rax
    mov     %rax, 0x04(%rsp)
    mov     %r14d, %edi
    mov     $1, %esi
    mov     %r12d, %edx
    lea     0x00(%rsp), %r10
    mov     $233, %eax
    syscall
    test    %rax, %rax
    jnz     .Lfail

    /* write eventfd = 1 so the inner instance has a ready event */
    movq    $1, 0x10(%rsp)
    mov     %r13d, %edi
    lea     0x10(%rsp), %rsi
    mov     $8, %edx
    mov     $1, %eax
    syscall
    cmp     $8, %rax
    jne     .Lfail

    /* epoll_pwait(outer, out, 4, 0, NULL, 0): reports the nested epfd */
    mov     %r14d, %edi
    lea     0x20(%rsp), %rsi
    mov     $4, %edx
    xor     %r10d, %r10d
    xor     %r8d, %r8d
    xor     %r9d, %r9d
    mov     $281, %eax
    syscall
    cmp     $1, %rax
    jne     .Lfail
    testl   $1, 0x20(%rsp)
    jz      .Lfail
    movabs  $0xB1B2B3B4B5B6B7B8, %rax
    cmp     %rax, 0x24(%rsp)
    jne     .Lfail

    lea     .Lnest(%rip), %rsi
    mov     $1, %edi
    mov     $.Lnest_end-.Lnest, %edx
    mov     $1, %eax
    syscall

    /* rt_sigprocmask(0, NULL, &old, 8): the current mask is 0 */
    xor     %edi, %edi
    xor     %esi, %esi
    lea     0x90(%rsp), %rdx
    mov     $8, %r10d
    mov     $14, %eax
    syscall
    test    %rax, %rax
    jnz     .Lfail
    cmpq    $0, 0x90(%rsp)
    jne     .Lfail

    /* a fresh empty epoll so the sigmask wait parks and times out */
    xor     %edi, %edi
    mov     $291, %eax
    syscall
    test    %rax, %rax
    js      .Lfail
    mov     %eax, %r15d

    /* temporary sigmask = block SIGINT (bit 1 = 0x2) */
    movq    $0x2, 0x88(%rsp)

    /* epoll_pwait(..., &sigmask, 16): a foreign sigsetsize is -EINVAL */
    mov     %r15d, %edi
    lea     0x20(%rsp), %rsi
    mov     $4, %edx
    xor     %r10d, %r10d
    lea     0x88(%rsp), %r8
    mov     $16, %r9d
    mov     $281, %eax
    syscall
    cmp     $-22, %rax
    jne     .Lfail

    /* epoll_pwait(..., 10 ms, &sigmask, 8): parks, returns 0 */
    mov     %r15d, %edi
    lea     0x20(%rsp), %rsi
    mov     $4, %edx
    mov     $10, %r10d
    lea     0x88(%rsp), %r8
    mov     $8, %r9d
    mov     $281, %eax
    syscall
    test    %rax, %rax
    jnz     .Lfail

    /* the pre-call mask is restored (0) */
    xor     %edi, %edi
    xor     %esi, %esi
    lea     0x90(%rsp), %rdx
    mov     $8, %r10d
    mov     $14, %eax
    syscall
    test    %rax, %rax
    jnz     .Lfail
    cmpq    $0, 0x90(%rsp)
    jne     .Lfail

    /* timeout 0 with sigmask still returns 0 and restores the mask */
    mov     %r15d, %edi
    lea     0x20(%rsp), %rsi
    mov     $4, %edx
    xor     %r10d, %r10d
    lea     0x88(%rsp), %r8
    mov     $8, %r9d
    mov     $281, %eax
    syscall
    test    %rax, %rax
    jnz     .Lfail
    xor     %edi, %edi
    xor     %esi, %esi
    lea     0x90(%rsp), %rdx
    mov     $8, %r10d
    mov     $14, %eax
    syscall
    test    %rax, %rax
    jnz     .Lfail
    cmpq    $0, 0x90(%rsp)
    jne     .Lfail

    lea     .Lsigmask(%rip), %rsi
    mov     $1, %edi
    mov     $.Lsigmask_end-.Lsigmask, %edx
    mov     $1, %eax
    syscall

    lea     .Lok(%rip), %rsi
    mov     $1, %edi
    mov     $.Lok_end-.Lok, %edx
    mov     $1, %eax
    syscall
    mov     $42, %edi
    mov     $231, %eax
    syscall
    jmp     .Lhang

.Lfail:
    lea     .Lfail_msg(%rip), %rsi
    mov     $1, %edi
    mov     $.Lfail_msg_end-.Lfail_msg, %edx
    mov     $1, %eax
    syscall
.Lhang:
    jmp     .Lhang

.Lstart:
    .ascii  "E7EP-START\n"
.Lstart_end:
.Lready:
    .ascii  "E7EP-READY-OK\n"
.Lready_end:
.Ltimeout:
    .ascii  "E7EP-TIMEOUT-OK\n"
.Ltimeout_end:
.Lsock:
    .ascii  "E7EP-SOCK-OK\n"
.Lsock_end:
.Lpipe:
    .ascii  "E7EP-PIPE-OK\n"
.Lpipe_end:
.Lnest:
    .ascii  "E7EP-NEST-OK\n"
.Lnest_end:
.Lsigmask:
    .ascii  "E7EP-SIGMASK-OK\n"
.Lsigmask_end:
.Lok:
    .ascii  "E7EP-OK\n"
.Lok_end:
.Lfail_msg:
    .ascii  "E7EP-FAIL\n"
.Lfail_msg_end:
