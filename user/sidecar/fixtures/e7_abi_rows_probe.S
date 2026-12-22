/* e7_abi_rows_probe.S — the ten Python-census rows' native boot probe.
 *
 * Freestanding, one .text section, _start at file offset 0 (the flat mapper
 * enters at image_entry = 0, like e7_openat_probe.S).
 *
 * The kernel's table (kernel/linux_abi.c) now classifies ten numbers that the
 * Python candidate's census measured and this table used to leave UNKNOWN:
 * fstat 5, ioctl 16, readv 19, getcwd 79, readlink 89 (all LSC_FD — the fd
 * table and path resolution), and getuid 102, getgid 104, geteuid 107,
 * getegid 108, getrandom 318 (LSC_LOCAL — the sidecar owns them). A class is
 * a claim about WHERE the semantics live; this probe is the boot half that
 * makes the claim observable: each number is really trapped in ring 3, really
 * dispatched under its row, and really answered across the seam.
 *
 * Every one of the ten now has a sidecar arm (linux.rs's fstat/ioctl/readv/
 * getcwd/readlink/identity/getrandom cases) and a kernel reply plan where the
 * caller's out-pointer gets bytes back, so the answers below are real values,
 * not refusals. The fixture PRINTS each answer — the returned rax in hex —
 * and its committed serial is the record:
 *
 *   E7AR-START        the program ran
 *   <num> <hex>       one line per call: the syscall number, then its return
 *                     as sixteen hex digits (a negative value is an errno:
 *                     ffffffffffffffea = -22, i.e. -EINVAL)
 *   E7AR-END          every one of the ten was asked
 *   E7AR-FAIL         the scratch page could not be mapped (never a verdict
 *                     on a syscall)
 *
 * The tag is the NUMBER, not a name, for one measured reason: the sidecar
 * logs the first 24 bytes of every console write it performs
 * (`write ok len=N |...|`), and that line is written by the kernel in one
 * piece. A tag plus sixteen digits is at most 21 bytes, so each answer is
 * readable in that atomic excerpt even when another child's console bytes
 * splice into the longer console line (measured: one report's line was
 * interleaved into a kernel log line and could not be grepped at a line
 * start). Number-to-name is this header's table, above.
 *
 * The mapping, used by tests/linux_abi_rows_probe_check.sh:
 *   5 fstat   16 ioctl   19 readv   79 getcwd   89 readlink
 *   102 getuid   104 getgid   107 geteuid   108 getegid   318 getrandom
 *
 * tests/linux_abi_rows_probe_check.sh asserts, on a live boot, that all ten
 * labels appear AND that the sidecar logged all ten forwards for this child
 * (`child=e7.abi.probe.0`), which is the fact a table class alone cannot
 * show: without a row, the kernel's dispatch refuses the number as UNKNOWN at
 * the trap and no sidecar line exists at all.
 *
 * Call shapes are chosen to be honest with no fd state in this shim:
 *   fstat(1, buf)             the console descriptor, the only one a probe has
 *   ioctl(1, TCGETS, buf)     0x5401, the census's twelve-call shape
 *   readv(0, iov_len = 0, 1)  a zero-length gather: Linux reads nothing and
 *                             returns 0, so the probe never blocks on input
 *   getcwd(buf, 128)          a stack-sized ask
 *   readlink("/", buf, 128)   "/" is not a symlink; the answer is the shim's
 *   getuid/getgid/geteuid/getegid   no arguments
 *   getrandom(buf, 16, 0)     16 bytes, no GRND_* flag
 *
 * Build (build_abi_rows_probe.sh; the committed .flat is its byte-exact
 * output):
 *   gcc -nostdlib -static -no-pie -Wl,-Ttext=0x1000 -Wl,-e,_start \
 *       -o /tmp/e7_abi_rows_probe.elf e7_abi_rows_probe.S
 *   objcopy -O binary -j .text /tmp/e7_abi_rows_probe.elf \
 *       e7_abi_rows_probe.flat
 *
 * Scratch page (base in rbx): one brk page, the destination every call is
 * given — 0x00 statbuf/termios, 0x40 the readv iovec {iov_base, iov_len = 0}.
 */

    .text
    .globl _start
_start:
    lea     .Lstart(%rip), %rsi
    mov     $.Lstart_end-.Lstart, %edx
    call    .Lputs

    /* One page of scratch: every out-pointer below lands in it. */
    xor     %rdi, %rdi
    mov     $12, %eax                 /* brk(0) */
    syscall
    test    %rax, %rax
    jz      .Lfail
    test    $0xfff, %rax
    jnz     .Lfail
    mov     %rax, %rbx                /* rbx = scratch base */
    lea     0x1000(%rbx), %rdi
    mov     $12, %eax                 /* brk(base + 0x1000) */
    syscall
    cmp     %rdi, %rax
    jne     .Lfail

    /* fstat (5): fd 1, the console descriptor this probe was born with. */
    lea     .Lfstat(%rip), %r14
    mov     $.Lfstat_end-.Lfstat, %r15
    mov     $1, %edi
    mov     %rbx, %rsi
    mov     $5, %eax
    syscall
    call    .Lreport

    /* ioctl (16): 0x5401 is TCGETS, the census's twelve-call shape. */
    lea     .Lioctl(%rip), %r14
    mov     $.Lioctl_end-.Lioctl, %r15
    mov     $1, %edi
    mov     $0x5401, %esi
    mov     %rbx, %rdx
    mov     $16, %eax
    syscall
    call    .Lreport

    /* readv (19): one iovec whose length is 0, so the read returns 0 at
     * once and can never park this probe on console input. */
    lea     .Lreadv(%rip), %r14
    mov     $.Lreadv_end-.Lreadv, %r15
    mov     %rbx, 0x40(%rbx)          /* iov_base = scratch */
    movq    $0, 0x48(%rbx)            /* iov_len  = 0      */
    xor     %edi, %edi                /* fd 0              */
    lea     0x40(%rbx), %rsi
    mov     $1, %edx                  /* one iovec         */
    mov     $19, %eax
    syscall
    call    .Lreport

    /* getcwd (79). */
    lea     .Lgetcwd(%rip), %r14
    mov     $.Lgetcwd_end-.Lgetcwd, %r15
    mov     %rbx, %rdi
    mov     $128, %esi
    mov     $79, %eax
    syscall
    call    .Lreport

    /* readlink (89): "/" — the root is a directory, so Linux's own answer
     * is EINVAL; the shim's answer is what the serial records. */
    lea     .Lreadlink(%rip), %r14
    mov     $.Lreadlink_end-.Lreadlink, %r15
    lea     .Lroot(%rip), %rdi
    mov     %rbx, %rsi
    mov     $128, %edx
    mov     $89, %eax
    syscall
    call    .Lreport

    /* The four identities, in census order. */
    lea     .Lgetuid(%rip), %r14
    mov     $.Lgetuid_end-.Lgetuid, %r15
    mov     $102, %eax
    syscall
    call    .Lreport

    lea     .Lgetgid(%rip), %r14
    mov     $.Lgetgid_end-.Lgetgid, %r15
    mov     $104, %eax
    syscall
    call    .Lreport

    lea     .Lgeteuid(%rip), %r14
    mov     $.Lgeteuid_end-.Lgeteuid, %r15
    mov     $107, %eax
    syscall
    call    .Lreport

    lea     .Lgetegid(%rip), %r14
    mov     $.Lgetegid_end-.Lgetegid, %r15
    mov     $108, %eax
    syscall
    call    .Lreport

    /* getrandom (318): sixteen bytes, flags 0. */
    lea     .Lgetrandom(%rip), %r14
    mov     $.Lgetrandom_end-.Lgetrandom, %r15
    mov     %rbx, %rdi
    mov     $16, %esi
    xor     %edx, %edx
    mov     $318, %eax
    syscall
    call    .Lreport

    /* ---- Increment 45: the syscall-gap batch ---- */

    /* uname(63, scratch) and its first field. */
    lea     .Luname(%rip), %r14
    mov     $.Luname_end-.Luname, %r15
    mov     %rbx, %rdi
    mov     $63, %eax
    syscall
    call    .Lreport
    movabs  $0x00000078756e694c, %rax
    cmpq    %rax, (%rbx)
    sete    %al
    movzbl  %al, %eax
    lea     .Luname_c(%rip), %r14
    mov     $.Luname_c_end-.Luname_c, %r15
    call    .Lreport

    /* gettimeofday(96, scratch, NULL) and the pinned epoch seconds. */
    lea     .Lgtod(%rip), %r14
    mov     $.Lgtod_end-.Lgtod, %r15
    mov     %rbx, %rdi
    xor     %esi, %esi
    mov     $96, %eax
    syscall
    call    .Lreport
    movabs  $1767744000, %rax
    cmpq    %rax, (%rbx)
    sete    %al
    movzbl  %al, %eax
    lea     .Lgtod_c(%rip), %r14
    mov     $.Lgtod_c_end-.Lgtod_c, %r15
    call    .Lreport

    /* getppid(110): the parent pid the fork/spawn path stamped. */
    lea     .Lgetppid(%rip), %r14
    mov     $.Lgetppid_end-.Lgetppid, %r15
    mov     $110, %eax
    syscall
    call    .Lreport

    /* pipe(22, scratch): write "PIPE", read it back, then dup2/dup3/dup/
     * fcntl(F_DUPFD) must share the same pipe backing. */
    lea     .Lpipe(%rip), %r14
    mov     $.Lpipe_end-.Lpipe, %r15
    lea     0x100(%rbx), %rdi
    mov     $22, %eax
    syscall
    call    .Lreport
    mov     0x100(%rbx), %r12d
    mov     0x104(%rbx), %r13d
    lea     .Lpipew(%rip), %r14
    mov     $.Lpipew_end-.Lpipew, %r15
    mov     %r13d, %edi
    lea     .Ldata_pipe(%rip), %rsi
    mov     $4, %edx
    mov     $1, %eax
    syscall
    call    .Lreport
    lea     .Lpiper(%rip), %r14
    mov     $.Lpiper_end-.Lpiper, %r15
    mov     %r12d, %edi
    lea     0x120(%rbx), %rsi
    mov     $8, %edx
    xor     %eax, %eax
    syscall
    call    .Lreport
    lea     .Lpipec(%rip), %r14
    mov     $.Lpipec_end-.Lpipec, %r15
    cmpl    $0x45504950, 0x120(%rbx)
    sete    %al
    movzbl  %al, %eax
    call    .Lreport

    lea     .Ldup2(%rip), %r14
    mov     $.Ldup2_end-.Ldup2, %r15
    mov     %r13d, %edi
    mov     $8, %esi
    mov     $33, %eax
    syscall
    call    .Lreport
    lea     .Ldup2w(%rip), %r14
    mov     $.Ldup2w_end-.Ldup2w, %r15
    mov     $8, %edi
    lea     .Ldata_dup(%rip), %rsi
    mov     $4, %edx
    mov     $1, %eax
    syscall
    call    .Lreport
    lea     .Ldup2r(%rip), %r14
    mov     $.Ldup2r_end-.Ldup2r, %r15
    mov     %r12d, %edi
    lea     0x120(%rbx), %rsi
    mov     $8, %edx
    xor     %eax, %eax
    syscall
    call    .Lreport
    lea     .Ldup2c(%rip), %r14
    mov     $.Ldup2c_end-.Ldup2c, %r15
    cmpl    $0x58505544, 0x120(%rbx)
    sete    %al
    movzbl  %al, %eax
    call    .Lreport

    lea     .Ldup3(%rip), %r14
    mov     $.Ldup3_end-.Ldup3, %r15
    mov     %r13d, %edi
    mov     $9, %esi
    mov     $0x80000, %edx
    mov     $292, %eax
    syscall
    call    .Lreport
    lea     .Ldup(%rip), %r14
    mov     $.Ldup_end-.Ldup, %r15
    mov     %r13d, %edi
    mov     $32, %eax
    syscall
    call    .Lreport
    lea     .Lfdup(%rip), %r14
    mov     $.Lfdup_end-.Lfdup, %r15
    mov     %r12d, %edi
    xor     %esi, %esi
    mov     $10, %edx
    mov     $72, %eax
    syscall
    call    .Lreport
    lea     .Lfdupc(%rip), %r14
    mov     $.Lfdupc_end-.Lfdupc, %r15
    mov     %r12d, %edi
    mov     $1030, %esi
    mov     $11, %edx
    mov     $72, %eax
    syscall
    call    .Lreport
    lea     .Lfgetfd(%rip), %r14
    mov     $.Lfgetfd_end-.Lfgetfd, %r15
    mov     $11, %edi
    mov     $1, %esi
    mov     $72, %eax
    syscall
    call    .Lreport

    /* socketpair(53, AF_UNIX=1, SOCK_STREAM=1, 0, scratch). */
    lea     .Lsockp(%rip), %r14
    mov     $.Lsockp_end-.Lsockp, %r15
    mov     $1, %edi
    mov     $1, %esi
    xor     %edx, %edx
    lea     0x100(%rbx), %r10
    mov     $53, %eax
    syscall
    call    .Lreport
    mov     0x100(%rbx), %r12d
    mov     0x104(%rbx), %r13d
    mov     %r12d, 0x3f0(%rbx)
    mov     %r13d, 0x3f4(%rbx)
    lea     .Lsockw(%rip), %r14
    mov     $.Lsockw_end-.Lsockw, %r15
    mov     %r12d, %edi
    lea     .Ldata_sock(%rip), %rsi
    mov     $4, %edx
    mov     $1, %eax
    syscall
    call    .Lreport
    lea     .Lsockr(%rip), %r14
    mov     $.Lsockr_end-.Lsockr, %r15
    mov     %r13d, %edi
    lea     0x120(%rbx), %rsi
    mov     $8, %edx
    xor     %eax, %eax
    syscall
    call    .Lreport
    lea     .Lsockc(%rip), %r14
    mov     $.Lsockc_end-.Lsockc, %r15
    cmpl    $0x4b434f53, 0x120(%rbx)
    sete    %al
    movzbl  %al, %eax
    call    .Lreport

    /* pipe2(293, scratch, O_CLOEXEC=0x80000): the same pipe with flags. */
    lea     .Lpipe2(%rip), %r14
    mov     $.Lpipe2_end-.Lpipe2, %r15
    lea     0x100(%rbx), %rdi
    mov     $0x80000, %esi
    mov     $293, %eax
    syscall
    call    .Lreport
    mov     0x100(%rbx), %r12d
    mov     0x104(%rbx), %r13d
    lea     .Lpipe2w(%rip), %r14
    mov     $.Lpipe2w_end-.Lpipe2w, %r15
    mov     %r13d, %edi
    lea     .Ldata_pipe2(%rip), %rsi
    mov     $4, %edx
    mov     $1, %eax
    syscall
    call    .Lreport
    lea     .Lpipe2r(%rip), %r14
    mov     $.Lpipe2r_end-.Lpipe2r, %r15
    mov     %r12d, %edi
    lea     0x120(%rbx), %rsi
    mov     $8, %edx
    xor     %eax, %eax
    syscall
    call    .Lreport
    lea     .Lpipe2c(%rip), %r14
    mov     $.Lpipe2c_end-.Lpipe2c, %r15
    cmpl    $0x4b4f3250, 0x120(%rbx)
    sete    %al
    movzbl  %al, %eax
    call    .Lreport

    /* Increment 46: nanosleep/clock_nanosleep. */
    lea     .Lsleep(%rip), %r14
    mov     $.Lsleep_end-.Lsleep, %r15
    movq    $0, 0x200(%rbx)
    movq    $10000000, 0x208(%rbx)
    lea     0x200(%rbx), %rdi
    xor     %esi, %esi
    mov     $35, %eax
    syscall
    call    .Lreport
    lea     .Lcnsleep(%rip), %r14
    mov     $.Lcnsleep_end-.Lcnsleep, %r15
    mov     $1, %edi
    xor     %esi, %esi
    lea     0x200(%rbx), %rdx
    xor     %r10d, %r10d
    mov     $230, %eax
    syscall
    call    .Lreport

    /* getsockname(51) on the socketpair: unnamed AF_UNIX => family + len 2. */
    mov     0x3f0(%rbx), %r12d
    mov     0x3f4(%rbx), %r13d
    movq    $0, 0x220(%rbx)
    movq    $0, 0x228(%rbx)
    movl    $128, 0x2a0(%rbx)
    lea     .Lgetsockname(%rip), %r14
    mov     $.Lgetsockname_end-.Lgetsockname, %r15
    mov     %r13d, %edi
    lea     0x220(%rbx), %rsi
    lea     0x2a0(%rbx), %rdx
    mov     $51, %eax
    syscall
    call    .Lreport
    lea     .Lgetsockname_c(%rip), %r14
    mov     $.Lgetsockname_c_end-.Lgetsockname_c, %r15
    xor     %eax, %eax
    cmpl    $1, 0x220(%rbx)
    sete    %al
    cmpl    $2, 0x2a0(%rbx)
    sete    %cl
    andb    %cl, %al
    movzbl  %al, %eax
    call    .Lreport

    /* setsockopt(54): SOL_SOCKET SO_REUSEADDR=1 on the socketpair. */
    movl    $1, 0x2b0(%rbx)
    lea     .Lsetsockopt(%rip), %r14
    mov     $.Lsetsockopt_end-.Lsetsockopt, %r15
    mov     %r12d, %edi
    mov     $1, %esi
    mov     $2, %edx
    lea     0x2b0(%rbx), %r10
    mov     $4, %r8d
    mov     $54, %eax
    syscall
    call    .Lreport

    /* getsockopt(55): SOL_SOCKET SO_TYPE => SOCK_STREAM=1, len=4. */
    movl    $16, 0x2b4(%rbx)
    movl    $0xffffffff, 0x2c0(%rbx)
    lea     .Lgetsockopt(%rip), %r14
    mov     $.Lgetsockopt_end-.Lgetsockopt, %r15
    mov     %r13d, %edi
    mov     $1, %esi
    mov     $3, %edx
    lea     0x2c0(%rbx), %r10
    lea     0x2b4(%rbx), %r8
    mov     $55, %eax
    syscall
    call    .Lreport
    lea     .Lgetsockopt_c(%rip), %r14
    mov     $.Lgetsockopt_c_end-.Lgetsockopt_c, %r15
    xor     %eax, %eax
    cmpl    $1, 0x2c0(%rbx)
    sete    %al
    cmpl    $4, 0x2b4(%rbx)
    sete    %cl
    andb    %cl, %al
    movzbl  %al, %eax
    call    .Lreport

    /* sendmsg(46) with one iovec ("MSG1") on fd r12. */
    movq    $0, 0x300(%rbx)
    movl    $0, 0x308(%rbx)
    lea     0x380(%rbx), %rax
    movq    %rax, 0x310(%rbx)
    movq    $1, 0x318(%rbx)
    movq    $0, 0x320(%rbx)
    movq    $0, 0x328(%rbx)
    movq    $0, 0x330(%rbx)
    lea     .Ldata_msg(%rip), %rax
    movq    %rax, 0x380(%rbx)
    movq    $4, 0x388(%rbx)
    lea     .Lsendmsg(%rip), %r14
    mov     $.Lsendmsg_end-.Lsendmsg, %r15
    mov     %r12d, %edi
    lea     0x300(%rbx), %rsi
    xor     %edx, %edx
    mov     $46, %eax
    syscall
    call    .Lreport

    /* recvmsg(47) into one iovec at 0x3a0 on fd r13. */
    movq    $0, 0x340(%rbx)
    movq    $0, 0x348(%rbx)
    lea     0x390(%rbx), %rax
    movq    %rax, 0x350(%rbx)
    movq    $1, 0x358(%rbx)
    movq    $0, 0x360(%rbx)
    movq    $0, 0x368(%rbx)
    movq    $0, 0x370(%rbx)
    lea     0x3a0(%rbx), %rax
    movq    %rax, 0x390(%rbx)
    movq    $8, 0x398(%rbx)
    lea     .Lrecvmsg(%rip), %r14
    mov     $.Lrecvmsg_end-.Lrecvmsg, %r15
    mov     %r13d, %edi
    lea     0x340(%rbx), %rsi
    xor     %edx, %edx
    mov     $47, %eax
    syscall
    call    .Lreport
    lea     .Lrecvmsg_c(%rip), %r14
    mov     $.Lrecvmsg_c_end-.Lrecvmsg_c, %r15
    xor     %eax, %eax
    cmpl    $0x3147534d, 0x3a0(%rbx)
    sete    %al
    cmpl    $0, 0x370(%rbx)
    sete    %cl
    andb    %cl, %al
    movzbl  %al, %eax
    call    .Lreport

    lea     .Lend(%rip), %rsi
    mov     $.Lend_end-.Lend, %edx
    call    .Lputs
    xor     %edi, %edi
    mov     $231, %eax                /* exit_group */
    syscall
    jmp     .Lhang

