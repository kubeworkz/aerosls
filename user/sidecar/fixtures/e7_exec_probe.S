/* e7_exec_probe.S — P1-E live execve probe, first stage.
 *
 * Flat .text image, _start at offset 0. It forks, the child calls execve on
 * /tmp/e7-exec/stage.elf with three argv strings and two envp strings, and
 * the parent waits with wait4 and requires exit status 7. The sidecar stages
 * the second-stage ELF into the VFS before this probe is spawned.
 *
 * It also runs a sh-shaped loop of three fork/exec/wait iterations and a
 * SIGCHLD delivery phase while the parent is parked.
 * Markers: E7EX-START, E7EX-WAIT-OK, E7LOOP-CHILD, E7LOOP-WAIT-OK,
 * E7LOOP-OK, E7COW-CHILD-OK, E7COW-PARENT-OK, E7COW-UNMAP-CHILD,
 * E7COW-UNMAP-PARENT-OK, E7COW-STRESS-CHILD, E7COW-STRESS-PARENT-OK,
 * E7DYN-WAIT-OK, E7DYN-EXEC-FAIL, E7STD-WAIT-OK, E7STD-EXEC-FAIL,
 * E7EX-OK, E7EX-FAIL, E7EX-EXEC-FAIL.
 */
    .text
    .globl _start
_start:
    mov     $1, %eax
    mov     $1, %edi
    lea     .Lstart(%rip), %rsi
    mov     $.Lstart_len, %edx
    syscall

    /* Stack layout: [rsp] = wait4 status, [rsp+16..48) = sigaction. */
    sub     $48, %rsp

    /* openat(AT_FDCWD, path, O_WRONLY|O_CREAT|O_CLOEXEC, 0644): fd 3. */
    mov     $257, %eax
    mov     $-100, %edi
    lea     .Lclo_path(%rip), %rsi
    mov     $0x80041, %edx            /* O_WRONLY|O_CREAT|O_CLOEXEC */
    mov     $0644, %r10d
    syscall
    cmp     $3, %rax
    jne     .Lfail

    /* rt_sigaction(SIGUSR1, act, NULL, 8): install a caught handler. */
    lea     .Lhandler(%rip), %rax
    mov     %rax, 16(%rsp)
    movq    $0, 24(%rsp)
    movq    $0, 32(%rsp)
    movq    $0, 40(%rsp)
    mov     $13, %eax
    mov     $10, %edi
    lea     16(%rsp), %rsi
    xor     %edx, %edx
    mov     $8, %r10d
    syscall
    test    %rax, %rax
    jnz     .Lfail

    /* rt_sigaction(SIGUSR2, SIG_IGN, NULL, 8): an ignored disposition must
     * survive exec. */
    movq    $1, 16(%rsp)
    movq    $0, 24(%rsp)
    movq    $0, 32(%rsp)
    movq    $0, 40(%rsp)
    mov     $13, %eax
    mov     $12, %edi
    lea     16(%rsp), %rsi
    xor     %edx, %edx
    mov     $8, %r10d
    syscall
    test    %rax, %rax
    jnz     .Lfail

    /* fork(57) */
    mov     $57, %eax
    syscall
    test    %rax, %rax
    js      .Lfail
    jz      .Lchild
    mov     %rax, %r12                /* child pid */

    /* wait4(pid, rsp, 0, 0) */
    mov     $61, %eax
    mov     %r12, %rdi
    mov     %rsp, %rsi
    xor     %edx, %edx
    xor     %r10d, %r10d
    syscall
    cmp     %r12, %rax
    jne     .Lfail
    mov     (%rsp), %eax
    cmp     $0x700, %eax              /* WIFEXITED and exit status 7 */
    jne     .Lfail

    mov     $1, %eax
    mov     $1, %edi
    lea     .Lwait_ok(%rip), %rsi
    mov     $.Lwait_ok_len, %edx
    syscall

    /* vfork phase 1: the child delays before execve. The parent must stay
     * blocked until exec, then resume with the child pid. The child shares
     * the parent's address space, so it reads the sentinel at 8(%rsp) and
     * writes the replacement before exec; the resumed parent checks it. */
    movabs  $0x1122334455667788, %rax
    mov     %rax, 8(%rsp)
    mov     $58, %eax
    syscall
    test    %rax, %rax
    js      .Lfail
    jz      .Lvfork_exec_child
    mov     %rax, %r12
    mov     8(%rsp), %rax
    movabs  $0x55AA55AA11223344, %rcx
    cmp     %rcx, %rax
    jne     .Lfail
    mov     $1, %eax
    mov     $1, %edi
    lea     .Lvfork_shared_exec_ok(%rip), %rsi
    mov     $.Lvfork_shared_exec_ok_len, %edx
    syscall
    mov     $1, %eax
    mov     $1, %edi
    lea     .Lvfork_exec_parent(%rip), %rsi
    mov     $.Lvfork_exec_parent_len, %edx
    syscall
    mov     $61, %eax
    mov     %r12, %rdi
    mov     %rsp, %rsi
    xor     %edx, %edx
    xor     %r10d, %r10d
    syscall
    cmp     %r12, %rax
    jne     .Lfail
    mov     (%rsp), %eax
    cmp     $0x700, %eax
    jne     .Lfail
    mov     $1, %eax
    mov     $1, %edi
    lea     .Lvfork_exec_wait_ok(%rip), %rsi
    mov     $.Lvfork_exec_wait_ok_len, %edx
    syscall

    /* vfork phase 2: the child exits without exec. The parent must stay
     * blocked until the child exits, then resume with the child pid. The
     * shared address space must survive until the child exits, so the
     * child's write is visible when the parent resumes. */
    movabs  $0x8877665544332211, %rax
    mov     %rax, 8(%rsp)
    mov     $58, %eax
    syscall
    test    %rax, %rax
    js      .Lfail
    jz      .Lvfork_exit_child
    mov     %rax, %r12
    mov     8(%rsp), %rax
    movabs  $0x0F1E2D3C4B5A6978, %rcx
    cmp     %rcx, %rax
    jne     .Lfail
    mov     $1, %eax
    mov     $1, %edi
    lea     .Lvfork_shared_exit_ok(%rip), %rsi
    mov     $.Lvfork_shared_exit_ok_len, %edx
    syscall
    mov     $1, %eax
    mov     $1, %edi
    lea     .Lvfork_exit_parent(%rip), %rsi
    mov     $.Lvfork_exit_parent_len, %edx
    syscall
    mov     $61, %eax
    mov     %r12, %rdi
    mov     %rsp, %rsi
    xor     %edx, %edx
    xor     %r10d, %r10d
    syscall
    cmp     %r12, %rax
    jne     .Lfail
    mov     (%rsp), %eax
    cmp     $0xB00, %eax
    jne     .Lfail
    mov     $1, %eax
    mov     $1, %edi
    lea     .Lvfork_exit_wait_ok(%rip), %rsi
    mov     $.Lvfork_exit_wait_ok_len, %edx
    syscall

    /* async SIGCHLD: install a handler, fork a child that exits, and block
     * in poll(NULL, 0, -1). The child exit must run the handler without a
     * wait4 call from the parent; the handler returns and poll resumes. */
    lea     .Lchld_handler(%rip), %rax
    mov     %rax, 16(%rsp)
    movq    $0, 24(%rsp)             /* sa_flags */
    lea     .Lchld_restorer(%rip), %rax
    mov     %rax, 32(%rsp)           /* sa_restorer */
    movq    $0, 40(%rsp)             /* sa_mask */
    mov     $13, %eax                /* rt_sigaction(SIGCHLD, act, NULL, 8) */
    mov     $17, %edi
    lea     16(%rsp), %rsi
    xor     %edx, %edx
    mov     $8, %r10d
    syscall
    test    %rax, %rax
    jnz     .Lfail

    mov     $57, %eax                /* fork */
    syscall
    test    %rax, %rax
    js      .Lfail
    jz      .Lchld_child
    mov     %rax, %r12               /* child pid */

    /* poll(NULL, 0, -1): park until SIGCHLD runs the handler. */
    xor     %edi, %edi
    xor     %esi, %esi
    mov     $-1, %edx
    mov     $7, %eax
    syscall

    mov     $1, %eax
    mov     $1, %edi
    lea     .Lchld_resume(%rip), %rsi
    mov     $.Lchld_resume_len, %edx
    syscall

    mov     $61, %eax                /* wait4(child, rsp, 0, 0) */
    mov     %r12, %rdi
    mov     %rsp, %rsi
    xor     %edx, %edx
    xor     %r10d, %r10d
    syscall
    cmp     %r12, %rax
    jne     .Lfail
    mov     (%rsp), %eax
    cmp     $0x900, %eax             /* WIFEXITED and exit status 9 */
    jne     .Lfail
    mov     $1, %eax
    mov     $1, %edi
    lea     .Lchld_wait_ok(%rip), %rsi
    mov     $.Lchld_wait_ok_len, %edx
    syscall

    /* async SIGCHLD while blocked in futex: re-arm the handler, fork an
     * exiting child, and wait forever on a futex word. */
    lea     .Lchld_futex_handler(%rip), %rax
    mov     %rax, 16(%rsp)
    movq    $0, 24(%rsp)
    lea     .Lchld_futex_restorer(%rip), %rax
    mov     %rax, 32(%rsp)           /* sa_restorer */
    movq    $0, 40(%rsp)             /* sa_mask */
    mov     $13, %eax                /* rt_sigaction(SIGCHLD, act, NULL, 8) */
    mov     $17, %edi
    lea     16(%rsp), %rsi
    xor     %edx, %edx
    mov     $8, %r10d
    syscall
    test    %rax, %rax
    jnz     .Lfail

    mov     $57, %eax                /* fork */
    syscall
    test    %rax, %rax
    js      .Lfail
    jz      .Lchld_futex_child
    mov     %rax, %r12               /* child pid */

    /* futex(rsp, FUTEX_WAIT_PRIVATE, 0, NULL): park until SIGCHLD runs the
     * handler; the child exit must wake this wait through the kernel. */
    movq    $0, 0(%rsp)              /* futex word */
    mov     $202, %eax
    mov     %rsp, %rdi
    mov     $128, %esi
    xor     %edx, %edx
    xor     %r10d, %r10d
    syscall

    mov     $1, %eax
    mov     $1, %edi
    lea     .Lchld_futex_resume(%rip), %rsi
    mov     $.Lchld_futex_resume_len, %edx
    syscall

    mov     $61, %eax                /* wait4(child, rsp, 0, 0) */
    mov     %r12, %rdi
    mov     %rsp, %rsi
    xor     %edx, %edx
    xor     %r10d, %r10d
    syscall
    cmp     %r12, %rax
    jne     .Lfail
    mov     (%rsp), %eax
    cmp     $0xA00, %eax             /* WIFEXITED and exit status 10 */
    jne     .Lfail
    mov     $1, %eax
    mov     $1, %edi
    lea     .Lchld_futex_wait_ok(%rip), %rsi
    mov     $.Lchld_futex_wait_ok_len, %edx
    syscall

    /* Reset SIGCHLD to SIG_DFL so wait4 in the sh-shaped loop reaps each
     * child directly, as a shell without a SIGCHLD handler does. */
    movq    $0, 16(%rsp)
    movq    $0, 24(%rsp)
    movq    $0, 32(%rsp)
    movq    $0, 40(%rsp)
    mov     $13, %eax                /* rt_sigaction(SIGCHLD, sig_dfl, NULL, 8) */
    mov     $17, %edi
    lea     16(%rsp), %rsi
    xor     %edx, %edx
    mov     $8, %r10d
    syscall
    test    %rax, %rax
    jnz     .Lfail

    /* sh-shaped fork/exec/wait loop: three sequential iterations of fork,
     * child execve(stage.elf), and parent wait4(-1) reaping status 7. */
    xor     %r13d, %r13d             /* loop counter */
.Lsh_loop:
    cmp     $3, %r13d
    jge     .Lsh_loop_done
    mov     $57, %eax                /* fork */
    syscall
    test    %rax, %rax
    js      .Lfail
    jz      .Lsh_child
    mov     %rax, %r12               /* child pid */

    mov     $61, %eax                /* wait4(-1, rsp, 0, 0) */
    mov     $-1, %rdi
    mov     %rsp, %rsi
    xor     %edx, %edx
    xor     %r10d, %r10d
    syscall
    cmp     %r12, %rax
    jne     .Lfail
    mov     (%rsp), %eax
    cmp     $0x700, %eax             /* WIFEXITED and exit status 7 */
    jne     .Lfail
    mov     $1, %eax
    mov     $1, %edi
    lea     .Lsh_wait_ok(%rip), %rsi
    mov     $.Lsh_wait_ok_len, %edx
    syscall
    inc     %r13d
    jmp     .Lsh_loop
.Lsh_loop_done:
    mov     $1, %eax
    mov     $1, %edi
    lea     .Lsh_done(%rip), %rsi
    mov     $.Lsh_done_len, %edx
    syscall

    /* P1-E COW fork: both sides start with the same old sentinel in stack
     * slot 8(%rsp). After fork the parent writes a new value (COW break in
     * the parent); the child must still read the old value. The child then
     * writes its own value (COW break in the child); the parent must still
     * see its new value after wait4 reaps exit status 12. */
    movabs  $0x1111222233334444, %rax
    mov     %rax, 8(%rsp)
    mov     $57, %eax                 /* fork */
    syscall
    test    %rax, %rax
    js      .Lfail
    jz      .Lcow_child
    mov     %rax, %r12                /* child pid */
    movabs  $0x9999AAAABBBBCCCC, %rax
    mov     %rax, 8(%rsp)             /* parent write: must not reach child */
    mov     $61, %eax                 /* wait4(child, rsp, 0, 0) */
    mov     %r12, %rdi
    mov     %rsp, %rsi
    xor     %edx, %edx
    xor     %r10d, %r10d
    syscall
    cmp     %r12, %rax
    jne     .Lfail
    mov     (%rsp), %eax
    cmp     $0xC00, %eax              /* WIFEXITED and exit status 12 */
    jne     .Lfail
    mov     8(%rsp), %rax             /* child write must not reach parent */
    movabs  $0x9999AAAABBBBCCCC, %rcx
    cmp     %rcx, %rax
    jne     .Lfail
    mov     $1, %eax
    mov     $1, %edi
    lea     .Lcow_parent_msg(%rip), %rsi
    mov     $.Lcow_parent_msg_len, %edx
    syscall

    /* P1-E COW leaf release: the child unmaps a COW-shared mmap page and
     * then exits, so teardown releases its other COW-shared leaves. The
     * parent must still own that page and its stack with the same bytes
     * and write access. */
    xor     %rdi, %rdi               /* mmap(NULL, 4096, RW, ANON|PRIVATE) */
    mov     $0x1000, %esi
    mov     $3, %edx
    mov     $0x22, %r10d
    mov     $-1, %r8
    xor     %r9d, %r9d
    mov     $9, %eax
    syscall
    test    %rax, %rax
    jle     .Lfail
    test    $0xfff, %rax
    jnz     .Lfail
    mov     %rax, 16(%rsp)            /* shared mmap page */
    mov     16(%rsp), %rcx
    movabs  $0x1234ABCD5678EF90, %rax
    mov     %rax, (%rcx)              /* page sentinel in both views */
    movabs  $0x0FEDCBA987654321, %rax
    mov     %rax, 8(%rsp)             /* stack sentinel in both views */
    mov     $57, %eax                 /* fork */
    syscall
    test    %rax, %rax
    js      .Lfail
    jz      .Lcow_unmap_child
    mov     %rax, %r12                /* child pid */
    mov     $61, %eax                 /* wait4(child, rsp, 0, 0) */
    mov     %r12, %rdi
    mov     %rsp, %rsi
    xor     %edx, %edx
    xor     %r10d, %r10d
    syscall
    cmp     %r12, %rax
    jne     .Lfail
    mov     (%rsp), %eax
    cmp     $0xE00, %eax              /* WIFEXITED and exit status 14 */
    jne     .Lfail
    mov     16(%rsp), %rcx
    mov     (%rcx), %rax              /* child's munmap must not touch parent */
    movabs  $0x1234ABCD5678EF90, %rdx
    cmp     %rdx, %rax
    jne     .Lfail
    mov     8(%rsp), %rax             /* child exit must not touch parent stack */
    movabs  $0x0FEDCBA987654321, %rdx
    cmp     %rdx, %rax
    jne     .Lfail
    movabs  $0x6A6B6C6D6E6F7071, %rax /* both parent mappings stay writable */
    mov     16(%rsp), %rcx
    mov     %rax, (%rcx)
    mov     %rax, 8(%rsp)
    cmp     %rax, (%rcx)
    jne     .Lfail
    cmp     %rax, 8(%rsp)
    jne     .Lfail
    mov     $1, %eax
    mov     $1, %edi
    lea     .Lcow_unmap_parent_msg(%rip), %rsi
    mov     $.Lcow_unmap_parent_msg_len, %edx
    syscall

    /* P1-E COW stress: touch 15 heap pages, fork four times, let each child
     * exit, then keep writing the first eight pages and verify all fifteen.
     * The last seven pages stay COW-shared until parent teardown, so their
     * frames must be freed only by the last owner. */
    xor     %rdi, %rdi               /* brk(0): heap base */
    mov     $12, %eax
    syscall
    test    %rax, %rax
    jz      .Lfail
    test    $0xfff, %rax
    jnz     .Lfail
    mov     %rax, %r14               /* r14 = heap base */
    lea     0xf000(%r14), %rdi       /* brk(base + 15 pages) */
    mov     $12, %eax
    syscall
    lea     0xf000(%r14), %rcx
    cmp     %rcx, %rax
    jne     .Lfail
    /* Initial pattern on all 15 pages. */
    xor     %r15d, %r15d
