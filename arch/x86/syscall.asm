bits 64
global syscall_entry_stub
global enter_user_process
extern do_syscall          ; C dispatcher for syscalls not in the asm table
extern sys_sls_allocate
extern sys_sls_valloc
extern sys_sls_vfree
extern sys_sls_obj_stat
extern sys_sls_obj_list
extern sys_sls_role_set
extern sys_sls_grant
extern sys_sls_select
extern sys_sls_update
extern sys_sls_insert
extern sys_sls_tx_begin
extern sys_sls_tx_commit
extern sys_sls_tx_rollback
extern sys_sls_tx_recover
extern sys_sls_svc_list
extern sys_sls_svc_crash
extern sys_sls_svc_restart
extern sys_sls_ipc_stat
extern sys_sls_ipc_post
extern sys_sls_tier_list
extern sys_sls_tier_promote
extern sys_sls_tier_demote
extern sys_sls_delete
extern sys_sls_schema_set
extern sys_sls_schema_show
extern sys_sls_query
extern sys_sls_query_scan

; MSR Address Constants
IA32_KERNEL_GS_BASE equ 0xC0000102

section .text
syscall_entry_stub:
    swapgs
    mov [gs:0], rsp
    mov rsp, [gs:8]

    ; Save callee-saved regs (C ABI requires caller to preserve these).
    ; Also save RCX (user RIP) and R11 (user RFLAGS) which SYSCALL destroys.
    ; Caller-saved regs (R8-R10, RSI, RDX, RDI) are NOT on this push list —
    ; the kernel clobbers them mid-syscall (in-repo asm may still list them
    ; as clobbers) — but E7 increment 13 RESTORES them at
    ; syscall_return_path from the linux_args capture below, so they
    ; survive the round trip the way Linux promises (only RAX = result,
    ; RCX and R11 change across a syscall). A real musl binary holds
    ; live values across one — __libc_sigaction keeps `act` in R8
    ; through its unmask rt_sigprocmask — and it #PF'd at 0x8054bdf
    ; reading 0x88(R8) with R8 back as kernel scratch (0x90/0x91) until
    ; the restore landed.
    push rbp
    push rbx
    push r12
    push r13
    push r14
    push r15
    push rcx       ; user RIP (set by CPU on SYSCALL)
    push r11       ; user RFLAGS

    ; Save the entry registers to per-CPU scratch ([gs:0x10..0x50]) right
    ; away. Park/resume capture reads these (proc_park_capture and the
    ; handoff/yield captures in process.c) — the copy on the syscall stack
    ; at [top-64..top-8] is NOT safe to read later: the -O2 call chain
    ; (do_syscall -> sys_sls_chan_* -> k_chan_* -> ...) may reuse that
    ; region for its own locals before the capture runs, so a late read can
    ; capture garbage and the resumed process sysrets with corrupted
    ; callee-saved regs / user RSP (caught live: resumed processes faulted
    ; at rip=0 and wrote to 0xf000ff53f000ff73). Must run BEFORE any call.
    mov [gs:0x10], r11
    mov [gs:0x18], rcx
    mov [gs:0x20], r15
    mov [gs:0x28], r14
    mov [gs:0x30], r13
    mov [gs:0x38], r12
    mov [gs:0x40], rbx
    mov [gs:0x48], rbp

    ; E7 (increment 2, Linux ABI Shim Design §3.4): the six Linux argument
    ; registers, to the SIBLING per-CPU block [gs:0x50..0x80), BEFORE any
    ; call and before the number chain — for the same reason the block
    ; above exists: a Linux-personality task's arguments live only in
    ; rdi/rsi/rdx/r10/r8/r9, and the entry path DESTROYS them by the time
    ; C could look (`mov rsi,rdi; mov rdi,rax` in .unknown_syscall). The
    ; SLS path pays six stores and reads nothing; capturing unconditionally
    ; is the honest first cut — a personality-gated capture would need the
    ; personality in a register here, and the fast path is deferred to a
    ; measurement (§3.7), not assumed.
    mov [gs:0x50], rdi
    mov [gs:0x58], rsi
    mov [gs:0x60], rdx
    mov [gs:0x68], r10
    mov [gs:0x70], r8
    mov [gs:0x78], r9

    ; ── Route on syscall number in RAX ───────────────────────────────────────
    cmp rax, 105
    je  .do_sls_allocate
    ; 110 (getppid in the Linux census, valloc in the SLS table) is
    ; deliberately NOT routed here for the same reason as 131: the asm
    ; table runs before do_syscall's personality branch, so number alone
    ; cannot decide. SLS still reaches sys_sls_valloc through
    ; do_syscall's SYS_SLS_VALLOC arm.
    cmp rax, 111
    je  .do_sls_vfree
    cmp rax, 112
    je  .do_sls_obj_stat
    cmp rax, 113
    je  .do_sls_obj_list
    cmp rax, 114
    je  .do_sls_role_set
    ; 115 (getgroups in the Linux guest console, grant in the SLS table) is
    ; deliberately NOT routed here, for the same reason as 110 and 131: the
    ; asm table runs before do_syscall's personality branch, so a Linux
    ; task's getgroups became an SLS grant and crashed the kernel on the
    ; guest pointer. SLS still reaches sys_sls_grant through do_syscall's
    ; SYS_SLS_GRANT arm.
    cmp rax, 117
    je  .do_sls_select
    cmp rax, 118
    je  .do_sls_update
    cmp rax, 119
    je  .do_sls_insert
    cmp rax, 120
    je  .do_sls_tx_begin
    cmp rax, 121
    je  .do_sls_tx_commit
    cmp rax, 122
    je  .do_sls_tx_rollback
    cmp rax, 123
    je  .do_sls_tx_recover
    cmp rax, 130
    je  .do_sls_svc_list
    ; 131 (sigaltstack in the Linux census) is deliberately NOT routed here.
    ; This table runs BEFORE do_syscall's personality branch, so an asm route
    ; would decide the number's meaning by number alone: the real firstuser's
    ; sigaltstack(NULL, &old) became an SLS svc_crash of a NULL service name,
    ; its old stack_t stayed zeroed, and Rust std skipped the guard-page
    ; mmap+mprotect. SLS still reaches sys_sls_svc_crash through do_syscall's
    ; SYS_SLS_SVC_CRASH arm, so only the Linux personality changes.
    cmp rax, 132
    je  .do_sls_svc_restart
    cmp rax, 133
    je  .do_sls_ipc_stat
    cmp rax, 134
    je  .do_sls_ipc_post
    cmp rax, 140
    je  .do_sls_tier_list
    cmp rax, 141
    je  .do_sls_tier_promote
    cmp rax, 142
    je  .do_sls_tier_demote
    cmp rax, 143
    je  .do_sls_delete
    cmp rax, 144
    je  .do_sls_schema_set
    cmp rax, 145
    je  .do_sls_schema_show
    cmp rax, 150
    je  .do_sls_query
    cmp rax, 151
    je  .do_sls_query_scan
    jmp .unknown_syscall

.do_sls_allocate:
    call sys_sls_allocate
    jmp  syscall_return_path

.do_sls_valloc:
    ; RDI = pointer to SLSVallocRequest
    call sys_sls_valloc
    jmp  syscall_return_path

.do_sls_vfree:
    ; RDI = const char* name
    call sys_sls_vfree
    jmp  syscall_return_path

.do_sls_obj_stat:
    ; RDI = const char* name
    call sys_sls_obj_stat
    jmp  syscall_return_path

.do_sls_obj_list:
    ; no arguments
    call sys_sls_obj_list
    jmp  syscall_return_path

.do_sls_role_set:
    ; RDI = pointer to SLSRoleRequest
    call sys_sls_role_set
    jmp  syscall_return_path

.do_sls_grant:
    ; RDI = pointer to args[2] = { req_ptr, is_grant }
    mov  rsi, [rdi + 8]     ; is_grant = args[1]
    mov  rdi, [rdi]         ; req      = args[0]
    call sys_sls_grant
    jmp  syscall_return_path

.do_sls_select:
    call sys_sls_select
    jmp  syscall_return_path

.do_sls_update:
    call sys_sls_update
    jmp  syscall_return_path

.do_sls_insert:
    call sys_sls_insert
    jmp  syscall_return_path

.do_sls_tx_begin:
    ; RDI = thread_id (passed as pointer-sized integer)
    ; Convert pointer to uint32_t by truncation — ABI-safe on x86_64
    call sys_sls_tx_begin
    jmp  syscall_return_path

.do_sls_tx_commit:
    call sys_sls_tx_commit
    jmp  syscall_return_path

.do_sls_tx_rollback:
    call sys_sls_tx_rollback
    jmp  syscall_return_path

.do_sls_tx_recover:
    call sys_sls_tx_recover
    jmp  syscall_return_path

.do_sls_svc_list:
    ; no arguments
    call sys_sls_svc_list
    jmp  syscall_return_path

.do_sls_svc_restart:
    ; RDI = const char* name
    call sys_sls_svc_restart
    jmp  syscall_return_path

.do_sls_ipc_stat:
    ; no arguments — print inline
    call sys_sls_svc_list   ; reuse svc_list for combined IPC/service stats
    jmp  syscall_return_path

.do_sls_ipc_post:
    ; RDI = pointer to IPCPostRequest
    call sys_sls_ipc_post
    jmp  syscall_return_path

.do_sls_tier_list:
    ; no arguments
    call sys_sls_tier_list
    jmp  syscall_return_path

.do_sls_tier_promote:
    ; RDI = const char* name
    call sys_sls_tier_promote
    jmp  syscall_return_path

.do_sls_tier_demote:
    ; RDI = const char* name
    call sys_sls_tier_demote
    jmp  syscall_return_path

.do_sls_delete:
    ; RDI = pointer to SLSRecordRequest
    call sys_sls_delete
    jmp  syscall_return_path

.do_sls_schema_set:
    ; RDI = pointer to SLSSchemaRequest
    call sys_sls_schema_set
    jmp  syscall_return_path

.do_sls_schema_show:
    ; RDI = const char* name
    call sys_sls_schema_show
    jmp  syscall_return_path

.do_sls_query:
    ; RDI = const char* query text
    call sys_sls_query
    jmp  syscall_return_path

.do_sls_query_scan:
    ; no arguments
    call sys_sls_query_scan
    jmp  syscall_return_path

.unknown_syscall:
    ; Fall through to the C dispatcher for any syscall number not handled above.
    ; do_syscall(uint64_t num, void* arg): rdi = num, rsi = arg
    mov  rsi, rdi          ; arg was in RDI
    mov  rdi, rax          ; syscall number from RAX
    call do_syscall
    ; return value already in RAX
    jmp  syscall_return_path

; Phase 1.5: cap_recv_resume() (process.c) re-runs a parked recv and then
; jumps HERE to reuse the canonical syscall-return sequence — the eight pops
; undo the entry pushes (r11, rcx, r15..rbp), [gs:0] holds the user RSP the
; resume path restored, the six-register restore below returns the
; argument registers, and the trailing swapgs+sysret lands back in Ring-3.
; (Note: this label is deliberately NOT named `.syscall_return` — a leading
; dot would scope it to the previous non-local label and every `jmp` above
; would break. It is the shared return path for both entry modes.)
global syscall_return_path
syscall_return_path:
    pop  r11
    pop  rcx
    pop  r15
    pop  r14
    pop  r13
    pop  r12
    pop  rbx
    pop  rbp

    mov  rsp, [gs:0]
    ; E7 increment 13 (§10.13's register wall): return the six Linux
    ; argument registers from THIS entry's capture ([gs:0x50..0x80)) —
    ; Linux changes only RAX (result), RCX and R11 across a syscall, so
    ; a live value in any of them must survive. On the direct path the
    ; capture is this very entry's (only the entry stub writes that
    ; block, and no other syscall can have run on this core mid-flight);
    ; cap_recv_resume()/cap_sysret_resume() re-stamp it from park_ctx
    ; before they jump here, so a resume returns the PARKED task's own
    ; registers, not whoever last trapped. Never touch RAX — it carries
    ; the syscall's return value.
    mov  rdi, [gs:0x50]
    mov  rsi, [gs:0x58]
    mov  rdx, [gs:0x60]
    mov  r10, [gs:0x68]
    mov  r8,  [gs:0x70]
    mov  r9,  [gs:0x78]
    swapgs
    o64 sysret          ; return to Ring-3 (NASM 2.16: use o64 sysret, not sysretq)