.Lfail:
    lea     .Lfail_msg(%rip), %rsi
    mov     $.Lfail_msg_end-.Lfail_msg, %edx
    call    .Lputs
.Lhang:
    jmp     .Lhang

/* write(1, rsi, rdx) — the one console call, then back. Clobbers rdi/rax. */
.Lputs:
    mov     $1, %edi
    mov     $1, %eax
    syscall
    ret

/* One report, ONE write: r14 = tag, r15 = its length, rax = the value.
 * The line is tag ++ sixteen lowercase hex digits ++ '\n', built on the
 * stack. At most 21 bytes, so the sidecar's 24-byte write excerpt carries
 * the whole answer atomically (see the header). Clobbers
 * rax/rdi/rsi/rdx/rcx/r8/r9/r10/r11. */
.Lreport:
    sub     $72, %rsp
    mov     %rax, %r11                /* the value: the copy below uses al */
    mov     %rsp, %r8                 /* r8 = line buffer */
    xor     %ecx, %ecx
.Lrep_copy:
    cmp     %r15, %rcx
    je      .Lrep_hex
    mov     (%r14,%rcx,1), %al
    mov     %al, (%r8,%rcx,1)
    inc     %rcx
    jmp     .Lrep_copy
.Lrep_hex:
    xor     %r10d, %r10d
.Lrep_digit:
    mov     %r11, %rax
    shr     $60, %rax
    and     $0xf, %al
    lea     .Lnib(%rip), %r9
    movzbl  (%r9,%rax,1), %eax
    mov     %al, (%r8,%rcx,1)
    shl     $4, %r11
    inc     %rcx
    inc     %r10
    cmp     $16, %r10d
    jne     .Lrep_digit
    movb    $10, (%r8,%rcx,1)
    inc     %rcx
    mov     $1, %edi
    mov     %r8, %rsi
    mov     %rcx, %rdx
    mov     $1, %eax
    syscall
    add     $72, %rsp
    ret

.Lroot:
    .asciz  "/"
.Lnib:
    .ascii  "0123456789abcdef"
.Lstart:
    .ascii  "E7AR-START\n"
.Lstart_end:
.Lfstat:
    .ascii  "5 "
.Lfstat_end:
.Lioctl:
    .ascii  "16 "
.Lioctl_end:
.Lreadv:
    .ascii  "19 "
.Lreadv_end:
.Lgetcwd:
    .ascii  "79 "
.Lgetcwd_end:
.Lreadlink:
    .ascii  "89 "
.Lreadlink_end:
.Lgetuid:
    .ascii  "102 "
.Lgetuid_end:
.Lgetgid:
    .ascii  "104 "
