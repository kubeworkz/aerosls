/* app_hello.S — the app-bundle A1 fixture, as a LINUX program.
 *
 * A1 used to spawn its app through 310 as a flat SLS image. That image's
 * sls_puts is syscall 165; a LINUX-personality child forwards every syscall
 * to its parent's environment, and 165 is not a Linux number, so the child
 * could never print. The app is therefore a LINUX ELF, spawned by the POSIX
 * sidecar with 328 (SYS_SLS_LINUX_SPAWN), and its markers cross the shim's
 * write(1) seam like every other Linux child's.
 *
 * Two write(1)s and exit_group(231). Nothing else: this fixture exists to
 * show that the IMPORTED bytes are the bytes that ran, so every answer it
 * needs (write, exit_group) is a seam the shim already serves.
 *
 * Build (the committed .elf is the byte-exact output; build_app_hello.sh):
 *   gcc -nostdlib -static -no-pie -Wl,--build-id=none -Wl,-Ttext=0x400000 \
 *       -Wl,-e,_start -o app_hello.elf app_hello.S
 *
 * ET_EXEC at the linked vaddr: §5.1's gate accepts linked vaddrs only, and
 * the kernel's ELF mapper copies the bytes out of the staging buffer, so the
 * fixture needs no fixups at import.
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

    /* write(1, "[hello] linux app: done\n", 24) */
    mov     $1, %eax
    mov     $1, %edi
    lea     .Ldone(%rip), %rsi
    mov     $.Ldone_len, %edx
    syscall

    /* exit_group(0) — the sidecar reaps; this task never runs again. */
    mov     $231, %eax
    xor     %edi, %edi
    syscall
.Lpark:
    jmp     .Lpark

.Lstart:
    .ascii  "[hello] linux app: starting\n"
    .set    .Lstart_len, . - .Lstart
.Ldone:
    .ascii  "[hello] linux app: done\n"
    .set    .Ldone_len, . - .Ldone