.Lstress_init:
    mov     %r15, %rcx
    shl     $12, %rcx
    add     %r14, %rcx
    movabs  $0xA500000000000000, %rax
    add     %r15, %rax
    mov     %rax, (%rcx)
    inc     %r15d
    cmp     $15, %r15d
    jl      .Lstress_init
    mov     $4, %r13d                /* four fork/exit/write cycles */
.Lstress_cycle:
    /* Checksum the current 15 pages before fork. */
    xor     %rbx, %rbx
    xor     %r15d, %r15d
.Lstress_sum_before:
    mov     %r15, %rcx
    shl     $12, %rcx
    add     %r14, %rcx
    add     (%rcx), %rbx
    inc     %r15d
    cmp     $15, %r15d
    jl      .Lstress_sum_before
    mov     $57, %eax
    syscall
    test    %rax, %rax
    js      .Lfail
    jz      .Lstress_child
    mov     %rax, %r12                /* child pid */
    mov     $61, %eax                 /* wait4(child, rsp, 0, 0) */
    mov     %r12, %rdi
    mov     %rsp, %rsi
    xor     %edx, %edx
    xor     %r10d, %r10d
    syscall
    cmp     %r12, %rax
    jne     .Lfail
    mov     (%rsp), %eax
    cmp     $0xF00, %eax              /* WIFEXITED and exit status 15 */
    jne     .Lfail
    xor     %rax, %rax
    xor     %r15d, %r15d
.Lstress_sum_after:
    mov     %r15, %rcx
    shl     $12, %rcx
    add     %r14, %rcx
    add     (%rcx), %rax
    inc     %r15d
    cmp     $15, %r15d
    jl      .Lstress_sum_after
    cmp     %rbx, %rax                /* child exit must not corrupt parent */
    jne     .Lfail
    /* Keep writing the first eight pages and check each read-back. */
    xor     %r15d, %r15d
.Lstress_write:
    mov     %r15, %rcx
    shl     $12, %rcx
    add     %r14, %rcx
    movabs  $0xC000000000000000, %rax
    mov     %r13, %rdx
    shl     $8, %rdx
    add     %rdx, %rax
    add     %r15, %rax
    mov     %rax, (%rcx)
    cmp     %rax, (%rcx)
    jne     .Lfail
    inc     %r15d
    cmp     $8, %r15d
    jl      .Lstress_write
    dec     %r13d
    jnz     .Lstress_cycle
    mov     $1, %eax
    mov     $1, %edi
    lea     .Lstress_parent_msg(%rip), %rsi
    mov     $.Lstress_parent_msg_len, %edx
    syscall

    /* M2: dynamic linking live check — fork, the child execs the PIE main
     * through the guest /tmp/e7-dyn/ld.so, the parent waits for exit
     * status 0 and prints E7DYN-WAIT-OK. */
    mov     $57, %eax                 /* fork */
    syscall
    test    %rax, %rax
    jz      .Ldyn_child
    js      .Lfail
    mov     %rax, %rdi
    mov     $61, %eax                 /* wait4(pid, &status, 0, NULL) */
    lea     (%rsp), %rsi
    xor     %edx, %edx
    xor     %r10d, %r10d
    syscall
    test    %rax, %rax
    js      .Lfail
    cmpl    $0, (%rsp)
    jne     .Lfail
    mov     $1, %eax
    mov     $1, %edi
    lea     .Ldyn_wait_msg(%rip), %rsi
    mov     $.Ldyn_wait_msg_len, %edx
    syscall
    jmp     .Lstd_phase

.Ldyn_child:
    sub     $32, %rsp
    lea     .Ldyn_main_path(%rip), %rax
    mov     %rax, 0(%rsp)
    movq    $0, 8(%rsp)
    movq    $0, 16(%rsp)
    mov     $59, %eax                 /* execve("/tmp/e7-dyn/main", argv, envp) */
    lea     .Ldyn_main_path(%rip), %rdi
    mov     %rsp, %rsi
    lea     8(%rsp), %rdx
    syscall
    mov     $1, %eax
    mov     $1, %edi
    lea     .Ldyn_fail_msg(%rip), %rsi
    mov     $.Ldyn_fail_msg_len, %edx
    syscall
    mov     $231, %eax
    mov     $2, %edi
    syscall

.Lstd_phase:
    /* M2 standard /lib interpreter path: fork, the child execs the PIE main
     * whose PT_INTERP is /lib/ld-musl-x86_64.so.1, the parent waits for
     * exit status 0 and prints E7STD-WAIT-OK. */
    mov     $57, %eax                 /* fork */
    syscall
    test    %rax, %rax
    jz      .Lstd_child
    js      .Lfail
    mov     %rax, %r12                /* child pid */
    mov     $61, %eax                 /* wait4(pid, &status, 0, NULL) */
    mov     %r12, %rdi
    lea     (%rsp), %rsi
    xor     %edx, %edx
    xor     %r10d, %r10d
    syscall
    cmp     %r12, %rax                /* reaped the waited child */
    jne     .Lfail
    mov     (%rsp), %eax              /* raw status: WIFEXITED, exit 0 */
    test    %eax, %eax
    jne     .Lfail
    mov     $1, %eax
    mov     $1, %edi
    lea     .Lstd_wait_msg(%rip), %rsi
    mov     $.Lstd_wait_msg_len, %edx
    syscall
    jmp     .Ldyn_done

.Lstd_child:
    sub     $32, %rsp
    lea     .Lstd_main_path(%rip), %rax
    mov     %rax, 0(%rsp)
    movq    $0, 8(%rsp)
    movq    $0, 16(%rsp)
    mov     $59, %eax                 /* execve("/tmp/e7-std/main", argv, envp) */
    lea     .Lstd_main_path(%rip), %rdi
    mov     %rsp, %rsi
    lea     8(%rsp), %rdx
    syscall
    mov     $1, %eax
    mov     $1, %edi
    lea     .Lstd_fail_msg(%rip), %rsi
    mov     $.Lstd_fail_msg_len, %edx
    syscall
    mov     $231, %eax
    mov     $2, %edi
    syscall
.Ldyn_done:

    mov     $1, %eax
    mov     $1, %edi
    lea     .Lok(%rip), %rsi
    mov     $.Lok_len, %edx
    syscall

    mov     $231, %eax
    xor     %edi, %edi
    syscall

.Lchild:
    /* Build argv/envp on the stack with RIP-relative addresses: the flat
     * image is linked at 0x1000 but mapped at 0x400000000000, so static
     * .quad pointers would carry the wrong base. */
    sub     $128, %rsp

    /* Record a known tkill tid, block SIGTSTP (20), and make it pending:
     * the new image must keep that mask and pending bit. */
    mov     $0x1DECAF, %r12
    mov     %r12, %rdi
    mov     $218, %eax
    syscall
    cmp     %r12, %rax
    jne     .Lfail
    movq    $524288, 64(%rsp)         /* bit 19 = signal 20 */
    mov     $14, %eax                 /* rt_sigprocmask(SIG_BLOCK, set) */
    xor     %edi, %edi
    lea     64(%rsp), %rsi
    xor     %edx, %edx
    mov     $8, %r10d
    syscall
    test    %rax, %rax
    jnz     .Lfail
    mov     $200, %eax                /* tkill(0x1DECAF, SIGTSTP) */
    mov     %r12, %rdi
    mov     $20, %esi
    syscall
    test    %rax, %rax
    jnz     .Lfail

    /* Failed execve regression: argv[1] is an unmapped pointer, so the
     * sidecar reads the image but the kernel rejects argv with -EFAULT.
     * The old task must keep its fd 3 and signal state. */
    lea     .Lstage(%rip), %rax
    mov     %rax, 0(%rsp)
    movq    $16, 8(%rsp)
    movq    $0, 16(%rsp)
    lea     .Lenva(%rip), %rax
    mov     %rax, 32(%rsp)
    lea     .Lenvb(%rip), %rax
    mov     %rax, 40(%rsp)
    movq    $0, 48(%rsp)
    mov     $59, %eax
    lea     .Lpath(%rip), %rdi
    mov     %rsp, %rsi
    lea     32(%rsp), %rdx
    syscall
    cmp     $-14, %rax
    jne     .Lfail

    /* fd 3 must still be open with FD_CLOEXEC set: fcntl(3, F_GETFD). */
    mov     $72, %eax
    mov     $3, %edi
    mov     $1, %esi
    xor     %edx, %edx
    syscall
    cmp     $1, %rax
    jne     .Lfail

    /* The caught SIGUSR1 handler must still be installed. */
    mov     $13, %eax
    mov     $10, %edi
    xor     %esi, %esi
    lea     72(%rsp), %rdx
    mov     $8, %r10d
    syscall
    test    %rax, %rax
    jnz     .Lfail
    lea     .Lhandler(%rip), %rax
    cmp     %rax, 72(%rsp)
    jne     .Lfail

    /* SIG_IGN on SIGUSR2 must still be 1. */
    mov     $13, %eax
    mov     $12, %edi
    xor     %esi, %esi
    lea     72(%rsp), %rdx
    mov     $8, %r10d
    syscall
    test    %rax, %rax
    jnz     .Lfail
    mov     72(%rsp), %rax
    cmp     $1, %rax
    jne     .Lfail

    /* The blocked mask must still contain SIGTSTP bit 19. */
    movq    $0, 64(%rsp)
    mov     $14, %eax
    xor     %edi, %edi
    lea     64(%rsp), %rsi
    lea     104(%rsp), %rdx
    mov     $8, %r10d
    syscall
    test    %rax, %rax
    jnz     .Lfail
    testq   $524288, 104(%rsp)
    jz      .Lfail

    mov     $1, %eax
    mov     $1, %edi
    lea     .Lbadexec_ok(%rip), %rsi
    mov     $.Lbadexec_ok_len, %edx
    syscall

    /* Now the valid argv for the real exec. */
    lea     .Lstage(%rip), %rax
    mov     %rax, 0(%rsp)
    lea     .Lalpha(%rip), %rax
    mov     %rax, 8(%rsp)
    lea     .Lbeta(%rip), %rax
    mov     %rax, 16(%rsp)
    movq    $0, 24(%rsp)
    lea     .Lenva(%rip), %rax
    mov     %rax, 32(%rsp)
    lea     .Lenvb(%rip), %rax
    mov     %rax, 40(%rsp)
    movq    $0, 48(%rsp)

    mov     $59, %eax                 /* execve(path, argv, envp) */
    lea     .Lpath(%rip), %rdi
    mov     %rsp, %rsi
    lea     32(%rsp), %rdx
    syscall
    /* A successful execve never returns here. */
    mov     $1, %eax
    mov     $1, %edi
    lea     .Lexec_fail(%rip), %rsi
    mov     $.Lexec_fail_len, %edx
    syscall
    mov     $231, %eax
    mov     $1, %edi
    syscall

.Lvfork_exec_child:
    sub     $128, %rsp
    mov     136(%rsp), %rax          /* parent's 8(%rsp) in the shared stack */
    movabs  $0x1122334455667788, %rcx
    cmp     %rcx, %rax
    jne     .Lfail
    movabs  $0x55AA55AA11223344, %rax
    mov     %rax, 136(%rsp)
    mov     $1, %eax
    mov     $1, %edi
    lea     .Lvfork_shared_exec_child_msg(%rip), %rsi
    mov     $.Lvfork_shared_exec_child_msg_len, %edx
    syscall
    mov     $1, %eax
    mov     $1, %edi
    lea     .Lvfork_exec_child_msg(%rip), %rsi
    mov     $.Lvfork_exec_child_msg_len, %edx
    syscall

    /* Pause this child so an incorrectly unsuspended parent would get the
     * CPU and print its marker before this child reaches execve. */
    movq    $0, 64(%rsp)
    movq    $1, 72(%rsp)              /* 1 second timeout */
    movq    $0, 80(%rsp)
    mov     $202, %eax                /* futex(WAIT_PRIVATE, timeout) */
    lea     64(%rsp), %rdi
    mov     $128, %esi
    xor     %edx, %edx
    lea     72(%rsp), %r10
    syscall
    cmp     $-110, %rax               /* -ETIMEDOUT */
    je      .Lvfork_exec_delay_done
    cmp     $-11, %rax                /* -EAGAIN (no other runnable) */
    je      .Lvfork_exec_delay_done
    jmp     .Lfail

