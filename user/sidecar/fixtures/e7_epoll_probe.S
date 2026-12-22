/* e7_epoll_probe.S — E7 increment 52: epoll eventfd source + blocking wait.
 *
 * Freestanding, one .text section, _start at file offset 0.
 *
 * Flow:
 *   - epoll_create1(EPOLL_CLOEXEC) and eventfd2(0, EFD_CLOEXEC|EFD_NONBLOCK);
 *   - epoll_ctl(ADD) copies a 12-byte packed epoll_event {events=EPOLLIN,
 *     data=0x1122334455667788} in;
 *   - write(eventfd, 1) is a ready event source: epoll_pwait(timeout -1)
 *     returns 1 with the registered event and data;
 *   - read(eventfd) drains the counter to 1; a second read is -EAGAIN;
 *   - epoll_pwait(timeout 20 ms) with an empty eventfd parks and returns 0
 *     after the deadline (the blocking-wait half).
 *
 * Markers:
 *   E7EP-START        the program ran
 *   E7EP-READY-OK     the ready event carried EPOLLIN and the data word
 *   E7EP-TIMEOUT-OK   the 20 ms empty epoll_pwait returned 0
 *   E7EP-OK           the exchange completed
 *   E7EP-FAIL         any check failed (must be absent)
 *
 * Build (build_epoll_probe.sh; the committed .flat is its byte-exact output):
 *   gcc -nostdlib -static -no-pie -Wl,-Ttext=0x1000 -Wl,-e,_start \
 *       -o /tmp/e7_epoll_probe.elf e7_epoll_probe.S
 *   objcopy -O binary -j .text /tmp/e7_epoll_probe.elf e7_epoll_probe.flat
 *
 * Stack layout (96 bytes):
 *   0x00..0x0c packed input epoll_event
 *   0x10..0x18 write value (1)
 *   0x20..0x50 output event array (4 * 12 bytes)
 *   0x50..0x58 read value
 */
    .text
    .globl _start
_start:
    lea     .Lstart(%rip), %rsi
    mov     $1, %edi
    mov     $.Lstart_end-.Lstart, %edx
    mov     $1, %eax
    syscall

    sub     $96, %rsp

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
    movl    $1, 0x00(%rsp)            /* events = EPOLLIN */
    movabs  $0x1122334455667788, %rax
    mov     %rax, 0x04(%rsp)          /* packed data */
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
    testl   $1, 0x20(%rsp)            /* EPOLLIN */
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
    cmp     $-11, %rax                /* -EAGAIN */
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
.Lok:
    .ascii  "E7EP-OK\n"
.Lok_end:
.Lfail_msg:
    .ascii  "E7EP-FAIL\n"
.Lfail_msg_end:
