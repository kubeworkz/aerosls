/* app_hello.S — the app-bundle A1 fixture, as a LINUX program.
 *
 * A1 used to spawn its app through 310 as a flat SLS image. That image's
 * sls_puts is syscall 165; a LINUX-personality child forwards every syscall
 * to its parent's environment, and 165 is not a Linux number, so the child
 * could never print. The app is therefore a LINUX ELF, spawned by the POSIX
 * sidecar with 328 (SYS_SLS_LINUX_SPAWN), and its markers cross the shim's
 * write(1) seam like every other Linux child's.
 *
 * What it proves about the IMPORT: it opens `/tmp/app.extent` — the file the
 * sidecar published from the bundle's extent through the READ-only MEM grant
 * init sent — reads its first 8 bytes, and writes them as hex. The fixture
 * extent is byte i = (i*29 + 17) & 0xFF, so the first 8 bytes are
 * 112e4b6885a2bfdc. A line with any other value means the app read some
 * other bytes.
 *
 * Syscalls: openat(257), read(0), write(1), exit_group(231) — all seams the
 * shim already answers.
 *
 * Build (the committed .elf is the byte-exact output; build_app_hello.sh):
 *   gcc -nostdlib -static -no-pie -Wl,--build-id=none -Wl,-Ttext=0x400000 \
 *       -Wl,-e,_start -o app_hello.elf app_hello.S
 *
 * ET_EXEC at the linked vaddr: §5.1's gate accepts linked vaddrs only, and
 * the kernel's ELF mapper copies the bytes out of the staging buffer, so the
 * fixture needs no fixups at import. r12–r15 are the preserved registers
 * (the SLS ABI does not promise the argument registers across a syscall).
 */
    .text
    .globl _start
_start:
    /* write(1, "[hello] linux app: starting\n", 28) */
    mov     $1, %eax
    mov     $1, %edi
    lea     .Lstart(%rip), %rsi
    mov     $.Lstart_len, %edx
    syscall

    /* fd = openat(AT_FDCWD, "/tmp/app.extent", O_RDONLY, 0) */
    mov     $257, %eax
    mov     $-100, %edi
    lea     .Lpath(%rip), %rsi
    xor     %edx, %edx
    xor     %r10d, %r10d
    syscall
    test    %rax, %rax
    js      .Lmissing
    mov     %eax, %r12d

    /* n = read(fd, buf, 8); buf is the stack below */
    sub     $64, %rsp
    mov     $0, %eax
    mov     %r12d, %edi
    mov     %rsp, %rsi
    mov     $8, %edx
    syscall
    cmp     $8, %rax
    jne     .Lmissing

    /* Copy the "...extent ................\n" template to rsp+16 and fill
     * its 16 dots with hex. ONE write: the sidecar's console is shared with
     * the boot's other work, and three writes let another line land between
     * them (measured), splitting the value the gate must read as one line. */
    lea     .Ltemplate(%rip), %rsi
    lea     16(%rsp), %rdi
    mov     $.Ltemplate_len, %ecx
    rep     movsb

    lea     .Lhexdigits(%rip), %rbx
    xor     %ecx, %ecx
.Lhex_loop:
    movzbl  (%rsp,%rcx,1), %edx
    mov     %edx, %eax
    shr     $4, %eax
    and     $0xF, %edx
    movzbl  (%rbx,%rax,1), %r8d
    mov     %r8b, 42(%rsp,%rcx,2)
    movzbl  (%rbx,%rdx,1), %r8d
    mov     %r8b, 43(%rsp,%rcx,2)
    inc     %rcx
    cmp     $8, %rcx
    jne     .Lhex_loop

    /* write(1, line, 43) */
    mov     $1, %eax
    mov     $1, %edi
    lea     16(%rsp), %rsi
    mov     $.Ltemplate_len, %edx
    syscall
    add     $64, %rsp
    jmp     .Ldone

.Lmissing:
    /* write(1, "[hello] linux app: extent MISSING\n", 34) */
    mov     $1, %eax
    mov     $1, %edi
    lea     .Lmiss(%rip), %rsi
    mov     $.Lmiss_len, %edx
    syscall

.Ldone:
    /* write(1, "[hello] linux app: done\n", 24) */
    mov     $1, %eax
    mov     $1, %edi
    lea     .Ldonemsg(%rip), %rsi
    mov     $.Ldone_len, %edx
    syscall

    /* exit_group(0) — the sidecar reaps; this task never runs again. */
    mov     $231, %eax
    xor     %edi, %edi
    syscall
.Lpark:
    jmp     .Lpark

.Lpath:
    .asciz  "/tmp/app.extent"
.Lhexdigits:
    .ascii  "0123456789abcdef"
.Lstart:
    .ascii  "[hello] linux app: starting\n"
    .set    .Lstart_len, . - .Lstart
.Ltemplate:
    .ascii  "[hello] linux app: extent ................\n"
    .set    .Ltemplate_len, . - .Ltemplate
.Lmiss:
    .ascii  "[hello] linux app: extent MISSING\n"
    .set    .Lmiss_len, . - .Lmiss
.Ldonemsg:
    .ascii  "[hello] linux app: done\n"
    .set    .Ldone_len, . - .Ldonemsg
