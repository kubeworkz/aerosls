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
.Lend:
    .ascii  "E7AR-END\n"
.Lend_end:
.Lfail_msg:
    .ascii  "E7AR-FAIL\n"
.Lfail_msg_end:
