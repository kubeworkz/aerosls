/* ro_access_probe.S — guest-console proof that access(21) with W_OK on a
 * read-only aerofs path returns EROFS.
 *
 * Test-only fixture for the e7_ro_access sidecar profile. The profile seeds a
 * tenant environment's root ramdisk with a v1 (read-only) aerofs image and
 * stages this ELF at /tmp/ro_access_probe. The guard drives the environment
 * console (the BusyBox ash the tenant runs), executes /tmp/ro_access_probe,
 * and reads these positive markers from the console stream:
 *
 *   ROACCESS-FOK-OK       access("/root", F_OK) returned 0: the path exists
 *                         and the access syscall itself works.
 *   ROACCESS-WOK-EROFS    access("/root", W_OK) returned exactly -30
 *                         (-EROFS): the read-only v1 aerofs mount refuses
 *                         W_OK even for uid 0.
 *   ROACCESS-TMP-OK       access("/tmp", W_OK) returned 0: the writable ramfs
 *                         mount still grants W_OK (the control).
 *
 * A wrong result prints the matching ROACCESS-*-BAD marker instead. The probe
 * ends with exit_group(0); the guard requires every OK marker and none of the
 * BAD markers.
 *
 * Build (build_ro_access_probe.sh produces fixtures/ro_access_probe.elf):
 *   gcc -nostdlib -static -no-pie -Wl,--build-id=none -Wl,-Ttext=0x400000 \
 *       -Wl,-e,_start -o ro_access_probe.elf ro_access_probe.S
 *
 * Everything lives in .text so the ELF has one linked segment at 0x400000,
 * the same shape as the E7 candidate fixture the ELF mapper is tested on.
 */
    .text
    .globl _start
_start:
    /* Control 1: access("/root", F_OK) must return 0. */
    lea     .Lpath(%rip), %rdi
    xor     %esi, %esi
    mov     $21, %eax
    syscall
    test    %rax, %rax
    jnz     .Lfok_bad
    lea     .Lfok_ok(%rip), %rsi
    mov     $.Lfok_ok_end-.Lfok_ok, %edx
    jmp     .Lfok_write
.Lfok_bad:
    lea     .Lfok_bad_msg(%rip), %rsi
    mov     $.Lfok_bad_end-.Lfok_bad_msg, %edx
.Lfok_write:
    mov     $1, %edi
    mov     $1, %eax
    syscall

    /* The assertion: access("/root", W_OK) must return exactly -30 (-EROFS). */
    lea     .Lpath(%rip), %rdi
    mov     $2, %esi
    mov     $21, %eax
    syscall
    cmp     $-30, %rax
    jne     .Lwok_bad
    lea     .Lwok_ok(%rip), %rsi
    mov     $.Lwok_ok_end-.Lwok_ok, %edx
    jmp     .Lwok_write
.Lwok_bad:
    lea     .Lwok_bad_msg(%rip), %rsi
    mov     $.Lwok_bad_end-.Lwok_bad_msg, %edx
.Lwok_write:
    mov     $1, %edi
    mov     $1, %eax
    syscall

    /* Control 2: access("/tmp", W_OK) on the writable ramfs must return 0. */
    lea     .Ltmppath(%rip), %rdi
    mov     $2, %esi
    mov     $21, %eax
    syscall
    test    %rax, %rax
    jnz     .Ltmp_bad
    lea     .Ltmp_ok(%rip), %rsi
    mov     $.Ltmp_ok_end-.Ltmp_ok, %edx
    jmp     .Ltmp_write
.Ltmp_bad:
    lea     .Ltmp_bad_msg(%rip), %rsi
    mov     $.Ltmp_bad_end-.Ltmp_bad_msg, %edx
.Ltmp_write:
    mov     $1, %edi
    mov     $1, %eax
    syscall

    /* exit_group(0) */
    xor     %edi, %edi
    mov     $231, %eax
    syscall
.Lhang:
    jmp     .Lhang

.Lpath:
    .asciz  "/root"
.Ltmppath:
    .asciz  "/tmp"

.Lfok_ok:
    .ascii  "ROACCESS-FOK-OK\n"
.Lfok_ok_end:
.Lfok_bad_msg:
    .ascii  "ROACCESS-FOK-BAD\n"
.Lfok_bad_end:

.Lwok_ok:
    .ascii  "ROACCESS-WOK-EROFS\n"
.Lwok_ok_end:
.Lwok_bad_msg:
    .ascii  "ROACCESS-WOK-BAD\n"
.Lwok_bad_end:

.Ltmp_ok:
    .ascii  "ROACCESS-TMP-OK\n"
.Ltmp_ok_end:
.Ltmp_bad_msg:
    .ascii  "ROACCESS-TMP-BAD\n"
.Ltmp_bad_end:
