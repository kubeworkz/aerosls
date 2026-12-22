/* e7_vdso_probe.S — E7 increment 49: no vDSO, clock reads are real syscalls.
 *
 * Freestanding, one .text section, _start at file offset 0 (the flat mapper
 * enters at image_entry = 0, like e7_thread_probe.S).
 *
 * The probe walks the initial stack Linux's auxv builder wrote:
 *   - argc at (%rsp), argv, envp, then auxv {type, value} pairs ending at
 *     AT_NULL. AT_SYSINFO_EHDR (33) must be absent: this kernel ships no vDSO.
 *     A present 33 fails the probe.
 *   - clock_gettime(228, CLOCK_REALTIME) must trap and return the pinned gate
 *     epoch seconds with zero nanoseconds.
 *   - clock_gettime(228, CLOCK_MONOTONIC) must trap and return (1, 0), the
 *     non-zero value Go's runtime needs.
 *   - gettimeofday(96, tv, NULL) must trap and return the same epoch seconds
 *     with zero microseconds.
 *
 * The serial markers prove the probe ran; the sidecar's own
 * `[E7] linux: num=000000E4 child=e7.vdso.probe.0 ok + payload` and
 * `num=00000060 child=e7.vdso.probe.0 ok + payload` lines prove the clock
 * calls really crossed the syscall seam instead of resolving in a page.
 *
 * Markers:
 *   E7VD-START     the program ran
 *   E7VD-AUX-OK    AT_SYSINFO_EHDR was absent from the auxv
 *   E7VD-CLOCK-OK  both clock_gettime shapes and gettimeofday returned the pinned values
 *   E7VD-FAIL      any check failed (must be absent)
 *
 * Build (build_vdso_probe.sh; the committed .flat is its byte-exact output):
 *   gcc -nostdlib -static -no-pie -Wl,-Ttext=0x1000 -Wl,-e,_start \
 *       -o /tmp/e7_vdso_probe.elf e7_vdso_probe.S
 *   objcopy -O binary -j .text /tmp/e7_vdso_probe.elf e7_vdso_probe.flat
 */
    .text
    .globl _start
_start:
    lea     .Lstart(%rip), %rsi
    mov     $1, %edi
    mov     $.Lstart_end-.Lstart, %edx
    mov     $1, %eax
    syscall

    /* Walk initial stack: argc, argv[0..argc], envp[], auxv[]. */
    mov     (%rsp), %rcx              /* argc */
    lea     16(%rsp,%rcx,8), %rbx     /* envp[0] */
.Lenv_loop:
    cmpq    $0, (%rbx)
    je      .Laux_start
    add     $8, %rbx
    jmp     .Lenv_loop
.Laux_start:
    add     $8, %rbx                  /* first auxv type */
    mov     $64, %r13d                /* bound the walk */
.Laux_loop:
    test    %r13d, %r13d
    jz      .Lfail
    dec     %r13d
    mov     (%rbx), %rax              /* auxv type */
    test    %rax, %rax
    jz      .Laux_ok                  /* AT_NULL */
    cmp     $33, %rax                 /* AT_SYSINFO_EHDR must be absent */
    je      .Lfail
    add     $16, %rbx
    jmp     .Laux_loop
.Laux_ok:
    lea     .Laux_ok_msg(%rip), %rsi
    mov     $1, %edi
    mov     $.Laux_ok_msg_end-.Laux_ok_msg, %edx
    mov     $1, %eax
    syscall

    sub     $32, %rsp                 /* 16-byte scratch for timespec/timeval */
    mov     $1767744000, %rdx         /* GATE_EPOCH_SECS */

    /* clock_gettime(228, CLOCK_REALTIME) */
    xor     %edi, %edi
    mov     %rsp, %rsi
    mov     $228, %eax
    syscall
    test    %rax, %rax
    jnz     .Lfail
    mov     (%rsp), %rax
    cmp     %rdx, %rax
    jne     .Lfail
    mov     8(%rsp), %rax
    test    %rax, %rax
    jnz     .Lfail

    /* clock_gettime(228, CLOCK_MONOTONIC) */
    mov     $1, %edi
    mov     %rsp, %rsi
    mov     $228, %eax
    syscall
    test    %rax, %rax
    jnz     .Lfail
    mov     (%rsp), %rax
    cmp     $1, %rax
    jne     .Lfail
    mov     8(%rsp), %rax
    test    %rax, %rax
    jnz     .Lfail

    /* gettimeofday(96, tv, NULL) */
    mov     $1767744000, %rdx
    mov     %rsp, %rdi
    xor     %esi, %esi
    mov     $96, %eax
    syscall
    test    %rax, %rax
    jnz     .Lfail
    mov     (%rsp), %rax
    cmp     %rdx, %rax
    jne     .Lfail
    mov     8(%rsp), %rax
    test    %rax, %rax
    jnz     .Lfail

    add     $32, %rsp
    lea     .Lclock_ok(%rip), %rsi
    mov     $1, %edi
    mov     $.Lclock_ok_end-.Lclock_ok, %edx
    mov     $1, %eax
    syscall
    mov     $42, %edi
    mov     $231, %eax                /* exit_group */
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
    .ascii  "E7VD-START\n"
.Lstart_end:
.Laux_ok_msg:
    .ascii  "E7VD-AUX-OK\n"
.Laux_ok_msg_end:
.Lclock_ok:
    .ascii  "E7VD-CLOCK-OK\n"
.Lclock_ok_end:
.Lfail_msg:
    .ascii  "E7VD-FAIL\n"
.Lfail_msg_end:
