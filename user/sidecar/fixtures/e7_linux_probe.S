/* e7_linux_probe.S — E7's first Linux-personality task, as a payload
 * (AeroSLS-Linux-ABI-Shim-Design-v0.1.md §3.3 steps 5-7, boot proof).
 *
 * Freestanding, position-independent, ONE .text section, _start at the
 * section's start — the kernel's flat sidecar-image mapper
 * (kernel/cap.c cap_create_sidecar_in_personality step 5) copies the file
 * at USER_PROC_CODE_BASE and enters at image_entry = offset 0.
 *
 * Build (the committed .flat is the byte-exact output; build_probe.sh):
 *   gcc -nostdlib -static -no-pie -Wl,-Ttext=0x1000 -Wl,-e,_start \
 *       -o probe.elf e7_linux_probe.S
 *   objcopy -O binary -j .text probe.elf e7_linux_probe.flat
 *
 * The sequence is a machine-checked argument about the round trip:
 *   218 (set_tid_address) — §5.6's store-and-ignore: the answer must be
 *       the argument echo itself (args[0] -> rax). A mismatch issues the
 *       MARKER number 391, whose ABSENCE the boot evidence asserts.
 *   39  — outside the census: the sidecar answers CAP_ENOSYS (-10) and
 *       §5.7's map must deliver -38 into rax, never the raw CAP code. A
 *       mismatch issues MARKER 392 (also asserted absent).
 *   40  — a third full round trip; its arrival is the sidecar's
 *       `[E7] linux: num=40 -> ENOSYS` line.
 *   158 (arch_prctl, ARCH_SET_FS) — §5.3's one kernel semantic: the grant
 *       must MOVE the MSR or the %fs read below walks into unmapped linear
 *       0 and this task dies with every following line absent from the log;
 *       its success latches as number 187 (0xBB, present only on success)
 *       and its wrong-place variant issues MARKER 393 (absent, like 391/392).
 *   1 (write, the fd class) — E7 increment 5's byte crossing: the bytes
 *       live in THIS task's address space (a separate cr3 by §3.5), so
 *       the kernel must copy them out before the sidecar's fd table can
 *       perform them on the console. The string .Lmsg is the POSITIVE
 *       marker: it reaches the serial log iff plan, copy, message,
 *       payload check, fd table and console all held, and iff it did, rax
 *       must equal its length. The same write to a descriptor that does
 *       not exist must answer -EBADF exactly; anything else — a short or
 *       failed write, a wrong error — issues MARKER 394 (asserted
 *       ABSENT, the 391/392/393 discipline).
 *   12 (brk, the mem class) — E7 increment 6's budget span (§5.4): brk(0)
 *       must come back as a page-aligned, nonzero break; brk(base+0x2000)
 *       must ECHO the request (the grant); the fresh heap page must READ
 *       ZERO (the kernel zero-fills every frame it maps — a recycled
 *       frame must not carry its last tenant's bytes into this task);
 *       writing "E7MEM-BRK-OK\n" into that page and write(1, page, 13)
 *       must return 13 — the bytes crossing through increment 5's seam
 *       FROM THE HEAP ITSELF is what proves the mapping is real; brk far
 *       past the 64 KiB budget must come back as the UNCHANGED current
 *       break (Linux's brk failure shape — the current break, NOT
 *       -ENOMEM); mprotect(W|X) must be exactly -EPERM. Each wrong
 *       outcome issues its own MARKER — 395 (the seam lied: bad base or
 *       grant echo), 396 (a fresh heap page was not zero), 397 (the
 *       budget refusal moved the break anyway), 398 (W|X was not
 *       refused) — all asserted ABSENT, the 391/392 discipline.
 *   9 (mmap, the mem class) — E7 increment 16's anonymous-map half
 *       (§5.4): mmap(NULL, 4096, RW, ANON|PRIVATE) must come back
 *       page-aligned, nonzero and INSIDE the span (the ledger's cursor
 *       hands out the span's top page); that page must READ ZERO and
 *       carry "E7MEM-MMAP-OK\n" out through write(1, page, 14) — the
 *       bytes crossing FROM THE MAPPED PAGE, the brk twin; the guard
 *       mmap(base, 4096, PROT_NONE, FIXED|ANON|PRIVATE) must echo the
 *       base EXACTLY (Linux MAP_FIXED replaces the brk heap's first
 *       page — never touched again below); mmap(W|X) must be exactly
 *       -EPERM (the §5.4 twin); and a 1 MiB arena — 16x the span —
 *       must be exactly -ENOMEM (the budget shape; unlike brk, mmap's
 *       failure shape IS an errno). Each wrong outcome issues its own
 *       MARKER — 399 (the arena grant lied: errno, alignment or
 *       span), 400 (a fresh arena page was not zero), 401 (the FIXED
 *       guard did not echo the base), 402 (mmap's W|X was not refused),
 *       403 (the over-budget arena was not -ENOMEM) — asserted ABSENT,
 *       the 391/392 discipline.
 *   11 (munmap, the mem class) — E7 increment 25's last memory seam
 *       (§5.4): munmap(arena, 0x1000) must succeed (rax 0), a second
 *       call over the same range must also succeed (POSIX: the kernel's
 *       page tables are the truth, and there is nothing left to free),
 *       and munmap(base, 0x1000) below the current break must be
 *       exactly -EINVAL (-22) — v1 keeps the break's pages with brk.
 *       The successful unmap writes "E7MEM-MUNMAP-OK\n" (16 bytes)
 *       through increment 5's seam; any wrong outcome issues MARKER 404,
 *       asserted ABSENT with the map block's.
 *   10 (mprotect, the soft half of §10.15) — after the map block has
 *       proved its own pages, mprotect(base+0x1000, 0x1000, PROT_NONE)
 *       must return 0: the kernel keeps the second brk page's frame and
 *       installs a present, supervisor-only soft leaf. The positive marker
 *       "E7MEM-SOFT-OK\n" (14 bytes) is written through the fd seam —
 *       proof the transition completed before the page is touched — then a
 *       READ of that page must take a Ring-3 #PF (error=0x5, a user access
 *       to a present supervisor page). The task's death IS the observation:
 *       this shim has no signal frames, so there is no handler to return to.
 *       A refused mprotect issues MARKER 405; a read that succeeds issues
 *       MARKER 406 (the U/S clear or SOFT_NONE was lost) — both asserted
 *       ABSENT. The page is the SECOND brk page because 5m's PROT_NONE
 *       MAP_FIXED replaced the first with a reservation that has no frame
 *       for mprotect to protect.
 *   231 (exit_group) — the sidecar reaps; no reply is owed and this task
 *       never runs again (the hang below is unreachable by design).
 *
 * Registers: immediates only, and the preserved values live in r12–r15 —
 * callee-saved, pushed by the entry stub and restored by the park/resume
 * (park_ctx) — because the kernel's SLS ABI does NOT promise the argument
 * registers survive a syscall return. The mmap block's FLAGS argument
 * rides %r10, never %rcx: SYSCALL itself clobbers rcx (the psABI's fourth
 * syscall argument register is r10) — measured: flags in rcx arrive as 0
 * and the arena request is refused by name.
 */
    .text
    .globl _start
_start:
    /* 1. set_tid_address(0x1DECAF): rax must return 0x1DECAF. */
    mov     $0x1DECAF, %r12
    mov     %r12, %rdi
    mov     $218, %eax
    syscall
    cmp     %r12, %rax
    je      .Ltid_ok
    mov     $391, %eax          /* MARKER: 218's ret did not echo the arg */
    syscall
.Ltid_ok:
    /* 2. syscall 39 (outside the census): rax must return -38 (-ENOSYS),
     *    which only happens if the sidecar's CAP status was mapped. */
    mov     $39, %eax
    syscall
    cmp     $-38, %rax
    je      .Lenosys_ok
    mov     $392, %eax          /* MARKER: the reply status was not mapped */
    syscall
.Lenosys_ok:
    /* 3. a third round trip: 40 must ARRIVE (the sidecar logs it). */
    mov     $40, %eax
    syscall
    /* 4. arch_prctl(ARCH_SET_FS, &_start) — §5.3's one kernel semantic.
     *    rdi = cmd 0x1002, rsi = a user-canonical MAPPED address (the
     *    image's own _start: USER_PROC_CODE_BASE + 0). Outcomes, each
     *    visible in the serial log:
     *      - DENIED: rax != 0 -> .Lhang, and NO latch line appears;
     *      - granted but the MSR did not move: %fs:0 reads linear 0
     *        (never mapped) -> #PF -> this task dies -> nothing below
     *        runs, not even exit_group;
     *      - success: direct read == %fs read, latch 187 (0xBB) issues,
     *        and the sidecar's `[E7] linux: num=000000BB -> ENOSYS` is the
     *        POSITIVE marker — its presence IS the assertion;
     *      - the base moved but to the wrong place: MARKER 393 (asserted
     *        ABSENT — the 391/392 discipline).
     *
     *    Register discipline, learned from the live boot that faulted
     *    here: the target address rides r15 (callee-saved — park_ctx
     *    preserves r12..r15), NEVER r8: the resume clobbers caller-saved
     *    registers, and the first run read `(%r8)` with r8 left at a
     *    kernel scratch value (fault addr 0x16/0x10 across two boots).
     *    And the %fs operand is displacement 0, not the address again:
     *    linear = FS_BASE + disp, so with FS_BASE = _start the read that
     *    proves the base landed is %fs:0 — adding _start twice would ask
     *    for 0x8000_0000_0000, non-canonical by construction. */
    lea     _start(%rip), %r15
    mov     %r15, %rsi
    mov     $0x1002, %edi          /* ARCH_SET_FS */
    mov     $158, %eax
    syscall
    test    %rax, %rax
    jnz     .Lhang                 /* refused: parked forever, no latch */
    mov     (%r15), %r13           /* the eight bytes at _start, direct  */
    mov     %fs:0, %r14            /* FS_BASE + 0 == _start iff applied  */
    cmp     %r13, %r14
    je      .Lfs_ok
    mov     $393, %eax             /* MARKER: base wrong-but-mapped */
    syscall
    jmp     .Lfs_done
.Lfs_ok:
    mov     $187, %eax             /* LATCH: the applied FS base read back */
    syscall
.Lfs_done:
    /* 5. write(1, .Lmsg, .Lmsgend-.Lmsg) — the fd class (E7 increment 5):
     *    the kernel's copy out of THIS task's address space, then the
     *    sidecar's fd table, then the console. rax must equal the count;
     *    then the same write to descriptor 0x77 (never opened — open() is
     *    still ENOSYS, so no fd beyond 0/1/2 can exist) must come back
     *    exactly -EBADF (-9, CAP_EBADF's map), not a fabricated number and
     *    not a success. Either wrong issues MARKER 394, asserted ABSENT by
     *    the evidence. Argument registers are set fresh immediately before
     *    each trap — only r12/r15 survive the park, and neither is needed
     *    past the fs block above. */
    lea     .Lmsg(%rip), %rsi
    mov     $1, %edi                /* fd 1 — the task's console      */
    mov     $.Lmsgend-.Lmsg, %edx   /* count: the message's own length */
    mov     $1, %eax
    syscall
    cmp     $.Lmsgend-.Lmsg, %rax
    jne     .Lfd_bad                /* failed or short: not a write   */
    lea     .Lmsg(%rip), %rsi
    mov     $0x77, %edi             /* a descriptor that cannot exist */
    mov     $.Lmsgend-.Lmsg, %edx
    mov     $1, %eax
    syscall
    cmp     $-9, %rax               /* -EBADF, and only -EBADF        */
    je      .Lfd_done
.Lfd_bad:
    mov     $394, %eax              /* MARKER: the fd-class seam lied */
    syscall
.Lfd_done:
    /* 5b. brk(0) — the mem class (E7 increment 6, §5.4): the budget
     *    span's base must come back page-aligned and nonzero (the span
     *    sits directly above this task's stack, decided at create from
     *    the manifest's BUDGET record). r12 holds it across every park
     *    below — callee-saved, like the fs block's r15. */
    xor     %rdi, %rdi
    mov     $12, %eax
    syscall
    test    %rax, %rax
    jz      .Lmem_bad            /* zero is not a break */
    test    $0xfff, %rax
    jnz     .Lmem_bad            /* the span starts page-aligned */
    mov     %rax, %r12           /* r12 = heap base */
    /* 5c. brk(base+0x2000) — a growth INSIDE the 64 KiB budget must be
     *    granted: rax must echo the request exactly (the kernel maps the
     *    granted pages with fresh partition-charged frames; the sidecar's
     *    ledger and the kernel's stamped span are the same truth). */
    lea     0x2000(%r12), %r13
    mov     %r13, %rdi
    mov     $12, %eax
    syscall
    cmp     %r13, %rax
    jne     .Lmem_bad            /* the grant did not echo the request */
    /* 5d. the fresh heap page must READ ZERO — the kernel zero-fills
     *    every frame it maps (the pool recycles frames across tasks and
     *    partitions; an unzeroed frame would leak its last tenant's
     *    bytes into this task's heap). A non-zero read is a different
     *    failure than a bad grant, hence its own marker. */
    cmpq    $0, (%r12)
    jne     .Lmem_zero_bad
    /* 5e. the memory is REAL: build "E7MEM-BRK-OK\n" (13 bytes) IN the
     *    new heap page, then write(1, page, 13) through increment 5's
     *    seam — the kernel copies the bytes out of this task's OWN
     *    freshly-mapped heap, the fd table performs them on the console.
     *    The string on serial IS the proof the page exists and is
     *    writable; rax must return 13. */
    movabs  $0x52422D4D454D3745, %rax    /* "E7MEM-BR" (little-endian) */
    mov     %rax, (%r12)
    movabs  $0x00000A4B4F2D4B, %rax      /* "K-OK\n" + NULs            */
    mov     %rax, 8(%r12)
    lea     (%r12), %rsi
    mov     $1, %edi                /* fd 1 — the task's console      */
    mov     $13, %edx
    mov     $1, %eax
    syscall
    cmp     $13, %rax
    jne     .Lmem_bad            /* the heap write failed or came back short */
    /* 5f. brk(base+128 KiB) — past the 64 KiB budget: the break must NOT
     *    move, and the answer must be the UNCHANGED current break
     *    (r13), which is Linux's own brk failure shape — the current
     *    break, NOT -ENOMEM. A negative rax here would be a lie no
     *    libc's brk wrapper is written against. */
    lea     0x20000(%r12), %r14
    mov     %r14, %rdi
    mov     $12, %eax
    syscall
    cmp     %r13, %rax
    jne     .Lmem_budget_bad
    /* 5g. mprotect(heap, 0x1000, PROT_WRITE|PROT_EXEC) — §5.4's W^X
     *    refusal must come back exactly -EPERM (-1): simultaneous
     *    write+execute is refused by the shim itself, and -1 is what the
     *    §5.7 map delivers for CAP_EPERM (-12). prot is 0x6 — WRITE(0x2)
     *    | EXEC(0x4); 0x3 would be READ|WRITE, which must NOT be refused. */
    mov     %r12, %rdi
    mov     $0x1000, %esi
    mov     $6, %edx             /* PROT_WRITE|PROT_EXEC */
    mov     $10, %eax
    syscall
    cmp     $-1, %rax
    je      .Lmmap               /* the W|X twin passed: the map block  */
    mov     $398, %eax           /* MARKER: W|X was not refused as -EPERM */
    syscall
    jmp     .Lmem_done

    /* 5h. mmap(NULL, 0x1000, PROT_READ|PROT_WRITE, ANON|PRIVATE) — the
     *    measured allocator's arena shape (increment 16). The answer
     *    must be page-aligned, nonzero, and INSIDE the span: below
     *    base+64 KiB, where the ledger's descending cursor hands out
     *    the span's TOP page. fd/offset ride -1/0 as the census
     *    measured them (ignored for ANONYMOUS). */
.Lmmap:
    xor     %rdi, %rdi          /* addr = NULL                        */
    mov     $0x1000, %esi       /* len                                */
    mov     $3, %edx            /* PROT_READ|PROT_WRITE               */
    mov     $0x22, %r10         /* flags — R10, not RCX: syscall      */
                                /* itself clobbers rcx (the psABI's    */
                                /* fourth argument register for a      */
                                /* syscall is r10 — measured: rcx lost */
                                /* the flags and the request refused)  */
    mov     $-1, %r8            /* fd  = -1 (ignored)                 */
    xor     %r9, %r9            /* off = 0                            */
    mov     $9, %eax
    syscall
    test    %rax, %rax
    jle     .Lmmap_bad          /* a negative errno, or zero: no arena */
    test    $0xfff, %rax
    jnz     .Lmmap_bad          /* the arena must be page-aligned     */
    lea     0x10000(%r12), %rcx /* the span's limit                   */
    cmp     %rcx, %rax
    jae     .Lmmap_bad          /* outside the span: the ledger lied  */
    mov     %rax, %r14          /* r14 = the granted arena            */
    /* 5i. the arena must READ ZERO — anonymous memory must not carry
     *    the pool's last tenant's bytes (the brk twin, MARKER 396's
     *    rule, over the map's own frames). Then build "E7MEM-MMAP-OK\n"
     *    (14 bytes) IN it and write(1, page, 14) through increment 5's
     *    seam — the bytes crossing FROM THE MAPPED PAGE are what prove
     *    the mapping is real; rax must return 14. */
    cmpq    $0, (%r14)
    jne     .Lmmap_zero_bad
    movabs  $0x4D4D2D4D454D3745, %rax    /* "E7MEM-MM" (little-endian) */
    mov     %rax, (%r14)
    movabs  $0x00000A4B4F2D5041, %rax    /* "AP-OK\n" + NULs          */
    mov     %rax, 8(%r14)
    mov     %r14, %rsi
    mov     $1, %edi             /* fd 1 — the task's console         */
    mov     $14, %edx
    mov     $1, %eax
    syscall
    cmp     $14, %rax
    jne     .Lmmap_bad           /* the arena write failed or short   */
    /* 5j. munmap(arena, 0x1000) — E7 increment 25: the arena's frame
     *    returns through the channel; rax must be 0. A second call over
     *    the same range is success (POSIX): the kernel's page tables are
     *    the truth, so there is nothing left to free. */
    mov     %r14, %rdi
    mov     $0x1000, %esi
    mov     $11, %eax
    syscall
    test    %rax, %rax
    jne     .Lmunmap_bad
    mov     %r14, %rdi
    mov     $0x1000, %esi
    mov     $11, %eax
    syscall
    test    %rax, %rax
    jne     .Lmunmap_bad
    /* 5k. munmap(base, 0x1000) — below the current break: v1 refuses
     *    EINVAL (-22); the break's pages are brk's seam. */
    mov     %r12, %rdi
    mov     $0x1000, %esi
    mov     $11, %eax
    syscall
    cmp     $-22, %rax
    jne     .Lmunmap_bad
    /* 5l. the on-target marker: "E7MEM-MUNMAP-OK\n" (16 bytes) through
     *    the same fd seam. */
    lea     .Lmunmap_msg(%rip), %rsi
    mov     $1, %edi
    mov     $16, %edx
    mov     $1, %eax
    syscall
    cmp     $16, %rax
    jne     .Lmunmap_bad
    /* 5m. mmap(base, 0x1000, PROT_NONE, FIXED|ANON|PRIVATE) — the
     *    measured allocator's guard page, landing ON the brk heap's
     *    first page: Linux MAP_FIXED REPLACES (the old frame returns,
     *    PROT_NONE backs none), and the reply must echo the address
     *    EXACTLY — the one-truth rule over an address. Never touch the
     *    page after this: it is PROT_NONE now, and any access faults. */
    mov     %r12, %rdi          /* addr = the heap base               */
    mov     $0x1000, %esi
    xor     %edx, %edx          /* PROT_NONE                          */
    mov     $0x32, %r10         /* flags in R10 (the syscall ABI)     */
    mov     $-1, %r8
    xor     %r9, %r9
    mov     $9, %eax
    syscall
    cmp     %r12, %rax
    jne     .Lmmap_fixed_bad
    /* 5n. mmap(NULL, 0x1000, PROT_WRITE|PROT_EXEC, ANON|PRIVATE) —
     *    §5.4's W^X refusal must come back exactly -EPERM (-1): the
     *    same rule 5g measured over mprotect, over a prot word that
     *    arrives with a mapping ask. */
    xor     %rdi, %rdi
    mov     $0x1000, %esi
    mov     $6, %edx             /* PROT_WRITE|PROT_EXEC               */
    mov     $0x22, %r10         /* flags in R10 (the syscall ABI)     */
    mov     $-1, %r8
    xor     %r9, %r9
    mov     $9, %eax
    syscall
    cmp     $-1, %rax
    jne     .Lmmap_wx_bad
    /* 5o. mmap(NULL, 1 MiB, RW, ANON|PRIVATE) — the whole ask is 16x
     *    the span, so the answer must be exactly -ENOMEM (-12): the
     *    cursor cannot fit it, and unlike brk's denial echo, mmap's
     *    failure shape IS an errno. */
    xor     %rdi, %rdi
    mov     $0x100000, %esi      /* 1 MiB                              */
    mov     $3, %edx
    mov     $0x22, %r10         /* flags in R10 (the syscall ABI)     */
    mov     $-1, %r8
    xor     %r9, %r9
    mov     $9, %eax
    syscall
    cmp     $-12, %rax
    jne     .Lmmap_budget_bad
    jmp     .Lsoft               /* the whole seam held: the soft case   */

    /* 5p. mprotect(base+0x1000, 0x1000, PROT_NONE) — §10.15's live
     *    soft transition. This is the second brk page: 5m replaced the
     *    first with a PROT_NONE reservation that has no frame to protect,
     *    while this one is still a present, writable user leaf. The
     *    kernel's apply prewalks the leaf, preserves its frame, clears
     *    U/S and W, sets SOFT_NONE and invlpg's it. The marker write from
     *    .text through increment 5's fd seam proves the syscall returned
     *    0 before the access; the read then MUST fault. A successful read
     *    means the soft bit or the U/S clear did not take effect. */
.Lsoft:
    lea     0x1000(%r12), %r13
    mov     %r13, %rdi
    mov     $0x1000, %esi
    xor     %edx, %edx          /* PROT_NONE                          */
    mov     $10, %eax
    syscall
    test    %rax, %rax
    jne     .Lsoft_bad
    /* The page is soft-PROT_NONE. Its PROOF — the marker write followed by
     * a read that must #PF — is the LAST thing this program does, and it is
     * now reached from the SIGNAL HANDLER (increment 28's live half): the
     * delivery below is terminal for this probe, because a handler that
     * cannot yet return (no rt_sigreturn row) either exits or dies, and
     * dying on the soft page is the proof this file already owed. So the
     * order is: arm the soft page here, deliver the signal, and let the
     * handler finish the case. */
    jmp     .Lsig_try

.Lsoft_tail:
    lea     .Lsoft_msg(%rip), %rsi
    mov     $1, %edi
    mov     $14, %edx
    mov     $1, %eax
    syscall
    cmp     $14, %rax
    jne     .Lsoft_bad
    mov     (%r13), %rax        /* must #PF; reading is the negative  */
    mov     $406, %eax          /* MARKER: PROT_NONE did not fault    */
    syscall
    jmp     .Lmem_done
.Lsoft_bad:
    mov     $405, %eax          /* MARKER: the soft transition lied   */
    syscall
    jmp     .Lmem_done

.Lmmap_bad:
    mov     $399, %eax           /* MARKER: the arena grant lied       */
    syscall
    jmp     .Lmem_done
.Lmmap_zero_bad:
    mov     $400, %eax           /* MARKER: a fresh arena page not zero */
    syscall
    jmp     .Lmem_done
.Lmmap_fixed_bad:
    mov     $401, %eax           /* MARKER: the FIXED guard no echo    */
    syscall
    jmp     .Lmem_done
.Lmmap_wx_bad:
    mov     $402, %eax           /* MARKER: mmap's W|X not refused     */
    syscall
    jmp     .Lmem_done
.Lmmap_budget_bad:
    mov     $403, %eax           /* MARKER: over-budget not -ENOMEM    */
    syscall
    jmp     .Lmem_done
.Lmunmap_bad:
    mov     $404, %eax           /* MARKER: the munmap seam lied         */
    syscall
    jmp     .Lmem_done
.Lmem_bad:
    mov     $395, %eax           /* MARKER: the brk seam lied (base/echo) */
    syscall
    jmp     .Lmem_done
.Lmem_zero_bad:
    mov     $396, %eax           /* MARKER: a fresh heap page was not zero */
    syscall
    jmp     .Lmem_done
.Lmem_budget_bad:
    mov     $397, %eax           /* MARKER: the budget refusal moved it */
    syscall
.Lmem_done:
    /* 6. exit_group(42): the sidecar reaps this task. */
    mov     $42, %edi
    mov     $231, %eax
    syscall
.Lhang:
    jmp     .Lhang

    /* 6. THE SIGNAL DELIVERY (E7 increment 28's live half). The three ends
     *    being wired means nothing unless a real ring-3 task is actually
     *    entered at a handler, so this is the flow the boot measures:
     *
     *      rt_sigaction(10, act, NULL, 8)  install SIGUSR1 -> .Lhandler
     *      tkill(0x1DECAF, 10)            the tid 218 echoed above, so the
     *                                     sidecar's own tid match passes
     *
     *    A delivery REPLACES this syscall's return: control resumes at
     *    .Lhandler with rsp on the kernel's frame and rdi = 10. The
     *    fall-through below is therefore the NEGATIVE proof — it is
     *    reached only if the reply came back as an errno, and it issues
     *    MARKER 409 so the boot can say which half was missing.
     *
     *    The handler does NOT return: rt_sigreturn has no table row yet
     *    (awaiting a real census trace), so returning would forward 15 and
     *    come back -ENOSYS. It writes its marker and exits with a code of
     *    its own instead — which is also the cleanest observable that the
     *    code that ran was the HANDLER's, not the probe's. */
.Lsig_try:
    /* 6a. THE REFUSAL (E7 increment 29c): rt_sigreturn(15) with NO handler
     *    entered. Nothing has delivered a frame to this task, so the
     *    sidecar's 15 arm refuses by name (E_INVAL, nothing mutated) and the
     *    kernel's gate must NOT restore — there is no frame to restore and no
     *    mask a handler ever unwound. The one thing this call owes the task is
     *    the errno Linux gives: exactly -22 (-EINVAL). Anything else issues
     *    MARKER 412, which the boot check asserts ABSENT.
     *
     *    It runs BEFORE rt_sigaction(13) below, which is what makes "no
     *    handler entered" a property of the program's order rather than a
     *    claim: the install is later in this same flow, so a restore here
     *    would be restoring a frame nobody built. "SIGRET-NOHAND-OK\n"
     *    (17 bytes) through increment 5's fd seam is the POSITIVE marker — it
     *    reaches the log iff the refusal came back as an errno AND this task
     *    kept running (a restore would have resumed it somewhere else and the
     *    write would never happen). */
    mov     $15, %eax
    syscall
    cmp     $-22, %rax          /* -EINVAL, and only -EINVAL */
    je      .Lsig_nohand_ok
    mov     $412, %eax          /* MARKER: the refusal was not -EINVAL */
    syscall
    jmp     .Lexit
.Lsig_nohand_ok:
    lea     .Lnohand_msg(%rip), %rsi
    mov     $1, %edi            /* fd 1: the task's console     */
    mov     $.Lnohand_end-.Lnohand_msg, %edx
    mov     $1, %eax
    syscall
    sub     $64, %rsp
    lea     .Lhandler(%rip), %rax
    mov     %rax, 0(%rsp)       /* sa_handler                        */
    movq    $0, 8(%rsp)         /* sa_flags: no SA_SIGINFO needed    */
    movq    $0, 16(%rsp)        /* sa_mask                           */
    lea     .Lrestorer(%rip), %rax
    mov     %rax, 24(%rsp)      /* sa_restorer: NONZERO — the kernel
                                 * refuses a delivery it cannot return
                                 * from, so a zero here would be a
                                 * refusal, not a delivery            */
    mov     %rsp, %rsi
    mov     $10, %edi           /* SIGUSR1                           */
    xor     %edx, %edx          /* oldact = NULL                     */
    mov     $8, %r10d           /* sigsetsize (the twin of 14's)      */
    mov     $13, %eax
    syscall
    test    %rax, %rax
    jne     .Lsig_install_bad

    /* 6c. fpstate: a known xmm0 value must survive the handler's clobber. */
    movabs  $0x1122334455667788, %rax
    movq    %rax, %xmm0
    movabs  $0x99aabbccddeeff00, %rax
    movq    %rax, %xmm1
    punpcklqdq %xmm1, %xmm0

    mov     $0x1DECAF, %rdi     /* the tid 218 echoed                 */
    mov     $10, %esi
    mov     $200, %eax
    syscall
    /* Back from the handler's rt_sigreturn: fpstate must have restored xmm0. */
    movq    %xmm0, %rax
    movabs  $0x1122334455667788, %rcx
    cmp     %rcx, %rax
    jne     .Lsig_fpu_bad
    psrldq  $8, %xmm0
    movq    %xmm0, %rax
    movabs  $0x99aabbccddeeff00, %rcx
    cmp     %rcx, %rax
    je      .Lsig_fpu_ok
.Lsig_fpu_bad:
    mov     $413, %eax          /* MARKER: fpstate not restored by 15 */
    syscall
.Lsig_fpu_ok:
    /* REACHED BY THE HANDLER'S RETURN (increment 29): the delivery replaced
     * this syscall's return with an entry into .Lhandler, the handler ended
     * in its restorer's rt_sigreturn, and the kernel restored THIS context
     * and resumed here. The marker is therefore written after a full
     * out-and-back trip through ring 3 and two kernel returns — and, because
     * the same instruction is also reachable if the tkill simply returned,
     * SIGHAND-OK above is what tells the two apart in the log. */
    lea     .Lsigret_msg(%rip), %rsi
    mov     $1, %edi
    mov     $10, %edx           /* "SIGRET-OK\n" (9 + newline)         */
    mov     $1, %eax
    syscall
    cmp     $10, %rax
    jne     .Lsig_install_bad
    jmp     .Lxkill_flow

.Lsig_install_bad:
    mov     $410, %eax          /* MARKER: rt_sigaction refused       */
    syscall
    jmp     .Lexit

    /* THE HANDLER. Entered in ring 3 by the kernel's own return path —
     * not called by this file — with rdi = 10 and rsp at the frame the
     * builder wrote (which is never read here: the exit is deliberate). */
.Lhandler:
    lea     .Lsig_msg(%rip), %rsi
    mov     $1, %edi            /* fd 1: the task's console           */
    mov     $11, %edx           /* "SIGHAND-OK\n"                     */
    mov     $1, %eax
    syscall
    /* …and RETURN through the frame: the restorer issues rt_sigreturn, the
     * kernel restores the interrupted context from the frame it built, and
     * control resumes after the tkill above. Before increment 29 this jump
     * was replaced by a death on the soft page, because a handler could not
     * return at all. */
    pcmpeqd %xmm0, %xmm0       /* clobber xmm0: fpstate must undo it */
    jmp     .Lrestorer

    /* The frame's pretcode. Never reached while a handler exits without
     * returning; its only job is to be a real, nonzero address so the
     * delivery is one the kernel will build. */
.Lrestorer:
    /* The frame's pretcode: what the handler "returns" to. It issues
     * rt_sigreturn (15), whose restore is the kernel's. */
    mov     $15, %eax
    syscall
    mov     $411, %eax          /* MARKER: the return trip refused */
    syscall
.Lexit:
    /* exit_group(42): the sidecar reaps this task. */
    mov     $42, %edi
    mov     $231, %eax
    syscall
    jmp     .Lhang

    /* The fd class's positive marker: printed on the console only if the
     * whole seam performed it (build_probe.sh keeps this in .text — one
     * section, _start at offset 0). */
    /* 6d. CROSS-TASK DELIVERY (E7 increment 39's live half). The parent
     *     forks two children. The first child parks in poll(NULL,0,-1); the
     *     parent sends tgkill(child, child, SIGUSR2), and the child's
     *     inherited handler writes XKILL-TG-OK and exits 0. The second child
     *     parks in the same poll; the parent sends kill(child, SIGKILL), and
     *     wait4 must reap the signal-death status 0x900. The parent's two
     *     wait4 markers prove both targets changed state; the child handler's
     *     marker proves the frame reached the target's ring 3. */
.Lxkill_flow:
    /* Install SIGUSR2 (12) -> .Lxkill_handler in the parent; fork copies the
     * disposition and restorer into the children. */
    lea     .Lxkill_handler(%rip), %rax
    mov     %rax, 0(%rsp)
    movq    $0, 8(%rsp)
    movq    $0, 16(%rsp)
    lea     .Lrestorer(%rip), %rax
    mov     %rax, 24(%rsp)
    mov     $12, %edi
    lea     (%rsp), %rsi
    xor     %edx, %edx
    mov     $8, %r10d
    mov     $13, %eax
    syscall
    test    %rax, %rax
    jne     .Lxkill_install_bad

    /* First child: target receives SIGUSR2 through tgkill. */
    mov     $57, %eax
    syscall
    test    %rax, %rax
    js      .Lxkill_fork_bad
    jz      .Lxkill_child
    mov     %rax, %r12                /* child pid = child tid for a fork */
    mov     $234, %eax                /* tgkill(child, child, 12) */
    mov     %r12, %rdi
    mov     %r12, %rsi
    mov     $12, %edx
    syscall
    test    %rax, %rax
    jne     .Lxkill_tg_bad
    mov     $61, %eax                 /* wait4(child, rsp, 0, 0) */
    mov     %r12, %rdi
    mov     %rsp, %rsi
    xor     %edx, %edx
    xor     %r10d, %r10d
    syscall
    cmp     %r12, %rax
    jne     .Lxkill_wait_bad
    cmpl    $0, (%rsp)
    jne     .Lxkill_wait_bad
    lea     .Lxkill_tgwait_msg(%rip), %rsi
    mov     $1, %edi
    mov     $.Lxkill_tgwait_end-.Lxkill_tgwait_msg, %edx
    mov     $1, %eax
    syscall

    /* Second child: target terminates on default SIGKILL through kill. */
    mov     $57, %eax
    syscall
    test    %rax, %rax
    js      .Lxkill_fork_bad
    jz      .Lxkill_child
    mov     %rax, %r13                /* second child pid */
    mov     $62, %eax                 /* kill(child, 9) */
    mov     %r13, %rdi
    mov     $9, %esi
    syscall
    test    %rax, %rax
    jne     .Lxkill_kill_bad
    mov     $61, %eax                 /* wait4(child, rsp, 0, 0) */
    mov     %r13, %rdi
    mov     %rsp, %rsi
    xor     %edx, %edx
    xor     %r10d, %r10d
    syscall
    cmp     %r13, %rax
    jne     .Lxkill_killwait_bad
    mov     (%rsp), %eax
    cmp     $0x900, %eax              /* WIFSIGNALED: signal 9, no core */
    jne     .Lxkill_killwait_bad
    lea     .Lxkill_killwait_msg(%rip), %rsi
    mov     $1, %edi
    mov     $.Lxkill_killwait_end-.Lxkill_killwait_msg, %edx
    mov     $1, %eax
    syscall

    /* Sibling-to-sibling delivery: parent forks target child (r12) and
     * sender child (r13); the sender inherits r12 and sends tgkill to its
     * sibling. The target parks in poll; its SIGALRM handler writes
     * XSIB-TG-OK and exits 0. Both children are reaped by the parent. */
    lea     .Lsib_handler(%rip), %rax
    mov     %rax, 0(%rsp)
    movq    $0, 8(%rsp)
    movq    $0, 16(%rsp)
    lea     .Lrestorer(%rip), %rax
    mov     %rax, 24(%rsp)
    mov     $14, %edi                 /* SIGALRM */
    lea     (%rsp), %rsi
    xor     %edx, %edx
    mov     $8, %r10d
    mov     $13, %eax
    syscall
    test    %rax, %rax
    jne     .Lsib_install_bad

    mov     $57, %eax                 /* fork target sibling */
    syscall
    test    %rax, %rax
    js      .Lsib_fork_bad
    jz      .Lsib_target_child
    mov     %rax, %r12                /* r12 = target sibling pid/tid */

    mov     $57, %eax                 /* fork sender sibling */
    syscall
    test    %rax, %rax
    js      .Lsib_fork_bad
    jz      .Lsib_sender_child
    mov     %rax, %r13                /* r13 = sender sibling pid */

    mov     $61, %eax                 /* wait4(sender, rsp, 0, 0) */
    mov     %r13, %rdi
    mov     %rsp, %rsi
    xor     %edx, %edx
    xor     %r10d, %r10d
    syscall
    cmp     %r13, %rax
    jne     .Lsib_sender_wait_bad
    cmpl    $0, (%rsp)
    jne     .Lsib_sender_wait_bad
    mov     $61, %eax                 /* wait4(target, rsp, 0, 0) */
    mov     %r12, %rdi
    mov     %rsp, %rsi
    xor     %edx, %edx
    xor     %r10d, %r10d
    syscall
    cmp     %r12, %rax
    jne     .Lsib_target_wait_bad
    cmpl    $0, (%rsp)
    jne     .Lsib_target_wait_bad
    lea     .Lsib_wait_msg(%rip), %rsi
    mov     $1, %edi
    mov     $.Lsib_wait_end-.Lsib_wait_msg, %edx
    mov     $1, %eax
    syscall

    /* Process-group kill: parent installs SIGALRM -> .Lgrp_handler, forks
     * two children that park in poll, then resets its OWN disposition to
     * SIG_IGN and sends kill(-pgid, SIGALRM). Both children's handlers must
     * write XGRP-TG-OK (two occurrences) and exit 0; the parent survives
     * because it ignores the signal and reaps both (XGRP-WAIT-OK). The
     * flow preserves r12-r14 because the soft-page tail after it relies on
     * r13 still holding that page's address. */
    push    %r12
    push    %r13
    push    %r14
    mov     $39, %eax                 /* getpid: parent's pgid */
    syscall
    mov     %rax, %r14
    lea     .Lgrp_handler(%rip), %rax
    mov     %rax, 0(%rsp)
    movq    $0, 8(%rsp)
    movq    $0, 16(%rsp)
    lea     .Lrestorer(%rip), %rax
    mov     %rax, 24(%rsp)
    mov     $14, %edi
    lea     (%rsp), %rsi
    xor     %edx, %edx
    mov     $8, %r10d
    mov     $13, %eax
    syscall
    test    %rax, %rax
    jne     .Lgrp_install_bad

    mov     $57, %eax                 /* first group child */
    syscall
    test    %rax, %rax
    js      .Lgrp_fork_bad
    jz      .Lgrp_child
    mov     %rax, %r12
    mov     $57, %eax                 /* second group child */
    syscall
    test    %rax, %rax
    js      .Lgrp_fork_bad
    jz      .Lgrp_child
    mov     %rax, %r13

    movq    $1, 0(%rsp)               /* SIG_IGN for the parent only */
    movq    $0, 8(%rsp)
    movq    $0, 16(%rsp)
    movq    $0, 24(%rsp)
    mov     $14, %edi
    lea     (%rsp), %rsi
    xor     %edx, %edx
    mov     $8, %r10d
    mov     $13, %eax
    syscall
    test    %rax, %rax
    jne     .Lgrp_ignore_bad

    mov     %r14, %rdi
    neg     %rdi                      /* kill(-pgid, SIGALRM) */
    mov     $14, %esi
    mov     $62, %eax
    syscall
    test    %rax, %rax
    jne     .Lgrp_kill_bad

    mov     $61, %eax                 /* wait4(child1, rsp, 0, 0) */
    mov     %r12, %rdi
    mov     %rsp, %rsi
    xor     %edx, %edx
    xor     %r10d, %r10d
    syscall
    cmp     %r12, %rax
    jne     .Lgrp_wait_bad
    cmpl    $0, (%rsp)
    jne     .Lgrp_wait_bad
    mov     $61, %eax                 /* wait4(child2, rsp, 0, 0) */
    mov     %r13, %rdi
    mov     %rsp, %rsi
    xor     %edx, %edx
    xor     %r10d, %r10d
    syscall
    cmp     %r13, %rax
    jne     .Lgrp_wait_bad
    cmpl    $0, (%rsp)
    jne     .Lgrp_wait_bad
    lea     .Lgrp_wait_msg(%rip), %rsi
    mov     $1, %edi
    mov     $.Lgrp_wait_end-.Lgrp_wait_msg, %edx
    mov     $1, %eax
    syscall

    /* Real-time queue: install SIGRT 32 -> .Lrtq_handler (SA_SIGINFO)
     * returning via the restorer, fork one child that polls three times, and
     * send rt_tgsigqueueinfo(child, child, 32, info) three times with
     * distinct si_value payloads. Each handler entry checks si_code and
     * si_value and writes XRTQ-P1/P2/P3-OK in FIFO order. A 160-byte local
     * frame holds the act and the 128-byte siginfo_t without touching the
     * group flow's saved r12-r14. */
    sub     $160, %rsp
    lea     .Lrtq_handler(%rip), %rax
    mov     %rax, 0(%rsp)
    movq    $4, 8(%rsp)               /* SA_SIGINFO */
    movq    $0, 16(%rsp)
    lea     .Lrestorer(%rip), %rax
    mov     %rax, 24(%rsp)
    mov     $32, %edi
    lea     (%rsp), %rsi
    xor     %edx, %edx
    mov     $8, %r10d
    mov     $13, %eax
    syscall
    test    %rax, %rax
    jne     .Lrtq_install_bad

    mov     $57, %eax
    syscall
    test    %rax, %rax
    js      .Lrtq_fork_bad
    jz      .Lrtq_child
    mov     %rax, %r12

    /* Zero the 128-byte siginfo_t at 32(%rsp), then fill si_signo=32,
     * si_code=SI_QUEUE(-1), and a per-instance si_value before each send. */
    xor     %eax, %eax
    mov     %rax, 32(%rsp)
    mov     %rax, 40(%rsp)
    mov     %rax, 48(%rsp)
    mov     %rax, 56(%rsp)
    mov     %rax, 64(%rsp)
    mov     %rax, 72(%rsp)
    mov     %rax, 80(%rsp)
    mov     %rax, 88(%rsp)
    mov     %rax, 96(%rsp)
    mov     %rax, 104(%rsp)
    mov     %rax, 112(%rsp)
    mov     %rax, 120(%rsp)
    mov     %rax, 128(%rsp)
    mov     %rax, 136(%rsp)
    mov     %rax, 144(%rsp)
    mov     %rax, 152(%rsp)
    movl    $32, 32(%rsp)
    movl    $-1, 40(%rsp)

    movabs  $0x1111111122222222, %rax
    mov     %rax, 56(%rsp)
    mov     $297, %eax
    mov     %r12, %rdi
    mov     %r12, %rsi
    mov     $32, %edx
    lea     32(%rsp), %r10
    syscall
    test    %rax, %rax
    jne     .Lrtq_send_bad
    movabs  $0x3333333344444444, %rax
    mov     %rax, 56(%rsp)
    mov     $297, %eax
    mov     %r12, %rdi
    mov     %r12, %rsi
    mov     $32, %edx
    lea     32(%rsp), %r10
    syscall
    test    %rax, %rax
    jne     .Lrtq_send_bad
    movabs  $0x5555555566666666, %rax
    mov     %rax, 56(%rsp)
    mov     $297, %eax
    mov     %r12, %rdi
    mov     %r12, %rsi
    mov     $32, %edx
    lea     32(%rsp), %r10
    syscall
    test    %rax, %rax
    jne     .Lrtq_send_bad

    mov     $61, %eax                 /* wait4(child, 32(%rsp), 0, 0) */
    mov     %r12, %rdi
    lea     32(%rsp), %rsi
    xor     %edx, %edx
    xor     %r10d, %r10d
    syscall
    cmp     %r12, %rax
    jne     .Lrtq_wait_bad
    cmpl    $0, 32(%rsp)
    jne     .Lrtq_wait_bad
    lea     .Lrtq_wait_msg(%rip), %rsi
    mov     $1, %edi
    mov     $.Lrtq_wait_end-.Lrtq_wait_msg, %edx
    mov     $1, %eax
    syscall

    /* Blocked standard signal payload: fork a child that blocks SIGUSR1
     * inside a SIGUSR2 handler, queues two rt_sigqueueinfo payloads to
     * itself while blocked, then returns through rt_sigreturn (restoring
     * mask 0). The poll parks and the sidecar wakes it with the pending
     * standard signal frame carrying the FIRST payload; the second send
     * collapsed and is discarded. */
    mov     $57, %eax
    syscall
    test    %rax, %rax
    js      .Lstdq_fork_bad
    jz      .Lstdq_child
    mov     %rax, %r12
    mov     $61, %eax                 /* wait4(child, 32(%rsp), 0, 0) */
    mov     %r12, %rdi
    lea     32(%rsp), %rsi
    xor     %edx, %edx
    xor     %r10d, %r10d
    syscall
    cmp     %r12, %rax
    jne     .Lstdq_wait_bad
    cmpl    $0, 32(%rsp)
    jne     .Lstdq_wait_bad
    lea     .Lstdq_wait_msg(%rip), %rsi
    mov     $1, %edi
    mov     $.Lstdq_wait_end-.Lstdq_wait_msg, %edx
    mov     $1, %eax
    syscall
    add     $160, %rsp
    pop     %r14
    pop     %r13
    pop     %r12
    jmp     .Lsoft_tail

.Lxkill_child:
    /* Park in the shared-fd wait path: the sidecar holds the poll pending
     * until the parent's signal frame is ready. */
    xor     %edi, %edi
    xor     %esi, %esi
    mov     $-1, %edx
    mov     $7, %eax
    syscall
    /* Only reached if poll returned without the signal being delivered. */
    lea     .Lxkill_pollret_msg(%rip), %rsi
    mov     $1, %edi
    mov     $.Lxkill_pollret_end-.Lxkill_pollret_msg, %edx
    mov     $1, %eax
    syscall
    mov     $420, %eax
    syscall
    mov     $3, %edi
    mov     $231, %eax
    syscall
    jmp     .Lhang

.Lxkill_handler:
    /* The child's SIGUSR2 handler: the only writer of XKILL-TG-OK. */
    lea     .Lxkill_tg_msg(%rip), %rsi
    mov     $1, %edi
    mov     $.Lxkill_tg_end-.Lxkill_tg_msg, %edx
    mov     $1, %eax
    syscall
    xor     %edi, %edi
    mov     $231, %eax
    syscall
    jmp     .Lhang

.Lxkill_install_bad:
    mov     $414, %eax
    syscall
    jmp     .Lsoft_tail
.Lxkill_fork_bad:
    mov     $415, %eax
    syscall
    jmp     .Lsoft_tail
.Lxkill_wait_bad:
    mov     $416, %eax
    syscall
    jmp     .Lsoft_tail
.Lxkill_killwait_bad:
    mov     $417, %eax
    syscall
    jmp     .Lsoft_tail
.Lxkill_tg_bad:
    mov     $418, %eax
    syscall
    jmp     .Lsoft_tail
.Lxkill_kill_bad:
    mov     $419, %eax
    syscall
    jmp     .Lsoft_tail

.Lmunmap_msg:
    .ascii  "E7MEM-MUNMAP-OK\n"

.Lsoft_msg:
    .ascii  "E7MEM-SOFT-OK\n"

.Lsig_msg:
    .ascii  "SIGHAND-OK\n"

.Lsigret_msg:
    .ascii  "SIGRET-OK\n"


.Lsib_target_child:
    xor     %edi, %edi
    xor     %esi, %esi
    mov     $-1, %edx
    mov     $7, %eax
    syscall
    lea     .Lsib_pollret_msg(%rip), %rsi
    mov     $1, %edi
    mov     $.Lsib_pollret_end-.Lsib_pollret_msg, %edx
    mov     $1, %eax
    syscall
    mov     $426, %eax
    syscall
    mov     $3, %edi
    mov     $231, %eax
    syscall
    jmp     .Lhang