.Lvfork_exec_delay_done:
    /* Failed execve first: argv[1] is unmapped, so the kernel returns
     * -EFAULT. The vfork parent must stay blocked; it may not resume until
     * this child later execs successfully. */
    lea     .Lstage(%rip), %rax
    mov     %rax, 0(%rsp)
    movq    $16, 8(%rsp)
    movq    $0, 16(%rsp)
    lea     .Lenva(%rip), %rax
    mov     %rax, 32(%rsp)
    lea     .Lenvb(%rip), %rax
    mov     %rax, 40(%rsp)
    movq    $0, 48(%rsp)
    mov     $59, %eax
    lea     .Lpath(%rip), %rdi
    mov     %rsp, %rsi
    lea     32(%rsp), %rdx
    syscall
    cmp     $-14, %rax
    jne     .Lfail
    mov     $1, %eax
    mov     $1, %edi
    lea     .Lvfork_badexec_child_msg(%rip), %rsi
    mov     $.Lvfork_badexec_child_msg_len, %edx
    syscall
    /* Pause after the failed exec: an incorrectly woken parent would print
     * its marker before the successful exec resumes it. */
    movq    $0, 64(%rsp)
    movq    $1, 72(%rsp)
    movq    $0, 80(%rsp)
    mov     $202, %eax
    lea     64(%rsp), %rdi
    mov     $128, %esi
    xor     %edx, %edx
    lea     72(%rsp), %r10
    syscall

    /* Same signal setup as the fork child so the second stage can check
     * its post-exec state. */
    mov     $0x1DECAF, %r12
    mov     %r12, %rdi
    mov     $218, %eax
    syscall
    cmp     %r12, %rax
    jne     .Lfail
    movq    $524288, 64(%rsp)
    mov     $14, %eax
    xor     %edi, %edi
    lea     64(%rsp), %rsi
    xor     %edx, %edx
    mov     $8, %r10d
    syscall
    test    %rax, %rax
    jnz     .Lfail
    mov     $200, %eax
    mov     %r12, %rdi
    mov     $20, %esi
    syscall
    test    %rax, %rax
    jnz     .Lfail

    lea     .Lstage(%rip), %rax
    mov     %rax, 0(%rsp)
    lea     .Lalpha(%rip), %rax
    mov     %rax, 8(%rsp)
    lea     .Lbeta(%rip), %rax
    mov     %rax, 16(%rsp)
    movq    $0, 24(%rsp)
    lea     .Lenva(%rip), %rax
    mov     %rax, 32(%rsp)
    lea     .Lenvb(%rip), %rax
    mov     %rax, 40(%rsp)
    movq    $0, 48(%rsp)

    mov     $59, %eax
    lea     .Lpath(%rip), %rdi
    mov     %rsp, %rsi
    lea     32(%rsp), %rdx
    syscall
    mov     $1, %eax
    mov     $1, %edi
    lea     .Lexec_fail(%rip), %rsi
    mov     $.Lexec_fail_len, %edx
    syscall
    mov     $231, %eax
    mov     $1, %edi
    syscall

.Lcow_child:
    mov     8(%rsp), %rax             /* child's view of the pre-fork slot */
    movabs  $0x1111222233334444, %rcx
    cmp     %rcx, %rax
    jne     .Lfail
    movabs  $0x5555666677778888, %rax
    mov     %rax, 8(%rsp)             /* child write: must not reach parent */
    mov     $1, %eax
    mov     $1, %edi
    lea     .Lcow_child_msg(%rip), %rsi
    mov     $.Lcow_child_msg_len, %edx
    syscall
    mov     $231, %eax                /* exit_group(12) */
    mov     $12, %edi
    syscall
    jmp     .Lfail

.Lcow_unmap_child:
    mov     8(%rsp), %rax             /* child's pre-fork stack sentinel */
    movabs  $0x0FEDCBA987654321, %rcx
    cmp     %rcx, %rax
    jne     .Lfail
    mov     16(%rsp), %rdi            /* munmap(shared page, 4096) */
    mov     $0x1000, %esi
    mov     $11, %eax
    syscall
    test    %rax, %rax
    jne     .Lfail
    mov     $1, %eax
    mov     $1, %edi
    lea     .Lcow_unmap_child_msg(%rip), %rsi
    mov     $.Lcow_unmap_child_msg_len, %edx
    syscall
    mov     $231, %eax                /* exit_group(14) */
    mov     $14, %edi
    syscall
    jmp     .Lfail

.Lstress_child:
    mov     $1, %eax
    mov     $1, %edi
    lea     .Lstress_child_msg(%rip), %rsi
    mov     $.Lstress_child_msg_len, %edx
    syscall
    mov     $231, %eax                /* exit_group(15) */
    mov     $15, %edi
    syscall
    jmp     .Lfail

.Lsh_child:
    sub     $128, %rsp
    mov     $1, %eax
    mov     $1, %edi
    lea     .Lsh_child_msg(%rip), %rsi
    mov     $.Lsh_child_msg_len, %edx
    syscall
    /* Same pre-exec signal setup as .Lchild so stage.elf can check its
     * post-exec state on every loop iteration. */
    mov     $0x1DECAF, %r12
    mov     %r12, %rdi
    mov     $218, %eax                /* set_tid_address */
    syscall
    cmp     %r12, %rax
    jne     .Lfail
    movq    $524288, 64(%rsp)         /* bit 19 = SIGTSTP */
    mov     $14, %eax                 /* rt_sigprocmask(SIG_BLOCK, set) */
    xor     %edi, %edi
    lea     64(%rsp), %rsi
    xor     %edx, %edx
    mov     $8, %r10d
    syscall
    test    %rax, %rax
    jnz     .Lfail
    mov     $200, %eax                /* tkill(0x1DECAF, SIGTSTP) */
    mov     %r12, %rdi
    mov     $20, %esi
    syscall
    test    %rax, %rax
    jnz     .Lfail

    lea     .Lstage(%rip), %rax
    mov     %rax, 0(%rsp)
    lea     .Lalpha(%rip), %rax
    mov     %rax, 8(%rsp)
    lea     .Lbeta(%rip), %rax
    mov     %rax, 16(%rsp)
    movq    $0, 24(%rsp)
    lea     .Lenva(%rip), %rax
    mov     %rax, 32(%rsp)
    lea     .Lenvb(%rip), %rax
    mov     %rax, 40(%rsp)
    movq    $0, 48(%rsp)

    mov     $59, %eax                 /* execve(path, argv, envp) */
    lea     .Lpath(%rip), %rdi
    mov     %rsp, %rsi
    lea     32(%rsp), %rdx
    syscall
    mov     $1, %eax
    mov     $1, %edi
    lea     .Lexec_fail(%rip), %rsi
    mov     $.Lexec_fail_len, %edx
    syscall
    mov     $231, %eax
    mov     $1, %edi
    syscall
    jmp     .Lfail

.Lchld_futex_child:
    sub     $128, %rsp
    mov     $1, %eax
    mov     $1, %edi
    lea     .Lchld_futex_child_msg(%rip), %rsi
    mov     $.Lchld_futex_child_msg_len, %edx
    syscall
    mov     $231, %eax                /* exit_group(10) */
    mov     $10, %edi
    syscall
    jmp     .Lfail

.Lchld_child:
    sub     $128, %rsp
    mov     $1, %eax
    mov     $1, %edi
    lea     .Lchld_child_msg(%rip), %rsi
    mov     $.Lchld_child_msg_len, %edx
    syscall
    mov     $231, %eax                /* exit_group(9) */
    mov     $9, %edi
    syscall
    jmp     .Lfail

.Lvfork_exit_child:
    sub     $128, %rsp
    mov     136(%rsp), %rax          /* parent's 8(%rsp) in the shared stack */
    movabs  $0x8877665544332211, %rcx
    cmp     %rcx, %rax
    jne     .Lfail
    movabs  $0x0F1E2D3C4B5A6978, %rax
    mov     %rax, 136(%rsp)
    mov     $1, %eax
    mov     $1, %edi
    lea     .Lvfork_shared_exit_child_msg(%rip), %rsi
    mov     $.Lvfork_shared_exit_child_msg_len, %edx
    syscall
    mov     $1, %eax
    mov     $1, %edi
    lea     .Lvfork_exit_child_msg(%rip), %rsi
    mov     $.Lvfork_exit_child_msg_len, %edx
    syscall
    /* Give an incorrectly unsuspended parent time to run and print first. */
    movq    $0, 64(%rsp)
    movq    $1, 72(%rsp)
    movq    $0, 80(%rsp)
    mov     $202, %eax
    lea     64(%rsp), %rdi
    mov     $128, %esi
    xor     %edx, %edx
    lea     72(%rsp), %r10
    syscall
    /* Failed execve first: the parent must stay blocked until exit. */
    lea     .Lstage(%rip), %rax
    mov     %rax, 0(%rsp)
    movq    $16, 8(%rsp)
    movq    $0, 16(%rsp)
    lea     .Lenva(%rip), %rax
    mov     %rax, 32(%rsp)
    lea     .Lenvb(%rip), %rax
    mov     %rax, 40(%rsp)
    movq    $0, 48(%rsp)
    mov     $59, %eax
    lea     .Lpath(%rip), %rdi
    mov     %rsp, %rsi
    lea     32(%rsp), %rdx
    syscall
    cmp     $-14, %rax
    jne     .Lfail
    mov     $1, %eax
    mov     $1, %edi
    lea     .Lvfork_badexec_exit_msg(%rip), %rsi
    mov     $.Lvfork_badexec_exit_msg_len, %edx
    syscall
    mov     $231, %eax                /* exit_group(11) */
    mov     $11, %edi
    syscall
    jmp     .Lfail

.Lfail:
    mov     $1, %eax
    mov     $1, %edi
    lea     .Lfail_msg(%rip), %rsi
    mov     $.Lfail_msg_len, %edx
    syscall
    mov     $231, %eax
    mov     $1, %edi
    syscall

.Lchld_handler:
    mov     $1, %eax
    mov     $1, %edi
    lea     .Lchld_handler_msg(%rip), %rsi
    mov     $.Lchld_handler_msg_len, %edx
    syscall
    jmp     .Lchld_restorer

.Lchld_restorer:
    mov     $15, %eax                 /* rt_sigreturn */
    syscall
    jmp     .Lfail

.Lchld_futex_handler:
    mov     $1, %eax
    mov     $1, %edi
    lea     .Lchld_futex_handler_msg(%rip), %rsi
    mov     $.Lchld_futex_handler_msg_len, %edx
    syscall
    jmp     .Lchld_futex_restorer

.Lchld_futex_restorer:
    mov     $15, %eax                 /* rt_sigreturn */
    syscall
    jmp     .Lfail

.Lstart:        .ascii "E7EX-START\n"
.Lstart_len    = . - .Lstart
.Lwait_ok:      .ascii "E7EX-WAIT-OK\n"
.Lwait_ok_len  = . - .Lwait_ok
.Lok:           .ascii "E7EX-OK\n"
.Lok_len       = . - .Lok
.Lfail_msg:     .ascii "E7EX-FAIL\n"
.Lfail_msg_len = . - .Lfail_msg
.Lexec_fail:    .ascii "E7EX-EXEC-FAIL\n"
.Lexec_fail_len = . - .Lexec_fail
.Lbadexec_ok:   .ascii "E7EX-BADEXEC-OK\n"
.Lbadexec_ok_len = . - .Lbadexec_ok
.Lvfork_exec_child_msg: .ascii "E7VF-EXEC-CHILD\n"
.Lvfork_exec_child_msg_len = . - .Lvfork_exec_child_msg
.Lvfork_badexec_child_msg: .ascii "E7VF-BADEXEC-CHILD\n"
.Lvfork_badexec_child_msg_len = . - .Lvfork_badexec_child_msg
.Lvfork_badexec_exit_msg: .ascii "E7VF-BADEXEC-EXIT-CHILD\n"
.Lvfork_badexec_exit_msg_len = . - .Lvfork_badexec_exit_msg
.Lvfork_exec_parent: .ascii "E7VF-EXEC-PARENT\n"
.Lvfork_exec_parent_len = . - .Lvfork_exec_parent
.Lvfork_exec_wait_ok: .ascii "E7VF-EXEC-WAIT-OK\n"
.Lvfork_exec_wait_ok_len = . - .Lvfork_exec_wait_ok
.Lvfork_exit_child_msg: .ascii "E7VF-EXIT-CHILD\n"
.Lvfork_exit_child_msg_len = . - .Lvfork_exit_child_msg
.Lvfork_exit_parent: .ascii "E7VF-EXIT-PARENT\n"
.Lvfork_exit_parent_len = . - .Lvfork_exit_parent
.Lvfork_exit_wait_ok: .ascii "E7VF-EXIT-WAIT-OK\n"
.Lvfork_exit_wait_ok_len = . - .Lvfork_exit_wait_ok
.Lvfork_shared_exec_child_msg: .ascii "E7VF-SHARED-EXEC-CHILD\n"
.Lvfork_shared_exec_child_msg_len = . - .Lvfork_shared_exec_child_msg
.Lvfork_shared_exec_ok: .ascii "E7VF-SHARED-EXEC-OK\n"
.Lvfork_shared_exec_ok_len = . - .Lvfork_shared_exec_ok
.Lvfork_shared_exit_child_msg: .ascii "E7VF-SHARED-EXIT-CHILD\n"
.Lvfork_shared_exit_child_msg_len = . - .Lvfork_shared_exit_child_msg
.Lvfork_shared_exit_ok: .ascii "E7VF-SHARED-EXIT-OK\n"
.Lvfork_shared_exit_ok_len = . - .Lvfork_shared_exit_ok
.Lchld_child_msg: .ascii "E7CHLD-CHILD\n"
.Lchld_child_msg_len = . - .Lchld_child_msg
.Lchld_handler_msg: .ascii "E7CHLD-HANDLER\n"
.Lchld_handler_msg_len = . - .Lchld_handler_msg
.Lchld_resume: .ascii "E7CHLD-RESUME\n"
.Lchld_resume_len = . - .Lchld_resume
.Lchld_wait_ok: .ascii "E7CHLD-WAIT-OK\n"
.Lchld_wait_ok_len = . - .Lchld_wait_ok
.Lchld_futex_child_msg: .ascii "E7CHLD-FUTEX-CHILD\n"
.Lchld_futex_child_msg_len = . - .Lchld_futex_child_msg
.Lchld_futex_handler_msg: .ascii "E7CHLD-FUTEX-HANDLER\n"
.Lchld_futex_handler_msg_len = . - .Lchld_futex_handler_msg
.Lchld_futex_resume: .ascii "E7CHLD-FUTEX-RESUME\n"
.Lchld_futex_resume_len = . - .Lchld_futex_resume
.Lchld_futex_wait_ok: .ascii "E7CHLD-FUTEX-WAIT-OK\n"
.Lchld_futex_wait_ok_len = . - .Lchld_futex_wait_ok
.Lsh_child_msg: .ascii "E7LOOP-CHILD\n"
.Lsh_child_msg_len = . - .Lsh_child_msg
.Lsh_wait_ok: .ascii "E7LOOP-WAIT-OK\n"
.Lsh_wait_ok_len = . - .Lsh_wait_ok
.Lsh_done: .ascii "E7LOOP-OK\n"
.Lsh_done_len = . - .Lsh_done
.Lcow_child_msg: .ascii "E7COW-CHILD-OK\n"
.Lcow_child_msg_len = . - .Lcow_child_msg
.Lcow_parent_msg: .ascii "E7COW-PARENT-OK\n"
.Lcow_parent_msg_len = . - .Lcow_parent_msg
.Lcow_unmap_child_msg: .ascii "E7COW-UNMAP-CHILD\n"
.Lcow_unmap_child_msg_len = . - .Lcow_unmap_child_msg
.Lcow_unmap_parent_msg: .ascii "E7COW-UNMAP-PARENT-OK\n"
.Lcow_unmap_parent_msg_len = . - .Lcow_unmap_parent_msg
.Lstress_child_msg: .ascii "E7COW-STRESS-CHILD\n"
.Lstress_child_msg_len = . - .Lstress_child_msg
.Lstress_parent_msg: .ascii "E7COW-STRESS-PARENT-OK\n"
.Lstress_parent_msg_len = . - .Lstress_parent_msg
.Ldyn_wait_msg: .ascii "E7DYN-WAIT-OK\n"
.Ldyn_wait_msg_len = . - .Ldyn_wait_msg
.Ldyn_fail_msg: .ascii "E7DYN-EXEC-FAIL\n"
.Ldyn_fail_msg_len = . - .Ldyn_fail_msg
.Ldyn_main_path: .asciz "/tmp/e7-dyn/main"
.Lstd_wait_msg: .ascii "E7STD-WAIT-OK\n"
.Lstd_wait_msg_len = . - .Lstd_wait_msg
.Lstd_fail_msg: .ascii "E7STD-EXEC-FAIL\n"
.Lstd_fail_msg_len = . - .Lstd_fail_msg
.Lstd_main_path: .asciz "/tmp/e7-std/main"

.Lpath:     .asciz "/tmp/e7-exec/stage.elf"
.Lclo_path: .asciz "/tmp/e7-exec/cloexec"

    .balign 8
.Lhandler:
    ret
.Lstage: .asciz "e7-stage"
.Lalpha: .asciz "alpha"
.Lbeta:  .asciz "beta"
.Lenva:  .asciz "E7_EXEC_KEY=value42"
.Lenvb:  .asciz "E7_EXEC_TWO=two"