.Lgetgid_end:
.Lgeteuid:
    .ascii  "107 "
.Lgeteuid_end:
.Lgetegid:
    .ascii  "108 "
.Lgetegid_end:
.Lgetrandom:
    .ascii  "318 "
.Lgetrandom_end:
.Ldata_pipe: .ascii "PIPE"
.Ldata_dup:  .ascii "DUPX"
.Ldata_sock: .ascii "SOCK"
.Ldata_pipe2: .ascii "P2OK"
.Ldata_msg:  .ascii "MSG1"
.Lsleep:      .ascii "35 "
.Lsleep_end:
.Lcnsleep:    .ascii "230 "
.Lcnsleep_end:
.Lgetsockname: .ascii "51 "
.Lgetsockname_end:
.Lgetsockname_c: .ascii "51c "
.Lgetsockname_c_end:
.Lsetsockopt: .ascii "54 "
.Lsetsockopt_end:
.Lgetsockopt: .ascii "55 "
.Lgetsockopt_end:
.Lgetsockopt_c: .ascii "55c "
.Lgetsockopt_c_end:
.Lsendmsg:    .ascii "46 "
.Lsendmsg_end:
.Lrecvmsg:    .ascii "47 "
.Lrecvmsg_end:
.Lrecvmsg_c:  .ascii "47c "
.Lrecvmsg_c_end:
.Lpipe2:   .ascii "293 "
.Lpipe2_end:
.Lpipe2w:  .ascii "293w "
.Lpipe2w_end:
.Lpipe2r:  .ascii "293r "
.Lpipe2r_end:
.Lpipe2c:  .ascii "293c "
.Lpipe2c_end:
.Luname:    .ascii "63 "
.Luname_end:
.Luname_c:  .ascii "63c "
.Luname_c_end:
.Lgtod:     .ascii "96 "
.Lgtod_end:
.Lgtod_c:   .ascii "96c "
.Lgtod_c_end:
.Lgetppid:  .ascii "110 "
.Lgetppid_end:
.Lpipe:     .ascii "22 "
.Lpipe_end:
.Lpipew:    .ascii "22w "
.Lpipew_end:
.Lpiper:    .ascii "22r "
.Lpiper_end:
.Lpipec:    .ascii "22c "
.Lpipec_end:
.Ldup2:     .ascii "33 "
.Ldup2_end:
.Ldup2w:    .ascii "8w "
.Ldup2w_end:
.Ldup2r:    .ascii "8r "
.Ldup2r_end:
.Ldup2c:    .ascii "8c "
.Ldup2c_end:
.Ldup3:     .ascii "292 "
.Ldup3_end:
.Ldup:      .ascii "32 "
.Ldup_end:
.Lfdup:     .ascii "72d "
.Lfdup_end:
.Lfdupc:    .ascii "72c "
.Lfdupc_end:
.Lfgetfd:   .ascii "72g "
.Lfgetfd_end:
.Lsockp:    .ascii "53 "
.Lsockp_end:
.Lsockw:    .ascii "53w "
.Lsockw_end:
.Lsockr:    .ascii "53r "
.Lsockr_end:
.Lsockc:    .ascii "53c "
.Lsockc_end:
.Lend:
    .ascii  "E7AR-END\n"
.Lend_end:
.Lfail_msg:
    .ascii  "E7AR-FAIL\n"
.Lfail_msg_end:
