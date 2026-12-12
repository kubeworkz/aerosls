/* app_hello.S — the app-bundle A1 fixture, as a LINUX program.
 *
 * A1 used to spawn its app through 310 as a flat SLS image. That image's
 * sls_puts is syscall 165; a LINUX-personality child forwards every syscall
 * to its parent's environment, and 165 is not a Linux number, so the child
 * could never print. The app is therefore a LINUX ELF, spawned by the POSIX
 * sidecar with 328 (SYS_SLS_LINUX_SPAWN), and its markers cross the shim's
 * write(1) seam like every other Linux child's.
 *
 * What it proves about the IMPORT: it opens `/app.store` — the live view of
 * the store region init granted the sidecar READ-only — and reads it twice.
 *
 *   1. offset 0, 8 bytes. The fixture extent is byte i = (i*29 + 17) & 0xFF,
 *      so this is 112e4b6885a2bfdc: the bundle's own files.
 *   2. offset 4096, 8 bytes, read ONCE and printed as "before": the import
 *      left that page zeroed, so this is eight zeros. It is printed, not
 *      dropped, because the gate needs to see that the marker was NOT there
 *      yet when the app first looked.
 *   3. the same offset, POLLED through the same open fd until it is not
 *      zero: the boot writes "LIVESTOR" there after this app is launched, so
 *      the bytes can only come from that later write. A copy of the extent
 *      would answer 0 (EOF) and print SHORT; a frozen view would time out
 *      and print NONE.
 *
 * Syscalls: openat(257), read(0), lseek(8), write(1), exit_group(231) — all
 * seams the shim already answers.
 *
 * Build (the committed .elf is the byte-exact output; build_app_hello.sh):
 *   gcc -nostdlib -static -no-pie -Wl,--build-id=none -Wl,-Ttext=0x400000 \
 *       -Wl,-e,_start -o app_hello.elf app_hello.S
 *
 * ET_EXEC at the linked vaddr: §5.1's gate accepts linked vaddrs only. r12–r15
 * are the preserved registers (the SLS ABI does not promise the argument
 * registers across a syscall); r13 is the stack buffer's base, fixed once.
 */
    .text
    .globl _start
_start:
    /* 43-byte line templates: 26-byte prefix + 16 hex digits + newline. */
    /* write(1, "[hello] linux app: starting\n", 28) */
    mov     $1, %eax
    mov     $1, %edi
    lea     .Lstart(%rip), %rsi
    mov     $.Lstart_len, %edx
    syscall

    sub     $64, %rsp
    mov     %rsp, %r13

    /* fd = openat(AT_FDCWD, "/app.store", O_RDONLY, 0) */
    mov     $257, %eax
    mov     $-100, %edi
    lea     .Lpath(%rip), %rsi
    xor     %edx, %edx
    xor     %r10d, %r10d
    syscall
    test    %rax, %rax
    js      .Lmissing
    mov     %eax, %r12d

    /* 1. read(fd, r13, 8) at offset 0 — the extent's own first bytes. */
    mov     $0, %eax
    mov     %r12d, %edi
    mov     %r13, %rsi
    mov     $8, %edx
    syscall
    cmp     $8, %rax
    jne     .Lmissing
    lea     .Lextent(%rip), %rsi
    lea     16(%r13), %rdi
    mov     $.Lline_len, %ecx
    rep     movsb
    call    .Lhex_encode
    mov     $1, %eax
    mov     $1, %edi
    lea     16(%r13), %rsi
    mov     $.Lline_len, %edx
    syscall

    /* 2. FIRST read of offset 4096, printed as it came back. The import left
     *    that page zeroed, and the boot writes the marker only after this app
     *    is running, so this line is the "before" — it must be eight zeros.
     *    If it already held the marker, the poll below would prove nothing. */
    call    .Lread4096
    test    %rax, %rax
    js      .Lshort
    cmp     $8, %rax
    jne     .Lshort
    lea     .Lbefore(%rip), %rsi
    lea     16(%r13), %rdi
    mov     $.Lline_len, %ecx
    rep     movsb
    call    .Lhex_encode
    mov     $1, %eax
    mov     $1, %edi
    lea     16(%r13), %rsi
    mov     $.Lline_len, %edx
    syscall

    /* 3. Poll the same offset through the SAME open fd until the marker
     *    appears. This is the retry path: the bytes were not there the first
     *    time, so seeing them now can only come from the boot's later write
     *    into the region. */
    mov     $1000000, %r14d
.Lpoll:
    call    .Lread4096
    test    %rax, %rax
    js      .Lshort
    cmp     $8, %rax
    jne     .Lshort
    mov     (%r13), %rax
    test    %rax, %rax
    jnz     .Lmarker
    dec     %r14d
    jnz     .Lpoll
    /* write(1, "[hello] linux app: marker NONE\n", 31) */
    mov     $1, %eax
    mov     $1, %edi
    lea     .Lnone(%rip), %rsi
    mov     $.Lnone_len, %edx
    syscall
    jmp     .Lpolldone

.Lmarker:
    lea     .Lmarkert(%rip), %rsi
    lea     16(%r13), %rdi
    mov     $.Lline_len, %ecx
    rep     movsb
    call    .Lhex_encode
    mov     $1, %eax
    mov     $1, %edi
    lea     16(%r13), %rsi
    mov     $.Lline_len, %edx
    syscall

.Lpolldone:
    add     $64, %rsp
    jmp     .Ldone

.Lmissing:
    /* write(1, "[hello] linux app: store MISSING\n", 33) */
    mov     $1, %eax
    mov     $1, %edi
    lea     .Lmiss(%rip), %rsi
    mov     $.Lmiss_len, %edx
    syscall
    add     $64, %rsp
    jmp     .Ldone

.Lshort:
    /* write(1, "[hello] linux app: marker SHORT\n", 32) */
    mov     $1, %eax
    mov     $1, %edi
    lea     .Lshrt(%rip), %rsi
    mov     $.Lshrt_len, %edx
    syscall
    add     $64, %rsp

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

/* lseek(fd, 4096, SEEK_SET) then read(fd, r13, 8); returns the read's count in
 * rax (a negative errno stays negative). Called with r12 = fd, r13 = buffer. */
.Lread4096:
    mov     $8, %eax
    mov     %r12d, %edi
    mov     $4096, %esi
    xor     %edx, %edx
    syscall
    test    %rax, %rax
    js      .Lrdbad
    mov     $0, %eax
    mov     %r12d, %edi
    mov     %r13, %rsi
    mov     $8, %edx
    syscall
.Lrdbad:
    ret

/* Hex-encode the 8 bytes at r13 into 16 bytes at r13+42. Preserves nothing
 * but r13 and the callee-saved set; the caller reloads what it needs. */
.Lhex_encode:
    lea     .Lhexdigits(%rip), %rbx
    xor     %ecx, %ecx
1:
    movzbl  (%r13,%rcx,1), %edx
    mov     %edx, %eax
    shr     $4, %eax
    and     $0xF, %edx
    movzbl  (%rbx,%rax,1), %r8d
    mov     %r8b, 42(%r13,%rcx,2)
    movzbl  (%rbx,%rdx,1), %r8d
    mov     %r8b, 43(%r13,%rcx,2)
    inc     %rcx
    cmp     $8, %rcx
    jne     1b
    ret

.Lpath:
    .asciz  "/app.store"
.Lhexdigits:
    .ascii  "0123456789abcdef"
.Lstart:
    .ascii  "[hello] linux app: starting\n"
    .set    .Lstart_len, . - .Lstart
.Lextent:
    .ascii  "[hello] linux app: extent ................\n"
    .set    .Lline_len, . - .Lextent
.Lbefore:
    .ascii  "[hello] linux app: before ................\n"
    .set    .Lbefore_len, . - .Lbefore
.Lmarkert:
    .ascii  "[hello] linux app: marker ................\n"
    .set    .Lmarkert_len, . - .Lmarkert
.Lnone:
    .ascii  "[hello] linux app: marker NONE\n"
    .set    .Lnone_len, . - .Lnone
.Lmiss:
    .ascii  "[hello] linux app: store MISSING\n"
    .set    .Lmiss_len, . - .Lmiss
.Lshrt:
    .ascii  "[hello] linux app: marker SHORT\n"
    .set    .Lshrt_len, . - .Lshrt
.Ldonemsg:
    .ascii  "[hello] linux app: done\n"
    .set    .Ldone_len, . - .Ldonemsg