.Lsib_sender_child:
    /* r12 was inherited from the parent's fork context: sibling target pid. */
    mov     $234, %eax                /* tgkill(target, target, 14) */
    mov     %r12, %rdi
    mov     %r12, %rsi
    mov     $14, %edx
    syscall
    test    %rax, %rax
    jne     .Lsib_send_bad
    lea     .Lsib_send_msg(%rip), %rsi
    mov     $1, %edi
    mov     $.Lsib_send_end-.Lsib_send_msg, %edx
    mov     $1, %eax
    syscall
    xor     %edi, %edi
    mov     $231, %eax
    syscall
    jmp     .Lhang

.Lsib_handler:
    lea     .Lsib_tg_msg(%rip), %rsi
    mov     $1, %edi
    mov     $.Lsib_tg_end-.Lsib_tg_msg, %edx
    mov     $1, %eax
    syscall
    xor     %edi, %edi
    mov     $231, %eax
    syscall
    jmp     .Lhang

.Lsib_install_bad:
    mov     $421, %eax
    syscall
    jmp     .Lsoft_tail
.Lsib_fork_bad:
    mov     $422, %eax
    syscall
    jmp     .Lsoft_tail
.Lsib_send_bad:
    mov     $423, %eax
    syscall
    mov     $4, %edi
    mov     $231, %eax
    syscall
    jmp     .Lhang
.Lsib_target_wait_bad:
    mov     $424, %eax
    syscall
    jmp     .Lsoft_tail
.Lsib_sender_wait_bad:
    mov     $425, %eax
    syscall
    jmp     .Lsoft_tail


.Lgrp_child:
    xor     %edi, %edi
    xor     %esi, %esi
    mov     $-1, %edx
    mov     $7, %eax
    syscall
    lea     .Lgrp_pollret_msg(%rip), %rsi
    mov     $1, %edi
    mov     $.Lgrp_pollret_end-.Lgrp_pollret_msg, %edx
    mov     $1, %eax
    syscall
    mov     $432, %eax
    syscall
    mov     $3, %edi
    mov     $231, %eax
    syscall
    jmp     .Lhang

.Lgrp_handler:
    lea     .Lgrp_tg_msg(%rip), %rsi
    mov     $1, %edi
    mov     $.Lgrp_tg_end-.Lgrp_tg_msg, %edx
    mov     $1, %eax
    syscall
    xor     %edi, %edi
    mov     $231, %eax
    syscall
    jmp     .Lhang

.Lgrp_install_bad:
    mov     $427, %eax
    syscall
    jmp     .Lsoft_tail
.Lgrp_ignore_bad:
    mov     $428, %eax
    syscall
    jmp     .Lsoft_tail
.Lgrp_fork_bad:
    mov     $429, %eax
    syscall
    jmp     .Lsoft_tail
.Lgrp_kill_bad:
    mov     $430, %eax
    syscall
    jmp     .Lsoft_tail
.Lgrp_wait_bad:
    mov     $431, %eax
    syscall
    jmp     .Lsoft_tail

/* Real-time queue flow: the child drains three queued SIGRT 32
 * deliveries. Each handler entry writes XRTQ-HAND-OK and returns through
 * .Lrestorer; execution resumes after the poll syscall, writes SIGRET-OK,
 * and parks again for the next queued instance. */
.Lrtq_child:
    mov     $3, %r12
.Lrtq_poll:
    xor     %edi, %edi
    xor     %esi, %esi
    mov     $200, %edx                /* finite so a lost instance fails */
    mov     $7, %eax
    syscall
    lea     .Lsigret_msg(%rip), %rsi
    mov     $1, %edi
    mov     $10, %edx
    mov     $1, %eax
    syscall
    dec     %r12
    jnz     .Lrtq_poll
    lea     .Lrtq_done_msg(%rip), %rsi
    mov     $1, %edi
    mov     $.Lrtq_done_end-.Lrtq_done_msg, %edx
    mov     $1, %eax
    syscall
    xor     %edi, %edi
    mov     $231, %eax
    syscall
    jmp     .Lhang

.Lrtq_handler:
    /* SA_SIGINFO: rsi names the siginfo_t in the frame. Check si_signo,
     * si_code=SI_QUEUE(-1) and the per-instance si_value, then write the
     * matching XRTQ-Pn-OK marker before returning through .Lrestorer. */
    cmpl    $32, 0(%rsi)
    jne     .Lrtq_payload_bad
    cmpl    $-1, 8(%rsi)
    jne     .Lrtq_payload_bad
    mov     24(%rsi), %rcx
    movabs  $0x1111111122222222, %rax
    cmp     %rax, %rcx
    je      .Lrtq_h1
    movabs  $0x3333333344444444, %rax
    cmp     %rax, %rcx
    je      .Lrtq_h2
    movabs  $0x5555555566666666, %rax
    cmp     %rax, %rcx
    je      .Lrtq_h3
    jmp     .Lrtq_payload_bad
.Lrtq_h1:
    lea     .Lrtq_p1_msg(%rip), %rsi
    mov     $1, %edi
    mov     $.Lrtq_p1_end-.Lrtq_p1_msg, %edx
    mov     $1, %eax
    syscall
    jmp     .Lrtq_hand_ok
.Lrtq_h2:
    lea     .Lrtq_p2_msg(%rip), %rsi
    mov     $1, %edi
    mov     $.Lrtq_p2_end-.Lrtq_p2_msg, %edx
    mov     $1, %eax
    syscall
    jmp     .Lrtq_hand_ok
.Lrtq_h3:
    lea     .Lrtq_p3_msg(%rip), %rsi
    mov     $1, %edi
    mov     $.Lrtq_p3_end-.Lrtq_p3_msg, %edx
    mov     $1, %eax
    syscall
    jmp     .Lrtq_hand_ok
.Lrtq_payload_bad:
    lea     .Lrtq_bad_msg(%rip), %rsi
    mov     $1, %edi
    mov     $.Lrtq_bad_end-.Lrtq_bad_msg, %edx
    mov     $1, %eax
    syscall
    jmp     .Lrestorer
.Lrtq_hand_ok:
    lea     .Lrtq_hand_msg(%rip), %rsi
    mov     $1, %edi
    mov     $.Lrtq_hand_end-.Lrtq_hand_msg, %edx
    mov     $1, %eax
    syscall
    jmp     .Lrestorer

.Lrtq_install_bad:
    mov     $433, %eax
    syscall
    jmp     .Lsoft_tail
.Lrtq_fork_bad:
    mov     $434, %eax
    syscall
    jmp     .Lsoft_tail
.Lrtq_send_bad:
    mov     $435, %eax
    syscall
    jmp     .Lsoft_tail
.Lrtq_wait_bad:
    mov     $436, %eax
    syscall
    jmp     .Lsoft_tail

/* Blocked standard signal flow: child installs SIGUSR1 (SA_SIGINFO) and
 * SIGUSR2, tkill's itself with SIGUSR2 to enter the outer handler, which
 * blocks SIGUSR1 and queues two standard payloads to itself. On return
 * through the restorer the mask is 0 and SIGUSR1 is pending with the first
 * payload; a parked poll receives that handler frame. */
.Lstdq_child:
    lea     .Lstdq_inner(%rip), %rax
    mov     %rax, 0(%rsp)
    movq    $4, 8(%rsp)               /* SA_SIGINFO */
    movq    $0, 16(%rsp)
    lea     .Lrestorer(%rip), %rax
    mov     %rax, 24(%rsp)
    mov     $10, %edi
    lea     (%rsp), %rsi
    xor     %edx, %edx
    mov     $8, %r10d
    mov     $13, %eax
    syscall
    test    %rax, %rax
    jne     .Lstdq_install_bad

    lea     .Lstdq_outer(%rip), %rax
    mov     %rax, 0(%rsp)
    movq    $0, 8(%rsp)
    movq    $0, 16(%rsp)
    lea     .Lrestorer(%rip), %rax
    mov     %rax, 24(%rsp)
    mov     $12, %edi
    lea     (%rsp), %rsi
    xor     %edx, %edx
    mov     $8, %r10d
    mov     $13, %eax
    syscall
    test    %rax, %rax
    jne     .Lstdq_install_bad

    mov     $39, %eax                 /* getpid -> own pid/tid */
    syscall
    mov     %rax, %r12
    mov     $200, %eax                /* tkill(pid, SIGUSR2) */
    mov     %r12, %rdi
    mov     $12, %esi
    syscall
    test    %rax, %rax
    jne     .Lstdq_send_bad
    lea     .Lstdq_outer_msg(%rip), %rsi
    mov     $1, %edi
    mov     $.Lstdq_outer_end-.Lstdq_outer_msg, %edx
    mov     $1, %eax
    syscall

    mov     $7, %eax                  /* parked poll wakes into SIGUSR1 */
    xor     %edi, %edi
    xor     %esi, %esi
    mov     $200, %edx
    syscall
    lea     .Lstdq_done_msg(%rip), %rsi
    mov     $1, %edi
    mov     $.Lstdq_done_end-.Lstdq_done_msg, %edx
    mov     $1, %eax
    syscall
    xor     %edi, %edi
    mov     $231, %eax
    syscall
    jmp     .Lhang

.Lstdq_outer:
    sub     $160, %rsp
    movq    $0x200, 0(%rsp)           /* SIGUSR1 bit */
    xor     %edi, %edi                /* SIG_BLOCK */
    mov     %rsp, %rsi
    xor     %edx, %edx
    mov     $8, %r10d
    mov     $14, %eax
    syscall
    test    %rax, %rax
    jne     .Lstdq_handler_bad

    xor     %eax, %eax
    mov     %rax, 32(%rsp)
    mov     %rax, 40(%rsp)
    mov     %rax, 48(%rsp)
    mov     %rax, 56(%rsp)
    mov     %rax, 64(%rsp)
    mov     %rax, 72(%rsp)
    mov     %rax, 80(%rsp)
    mov     %rax, 88(%rsp)
    mov     %rax, 96(%rsp)
    mov     %rax, 104(%rsp)
    mov     %rax, 112(%rsp)
    mov     %rax, 120(%rsp)
    mov     %rax, 128(%rsp)
    mov     %rax, 136(%rsp)
    mov     %rax, 144(%rsp)
    mov     %rax, 152(%rsp)
    movl    $10, 32(%rsp)
    movl    $-1, 40(%rsp)

    movabs  $0x7777777788888888, %rax
    mov     %rax, 56(%rsp)
    mov     $39, %eax
    syscall
    mov     %rax, %r12
    mov     $129, %eax                /* rt_sigqueueinfo(pid, 10, info) */
    mov     %r12, %rdi
    mov     $10, %esi
    lea     32(%rsp), %rdx
    syscall
    test    %rax, %rax
    jne     .Lstdq_handler_bad
    movabs  $0x99999999aaaaaaaa, %rax
    mov     %rax, 56(%rsp)
    mov     $129, %eax
    mov     %r12, %rdi
    mov     $10, %esi
    lea     32(%rsp), %rdx
    syscall
    test    %rax, %rax
    jne     .Lstdq_handler_bad
    add     $160, %rsp
    jmp     .Lrestorer
.Lstdq_handler_bad:
    lea     .Lstdq_bad_msg(%rip), %rsi
    mov     $1, %edi
    mov     $.Lstdq_bad_end-.Lstdq_bad_msg, %edx
    mov     $1, %eax
    syscall
    add     $160, %rsp
    jmp     .Lrestorer

.Lstdq_inner:
    cmpl    $10, 0(%rsi)
    jne     .Lstdq_bad
    cmpl    $-1, 8(%rsi)
    jne     .Lstdq_bad
    mov     24(%rsi), %rcx
    movabs  $0x7777777788888888, %rax
    cmp     %rax, %rcx
    jne     .Lstdq_bad
    lea     .Lstdq_p1_msg(%rip), %rsi
    mov     $1, %edi
    mov     $.Lstdq_p1_end-.Lstdq_p1_msg, %edx
    mov     $1, %eax
    syscall
    lea     .Lstdq_hand_msg(%rip), %rsi
    mov     $1, %edi
    mov     $.Lstdq_hand_end-.Lstdq_hand_msg, %edx
    mov     $1, %eax
    syscall
    jmp     .Lrestorer
.Lstdq_bad:
    lea     .Lstdq_bad_msg(%rip), %rsi
    mov     $1, %edi
    mov     $.Lstdq_bad_end-.Lstdq_bad_msg, %edx
    mov     $1, %eax
    syscall
    jmp     .Lrestorer

.Lstdq_install_bad:
    mov     $437, %eax
    syscall
    jmp     .Lsoft_tail
.Lstdq_fork_bad:
    mov     $438, %eax
    syscall
    jmp     .Lsoft_tail
.Lstdq_send_bad:
    mov     $439, %eax
    syscall
    jmp     .Lsoft_tail
.Lstdq_wait_bad:
    mov     $440, %eax
    syscall
    jmp     .Lsoft_tail

.Lnohand_msg:
    .ascii  "SIGRET-NOHAND-OK\n"
.Lnohand_end:

.Lxkill_tg_msg:
    .ascii  "XKILL-TG-OK\n"
.Lxkill_tg_end:

.Lxkill_tgwait_msg:
    .ascii  "XKILL-TG-WAIT-OK\n"
.Lxkill_tgwait_end:

.Lxkill_killwait_msg:
    .ascii  "XKILL-KILL-WAIT-OK\n"
.Lxkill_killwait_end:

.Lxkill_pollret_msg:
    .ascii  "XKILL-TG-POLL-RET\n"
.Lxkill_pollret_end:

.Lsib_tg_msg:
    .ascii  "XSIB-TG-OK\n"
.Lsib_tg_end:

.Lsib_send_msg:
    .ascii  "XSIB-SEND-OK\n"
.Lsib_send_end:

.Lsib_wait_msg:
    .ascii  "XSIB-WAIT-OK\n"
.Lsib_wait_end:

.Lsib_pollret_msg:
    .ascii  "XSIB-POLL-RET\n"
.Lsib_pollret_end:

.Lgrp_tg_msg:
    .ascii  "XGRP-TG-OK\n"
.Lgrp_tg_end:

.Lgrp_wait_msg:
    .ascii  "XGRP-WAIT-OK\n"
.Lgrp_wait_end:

.Lgrp_pollret_msg:
    .ascii  "XGRP-POLL-RET\n"
.Lgrp_pollret_end:

.Lrtq_hand_msg:
    .ascii  "XRTQ-HAND-OK\n"
.Lrtq_hand_end:

.Lrtq_p1_msg:
    .ascii  "XRTQ-P1-OK\n"
.Lrtq_p1_end:

.Lrtq_p2_msg:
    .ascii  "XRTQ-P2-OK\n"
.Lrtq_p2_end:

.Lrtq_p3_msg:
    .ascii  "XRTQ-P3-OK\n"
.Lrtq_p3_end:

.Lrtq_bad_msg:
    .ascii  "XRTQ-PAYLOAD-BAD\n"
.Lrtq_bad_end:

.Lrtq_done_msg:
    .ascii  "XRTQ-DONE-OK\n"
.Lrtq_done_end:

.Lrtq_wait_msg:
    .ascii  "XRTQ-WAIT-OK\n"
.Lrtq_wait_end:

.Lstdq_hand_msg:
    .ascii  "XSTDQ-HAND-OK\n"
.Lstdq_hand_end:

.Lstdq_p1_msg:
    .ascii  "XSTDQ-P1-OK\n"
.Lstdq_p1_end:

.Lstdq_outer_msg:
    .ascii  "XSTDQ-OUTER-OK\n"
.Lstdq_outer_end:

.Lstdq_bad_msg:
    .ascii  "XSTDQ-PAYLOAD-BAD\n"
.Lstdq_bad_end:

.Lstdq_done_msg:
    .ascii  "XSTDQ-DONE-OK\n"
.Lstdq_done_end:

.Lstdq_wait_msg:
    .ascii  "XSTDQ-WAIT-OK\n"
.Lstdq_wait_end:

.Lmsg:
    .ascii  "E7FD-WRITE-OK\n"
.Lmsgend:
