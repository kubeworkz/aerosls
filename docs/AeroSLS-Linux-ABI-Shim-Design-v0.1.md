# AeroSLS Static-Binary Linux ABI Shim — Design v0.1 (Phase E7)

**Status:** Design and implementation record; the gate's two halves are observed together in one automated run — `tests/e7_gate_check.sh --live`, its own `kernel-guards` step in `.github/workflows/ci.yml` — with everything it still leaves open tracked as Appendix B's OPEN rows (the thread limits and `clone3`'s `set_tid` among them, §10.31).
**Scope:** The design pass Phase E7 is gated on (`AeroSLS-POSIX-Environments-Roadmap-v0.1.md` §10, §13), plus the two items that document parks here — its Q5 (§14) and dynamic linking (§12, "Belongs to E7's design pass").
**Resolves:** (1) **syscall routing** — kernel-side Linux-personality dispatch, or forwarding to the owning POSIX sidecar core; (2) **architecture** — x86-64 or ARM64 first; (3) dynamic linking; (4) the shape of the inherited gate.
**Does not do:** blur the gate's two halves in its report. The design pass is implemented in place; §10 records each increment and its evidence, and Appendix B keeps the remaining gaps named.

---

## 0. Executive summary

- **D1 — Routing: forward, do not dispatch.** The kernel is a **trap demultiplexer, an argument marshaller and a parker**. It never grows a Linux semantic engine. POSIX/Linux semantics — file descriptors, pathnames, permissions, signals-as-process-state, the process model — stay in exactly one place, the POSIX sidecar core, where they already live. The kernel's job is to recognise a Linux-personality task at the trap, copy its registers into a request, hand that request to the task's owning environment over the channel it already has, park the task, and put the reply into `rax`. §3.
- **D2 — Architecture: x86-64 first.** This is a **dependency, not a preference**. E7 cannot run on ARM64 today because ARM64 has no userspace to run *in*: `arch/arm64/` is a translation-and-scheduling smoke harness (boot, GIC, MMU, PL011, an EL0 excursion for SIMI-translated blobs), not an OS with a process table, an ELF loader, partitions or capability tables. The ARM64 kernel is H2 item #1's work, not E7's. §4, including the amendment this proposes to H2 §2 item #2, which currently says ARM64.
- **D3 — Dynamic linking: originally refused for v1, reopened and landed as M2 (§6.2).** A dynamic linker is a userspace program. If the shim runs enough syscalls to run `ld.so`, it runs `ld.so` — there is no `dlopen` to add in the kernel. Refused for v1 under the H2 constraint ("static musl or nothing"); the trigger that reopened it is named, and it reopened as *more syscalls* plus a small exec-image container, not as a new shim feature. §6.
- **D4 — Target order, sharpened.** The H2 roadmap says "static Rust or Go first". The design pass sharpens that: **static, single-threaded Rust first**, because it needs no thread creation at all. **Go is second and gated on thread-group support**, because Go's runtime unconditionally creates OS threads and this kernel gives every process its own page table with no sharing path (`user_clone_page_table()`, `kernel/process.c`) and has no `clone`/`futex`/thread-group machinery anywhere. That is a deliverable, not a detail. Static CPython as H2 scopes it — conditional on the first user; Node stays out. §7.
- **D5 — The gate is two halves, and only one is E7's.** "A static binary doing the first user's actual work" (E7's) **and** "surviving a checkpoint/restore cycle" (v0.2's, §12 item 1). §8 states what "surviving" has to mean, and finds that the forwarding design *reduces* the checkpoint problem: a task parked in a Linux syscall is already in a fully-captured, well-defined saved state (`struct CapParkCtx`, `kernel/process.h`), so it can be checkpointed parked and restored parked.
- **D6 — The census target is a decision, not a discovery.** `AeroSLS-Roadmap-2026H2-v0.1.md` §5 states it in bold: "**There is no named first user.**" Verified against the tree, no candidate binary exists either — there is no Go source anywhere in the repository, no `std`-linked Rust binary, and every real operational workload is bash or Python. So E7's first deliverable cannot be a measurement of something that exists; it is the *designation* of what gets measured. §5.5.1 evaluates the four operations H2 §7 names against E7's own constraints, recommends the backup operation, and leaves the one-line decision where it belongs.

Three facts shape everything above, all measured rather than assumed (§2):

- **The ELF64 loader already loads a static Linux binary's segments.** `kernel/loader.c` parses `PT_LOAD`, honours `p_flags`, zero-fills BSS, quota-charges frames to the partition, and returns `e_entry`. A non-PIE static musl or Go binary is an `ET_EXEC` with absolute `p_vaddr`s; that is exactly what this loader maps. **No loader work is required for the first two targets.**
- **The syscall number spaces are not disjoint, so a personality is required under *either* option.** SLS claims 105–151, 160–162, 289–297 and 307–320; Linux x86-64 populates 0–~450. `105` is both `SYS_SLS_ALLOCATE` and Linux `setuid`; `107` is both `SYS_SLS_CHMOD` and Linux `geteuid`. "Dispatch on the number" is therefore not even a well-formed question — which is why Q5 is a question about *where semantics live*, not about whether the kernel reads the number.
- **169 distinct `SYS_` numbers are defined and 171 `case` arms exist** (172 `#define SYS_` lines, three `SYS_SLS_PROC_*` names aliased in `kernel/object_catalog.h`; `case SYS_` over `kernel/`, counted 2026-11-01; the design pass counted 165 lines and 165 arms). The H2 roadmap's "131" is stale; the head start has grown. The design deliberately does **not** spend it.

---

## 1. The question, restated, and what counts as an answer

`AeroSLS-POSIX-Environments-Roadmap-v0.1.md` §10 fixes E7's placement and leaves two questions:

> 1. **Syscall routing.** A static binary's `syscall` instruction traps to the kernel. Either the kernel dispatches Linux-personality syscalls itself (the H2 roadmap counts 131 existing `SYS_` handlers as a head start), or it forwards them to the owning POSIX sidecar's core over a channel, keeping POSIX semantics in one place. These have very different security and performance profiles.
> 2. **Architecture.** The H2 roadmap targets native ARM64; the sidecar world and the live cluster are x86-64 today.

An answer is only worth recording if it settles these against criteria that are checkable, not against taste. This document uses four, and the rest of §3 and §4 argue against them explicitly:

- **C1 — one implementation.** POSIX semantics must exist in exactly one place. This repo already treats two implementations of one thing as a defect, not a style preference: E6 §9.1 deleted `net/http.c`'s local `env_status_str()` switch in favour of `env_status_name()` in `kernel/env_proto.h` on exactly this ground ("two switches over one set of codes is exactly the drift this file's own header warns about").
- **C2 — no new authority for the Linux task.** §2 of the roadmap's design principles: tenant environments get **zero hardware capabilities**, kernel-enforced. Whatever runs a tenant's binary must not acquire authority the tenant profile denies, and must not *reach* authority through a confused deputy.
- **C3 — no widened kernel attack surface.** E2 and E3 spent real effort restricting `SYS_SLS_CREATE_SIDECAR` to the sidecar-creator tree and denying hardware capabilities to tenants. A routing decision that hands the Linux path the kernel's `SYS_` surface would spend that effort backwards.
- **C4 — every claim ships with a tooth.** §2's principle, applied literally: each of D1–D4 has a named, cheap arm that reddens for the clause it names (§10).

---

## 2. The ground this design stands on

Everything in this section is a reading of the tree, with the file named. Nothing here is inherited from a roadmap paragraph.

### 2.1 The trap door, and the ABI on the other side of it

Ring-3 executes `syscall`; the CPU lands in `syscall_entry_stub` (`arch/x86/syscall.asm`), which `swapgs`es, saves the user RSP and loads the kernel RSP through the per-CPU block, pushes the callee-saved registers and `rcx`/`r11`, then routes on **`rax`** with a hand-written compare chain for the dense SLS block (105, 110–124, 130–134, 140–145, 150, 151) and falls through to `.unknown_syscall`:

```
    mov  rsi, rdi          ; arg was in RDI
    mov  rdi, rax          ; syscall number from RAX
    call do_syscall
```

So the **SLS ring-3 ABI is: `rax` = number, `rdi` = a single pointer to a request struct, one return value in `rax`.** `do_syscall(uint64_t num, void* arg)` (`kernel/syscall_dispatch.h`) is the C half. Both sides are already written down: `_sls_syscall(num, arg)` in `user/libsls/sls.h` (C), `sls_syscall(num, arg)` in `user/aerosls/src/syscall.rs` (Rust), whose own comment states the convention and the clobber list.

Two properties of this stub matter for §3 and are the reason the Linux path is a *new* path rather than a widened one:

1. **The stub does not save the caller-saved argument registers.** Its own comment says so: "Caller-saved regs (R8-R10, RSI, RDX, RDI) are NOT preserved here — user programs must list them as clobbers in their inline asm." Linux's six syscall arguments live in `rdi, rsi, rdx, r10, r8, r9`. **A Linux-personality task's arguments are destroyed by the entry path as it stands today.** This is the single most concrete implementation consequence of D1 (§3.4).
2. **The registers that *are* saved are saved to the per-CPU block, before any call, on purpose.** `arch/x86/user_paging.h` documents `syscall_regs[8]` at `[gs:0x10..0x48]` and states the reason: the `-O2` call chain "may reuse `[top-64..top-8]`" on the syscall stack for its own locals, so a late read captured garbage, and the failure was observed live. Any Linux-path capture inherits that rule verbatim.

The gate that installs all of this is `syscall_gate_init()` in `arch/x86/user_paging.c`: `EFER.SCE|NXE`, `MSR_STAR` (so `SYSRETQ` yields CS `0x23`, SS `0x1B`), `MSR_LSTAR` = the stub, `MSR_SFMASK` clearing IF, and the two GS base MSRs. **`MSR_IA32_FS_BASE` is not touched anywhere in the tree** — see §5.3.

### 2.2 The number space, and why a personality is required either way

Counted in the tree on 2026-11-01: **169** distinct `#define SYS_` numbers over **172** lines (three `SYS_SLS_PROC_*` names are defined twice, in `kernel/object_catalog.h` and `kernel/process.h`), and **171** `case SYS_` arms — the design pass counted 165 lines and 165 arms. The ranges in use are 105–151 (the legacy/`SLS_` block the shell uses, some of it routed in asm), 160–162 (`SYS_SLS_PROC_*`, `kernel/process.h`), 289–297 (`SYS_SLS_CAP_*`, per `kernel/syscall_dispatch.c`), and 307–320 (`SYS_SLS_IO_*`/`DEV_MMAP`/`IRQ_*`/`BOOT_GEN` at 307–318, routed explicitly ahead of the legacy switch, and `SYS_SLS_ALLOC_REGION` 320, `kernel/cap.h`).

Linux x86-64 native numbers run 0–~450 over the same register. The spaces overlap in the SLS ranges, and two of the overlaps are numbers the shell already uses every boot:

| Number | SLS meaning | Linux x86-64 meaning |
|---|---|---|
| 105 | `SYS_SLS_ALLOCATE` (`kernel/syscall_dispatch.c`, `case 105`) | `setuid` |
| 107 | `SYS_SLS_CHMOD` | `geteuid` |
| 110–124 | `VALLOC`, `GRANT`, `TX_*`, … | `getppid`, `setsid`, `setreuid`, `getresuid`, `getsid`, … |
| 160 | `SYS_SLS_PROC_CREATE` | (unassigned in x86-64 native) |
| 320 | `SYS_SLS_ALLOC_REGION` | `kexec_file_load` |

**Consequence for Q5:** whichever option is chosen, the kernel must know *what kind of process is trapping* before it can interpret `rax` at all. A personality is not an optimisation of one option; it is a precondition of both. What Q5 actually decides is **where the semantics after that branch live** — the C `SYS_` switch, or the sidecar core.

### 2.3 The ELF64 loader already loads a static Linux binary's segments

`kernel/loader.c`'s ELF path (§ "ELF64 loader") does the following and nothing else:

- rejects non-64-bit and header-less images;
- for each `PT_LOAD` with `p_filesz != 0`, allocates `ceil(p_memsz/4096)` frames via **`allocate_physical_ram_frame_for_partition(partition_id)`** (quota-charged to the partition — the LPAR Phase 13 note in the code calls this out as deliberate, because `memsz` is attacker-controlled);
- zero-fills each frame, copies the file bytes, and maps it at `p_vaddr` with `USER_PTE_PRESENT|USER`, plus `WRITE` from `PF_W` and `NOEXEC` when `PF_X` is absent;
- returns `ehdr->e_entry`.

A static musl or Go binary is an `ET_EXEC` ELF with absolute `p_vaddr`s (typically `0x400000`-ish) and no `PT_INTERP`. **That is precisely this loader's contract.** So the first two targets need no loader change: the image contract in §5.1 is not a hope, it is a description of code that already runs.

The loader also handles flat binaries and SIMI objects, so a third format is already in the dispatch. Adding a Linux *personality* is orthogonal to adding a format — which is useful, because it means the design never has to touch the format dispatch.

### 2.4 The park/resume machinery, which is what makes forwarding cheap

`kernel/process.h` already carries everything a *blocking syscall* needs:

- `struct CapParkCtx` — the eight values the entry stub pushed (`r11`, `rcx`, `r15..rbp`) plus `user_rsp`, with the field order documented as load-bearing;
- `park_ctx`, `park_req`, `park_syscall` — the saved user state, the request pointer the resume re-runs, and the syscall the resume re-enters through `do_syscall`;
- `resume_kernel` / `resume_sysret` — the two resume modes, where `resume_sysret` returns to Ring-3 through the stub's **`syscall_return_path`** (a global label precisely because `cap_recv_resume()` jumps to it) "as if its syscall (send, yield) had simply taken a while";
- `cap_maybe_handoff` / `handoff_target` — immediate wakeup of the peer instead of waiting for the next tick.

Forwarding a Linux syscall to the sidecar is *the same shape as a blocking `cap_recv`*: park on a channel, be woken by the reply, return to Ring-3. **No new scheduling machinery is required.** This is the strongest single argument for D1, and it is a fact about existing code rather than a prediction.

### 2.5 The capability posture the shim must not weaken

- Tenant environments get a profile with `budget`, `console` and `ramdisk` and no network/uart/IRQ/NIC-BAR (`user/init/src/posix_manifest.rs`; E3 in the POSIX roadmap).
- `sidecar_authority` (`kernel/process.h`, E2) is the existing gate on *who may create sidecars*, and it is deliberately not inherited by HTTP/shell-spawned programs.
- Every kernel syscall handler resolves the caller through `cap_current_pid()` and its capability table — e.g. `sys_sls_dev_mmap` (`kernel/chan.c`) passes `cap_current_pid()` into `k_dev_mmap()`. Authority is per-process and already checked; nothing in this design may bypass it.
- The POSIX sidecar is explicitly **one trust domain**: its Phase 2 design (§7.4, and §0) states that a malicious program sharing its address space can corrupt the core, and that malicious-process isolation is deferred to a later per-task MMU model. §3.5 turns this into a hard constraint on where the Linux binary may run.

### 2.6 `checkpoint_trigger()` — what the design pass measured, and what P1a added

At the design pass, `kernel/checkpoint_mgr.c` built a dirty-mask-driven batch and called, in order: `persist_catalog`, `_records`, `_schemas`, `_programs`, `_partitions`, `_rowstore_headers`, `_row_constraints`, `_row_index_defs`, `_vecstore_headers`, `_vec_index_defs`, `_row_journal`, `_databases`, `_views`, `_tenants`, `_services`, `_workloads`, then `qemu_sls_tcache_sync()`, then wrote a header and a `state_tree_build()` snapshot. Callers: the periodic/`net/http.c:6624` route and `checkpoint_mgr.c:260`.

**There was no process state, no address space, no capability table, no channel, and no ramdisk content anywhere in that list.** The roadmap's §10 claim was confirmed by reading the function, and §8 made it a gate.

**P1a retired that finding.** `CKPT_REGION_ENV` (bit 17) now sits in the dirty mask beside the tcache, and `persist_environments()` writes the versioned environment record array and then `env_payload_capture_all()` — every captured task's mapped pages, park save areas and the console's buffered bytes — under a quiesce that restores exactly the pause state it found (`kernel/checkpoint_delta.h:46`; `kernel/persist.c:1139`; `kernel/env_ckpt.{h,c}`; `kernel/env_payload.{h,c}`). The list above is the design-time measurement, not the current walk.

---

## 3. Decision 1 — syscall routing: forward to the owning environment's core

### 3.1 The dichotomy is false, and saying so is the point

"Either the kernel dispatches, or it forwards to the sidecar" reads as a choice about whether the kernel is involved. It is not. **The `syscall` instruction's only destination is `MSR_LSTAR`, which is `syscall_entry_stub`.** There is no route that avoids the kernel. The real choice is narrower and more useful:

> After recognising a Linux-personality task at the trap, does the kernel **interpret** the syscall, or **describe** it and hand it to the environment?

Interpreting means growing a Linux semantic layer in C, beside a sidecar that already implements the same semantics in Rust. Describing means the kernel builds a fixed request, uses machinery it already has to deliver it and park, and keeps every semantic decision in one process.

### 3.2 Option A — kernel-side Linux-personality dispatch. Rejected.

The H2 roadmap's "131 `SYS_` handlers … which is a real head start" is true about the count (now 171 `case` arms) and misleading about the reuse, and the reason is worth stating in this repo's own terms:

- **The head start is the wrong kind of head start.** An existing `SYS_` arm is a *kernel-object* operation (`SYS_SLS_ALLOC_REGION`, `SYS_SLS_IO_OUT`, `SYS_SLS_QUERY`, …). A Linux binary's syscalls are *POSIX* operations — `openat`, `read`, `fstat`, `brk`, `mmap`, `arch_prctl`, `rt_sigaction`, `exit_group`. Almost none of the 171 is a Linux syscall's implementation; the overlap is `write`-class I/O onto a console, at best. What Linux needs is the layer the sidecar already has: fd tables, path resolution, permissions, pipes, `fork`/`exec` semantics (`AeroSLS-POSIX-Sidecar-Phase2-Design-v0.1.md` §3–§4).
- **It forks the semantics (violates C1).** fd ownership, pathname resolution and permission checks would then exist twice — once in `kernel/*.c` for Linux tasks and once in the sidecar core for POSIX tasks — and the two would have to be kept in step by hand. This repo's culture calls that out explicitly (E6 §9.1, quoted in C1). The whole architectural claim of the POSIX sidecar is that *"the kernel never implements `open()`, `read()`, `fork()`, etc. natively — every POSIX operation is synthesized inside the sidecar"* (Phase 2 design, header). Option A retracts that claim for the subset Linux binaries use.
- **It creates authority the tenant profile denies (violates C2, C3).** A task that reaches kernel `SYS_` arms is a task whose calls are checked against a capability table it must therefore *hold* something in. To make `openat` work kernel-side, the kernel must either hold the process's caps for it or grant the process caps that mean something — and every one of those is authority the E3 tenant profile exists to withhold. In the limiting case the Linux task becomes a second, less-reviewed path into the kernel's object model, which is the opposite of what E2 and E3 built.
- **It is more surface, not less (violates C3).** Roughly 200 Linux syscall arms, each with its own validation, in a ring-0 C switch that any process with the personality can reach. Option B's kernel-side addition is one branch and a fixed request struct.
- **Its one genuine advantage is real and is deferred, not denied.** A kernel-resident path is faster for syscalls the kernel can answer alone. §3.7 keeps that option and attaches it to a measurement instead of a preference.

### 3.3 Option B — forwarding, step by step. Chosen.

The mechanism, in the order the code would run it:

1. **Trap.** `syscall` lands in `syscall_entry_stub` as today.
2. **Capture, before any call.** The Linux path writes the six argument registers to per-CPU scratch *immediately*, next to the existing eight, for the reason §2.1(2) records. Nothing else runs first.
3. **Recognise.** `process_find_current()->personality == PROC_PERSONALITY_LINUX`? If not, fall into today's chain unchanged — byte for byte, so no existing path is perturbed.
4. **Describe.** Build a fixed-size `SLSLinuxSyscallRequest { uint64_t num; uint64_t args[6]; uint64_t ret; int32_t status; }` in kernel space. This is a description, not an interpretation: the kernel knows the Linux argument *positions* (they are ABI, not policy) and knows nothing about what `num` means.
5. **Deliver and park.** Post it on the task's single channel to its environment's POSIX sidecar and park the task on that channel (`park_req`/`park_syscall`, the same fields a `cap_recv` park uses, with `park_syscall` extended to name the Linux-trap resume).
6. **Answer.** The sidecar core performs the operation — through its own fd table, its own paths, its own permissions, and its own **SLS** syscalls, which are checked against *its* capability table by the code that already checks them — and replies with the return value or a `CAP_E*`.
7. **Return.** The park resume writes `ret` into `rax`, maps the status through the errno table (§5.7), and returns through the existing `syscall_return_path` so the task `sysret`s as if the syscall had simply taken a while.

Note what step 6 does to C1: **there is exactly one POSIX implementation, and the kernel is not a second one.** The sidecar's answer is expressed in the syscalls the sidecar was already authorised to make.

### 3.4 The detail that decides feasibility: six arguments, captured before any call

This is the part that a design pass is for, and it is easy to miss:

- **Linux passes six argument registers** (`rdi, rsi, rdx, r10, r8, r9`); SLS passes one pointer. The stub's push list (`rbp, rbx, r12–r15, rcx, r11`) and the per-CPU block (`syscall_regs[8]`) **do not contain `rdi/rsi/rdx/r10/r8/r9`**, and the stub's own contract says the user program must treat them as clobbered. `struct PerCPUData` (`arch/x86/user_paging.h`) is `{ user_rsp, kernel_rsp, syscall_regs[8] }` — nothing else. *(Increment 13 closes this bullet's RETURN side: `syscall_return_path` now restores all six from the `linux_args` capture before `sysret`, so they survive the round trip as Linux promises — only the mid-syscall window, and the in-repo clobber lists that correctly describe it, remain. §10.13's register wall.)*
- **Therefore the Linux path needs its own capture, and the existing offsets must stay frozen.** `syscall_regs[8]` at `[gs:0x10..0x48]` is read by the park/handoff/yield captures, and its comment records that a live failure came from reading that data late. The addition is a sibling block (`linux_args[6]`), written by step 2 above, before any call — not a widening of the existing block, and not a late read of the syscall stack.

This is also the honest boundary of the "forwarding is nearly free" claim in §2.4: forwarding is free *once the arguments are captured*, and capturing them is a real, small, testable change to the trap path with an existing precedent for its failure mode.

### 3.5 Where the Linux task lives: its own address space, holding one capability

The Linux binary **must be its own ring-3 process** — its own `cr3`, its own frames (charged to the partition), its own capability table — and **not** a task inside the POSIX sidecar's address space, which is how the sidecar's own BusyBox-class applets run today (Phase 2 design; `user/sidecar/src/applets.rs`).

The reason is §2.5's trust-domain statement, applied as a rule rather than a caveat. A program in the sidecar's address space can corrupt the core, and the core holds the environment's *capabilities* — budget, console, the ramdisk channel. A tenant's binary sharing that space would reach every one of them through the core, which is exactly the confused deputy C2 forbids, and it would make "zero hardware capabilities, kernel-enforced" untrue in practice while remaining true on paper. The kernel-enforced boundary has to be an MMU boundary, so the Linux task gets its own.

The consequence is a clean, assertable property:

> **A Linux-personality task's capability table contains exactly one entry: the channel to its environment's POSIX sidecar.**

No hardware caps, no `sidecar_authority`, no MEM caps of its own, no console — nothing else. Every effect it has on the world is a request to the sidecar, and the sidecar's reply is checked by the same code that checks every other sidecar syscall. This is the property §10.2's guard asserts, and it is toothable (§10.3).

The task is spawned by the environment's POSIX sidecar, whose `sidecar_authority` it already inherits (the E4 finding in the roadmap records that tenant sidecars in partition 1 hold it). Frames are quota-charged to the partition by `allocate_physical_ram_frame_for_partition()`, so the spawn is bounded by E3's budget without new machinery.

### 3.6 Security analysis

- **The kernel's Linux entry point is one branch, one fixed struct and a park.** It cannot reach `do_syscall`'s `SYS_` arms, because the personality branch selects a path that does not contain them. `do_syscall` stays reachable exactly by the processes that reach it today.
- **The Linux number space cannot be used to reach SLS numbers.** With D1 this is structural, not a filter: a Linux-personality task's `rax = 105` is *Linux 105* — it is described as `setuid` and forwarded; the sidecar answers `EPERM` under its own policy. §10.3 is the arm that proves the branch is what stops the other reading, by deleting it and watching an SLS effect appear.
- **No new syscall validation surface.** The kernel still validates everything it validates today, on the syscalls it dispatches today. The Linux path's validation is: is the caller's personality Linux, is its channel present, is the request well-formed. The semantic validation is the sidecar's, on the operations the sidecar already exposes.
- **Denial of service is bounded by the channel, not by trust.** A task that traps in a tight loop generates a message per trap. The sidecar channel's existing flow control and the park/wake path bound what the kernel will hold; the design's requirement is that a flooded environment *parks*, and cannot saturate a neighbour's partition share. **This must be measured, not asserted** (§10.2 and §10.4); E6's console guard already establishes the pattern — "every send must be accepted by the kernel's flow control (`queued` > 0, so an environment that never reads cannot exhaust the payload pool for the others)".
- **The honest residual.** The sidecar core becomes the security-critical translator for a language with more edge cases than the SLS syscall set. A bug there is a bug in a tenant's own environment (contained by the partition boundary), not a kernel bug — which is the correct blast radius, and is the argument for putting it there rather than in ring 0.

### 3.7 Cost, honestly, and the fast path deferred to a measurement

A forwarded syscall costs a channel round trip plus a park/wake, where a direct dispatch costs a call. For the first user — a static binary doing work, as H2 §2 item #2 defines it — that is acceptable, and the design refuses to argue about it from first principles. Instead:

- **The design requires one measurement before the gate:** a round-trip micro-benchmark of `getpid`-class forwarded syscalls (N ≈ 10⁵) against a direct `do_syscall` of the same shape, reported as a number in the E7 findings. This is a *required artifact*, not a nice-to-have.
- **The fast path is deferred, and its trigger is the census.** If the syscall histogram from §5.5 shows one or two numbers dominating (the likely candidates are memory growth and clock reads), the documented response is a **kernel fast path for those numbers only**, performed under the same personality branch and the same capture — an optimisation of D1's mechanism, not a reversal of D1. It is explicitly *not* "reopen Option A", because D1's rejection rests on C1–C3, none of which a faster dispatch addresses.

### 3.8 What would overturn Decision 1

- The measurement in §3.7 coming back so badly that the first user's actual work misses its gate — and a *documented* fast path (still within the personality branch, still one semantics implementation) failing to close it. The design would then revisit A for a **named, enumerated** syscall list, and would have to answer C1: where the two implementations are reconciled, and what keeps them from drifting.
- The sidecar core being unable to express an operation the census says is required — e.g. an operation whose semantics genuinely are kernel objects (page-table permission changes). The response is a *narrow* kernel-side SLS-level capability the sidecar can ask for, not a Linux semantic layer.

### 3.9 Rejected alternatives, in one line each

- **A — kernel-side interpretation.** Rejected on C1/C2/C3; §3.2.
- **Linux binary inside the sidecar's address space.** Rejected on C2: it reaches every capability the core holds; §3.5.
- **A separate "Linux sidecar" personality.** Rejected as premature: it duplicates the environment's fd/path/permission state, and the roadmap places E7 *inside* an environment (§10). If a later user needs a Linux environment with no POSIX environment, that is a new phase, and D1's mechanism survives it unchanged.
- **Translating the binary (reuse QEMU-SLS).** Rejected: it does not answer E7's question and does not run natively; §4.5.

---

## 4. Decision 2 — architecture: x86-64 first

### 4.1 The ARM64 dependency, measured

The claim "E7 runs on ARM64 in the H2 roadmap" is true of the *H2 roadmap* and does not survive contact with the tree. `arch/arm64/` and `kernel/kernel_arm64.c` (943 lines) are a **translation-and-scheduling smoke harness**, self-described in its own header:

- `boot_arm64.S` (353 lines), `gic.c` (152), `mmu.c` (138), `uart_pl011.c` (38);
- a boot gate that runs SIMI smoke programs at EL1 and EL0 — "smoke EL1 (MISS), smoke EL1 (HIT), LCG EL1 (MISS), LCG EL0 ×2 (HIT, HIT), mem EL0 ×2 … three translations total, each program's EL0 runs re-executing the same cached bytes";
- a bespoke `svc-from-EL0` handshake (`arm64_svc_from_el0`) that stores a user result and `eret`s to a continuation address, with a `VBAR_EL1` vector table;
- a `TTBR0` switch, a fresh user tree, `ELR_EL1`/`SPSR_EL1 = EL0t`, `eret` — an *excursion*, not a process.

What is absent is everything E7 needs to have a customer: a process table and partitions, a capability table, an ELF loader (the loader is `kernel/loader.c` + `user_map_page()`, both x86), a ring-3 spawn/exit path, channels, and any syscall ABI. **This is not "porting the marshaller"; it is the ARM64 port itself**, which the H2 roadmap budgets separately as item #1 (2.5 months, and its gate is memory-model-consistency under 10,000 injected crashes — a prerequisite for trusting *any* concurrent code on ARM64, including a shim).

### 4.2 Why x86-64 is the right first target, not merely the available one

- **Everything E7 depends on exists only there:** the trap stub and its gate, the ELF loader, the park/resume machinery, the process/capability/partition model, the sidecar world, the CI runners (`polyglot-e2e`, `kernel-guards`) and the live cluster.
- **It is the only architecture where a real first user's real binary can be run today** — H2 §7's "dogfood it" argument, applied: the first user is on x86-64 this window.
- **Native execution, not translation, is preserved.** A Linux x86-64 static binary runs *the same instructions*; only the ABI personality differs. This is a genuine and unusual property: the shim is an ABI layer, never an ISA layer.
- **The gate is reachable.** "A static binary doing the first user's actual work … surviving a checkpoint/restore cycle" is reachable on x86-64 as soon as v0.2's persistence lands; on ARM64 it is behind item #1 *and* v0.2.

### 4.3 The bounded ARM64 delta, so this is a decision and not a deferral

The design keeps ARM64 cheap by construction, and the seams are named:

- **What is per-arch and small:** the trap marshaller (a vector entry + `ESR_ELx` decode + the same six-argument capture, in `arch/arm64/`), the syscall **number table**, and the initial-stack builder. These are the only pieces that know the ISA.
- **What is arch-neutral by construction:** the personality, the request struct, the parking, and the entire semantic layer — the sidecar is already Rust and already the translation point. The Linux personality's *semantics* do not change between x86-64 and AArch64; only the numbers and the register names do.
- **What is neither, and is the real cost:** the ARM64 userspace OS. That is item #1's budget, and E7 should not be counted against it.
- **The binary, not the shim, changes target:** `x86_64-unknown-linux-musl` today, `aarch64-unknown-linux-musl` later. H2's "statically linked binaries only" makes this a *build* choice, not a shim feature. Note the pleasant consequence: the shim never needs a translator on either architecture.

### 4.4 This deviates from H2 §2 item #2, and the deviation is stated rather than buried

H2 §2 item #2 says, in bold, "**a Linux syscall ABI shim on the ARM64 kernel, for statically linked binaries only**", with "**Native execution on ARM64. Not translated.**" This design proposes an amendment:

> **Proposed amendment to `AeroSLS-Roadmap-2026H2-v0.1.md` §2 item #2:** the shim targets **x86-64 first**, with ARM64 as its immediate follow-on once H2 item #1's ARM64 port provides a userspace to run in. The constraint set is unchanged (static only; `strace`-measured surface; Rust → Go → conditional CPython; Node out); only the target order moves, and it moves because it is a dependency: on ARM64 today there is no process, no ELF loader and no syscall ABI for a shim to live in. The gate is unchanged, and it is *closer* on x86-64 because the first user is there.

The reasoning for stating it this way rather than silently choosing x86-64 is the same reasoning H2 §7 gives for publishing the verification documents as-is: the roadmap's ARM64 framing is load-bearing for the north star, and a design pass that quietly contradicts its parent document is worth less than one that says which sentence changes and why.

### 4.5 Positioning against QEMU-SLS — the tension H2 asks to resolve deliberately

H2 §2 item #2 flags two routes to foreign binaries and asks that they be positioned. They are not competitors, and the shim's positioning is clean:

- **The shim is native, per-architecture, ABI-only.** It runs *same-ISA* code and changes what the code's syscalls mean. It never translates an instruction.
- **QEMU-SLS translates**, works cross-ISA, and is the route for an x86-64 binary on an ARM64 node. It is slow and it is a differentiator, not a blocker.
- **They compose exactly where it matters:** on ARM64 the shim runs `aarch64-linux-musl` binaries natively while QEMU-SLS runs `x86_64` ones by translation — which is IBM i's own split, as H2 says.
- **E7 does not shrink QEMU-SLS's scope and QEMU-SLS cannot pass E7's gate** (no native execution, and E7's gate is native work). Conversely the shim **must not grow a translator**; that is the line that keeps them from competing by accident.

### 4.6 What would overturn Decision 2

The first user needing ARM64 specifically *and* item #1 landing first. In that case the shim's order flips and §4.3's seam list becomes the port plan — the decision is cheap to reverse precisely because the per-arch surface is small and this section names it.

---

## 5. The executable image contract

### 5.1 What "static binary" means here, exactly

The contract is what `kernel/loader.c` already implements, stated positively so the census can be run against it:

- **`ET_EXEC`, statically linked, no `PT_INTERP`.** Absolute `p_vaddr`s; mapped as-is; `e_entry` is the entry.
- **Built non-PIE — and that is a build flag, not a default.** A **static-PIE (`ET_DYN`) image is refused in v1**: it needs a load bias and self-relocation, which is loader work this pass deliberately does not open (§2.3's "no loader work" claim depends on this). **v0.1 of this document claimed `x86_64-unknown-linux-musl` produces non-PIE static executables. Measured, that was wrong**, and the first census run is what measured it: the target emitted `ET_DYN (Position-Independent Executable file)` and the census tool refused to trace it (`is ET_DYN (PIE)`) — the behaviour §5.5 asks that tool for. `-C relocation-model=static` is the fix (measured: `Type: EXEC`, no `PT_INTERP`, no `DT_NEEDED`, runs), and `backup/aerobackup/.cargo/config.toml` pins it for the musl triple so the crate owns its own contract. Note the mechanism, because it is a trap: cargo reads `.cargo/config.toml` relative to the **current directory**, not the manifest, so the `--manifest-path` form from the repo root silently builds a PIE that this section refuses. The census tool re-checks the contract on every run rather than trusting the config. Go's `exe` buildmode is non-PIE by default; that claim is **not** measured here and should be re-checked the same way if a Go candidate is ever designated.
- **Refused with a named reason, not a crash:** dynamic (`PT_INTERP` present), wrong class, no program headers — all refused up front with the loader's existing messages extended to name the personality requirement.
- **The image is not an SLS program and is not treated as one.** Personality is explicit at spawn (§5.6/§3.5), never inferred from bytes — inference would make the personality a function of an attacker-controlled file.

### 5.2 The initial stack and auxv

The native sidecar path enters `_start` with no arguments; a Linux binary expects the System V initial stack (argc/argv/envp/auxv) and a static libc start-up that reads it. This is a bona-fide deliverable and the kernel must build it:

- **argv/envp are the environment's to define** — the sidecar knows the command line and the environment (it is the thing that ran `exec`, Phase 2 §4.3); they cross on the spawn request. **Landed** as the manifest's `ARGENV` record (`SIDECAR_TAG_ARGENV`, format reference `user/proto/src/manifest.rs`): `argc u16, envc u16`, then the argv and envp strings each as `len u16 + bytes`, bounded (8/16 entries, 512 NUL-terminated bytes — the kernel's fixed parse arena) so over-bound or malformed records are refused BY NAME (`CAP_ERANGE`/`CAP_EINVAL`), never truncated. An **absent** record is the v1 answer — `argv = { name }`, an empty environment — so every manifest built before the record exists runs byte-identically; a record with no argv entries falls back to `{ name }` as argv[0]. The spawn sites that first cross it are the system POSIX sidecar's three Linux children (the probe, the census candidate and the designated first user — the pair crosses the same record, so image format stays its only difference), whose envp is this environment's default (`PATH=/bin`, `HOME=/root` — the shell's own default env, honest about time: these spawns run at boot, before any `export` exists).
- **auxv entries required by static musl/glibc start-up:** `AT_PHDR`, `AT_PHNUM`, `AT_PHENT`, `AT_ENTRY`, `AT_BASE`(0), `AT_PAGESZ`(4096), `AT_HWCAP`(0), `AT_HWCAP2`(0), `AT_CLKTCK`(100), `AT_RANDOM`(16 bytes from `kernel/entropy.c` — absent, stack canaries are worthless), `AT_SECURE`(0), `AT_PLATFORM`("x86_64"), `AT_EXECFN`. `AT_SYSINFO_EHDR` is **absent**, which is correct and must be explicit: there is no vDSO, so `clock_gettime`-class calls are real syscalls and must be in the census (§5.5). This list is not prose to be transcribed later — `tools/e7_stack_launcher.c` (§5.5) is the same list as code, which is how the vDSO declaration gets measured instead of believed.
- **The stack size is a real question, not a formality.** `PROC_USER_STACK_PAGES` is 8 (32 KiB) for ring-3 processes today, and its own comment records that it grew once already for a large ABI struct. A static libc's start-up plus argv/envp/auxv may exceed 32 KiB of headroom on a real workload; the design requires the Linux task's stack to be a **separately-sized, partition-charged allocation** decided by measurement, not by inheriting the native constant. **Landed, in structure:** increment 7 gives the Linux child one contiguous, partition-charged region sized from the manifest's `BUDGET` record — the gate's first user asks 64 KiB — while `PROC_USER_STACK_PAGES` keeps sizing the native paths. The gate's measured high-water is 3,488 bytes below the entry `%rsp`, leaving 57,424 of 64 KiB untouched (§11 Q2, `evidence/e7_stack_hwm.log`).

### 5.3 TLS — the one kernel change that cannot be avoided

A static musl or glibc binary sets up thread-local storage early and does it via **`arch_prctl(ARCH_SET_FS, ...)`**, which writes `MSR_IA32_FS_BASE` (0xC0000100). **At the design pass nothing in the tree wrote that MSR.** `syscall_gate_init()` (`arch/x86/user_paging.c`) programs `EFER`, `STAR`, `LSTAR`, `SFMASK`, `MSR_KERNEL_GS_BASE` and `MSR_GS_BASE` — FS was untouched, and `swapgs` swaps the GS base, not FS, so the kernel's own trap mechanism neither provided nor conflicted with it. That is no longer the state: increment 4 gave the gate an explicit baseline of 0 and `user_write_fs_base()` is the only writer after it (§10.9).

The deliverable it specified is explicit and small, and increment 4 closed it:

- a per-process `fs_base` (a field on `struct ProcessDescriptor`, beside `cr3`), set by the forwarded `arch_prctl(ARCH_SET_FS)` — the sidecar decides *whether* the task may, the kernel does the write;
- `wrmsr(MSR_IA32_FS_BASE, ...)` on context switch and on syscall return, so a switch between two Linux tasks does not carry the wrong TLS base;
- a user-addressable data selector for `%fs` (the GDT arrangement must be confirmed as part of this deliverable rather than assumed — `MSR_STAR` currently yields a user CS of `0x23` and SS of `0x1B`, and the flat data selector `%fs` needs is a GDT question, not a STAR question);
- zeroing on process create/teardown, in the same place the cap table is torn down, so a reused slot cannot inherit a stale base.

**What landed** (§10.9): `ProcessDescriptor.fs_base` beside `cr3`, with `fs_base_stage`/`fs_stage_valid` carrying the one-forward-at-a-time grant; the field and both staged words zeroed by `proc_clear_resume_state()` beside the personality reset, so a reused slot cannot inherit a stale base; the granted `ARCH_SET_FS` applied at the reply only after a user-canonical re-check; and every switch-in loading `next->fs_base` through `proc_build_resume_frame()`, the single frame builder all switches honour, so the invariant needs no personality branch. The GDT question the third bullet insists on confirming has an answer by construction for the measured candidate: user data is `0x1B`, there is no descriptor at `0x2b`, and the candidate's musl TLS path loads no FS selector at all — `%fs` addressing runs off the MSR (§10.9). The live proof is `evidence/e7_fs_base_shipped.log`: `arch_prctl` (158) granted, then a `%fs:0` read matching the direct read, so the MSR demonstrably moved.

`arch_prctl` is one syscall; the mechanism it needs is one MSR and one field. It is called out as its own section because it is the single place where the *kernel* — not the sidecar — is unavoidably part of a Linux semantic, and pretending otherwise would make the "the kernel interprets nothing" claim false in the one case a reader would check.

**Measured, not predicted.** The census of the designated candidate contains exactly this call, with its argument: `arch_prctl(ARCH_SET_FS, 0x47a1a8) = 0` (syscall 158, `tools/linux_syscall_census.txt`). So the one kernel-side Linux semantic in this design is not a hypothetical a reader has to take on trust — it is in the first user's first hundred syscalls, and it is the earliest thing the shim must implement.

### 5.4 Memory growth → the environment budget

A static Rust or Go binary grows its heap: `brk` and `mmap`/`munmap`/`mprotect`. These are not file operations and they are not sidecar-local: the memory has to be real.

- The design maps them onto **E3's environment budget** — the contiguous region the environment already owns (`SYS_SLS_ALLOC_REGION` 320, `kernel/cap.h`) — with `brk` as a bump pointer inside a reserved span and `mmap` as sub-allocations of the same budget, both refused with `ENOMEM` when the budget is exhausted. The hard ceiling is the partition's frame quota, kernel-enforced, because the frames are charged by `allocate_physical_ram_frame_for_partition()`.
- **`W^X` is a census question, not an assumption.** `mprotect(PROT_WRITE|PROT_EXEC)` is where H2 §2 item #2 draws the Node line ("V8 needs a JIT, which needs W^X page flipping"), so the shim's `mprotect` must **refuse simultaneous write+execute** and the census must show whether the first user's binary ever asks. Refusing it is also the honest place to prove H2's Node exclusion rather than restating it.
- The sidecar decides sizes (policy); the kernel provides frames (mechanism) — the same split as everywhere else.

**Both of those are measurements now, not assumptions.** The candidate's only `mprotect` is `mprotect(0x723f031ee000, 4096, PROT_NONE)` — it never asks for `W|X`, so §5.4's refusal can be enforced without blocking E7's gate, and H2's Node exclusion is provable at that line rather than restated. Its heap grows by `brk(NULL)` → `brk(0x3f968000)`, so the bump-pointer mapping is on the path rather than an optimisation for a case that might not arise.

### 5.5 The syscall census — the required artifact

H2 §2 item #2's constraint is "chosen by what the target binary actually calls — measured with `strace`, not guessed". So the first deliverable of E7 is **not code**; it is the measurement, and the instrument for it now exists: `tools/linux_syscall_census.sh`, driven by `tools/linux_abi_candidate.conf`, which

- **refuses to measure anything until a candidate is designated** — and a designation is not a name but a name plus a **provenance**, the real existing operation in this tree the binary is a rewrite of. A placeholder has no provenance, so a census of hello-world, or of whatever binary happened to be lying around, is not a run that is quietly wrong; it is a run that does not happen. Twenty teeth (the tool's `--selftest`) observe each refusal firing, including the negative controls — an artifact whose sha256 *does* match the designated binary passes, and a declaration that *is* backed by a proof passes;
- **enforces §5.1's image contract on the real file** before tracing it — `ET_EXEC`, no `PT_INTERP`, no `DT_NEEDED`. A PIE or dynamic candidate is refused with the reason rather than censused;
- traces with a **full `strace -f` trace**, not `-c`'s summary table (whose column layout shifts with the `errors` column, so a parser that misreads it yields a plausible, wrong histogram — the failure this tool exists to prevent), and keys each name to its **number** from the kernel's own `unistd_64.h`, because the shim dispatches on numbers;
- records the candidate's identity in the artifact's header — name, provenance, target and **sha256 of the traced binary** — so `--check` re-verifies that the artifact still describes the binary it claims to. **A stale census is refused**, which is what makes "re-run it when the binary changes" a guarantee rather than advice;
- **refuses a declared vDSO backstop that has no measurement beside it.** The declaration is the part of the census the trace structurally cannot produce, so it is the part most able to be wrong without looking wrong; `--check` therefore requires a proof (§5.5, `tools/linux_syscall_census_novdso.txt`), and the proof's own row set has to be the census's minus one `execve` plus the declared calls — so a declaration *and* a claim that nothing else moved are both machine-checked, on a host with no `strace` at all.

Then the shim's dispatch table is built **from that artifact**, and a host test asserts that **every number in the artifact has a table entry** (§10.1) — delete one entry and the test reddens by name. The artifact and its consuming test arrive together.

**The census has now run, and the first real run caught two wrong assumptions — which is the argument for having an instrument instead of a prediction.** The artifact is `tools/linux_syscall_census.txt`: 26 traced syscalls from `aerobackup`'s static musl build, plus one declared vDSO backstop.

- **The musl target builds static-PIE by default**, so §5.1's image contract refused the first attempt outright, before any table could be built on top of it. §5.1 now carries the correction and the flag.
- **The trace contained no clock syscall although the binary demonstrably read the clock** — its own output filename is a timestamp (`sls_storage-20260928-234732.img`) — so the read happened in the vDSO. That is a gap in the *measurement*, not in the binary: the shim has no vDSO by §5.2's own decision, so those calls become real traps there, and a **missing** requirement is indistinguishable from a requirement nobody needed. The tool therefore requires `CANDIDATE_VDSO_SYSCALLS` to be set — with the literal `none` as a distinct, explicit answer, because an unset key cannot be told apart from an oversight — and writes the set into the artifact as `# vdso-backstopped: <number> <name>` lines that `--check` validates against the kernel header and against the traced rows. `clock_gettime` (228) is the one declared; `gettimeofday` and `time` deliberately are not, since declaring a syscall with no evidence would be inventing a requirement rather than measuring one.

**And the declaration is measured now, not inferred.** Refusing to guess was the right response, but the evidence behind the one entry was weaker than the rest of this design accepts: a filename that is a timestamp proves the binary read a clock, not that the read went through the vDSO, and a declaration resting on it is the same "plausible and wrong" artefact the tool refuses everywhere else. So `--prove-vdso` starts the same candidate a second time with **no `AT_SYSINFO_EHDR` in the auxv** — the host stops behaving like a host with a vDSO — and the declared syscall has to appear in the trace as a real call while nothing else moves.

Removing one auxv entry is not something `PTRACE` can do here: the run is already traced by `strace`, and `PTRACE_TRACEME` while already traced fails with `EPERM`. So `tools/e7_stack_launcher.c` loads the `ET_EXEC` itself and builds the initial stack — maps the `PT_LOAD` segments, copies them in, applies their protections and `GNU_RELRO`, fills `argc`/`argv`/`envp`/`auxv` at the top of a fresh stack, and jumps to `e_entry`. Its auxv is an explicit list in its source, and the list simply does not contain `AT_SYSINFO_EHDR`. A single `write(2)` marker before the jump is the boundary in the trace, so the loader's own opens and mmaps stay out of the proof's rows and the two runs are comparable row for row.

**What the proof does and does not establish, precisely.** The launcher does not remove the vDSO *image* — the kernel mapped that when it exec'd the launcher, and nothing unmaps it. It removes the auxv *entry*, which is the only handle a static libc has on one: musl reaches the vDSO through `__vdsosym`, which scans `libc.auxv` for `AT_SYSINFO_EHDR` and has no second route. So the run presents AeroSLS's condition as musl experiences it, which is what the declaration is about — but it is not "a machine with no vDSO", and a libc that found the vDSO by scanning `/proc/self/maps` would still find one there. That residual is stated rather than papered over, because it is the boundary of what this measurement can see. The result:

| Run | Rows | The clock | The start |
|---|---|---|---|
| census (`strace`, kernel-built stack) | 26 | **absent** | `59 execve 1` — the target's own start |
| no-vDSO run (`--prove-vdso`) | 26 | **228 `clock_gettime` 1** | absent — the launcher is what was exec'd |

The other 25 rows are identical, counts and all. `clock_gettime(CLOCK_REALTIME, …)` appears exactly once, and it is unambiguously the target's: the launcher never reads the clock itself, and the call is below the marker. The mechanism is visible in the binary rather than argued from it — `__clock_gettime` calls through a `vdso_func` pointer and only falls back to `syscall 228` when that pointer is null, while `cgt_init` resolves it with `__vdsosym`, which scans `libc.auxv` for `AT_SYSINFO_EHDR`. That is the entry the launcher omits, so the fallback is the path taken, and it is now an observation instead of an inference about a filename.

**The proof then found a third defect, in the census's own fixture.** Comparing two row sets is only meaningful if both runs saw the same input, and they did not: `CANDIDATE_SETUP` created its six backups with `mkdir -p`, so a second `--run` inherited whatever the previous run had left behind — and this workload's whole tail (how many entries are `lstat`ed, how many are pruned, how many lines are printed) depends on how many files are already in the directory. The artifact first checked in recorded `lstat 8 / unlink 4 / write 103`; a clean fixture gives `lstat 7 / unlink 3 / write 102`, and the artifact has been regenerated to match (`CANDIDATE_SETUP` now clears its workspace). The 26-row **set** is unaffected — which is the part that matters, since the set is what the table is built from (§5.6) — but a setup that depends on leftovers is not a setup, and two censuses of the same binary on the same machine should not have been able to disagree.

**And the check is now a guard, which it could not honestly be before.** Its `--run` and `--check` modes both refuse to proceed until a candidate is *designated*, and there is no honest `# GUARD-KIND:` classification for "no first user has been designated yet" — that missing input is a business decision, not a build artefact and not a live cluster. So wiring it in earlier would either have reddened CI for a reason nothing in CI could fix, or added a permanent silent skip. With the designations, the census and the proof in the tree, `tests/linux_abi_census_check.sh` now runs in the guard set (`run_checks.sh`, and through it `deploy.sh`'s gate), and it is source-only: three checked-in files plus the kernel's syscall-number header, no `strace`, no cargo, no built binary. It carries no `GUARD-KIND` marker on purpose, because as written there is nothing it can legitimately be unable to do on a Linux runner.

Two things it adds beyond execing `--check`, both of them failures this repo has paid for before. **A vacuity control:** a pass requires *both* `census: ok` and `proof: ok` in the output, because a check that silently stopped checking would still exit 0 — the `commands_doc_check.sh` failure, where a missing `python3` made every capture empty and every check report `ok`. **And a broken instrument is not a missing prerequisite:** exit 2 means "cannot check" and is a skip, but bash exits 2 for a syntax error too, so a typo in the census tool would present as an owed skip and CI would stay green. Only an `ABORT:` line earns the skip; anything else exiting 2 is a failure.

`tests/linux_abi_census_check_smoke.sh` proves those teeth on every push, with three violations of deliberately different kinds — the proof losing its `# vdso-proved:` line (a declaration with no measurement), one ordinary row disappearing from the proof (the two runs of the same candidate disagreeing about something that is not declared), and a declaration naming a syscall the census already traced (two claims about one call) — then a restore check that both artifacts are byte-identical again. It edits committed artifacts and restores them with `git checkout --`, so it aborts if either is dirty at entry, and it is a `*_smoke.sh` precisely because it must never run in the guard gate that `deploy.sh` blocks on.

#### 5.5.1 The designation: what the constraints leave standing

The one input this design cannot supply is the census target — and that is not a gap in the design, it is what the roadmap says. `AeroSLS-Roadmap-2026H2-v0.1.md` §5 states it in bold: "**There is no named first user.**" It calls that the single largest risk in the roadmap, says the choice it feeds — "which language, which syscalls, which binary" — is unanswerable without one, because "`strace` on their actual workload is the specification", and gives the answer the project can act on: dogfood it, because "if Gridworkz runs something real on it, the first user exists on day one and is you" (§5, §7).

Verified against the tree, **no candidate binary exists yet either.** There is no Go source anywhere in the repository and no `std`-linked Rust binary; every real operational workload is bash or Python (`backup/backup.sh`, `backup/restore.sh`, `monitor/health_check.sh`, `deploy/deploy.sh`, `utils/*.py`); and the only static ELFs in the tree are the kernel images themselves (`my_sls_kernel.bin`, `sls_arm64_kernel.elf`), which are not Linux-ABI candidates at all. So the target must be **built**, not found — and §7 of H2 names the four operations to choose from. Evaluated against E7's own constraints:

| Named operation | What exists in the tree | Verdict |
|---|---|---|
| **logs** | rotation is `pm2-logrotate` plus a `logrotate` template (`AeroSLS-Operational-MVP-Roadmap-v0.1.md`) | **No candidate.** That is configuration of existing tools — there is no workload to write, so nothing to census. |
| **billing** | the only billing is `SlsUserPortal.tsx`, which `AeroSLS-Navigator-Parity-Gap-Roadmap-v0.1.md` §118 calls "a complete, self-aware fictional SaaS billing" demo; usage metering already exists in-kernel (`kernel/usage_metering.c`) | **No candidate.** Fictional, and a TSX web app is not a static binary. |
| **monitoring** | `monitor/health_check.sh` — real, running every two minutes against `https://aerosls.kubeworkz.io/api/health` | **Eliminated by E7's own scope**, and this is the useful elimination: it needs outbound TCP/TLS and a webhook POST — `socket`/`connect`/`sendto` — which §9 and POSIX-Environments v0.2 §12 item 2 place *after* E7. A census target must be reachable with the v1 core. |
| **backup** | `backup/backup.sh` (Operational-MVP Phase D) — real, hourly and daily via cron, with a retention policy; its core loop copies the storage image, then prunes to a retention count | **The recommendation.** No sockets, nothing inherently threaded, and its work is verifiable (a snapshot appears and the retention count holds). It exercises exactly §5.6's core — `openat`/`read`/`write`/`fstat`/`rename`/`unlink`/`getdents64`/`fsync`, plus `getrandom` for integrity — and it is the one named operation that can be **finished** inside a static single-threaded binary on that core. |

**Recommendation:** a static, single-threaded Rust rewrite of `backup/backup.sh`'s snapshot-and-retain core for `x86_64-unknown-linux-musl`, non-PIE, with the `pm2 stop`/`start` and the health poll left out — those are host orchestration, and the health poll is precisely the networking that eliminated the monitoring candidate. Its `CANDIDATE_PROVENANCE` is then `backup/backup.sh`: a real, running production operation, which is the anti-placeholder property the tool checks.

**The decision is recorded as taken: the backup operation is the designated target.** Which workload becomes the first user is a business decision with a product consequence — H2 §3's whole point is that the platform is proven against the first user's shape — and the reason the tool exists is so the decision is *explicit* rather than assumed. `tools/linux_abi_candidate.conf` now carries `CANDIDATE_STATE=designated` with `CANDIDATE_PROVENANCE=backup/backup.sh`, which leaves E7's remaining blockers mechanical rather than editorial: the candidate crate must be written, `x86_64-unknown-linux-musl` added to the toolchain, and `--run` executed on a host with `strace`. **Until that run happens, `--check` reports a named skip — "designated but not yet censused" — and never a pass.**

The census is also the input to two other decisions this document deliberately leaves as measurements: the fast-path list (§3.7) and the stack size (§5.2).

### 5.6 The syscall subset — measured

v0.1 of this section carried a prediction "offered so the census can falsify it". The census has run, so this is the measurement: `tools/linux_syscall_census.txt`, 26 traced syscalls from `aerobackup`'s static musl build plus the one declared vDSO backstop. **Four of v0.1's predictions were falsified**, and they are the reason the table is now an artifact rather than prose:

- **The `*at` forms are not what this candidate calls.** It uses the legacy `open` (2), `stat` (4), `lstat` (6), `unlink` (87), `rename` (82), `mkdir` (83) — *not* `openat`/`newfstatat`/`unlinkat`/`renameat2`/`mkdirat`. A shim built from the v0.1 prediction would have implemented the wrong nine syscalls and none of the right six, and it would have looked finished doing it.
- **No `futex`, no `clone`, no `clone3`.** Measured absent — D4's single-threaded-first ordering confirmed for this candidate rather than argued.
- **No `getrandom`, `nanosleep`, `ioctl`, `pipe2`, `dup`, `readlink`, `uname` or `gettid`.** Absent. §5.2 predicted `getrandom` would matter; it does not, because musl takes its entropy from the `AT_RANDOM` the kernel supplies in the auxv rather than from a syscall — the §5.2 decision `AT_RANDOM` must be present is what makes the syscall unnecessary.
- **`clock_gettime` is absent from the trace and is nevertheless required**, for the vDSO reason §5.5 records — and that reason is now measured rather than inferred: re-run with no `AT_SYSINFO_EHDR` in the auxv, the candidate makes the call as real syscall 228 and nothing else in its row set changes (§5.5).

The measured set, by destination:

| Numbers | Syscalls | Destination |
|---|---|---|
| 0, 1 | `read`, `write` | the copy's bulk plus the console; sidecar fd table |
| 2, 3, 8, 217 | `open`, `close`, `lseek`, `getdents64` | sidecar fd table + paths (Phase 2 §3–§4) |
| 4, 6 | `stat`, `lstat` | sidecar (retention reads mtimes; the tier listing stats every entry) |
| 74, 77, 82, 83, 87 | `fsync`, `ftruncate`, `rename`, `mkdir`, `unlink` | sidecar + §5.4's budget; `rename` is what makes the `.img.partial` → final swap atomic |
| 9, 10, 11, 12 | `mmap`, `mprotect`, `munmap`, `brk` | §5.4, budget-backed; `W|X` refused |
| 13, 14, 131 | `rt_sigaction`, `rt_sigprocmask`, `sigaltstack` | accepted and recorded; **never delivered** — the environment owns lifecycle (E5: `env destroy` is the kill path) |
| 158 | `arch_prctl(ARCH_SET_FS)` | §5.3's kernel MSR — the one kernel-side semantic, measured with its argument |
| 218, 231 | `set_tid_address`, `exit_group` | sidecar-local; on exit the sidecar reaps and the frames return to the partition |
| 59, 7, 72 | `execve`, `poll`, `fcntl` | the spawn path and std's own plumbing |
| 228 | **`clock_gettime`** (declared, vDSO-backstopped) | sidecar-local; there is no vDSO, so on AeroSLS this one is a real trap — measured, not inferred: §5.5's proof run without `AT_SYSINFO_EHDR` is what shows it |

Counts are deliberately absent from this table: they shift with the tier's population (a run with more backups to prune makes more `lstat` and `unlink` calls) and the *set* is what the table is built from. The artifact keeps the counts for the run that produced it.

**What this table means for the phase boundary:** 27 syscalls is small enough to implement deliberately one at a time with a tooth each, and the two hardest are already named — `arch_prctl(ARCH_SET_FS)` (§5.3) and the vDSO-backstopped `clock_gettime` (§5.5). It also means the *file* half of the shim is mostly the sidecar's existing fd table and path resolution (Phase 2 §3–§4) rather than new kernel semantics, which is the strongest available confirmation of D1: the syscalls this candidate makes are the syscalls the sidecar already answers for its own applets.

### 5.7 errno and the return convention

The two conventions already agree in **shape** and disagree in **numbering**, which makes this small and testable rather than open-ended:

- both put a negative value in `rax`; Linux requires `[-4095, -1]`, SLS returns the `CAP_E*` family as negatives widened through `u64`;
- the family is enumerable — `CAP_EINVAL` (−1) … `CAP_EPERM` (−12) plus `CAP_ERR_PROTO` (`kernel/cap.h`), with `CAP_NONE` (0xFFFF) used as an out-param sentinel in handlers such as `sys_sls_dev_mmap` (`kernel/chan.c`) — so the mapping is a **pure function with a host test over every code** (§10.1), and the sentinel must be translated, never leaked to a Linux task as a return value.

---

## 6. Decision 3 — dynamic linking: not in the shim

§12 of the POSIX roadmap parks dynamic linking here ("E7's design document decides it"). **Decision: refused for v1, and it is refused in a way that does not need a second decision later.**

The reason is structural rather than budgetary. A dynamic binary is a `PT_INTERP` image plus ELF objects; the thing that performs symbol resolution and relocation is **`ld.so`, a userspace program**. There is no `dlopen` for the kernel to implement, because there is no `dlopen` anywhere in a dynamic-link scenario that is not ordinary userspace code:

- H2's constraint is the policy: "No dynamic linker, no `.so` loading, no `dlopen`. Static musl or nothing." That remains the v1 contract, and §5.1 refuses `PT_INTERP` up front.
- **If dynamic linking is ever needed, the work is more syscalls, not a shim feature** — enough of `openat`/`mmap`/`read`/`fstat` that `ld.so` can load itself, find its objects, and relocate them (plus `AT_PHDR`/`AT_BASE` in the auxv and `mmap(PROT_EXEC)` in the budget, both already in §5). The shim would then run the *guest's* `ld.so` exactly as it runs the guest's binary.
- **Falsifiable trigger to revisit:** a named first user brings a dynamically linked binary *and* a static rebuild is impossible (a vendored blob, a licence, a toolchain that cannot link static). The response is then an `ld.so`-capable syscall set on a written schedule — and note that the answer is never "give the Linux task more authority", because `ld.so` needs no authority the static case lacks.

### 6.1 Reopening, with a number attached (recorded 2026-11-25, the P1 audit)

The P1 remediation plan's **P1-F** is this same decision restated against the
P1 audit finding "static binaries only". It is recorded here as **out of scope
for now** — not refused forever, and not waiting on a second design pass. What
§6 above lacked is the price, so this subsection names the syscall surface an
`ld.so`-capable shim would have to carry, each with the number the census would
have to grow:

| Needed by | Syscall (x86-64) | Why `ld.so`/libc needs it |
| --- | --- | --- |
| thread exit / robust mutexes | `set_robust_list` (273) | glibc's `pthread_exit` marks live robust mutexes; absent, a holder dies silently |
| restartable sequences | `rseq` (334) | glibc 2.35+ registers a per-thread rseq area during start-up, before `main` |
| stack canary / AT_RANDOM fallback | `getrandom` (318) | §5.2's `AT_RANDOM` covers the auxv case, but glibc and `ld.so` also call the syscall directly |
| path resolution | `newfstatat` (262) | `ld.so` stats each object and its `ld.so.cache` lookup path |
| object resolution | `readlinkat` (267) | resolving `/lib64/ld-linux-x86-64.so.2` and `$ORIGIN` chains |
| limits probing | `prlimit64` (302) | glibc sizes the main thread's stack and guard at start-up |
| CPU feature dispatch | `sched_getaffinity` (204) | libc picks memcpy/string variants from the affinity mask |
| `RELRO` / text relocation | `mprotect` outside §5.4's W\|X refusal | `ld.so` re-protects `.data.rel.ro` and text after relocation; the refusal is a *policy* here, so relaxing it is a deliberate exception with its own gate, not an oversight |

The loader half is the smaller half and is already designed: read `PT_INTERP`,
map the interpreter at `AT_BASE`, build the Linux-shaped initial stack with
§5.2's builder (`AT_PHDR`, `AT_ENTRY`, `AT_BASE`, `AT_PHNUM`, `AT_RANDOM`,
`AT_EXECFN`), and jump to it. `ld.so` then loads and relocates its objects
itself through `openat`/`read`/`mmap`, which the shim already runs — the
answer stays "more syscalls", exactly as §6 says, now with the list.

**Landed as M2 (see §6.2):** the syscall rows above, the `AT_BASE` auxv entry
and the packed main + `PT_INTERP` exec container are now in the tree, and a
live boot runs a PIE `main` through a guest `ld.so` that relocates it, loads
`lib.so` through file-backed `MAP_PRIVATE|MAP_FIXED` `mmap` of its `PT_LOAD`
segments, and exits 0. The `ld.so`-less limits are named in §6.2.

**Cost (before M2):** 4–6 increments in the P1 plan's units (each one a kernel/sidecar
change with a host test, a guard clause with teeth and one live arm), plus a
`sidecars.cpio` re-pack and an ISO boot per change because the archive is
tracked. **Why it is out of scope rather than merely unstarted:** every entry
in that table assumes working threads and signals, so the surface is only
worth carrying *after* P1-A/B (thread semantics: `CLONE_CHILD_CLEARTID`,
`clone3`) and P1-C/D (signal frames, async preemption) have landed. Before
them, `ld.so` starts and dies inside pthread or signal start-up — a worse state
than refusing the image by name.

**`cgo` is not this decision.** A static cgo binary needs threads and
per-thread channels (P1-B, P1-A), not the dynamic loader, and comes nearly free
once those land. **`dlopen` needs a real `ld.so`,** so the static-musl case
cannot have it at all — musl's own property, not a gap in this shim.

The §6 trigger remains the reopen condition; this subsection only makes the
answer to "how much?" a number instead of a shrug.

### 6.2 M2 — the guest `ld.so` path, landed

The reopen condition fired (the work item "dynamic linking: only static,
non-PIE programs load") and M2 landed the minimal real flow:

- **Exec image container.** The sidecar's execve reply keeps its 72-byte
  header and carries a 16-byte physical stage descriptor
  `{u64 kaddr, u32 len, u32 magic=SLSE}` pointing into a 1 MiB identity-mapped
  budget arena. The arena holds either one legacy packed ELF (static
  `ET_EXEC`) or the `SLSEXE2\0` container: 8-byte magic, `u32 main_len`,
  `u32 interp_len`, then the packed main image and the packed interpreter.
  `LINUX_EXEC_IMAGE_CAP` is now 1 MiB (and the sidecar read buffer 1 MiB); the
  cap covers a measured musl 1.2.5 `ld.so` (649,832-byte file, 644,716-byte
  packed container), which the earlier 512 KiB cap refused with `E2BIG`. The
  kernel copies from the arena on commit and answers the sidecar with
  `LINUX_STAGE_RELEASE_TAG` on refusal, so the single arena stays busy until
  either event. `exec_pack_elf` accepts `ET_DYN`; `exec_load` reads the main
  file, finds `PT_INTERP`, resolves that path in the same VFS, reads and packs
  the interpreter, and packs the pair into the arena (a total over the cap is
  `E2BIG`).
- **Mapper.** `elf64_map_image` maps the main image (`ET_EXEC` at bias 0, or
  `ET_DYN` at `ELF_DYN_MAIN_BASE 0x555555554000`) and the interpreter
  (`ET_DYN` at `ELF_DYN_INTERP_BASE 0x7ffff7fc0000`), refuses container
  mismatches, nested `PT_INTERP`, and overlap, and returns the interpreter's
  entry as the jump target plus the main image's `AT_PHDR`/`AT_ENTRY` and
  the interpreter's `AT_BASE`. The static `elf64_map_blob` keeps its
  `ET_EXEC`-only contract and gates. The combined `load_lo..load_hi` span is
  the mprotect window.
- **Initial stack.** `LinuxInitStackParams.base_vaddr` is `AT_BASE` (0 for a
  static image); `AT_PHDR`/`AT_PHNUM`/`AT_ENTRY` stay the main image's values.
- **File-backed mmap.** `MAP_PRIVATE` without `MAP_ANONYMOUS` is accepted
  for a `FD_KIND_FILE` descriptor with a page-aligned offset and a
  page-rounded length up to `LINUX_MMAP_FILE_CAP` (1 MiB). The sidecar reads
  the file range into the stage arena (preserving the fd offset), sends the
  16-byte descriptor, and the kernel copies those bytes into the granted
  frames (zero-filling the tail) and sets the executable PTE from
  `PROT_EXEC`. Shared maps, unknown flag bits, anonymous `PROT_EXEC` and
  W|X stay refused as before; `PROT_NONE` file maps stage nothing.
- **Syscalls (five new rows beside the already-landed `getrandom` and
  `set_robust_list`).** `sched_getaffinity` (204, 8-byte one-CPU mask),
  `newfstatat` (262, path `args[1]`, stat to `args[2]`), `readlinkat` (267,
  path `args[1]`, `EINVAL` for an existing path because the VFS has no
  symlinks), `prlimit64` (302, 16-byte pair to `args[3]`, any new-limit
  request refused `ENOSYS`), `rseq` (334, registration accepted with no
  thread state). `mprotect` keeps its W\|X refusal, so `ld.so` may set a
  relocated page to `PROT_READ` (RELRO) or `PROT_EXEC` (text) but never both
  write and execute.
- **Live proof.** `tests/linux_exec_probe_check.sh` boots and requires, in
  order after `E7COW-STRESS-PARENT-OK` and before `E7EX-OK`:
  `E7DYN-FMAP-OK` (the guest `ld.so` reserved `lib.so` then mapped each
  `PT_LOAD` segment with file-backed `MAP_PRIVATE|MAP_FIXED`), `E7DYN-LIB-OK`
  (the guest `ld.so` called the `DT_HASH`-resolved `lib_answer`),
  `E7DYN-RUNPATH-OK` (the guest `ld.so` followed the main image's
  `DT_NEEDED` entry in its `DT_RUNPATH` directory, opened it with old
  `open(2)` and checked its size with `fstat(5)`), `E7DYN-MSEG-OK` (the
  guest `ld.so` mapped three or more file-backed `PT_LOAD` segments of the
  separate-code library), `E7DYN-GNU-HASH-OK` (the guest `ld.so` resolved
  `gnu_answer` through `DT_GNU_HASH` and called it), `E7DYN-LDSO-OK` (main
  relocated with its `R_X86_64_RELATIVE` entry, the main RELRO page set to
  read-only), `E7DYN-SYS-OK` (the PIE main passed the five syscall checks),
  `E7DYN-BIG-OK` (the PIE main read its 16 KiB rodata blob through the
  staged exec path), `E7DYN-MAIN-OK` (the relocated pointer read back
  correctly), `E7DYN-WAIT-OK` (the probe reaped exit status 0), then
  `E7STD-INTERP-OK` and `E7STD-MAIN-OK` (the guest `ld.so` staged at the
  standard musl interpreter path `/lib/ld-musl-x86_64.so.1` ran the PIE
  fixture whose `PT_INTERP` is that path), and `E7STD-WAIT-OK` (the probe
  reaped that standard-layout main with exit status 0). Fixtures:
  `user/sidecar/fixtures/e7_dyn_main.c`, `e7_std_main.c`, `e7_dyn_ldso.c`,
  `e7_dyn_lib.c`, `e7_dyn_libgnu.c`, reproduced by `build_dyn_probe.sh`.
  The sidecar mounts a writable ramfs at `/lib` beside `/tmp` (the root
  aerofs image is read-only), stages the interpreter at both
  `/tmp/e7-dyn/ld.so` and the standard `/lib/ld-musl-x86_64.so.1` path, and
  the standard main links `libgnu.so` through its `DT_RUNPATH`.
- **Named limits.** This is enough of the shared-library loading path for a
  minimal musl-style `ld.so` flow (staged exec images up to 1 MiB and
  file-backed `MAP_PRIVATE|MAP_FIXED` `mmap` of `PT_LOAD` segments with
  `PROT_EXEC`). The 1 MiB cap covers a measured musl 1.2.5 `ld.so`, but no
  full musl or glibc image is in the tree: `MAP_SHARED` and writable file
  mappings are not served, and `ld.so.cache`, default system library search
  paths beyond the staged `/lib/ld-musl-x86_64.so.1` interpreter and
  symbol-version handling remain the guest loader's work beyond this
  minimal fixture. Those are the next named gaps, not silent gaps.

---

## 7. Decision 4 — the target order, sharpened: Rust, then Go behind threads

H2 §2 item #2's order is "static Rust or Go first", with the reason "no runtime to speak of, no dynamic linking, small syscall footprint". The design pass sharpens it, because the two are not equivalent in this kernel:

- **Static Rust, single-threaded — first.** Its start-up path is small, its syscall footprint is the §5.6 core, and it does not need thread creation. This is the proof the shim works, and it exercises every mechanism in §3 and §5 except threads.
- **Static Go — second, and gated on thread-group support.** Go's runtime creates OS threads unconditionally (`runtime.newm`/`sysmon`), which needs `clone`, true per-thread kernel stacks, `futex`, and a *shared* address space among threads. This kernel gives every process its own page table via `user_clone_page_table()` and has **no `clone`, no `futex`, and no thread-group concept anywhere** in `kernel/`. So "Rust or Go first" cannot be read as "either, now": Go requires a deliverable that has not been scoped, and it should be scoped rather than discovered.
- **Static CPython — conditional, as H2 scopes it, and the catch stands.** H2's own honest caveat is quoted in the roadmap: without `dlopen` there are no binary C extensions, "which removes most of why people choose Python. Scope this honestly or not at all." Nothing in this design changes that; the census decides it.
- **Node — out.** H2's grounds (JIT → W^X page flipping → threads → a scheduler contract this kernel does not have) are unchanged, and §5.4's refusal of `mprotect(W|X)` is where the exclusion becomes an enforced property rather than a paragraph.

---

## 8. The gate: two halves, one of which is v0.2's

The inherited gate is "a static binary doing the first user's actual work, running natively, **surviving a checkpoint/restore cycle**". §10 makes the second half a hard prerequisite because `checkpoint_trigger()` then persisted no environment state (§2.6, the design-time measurement; P1a has since landed the capture, and §10.14 records the gate's cycle half). The design's contribution is to say what "surviving" must mean, and to show that D1 makes it *smaller* than it looks:

- **What must be captured and restored:** the environment's sidecar address space, its capability table, its channels, its ramdisk contents (v0.2 §12 item 1), **plus** the Linux task's address space, its register/stack state, its `fs_base` (§5.3) and its single channel endpoint. E3's per-environment region is contiguous and partition-charged, which helps: it is one describable span, not a scattered set of allocations.
- **Why forwarding reduces the problem:** a task parked in a forwarded syscall is already in a fully-saved, well-defined state — `struct CapParkCtx` plus `park_req`/`park_syscall`/`resume_sysret` are exactly the values needed to re-run that syscall after restore. A checkpoint does not have to invent a way to save a task mid-operation: it can **serialize a parked task and restore it parked**, and the resume path that already exists finishes the syscall. A blocking-syscall design would have to solve this from scratch; a park-based one inherits the solution.
- **The gate test, concretely:** the first user's static binary runs its actual work inside an environment; the system checkpoints; the environment is restored (reboot or reload); the binary's work **continues and completes**, with its open descriptors still open and its heap still consistent. Passing means both halves — the work and the cycle — observed in one run, in the same spirit as E6's guard, which refused to accept "two empty streams" as isolation.
- **What became of that split:** the mechanism was v0.2's, and P1a landed it — `CKPT_REGION_ENV` (bit 17), the versioned record array and the payload (§2.6). E7's share was the Linux task's place in that record: increment 20 put `entry`/stack/caps, the 20-word context, `fs_base`, both cursors and every page's permission into the record and payload; increment 21 replayed them through a reboot and the tenant resumed at the captured `rip`/`rsp`, finishing the copy with its descriptors and heap intact; increment 22's harness runs both halves in one invocation and its live breaks redden by name — four arms after the `fs_base` tooth landed (§10.14, `evidence/e7_gate_reboot.log`, `evidence/e7_gate_teeth.log`, `evidence/e7_gate_teeth_fsbase.log`). The split survives as **reporting**, not as schedule: §10.4 still reports the two halves separately rather than blurring them. The automation no longer stops short of an arm: `--live`, `--teeth` and `--selfkill` are all CI steps in `kernel-guards` (own step, own `timeout-minutes`, `E7G_ARTIFACTS` under the runner's temp dir) — the self-kill step last, because its deferred teardown is the one E7 path no recorded replay reaches.

---

## 9. Scope, and explicitly not in scope

**In scope** (E7's own work): the personality field and its spawn plumbing; the trap-path Linux branch and the six-argument capture; the request struct, channel delivery and park/resume; the initial stack and auxv; `fs_base`/TLS; error mapping; the `brk`/`mmap` budget mapping; the census artifact and the table built from it; the Linux task's share of the checkpoint record and payload; the host teeth, the boot guard and the gate harness; the round-trip measurement.

**Explicitly not in scope:**

- **Dynamic linking** (§6) — refused for v1, with a named trigger and a scoped path; recorded as **P1-F out of scope** on 2026-11-25, with the syscall surface it would need (273, 334, 318, 262, 267, 302, 204, plus `mprotect` outside the W|X refusal) priced in §6.1.
- **Threads, `clone`, `futex`, thread groups** (§7) — refused in v1, named as Go's gate. Since landed: `clone`/`futex`/`gettid`/`getpid`/`exit`/`openat` in `docs/AeroSLS-E7-Thread-Group-Gate-v0.1.md` §7 (TG-1 I1–I5), `clone3` at §10.31, and one forward pair per thread at §10.32, with §10.31's two named limits still open.
- **The ARM64 rig** (§4.3) — it is H2 item #1's, not E7's.
- **The environment checkpoint/restore mechanism** (§8) — v0.2 item 1's, and landed as P1a: the capture, the versioned record and the payload are not E7's to build. E7's share of it — the Linux task's entry in that record, its per-page permissions and its resumed `rip`/`rsp` — is in scope and landed (§10.14, increments 20–21).
- **A translator** (§4.5) — QEMU-SLS's, and the line that keeps the two from competing.
- **Nested environments** — already closed in the POSIX roadmap §12 for the same reason LPAR §9 closed nested partitions.
- **Signal delivery to Linux tasks** (§5.6) — scoped out, then landed: dispositions accepted and recorded, the frame at increment 26 (§10.16), the delivery's mechanism at 27 (§10.17) and its wiring at 28 (§10.18), with §10.19 a handler running in ring 3 and §10.20 its return trip, fault delivery and the unmask following at §10.26–§10.30. E5's `env destroy` remains the lifecycle.
- **Networking syscalls** (`socket`, `connect`, …) — v0.2 item 2's, and H2 §2 item #2 does not require them for the first user.

---

## 10. Verification plan

Every claim above with a teething arm, in the repo's existing shape: host tests in `tests/run_all.sh`, a boot guard in `tests/run_checks.sh`, and a smoke file that asserts each arm reddens **for the clause it names** — the pattern E5 and E6 established, including the vacuity control ("two empty streams are not isolation").

The doc's own counts are checked too: `tests/linux_abi_doc_counts_check.sh`
re-derives every `CHECK`-site figure from the test file its paragraph cites,
and the clause-id and smoke-tooth counts from the personality guard and its
smoke, so a stale number reddens a guard instead of waiting for a reader.

### 10.1 Host teeth (no boot) — cheap, and they cover the parts that are pure functions

- `tests/linux_errno_map_host_test.c` — the §5.7 table, asserted **exhaustively over every `CAP_E*` code** including the `CAP_NONE` sentinel, in both directions where the reverse is defined. *Tooth:* change one mapping; the test reddens by name.
- `tests/linux_syscall_table_host_test.c` — **every number in `tools/linux_syscall_census.txt` has a dispatch-table entry**, and every entry names a class. *Tooth:* delete one entry; the test reddens naming the missing number. This is the tooth that makes §5.5's census load-bearing instead of decorative. It arrives with the artifact, since there is no table to check it against until the census has run — and `tests/linux_abi_census_check.sh` (the `--check` guard, §5.5) lands at the same moment.
- `tests/linux_abi_census_check.sh` — execs `--check`, which re-verifies the census against the binary's sha256 **and requires each declared vDSO backstop to be proved** by `tools/linux_syscall_census_novdso.txt`, whose rows must be the census's minus one `execve` plus the declared calls. *Teeth (in `tests/linux_abi_census_check_smoke.sh`, three of different kinds):* drop a `# vdso-proved:` line, delete an ordinary row from the proof, or declare a syscall the census already traced; each reddens naming the violation, and a restore check proves both artifacts are byte-identical afterwards. No boot, no `strace`, no toolchain — which is why it can be a guard at all, and why it runs in `verify` on every push rather than only on a census host.
- `tests/linux_initial_stack_host_test.c` — the §5.2 builder produces a well-formed argc/argv/envp/auxv image: required `AT_*` present, `AT_RANDOM` non-zero and non-repeating, pointers consistent, alignment per the psABI. *Tooth:* drop `AT_PHDR`; the test reddens on the required-entry assertion.
- `tests/linux_personality_host_test.c` — the request struct's size/ABI and the personality-check predicate. *Tooth:* invert the predicate; the test reddens on the "SLS number must not be interpreted as SLS" case.

### 10.2 The boot guard — proposed `tests/linux_abi_shim_check.sh`

On the unified boot, create one environment, run the first user's static binary inside it, and assert, in one run:

- **the binary actually ran**, on its own evidence — the same in-band-identity discipline E6 used, so echoing the request cannot fake it;
- **the capability census**: the Linux task's capability table contains **exactly one entry, the channel to its environment's sidecar** (§3.5), read from the same kernel source the process listing reads;
- **isolation**: two environments, each with its own Linux task, each stream containing only its own markers — with the cross-partition witness E6 established (same index in a second partition, proven live, then paused);
- **attribution**: the sidecar's reply is the only path by which the task's output appeared;
- **flow control under a flood**: a task issuing syscalls in a tight loop parks and does not disturb its neighbour's partition share (`queued > 0`, the E6 pattern);
- **the round-trip number** (§3.7) is printed and recorded.

### 10.3 The named sabotage tooth — routing (proposed, not landed)

**Status: proposed, never implemented — routing's failure side is unproven.**
`E7_TOOTH` accepts only empty or `1` (`Makefile`), so none of the five names
below can be selected; four of them appear nowhere in `kernel/`, `tests/` or
`tools/`, and the fifth, `no-cap-channel`, only in comments that refer to it
(`kernel/cap.c`, `tests/linux_personality_host_test.c`, §10.6) — never as a
value anything can select. What `--teeth` actually arms is four
checkpoint/payload breaks — `descriptor`, `no-fd`, `no-heap`, `fs_base`
(§10.14) — and not one of them
touches the routing branch. Nothing in the tree would redden if a
Linux-personality task's trap fell through to the number chain today, so §3.6's
"structural, not a filter" is asserted here and not shown; the gate's own
clauses say nothing about it either way.

What follows is the design of those arms, kept because the routing property is
the one worth a tooth and an unlanded arm should read as unlanded. Landing them
needs compile-time selection of all five (not the single `E7_TOOTH=1` profile),
one `--teeth`-class run per body against its own image, and each transcript
committed under `evidence/`.

- **`E7_TOOTH=personality-fallthrough`** — would make a Linux-personality
  task's trap fall through to the number chain instead of the forwarding path.
  **Would have to redden on an *SLS effect***: `rax = 105` reaching
  `sys_sls_allocate` (or another SLS number reaching its arm), observed as a
  value a Linux `setuid` could not produce, with every other assertion green so
  the failure is the branch's rather than a blanket crash. That is the arm
  §3.6's "structural, not a filter" would need.
- **`E7_TOOTH=no-cap-channel`** — would spawn the Linux task without its
  channel; red on the capability-census clause and on the first forwarded
  syscall **only**, with the boot clauses still green (the vacuity control: a
  guard that never forwarded anything and still claimed forwarding is the
  failure this arm would exist to catch).
- **`E7_TOOTH=leak-caller-regs`** — would capture the argument registers
  *after* a call rather than before. **Would have to redden on a
  wrong-argument clause**; `arch/x86/user_paging.h` records a live failure of
  exactly this shape, so the arm would turn §3.4 from a note into a check.
- **`E7_TOOTH=fs-base-unswitched`** — would skip `fs_base` restore on switch;
  red with two Linux tasks whose TLS regions differ. The `--teeth` `fs_base`
  arm is a different break (it re-stamps the checkpoint record's base) and does
  not cover the switch path.
- **`E7_TOOTH=w+x-allowed`** — would permit `mprotect(PROT_WRITE|PROT_EXEC)`;
  red on the §5.4 refusal clause, which is H2's Node exclusion as an enforced
  property. Today the refusal is pinned as source, and no boot permits it to
  see that the pin fails.

### 10.4 The gate run — reported in two halves

The gate is only "passed" when both halves are observed **in one run**, at
which point the report says so in one line — and that is the landed shape:
`tests/e7_gate_check.sh --live` is one invocation over two boots, asserting
across both transcripts (B1–B7, and D1–D2 when the drill is built in), and it
prints `e7_gate_check: the gate run passes` only when every clause holds. The
halves stay distinguishable in that list — the work half's stop line and the
cycle half's restore are judged on their own lines — so a partial run is never
described as gated. §10.14 records the run; `evidence/e7_gate_reboot.log` is
the resumed tenant it judges.

### 10.5 What has landed — increment 1 (the contracts)

E7 starts where this tree always starts: the record layer, before any
mechanism. Three of §9's in-scope items are pure functions with no
dependency on the trap path, the sidecar or a boot — the errno map (§5.7),
the syscall classification table built from the census (§5.6), and the
initial stack/auxv builder (§5.2) — and they are the contracts every later
increment consumes. They landed together as `kernel/linux_abi.h` /
`kernel/linux_abi.c` (in the x86 image's `X86_C_SRC`), each with the host
test §10.1 named:

- `tests/linux_errno_map_host_test.c` — 51 checks in that run (19
  `CHECK` sites over tables that loop), exhaustive over both
  families (all twelve `CAP_E*`, all fourteen `CAP_ERR_*` including the
  `CAP_ERR_OK` success arm), the `CAP_NONE` sentinel's translation to
  `-EIO` (§5.7's "translated, never leaked"), the range law (every result
  is 0 or inside `[-4095, -1]`, musl's errno window), and the reverse map
  **exactly where it is defined**: the twelve unique-preimage codes
  round-trip, and the five collapse errnos (`EPERM`, `ENOMEM`, `EINVAL`,
  `EIO`, `EBUSY`, which two or three CAP codes each map onto) return 0
  rather than guess which kernel-side truth the errno no longer carries.
- `tests/linux_syscall_table_host_test.c` — 69 checks (17 `CHECK` sites:
  48 rows plus 16 singles), parsing `tools/linux_syscall_census.txt` itself
  (traced rows *and* the declared vDSO backstop) so the artifact is the
  specification rather than a transcription: every one of the 27 numbers
  has a non-UNKNOWN class, the
  class of each is §5.6's destination asserted by name, `mprotect` carries
  `LSC_F_REFUSES_WX` (§5.4's W^X refusal pinned against the census's own
  row — H2's Node exclusion as a table property), and the number-space
  overlaps 105/160/320 are UNKNOWN: no entry, no semantics, no path to a
  `SYS_` arm. The table's length is pinned to the row count, so a future
  census run that adds a syscall reddens here until the table grows.
- `tests/linux_initial_stack_host_test.c` — 46 `CHECK` sites over a poisoned
  region: the canonical psABI image (argc lowest, strings highest — the
  first draft of the builder was inverted, and the pointer-walk is what
  caught it), §5.2's thirteen required `AT_*` each present exactly once
  with the value named, `AT_SYSINFO_EHDR` **absent** by decision (the vDSO
  honesty requirement asserted at the source, not at the trace),
  `AT_RANDOM` copied verbatim from the caller's entropy, a 16-byte-aligned
  entry rsp checked on the ABSOLUTE address, and the undersize/NULL
  refusals returning 0 rather than a plausible address.

All three run in `tests/run_all.sh` on every push; the module compiles
freestanding (`-ffreestanding -mno-red-zone`); teeth were verified by
sabotage (a flipped table class reddens naming `clock_gettime (228)`; a
flipped errno mapping reddens on the exact forward clause *and* the
round-trip that redefines the reverse).

What this increment is NOT: there is no personality field, no trap-path
branch, no six-argument capture, no request struct and no forwarding. The
Linux task does not exist yet, so the §8 checkpoint half of the gate is
not closer than it was — the extra-tasks hook cannot capture a task that
has not been built. Increment 2 is §3.3's mechanism (the personality, the
branch, the capture), increment 3 is §3.3's delivery (steps 5–7 — the
channel forward, the park/resume, the errno map applied to the reply, and
the sidecar core's first answers, §10.7), increment 4 is §5.3's `fs_base`,
and the checkpoint/restore integration is the increment AFTER the task can
park in a forwarded syscall — because that parked state is exactly what
§8 says a checkpoint serializes.

### 10.6 What has landed — increment 2 (the personality, the branch, the capture)

The first mechanism, and the whole of §3.3's steps 1–4 — with step 6's
sidecar deliberately still owed. What exists now:

- **The personality, stamped at spawn.** `PROC_PERSONALITY_SLS` (0) /
  `PROC_PERSONALITY_LINUX` (1) live in `kernel/linux_abi.h`; the field is
  `ProcessDescriptor.personality` (`kernel/process.h`), reset by
  `proc_clear_resume_state()` so a reused slot can never inherit one, and
  stamped inside `cap_create_sidecar_in_personality()` — before the HELD
  release, so a schedulable task never carries the wrong personality. The
  spawn is `SYS_SLS_LINUX_SPAWN` (328, unique across every `SYS_SLS_*`
  define): the same manifest path and the same request struct as 310, one
  argument different, and therefore the same E2 `sidecar_authority` gate —
  which lives inside the create both syscalls share (§11 Q3's answer, as
  proposed). An unknown personality value is refused `CAP_EINVAL` rather
  than stored.
- **The capture.** `PerCPUData` gains the sibling block `linux_args[6]`
  at `[gs:0x50..0x80)` — appended, with the existing offsets frozen by
  `_Static_assert`s (`syscall_regs` at 0x10, `linux_args` at 0x50, size
  0x80) so a C-side reorder is a build error instead of a silent desync
  with the asm's literals. `syscall_entry_stub` writes all six registers
  after its pushes and BEFORE any call — the §3.4 rule, inherited from
  the live failure that produced `syscall_regs`. The capture is
  unconditional for the honest first cut: six stores on the SLS path,
  nothing read; a personality-gated capture needs the personality in a
  register at trap time and is deferred with §3.7's fast path.
- **The branch.** `do_syscall()`'s FIRST act is the personality
  predicate, ahead of the driver-SDK switch and the legacy chain: a Linux
  task's trap reads the capture (`proc_read_linux_args()`), builds the
  §3.4 request through the pure `linux_syscall_describe()`, logs the
  number and its census class by name, and refuses with `-LINUX_ENOSYS` —
  a Linux errno, never a CAP-family value (§5.7). A non-Linux caller
  takes exactly the path it always took.

**Host test** (`tests/linux_personality_host_test.c`, 19 checks at
increment 2; 313 `CHECK` sites today): the predicate's truth table including
the "an unrecognised personality intercepts nothing" case (§10.3's
inversion is its sabotage tooth),
`PROC_PERSONALITY_SLS == 0` (BSS zero-init is the safe default), the
request struct's ABI as literals (72 bytes; num 0, args 8, ret 56,
status 64 — increment 3's channel post and the Rust mirror build against
these), and `describe()` as the pure copy it claims (poisoned in, ret and
status zeroed out, NULL capture defined).

**Source guard** (`tests/linux_personality_check.sh`, 18 clauses when it
landed, 174 clause ids today, no `GUARD-KIND` — source-only, so it
runs everywhere)
because none of the wiring is observable without a boot: the six captures at
their exact offsets and above the stub's first call; the predicate before the
first `switch (num)`; the refusal value; the slot reset; the create's stamp;
`sys_sls_linux_spawn` passing LINUX; the E2 gate still present; 328's
uniqueness across the number space. Its smoke
(`tests/linux_personality_check_smoke.sh`) proves eight teeth, each
mutating a COPY (the real tree is never touched) and each required to
redden naming its clause: a capture deleted, a capture redirected onto a
frozen `syscall_regs` offset, the static assert dropped, the predicate
inverted to SLS, the branch dead-coded, the spawn's LINUX argument
dropped, the slot reset deleted, the authority gate neutralised — plus a
restore check on the real tree. Verified: guard 18/18 in that run (exit 0);
smoke 9/9 in that run including the restore (exit 0); the five touched TUs
(`cap.c`, `process.c`, `syscall_dispatch.c`, `linux_abi.c`,
`user_paging.c`) syntax-check clean under freestanding flags.

**What this increment is NOT.** No forwarding: a Linux task's every
syscall is refused `-ENOSYS`, because the channel delivery and park /
resume (§3.3 steps 5–7) are increment 3 — and so is the sidecar core
that answers. No initial stack or ELF exec path yet (the spawn creates
the task through the sidecar manifest path, not through a Linux
`execve`); no `fs_base` (increment 4); no `brk`/`mmap` budget (5); no
boot guard — `tests/linux_abi_shim_check.sh` and its
`E7_TOOTH=personality-fallthrough` arm need a running Linux task, which
needs increment 3 to be anything but an `ENOSYS` machine. Until then the
guard above is what holds the routing, and it is deliberately source-
level: it can prove the branch is WIRED correctly, not that it FIRES —
and this document says which rather than letting a green guard imply
both.

### 10.7 What has landed — increment 3 (forward, park/resume, the map applied, the sidecar's first answers)

§3.3's steps 5–7, end to end in source, plus step 6's Rust half. The
branch stops refusing and starts delivering — while still interpreting
nothing. What exists now:

- **The post, and the arm that must precede it.** `cap_linux_find_channels`
  (`kernel/cap.c`) resolves the task's single sendable `CHAN_W` and single
  recv-able `CHAN_R` against `linux_channel_shape_ok` — exactly one of
  each, not "at least one": two candidates is a routing decision the
  kernel is not allowed to make, so it is refused rather than guessed
  between. The first trap then arms `cur->park_syscall =
  SYS_LINUX_TRAP_RESUME` **before** the post, because `cap_maybe_handoff`
  reads that state: a sysret handoff returned MID-forward would land back
  in ring-3 with its hardcoded `rax=0` and the reply would be lost.
  `k_linux_forward` (`kernel/chan.c`) resolves through the reply handle
  first (a broken or revoked channel is an errno, not a hang),
  `cap_send_msg`s the 72-byte description, then parks in
  `cap_wait_chans` — it returns **only** on a refusal and never reads a
  reply, by construction. Every refusal on this side leaves as a Linux
  errno: `-LINUX_ENOSYS` for a pre-delivery refusal (no channel, stray
  resume), `linux_errno_from_cap(status)` for the post's CAP status.
- **The resume, the only reader.** `SYS_LINUX_TRAP_RESUME` (0x4C494E52
  — "LINR", outside Linux's number space and outside every `SYS_SLS_*`)
  routes through the pure `linux_forward_resume_is_live`
  (`kernel/linux_abi.c`): a sentinel with no forward in flight — no arm,
  or a personality that intercepts nothing — is refused **by name**,
  never parked, the increment-2 discipline applied to the resume number.
  Armed, `k_linux_deliver` recvs into resume-frame locals (the first
  trap's frame died with it; park-time state travelled as values in
  `park_req`) and hands the payload to `linux_syscall_apply_reply`, which
  enforces the 72-byte size and the `num` echo **before** trusting
  anything — a mismatch is `-EPROTO`, "no answer that was not an
  answer" — and maps a nonzero `status` through §5.7 at the last
  possible moment, so a CAP-family value never crosses into `rax`.
  Status 0 means the sidecar's `ret` IS `rax`, passed through untouched
  (the brk/mmap contract). A spurious wake re-parks with the same
  expected `num`, so the echo check is identical on the third wake as on
  the first. The resulting `rax` rides the existing `cap_recv_resume` →
  `syscall_return_path` back to ring-3 as if the syscall had simply taken
  a while.
- **Step 6 — the sidecar core's answers (`user/sidecar/src/linux.rs`).**
  The spawn path registers each child's two channel handles
  (`linux::track`); the entry loop calls `linux::service` every pass —
  the same non-blocking poll shape as its console arm — and the forward
  channels join the quiesce **wait set** (`linux::append_wait`), so a
  child's request WAKES the sidecar rather than waiting for an idle
  pass. The answers are the census's, answered honestly: `set_tid_address`
  (218) is stored-and-ignored — single-threaded, so the register echo is
  the complete POSIX answer; `exit_group` (231) **reaps** — the task is
  parked awaiting exactly this exchange, so `proc_kill` is an immediate
  teardown and the frames return to the partition, and no reply is owed
  because the task never runs again (a pid that cannot be resolved is
  answered rather than left parked forever); everything else — every
  number outside the census — answers `-ENOSYS` with the number logged,
  §11 Q5's recommended policy: visible and cheap, never a silent success.
  The reply is the same 72-byte `#[repr(C)]` struct, `num`/`ret`/`status`
  at the offsets the host test pins, with a compile-time size assert as
  the last thing between a kernel/sidecar layout drift and an eternity of
  `-EPROTO`.
- **Why three of these are pure functions.** `linux_forward_resume_is_live`,
  `linux_channel_shape_ok` and `linux_syscall_apply_reply` live in
  `kernel/linux_abi.c` with the increment's own reason written down:
  every decision the forward path makes *before it parks* — "is this
  resume ours?", "is this table shape ours?", "is this payload an
  answer?" — is a decision a source guard can only hold if the source
  holds it as a named contract, and a host test can only bite if it is
  pure.

**Host test** (`tests/linux_personality_host_test.c`, 19 → **42
checks**): the sentinel's value as `"LINR"` and its fit inside
`park_syscall`'s `u32` (a truncation would strand a parked forward on a
different number); the in-flight truth table including both refusals
(SLS at the sentinel, a disarmed Linux task, an unrecognised
personality — each asserts nothing); the census table has no row for
the sentinel (`LSC_UNKNOWN`), so it can never be mistaken for a
describable syscall; the channel shape as a pure rule — only (1,1)
passes, and (0,1)/(1,0) is §10.3's `no-cap-channel` tooth as a function;
and `apply_reply` exhaustively: status-0 passthrough of a brk-class
64-bit value un-mangled, the in-place overlay the dispatcher reads back,
seven status rows mapped through §5.7 across both families plus the
`CAP_NONE` sentinel and an out-of-family value (both → `-EIO`), and the
refusals — undersize payload, zero size, a `num` echo from a different
syscall, NULL — each defined as `-EPROTO` rather than returning a
plausible value.

**Source guard** (`tests/linux_personality_check.sh`, 18 → **29
clauses**, still no `GUARD-KIND` — source-only, so it runs everywhere).
Clauses I–K hold increment 3 with one consequence per clause: the
forward/deliver pair exists at all; the post precedes the park *inside*
`k_linux_forward` (scoped to the function — `k_chan_send` parks on the
same shape for its own send); the arm is stamped before the call and
un-armed on the refusal paths; the resume arm checks the in-flight state
before it can deliver; both forward-failure exits cross
`linux_errno_from_cap`; `apply_reply` maps the status and refuses by
size and echo; the entry loop services **and** wait-qualifies the Linux
children; the answer arms are the census's shape; the wire size is
pinned twice; the reply fills `num`/`status` at the pinned offsets.
Because A–H (routing) and I–K (delivery) are one branch, they are one
guard: each half could be green alone while the seam between them is
broken.

Its smoke (`tests/linux_personality_check_smoke.sh`) proves, in that run,
**17 teeth + the restore check** (18/18, exit 0) on copies — the nine new
ones, each a plausible future edit: the post deleted (a park nothing wakes),
the arm stamp deleted (the mid-forward sysret handoff), the in-flight
gate inverted, the reply's status returned raw instead of mapped, the
num-echo check dead-coded, the entry loop's service call unhooked, the
default answer arm flipped into a silent success (the answer §11 Q5
forbids), the wire size moved 72 → 71, and the `num` echo never written
(every reply then dies `-EPROTO`). Baseline and restore controls as
before; the real tree is never touched.

**Also landed with it:** `tests/env_storage_durable_check.sh`'s S10
ceiling moved 327 → 328 with three new wiring clauses (S10g–S10i: the
define, the `case`, the handler — the ceiling moving WITH the wiring,
which its own comment already says is the rule), and each
cap-family host test's documented build command now also links
`kernel/linux_abi.c`, because a refusal can be produced anywhere and
the map must therefore be linkable everywhere. Verified in this
increment: guard 29/29 and smoke 18/18 in that run (both exit 0), the
personality host test 42/42, `tests/run_all.sh` over every
`*_host_test.c` green,
`tests/env_storage_durable_check.sh` green standalone, and the touched
TUs syntax-check clean under freestanding flags; the sidecar archives
were re-packed after the `user/` changes invalidated their stamps.

**What this increment is NOT.** Everything above is still source-level.
No qemu run has executed a real forward round trip: `tests/linux_abi_shim_check.sh`
(§10.2's boot guard — one environment, one Linux task, the capability
census, the attribution and flood clauses) still cannot run, and §10.3's
`E7_TOOTH` arms still have nothing live to sabotage. The sidecar answers
two syscalls for real and refuses the rest honestly, so a binary walking
past the census's edge errors loudly at the boundary rather than
receiving a fabricated value — but "a static binary doing the first
user's actual work" is not closer to the observed-work half of the gate
until a boot runs one. No `fs_base` (increment 4), no `brk`/`mmap`
budget (5), no checkpoint half (§8, v0.2's). And §3.7's round-trip
measurement is now *possible* rather than owed-in-principle: there is a
round trip to measure, still unmeasured.

**Superseded since — see §10.8:** a real forward round trip has since run
on QEMU twice per boot and its logs are committed; the boot guard
described above remains unwritten, so the observation is one real round
trip, not yet the full gate.

### 10.8 What has landed — the boot proof (the round trip runs on the real machine)

The one thing §10.7 said did not exist. A QEMU run now executes §3.3's
steps 5–7 for real — spawn, forward, answer, resume, reap — and the
serial logs are committed as evidence (`evidence/e7_phase5_shipped.log`,
`evidence/e7_unified_entry3.log`, `evidence/e7_e3_multi_env.log`).
Committed as `e7: increment 4 — the round trip is proven live on a real
boot`, taking the number the plan had reserved for `fs_base` (§5.3); the
number lives on the commit, the plan's sequence lives here — this
addendum records the proof, and `fs_base` was the next increment — since
landed as §10.9's, with `evidence/e7_fs_base_shipped.log` as its live proof.

**What runs.** The probe: `user/sidecar/fixtures/e7_linux_probe.S`
assembled to a 70-byte flat image (one `.text`, `_start` at file offset
0, the fixture's `build_probe.sh` carrying the exact build line) and
embedded by `user/sidecar/src/e7_probe.rs` with `include_bytes!`. Before
its event loop, the POSIX sidecar plants the payload at the TAIL of its
own budget region — identity-mapped, because `rust_entry` already stands
the heap there, so the write travels the heap's own mapping — builds a
zero-capability manifest (§3.5's shape as a construction: the child's
table gets only the messenger channel pair the create inserts;
`image_kaddr` footnoted as the tail), and spawns through the real **328**
(`k.linux_spawn` → `sys_sls_linux_spawn` →
`cap_create_sidecar_in_personality`). The sidecar is the design-true
creator: §3.5 places the task's single channel with *its environment's
sidecar*, and `linux::service` — the answers — lives in that same
binary.

**What the serial log shows** (verbatim; shipped ISO, default Phase-5
entry — the sequence recurs when the watchdog respawns the POSIX):

```
[SIDECAR] PID 105 'e7.linux.probe.0' released — runs on next schedule (BIB at 0x0000400000005000, entry 0x0000400000000000)
[E7] probe: spawned ch_r0000000D
[CAP] woken PID 104 (channel 11)
[E7] linux: num=000000DA  ok
[CAP] send handoff: PID 104 -> 105
[CAP] woken PID 105 (channel 13)
[E7] linux: num=00000027  -> ENOSYS
[E7] linux: num=00000028  -> ENOSYS
[E7] linux: num=000000E7  exit_group
[PROC] PID 105 terminated.
```

Each `[E7] linux:` line is one completed round trip: the child's trap
described from the `[gs:0x50..0x80)` capture, resolved to its one
channel pair, posted, parked; the sidecar's answer (218 echoed, two
outside-census numbers refused `-ENOSYS` per §11 Q5's policy, 231
reaped) rode `k_linux_deliver` → `linux_syscall_apply_reply` → §5.7 back
to ring-3 — and the NEXT line firing is the resume's proof: a task that
never came back would issue no further traps. Across both boots: zero
`refused` / `not delivered` / `stray trap` lines — those refusals exist
and are guarded (clauses I–K); they simply did not fire.

**The runs and their verdicts.** Shipped ISO default entry (the proof
above); `tests/e3_multi_env_boot_check.sh` → 0 — three live rootfs at
distinct storage regions, probe round trip inside the same boot;
`tests/unified_boot_check.sh` → 18/18 — which by ITS OWN design contains
no POSIX sidecar ("it would fight the kernel for the NIC and COM1"),
hence no §3.5 endpoint, hence no Linux task can exist *there*; the proof
lives on the Phase-5 entry of the same image, and the unified guard's
absence-assertion is itself the evidence that this is architectural
placement, not an omission. Alongside: `tests/linux_personality_check.sh`
29/29 and its smoke 18/18 unchanged in that run — a boot adds an
observation, not a new clause (174 clause ids and 176 smoke teeth today).

**Two environment findings, each with a boot's worth of confusion
behind them.** (a) The kernel Makefile tracks no header dependencies, so
a `process.h` change rebuilt only the files git rewrote; the resulting
mixed-layout link manufactured phantom panics (`parent pid=0`, a
`personality` field reading the impossible `4`) that a full
`rm kernel/*.x86.o arch/x86/*.o` deleted outright. (b) The boot image is
staged at physical `0x20000000` — past the end of a 512 MiB guest — so
a `-m 512M` boot loads init into unbacked phys and dies at ring-3 entry
on a `#PF` no code change explains; the harnesses' `-m 4G` is
load-bearing, and every manual `-m 512M` run manufactures that fault.

**What this proof is NOT.** `tests/linux_abi_shim_check.sh` (§10.2's
boot guard — capability census, attribution and flood clauses) is still
unwritten and §10.3's `E7_TOOTH` arms still have nothing to sabotage:
what the logs prove is ONE honest forwarded round trip per spawn, not
the census boundary, not the flood bound, not "the first user's actual
work". The probe rides the sidecar-manifest spawn path with
`image_entry = 0` by construction — no ELF/execve path exists (none was
claimed). §3.7's round trip remains unmeasured: serial lines carry no
timing, so "possible to measure" is still the honest status. And
`fs_base` (§5.3, the plan's increment 4) and the `brk`/`mmap` budget (5)
are untouched by this proof.

### 10.9 What has landed — the plan's increment 4 (`fs_base`, §5.3)

The one kernel-side Linux semantic, in the four places §5.3 names —
landed, guarded, host-tested and PROVEN on a live boot (the thing §10.7
said could not yet be done for anything, which §10.8 did for the round
trip; this increment has both).

- **The field, cleared where personality is cleared.**
  `ProcessDescriptor.fs_base` sits beside `cr3`, with `fs_base_stage` and
  `fs_stage_valid` carrying the one-forward-at-a-time staged grant;
  `proc_clear_resume_state()` zeroes all three beside its personality
  reset, so a reused slot never hands its predecessor's TLS to the next
  occupant.
- **The write, single-sited.** `user_write_fs_base()`
  (`arch/x86/user_paging.c`, declared beside the gate) is the tree's only
  writer of `MSR_IA32_FS_BASE`: gate init zeroes it once (the invariant
  "FSBASE == current task's fs_base" is TRUE from the first ring-3
  instruction), `proc_build_resume_frame()` loads `next->fs_base` on
  every switch-in (the single frame builder every switch honours), and
  the resume arm performs the granted SET — no personality branch, the
  invariant instead of a special case.
- **The seam: stage, grant, apply.** The first trap stages a real
  `ARCH_SET_FS` through the shared predicate
  `linux_arch_prctl_is_set_fs(num, args[0])` before the arm; the sidecar's
  158 arm is the POLICY half (grant only `0x1002` at a user-canonical
  address — `0x0000_7FFF_FFFF_FFFF` — `E_INVAL` for a bad address, ENOSYS
  otherwise: SET_GS has no GSR, GET_FS's value lives in the kernel's
  field); the reply arm re-checks `linux_fs_addr_is_user_canonical()`
  and writes — the grant decides WHETHER, the mechanism still refuses a
  value it cannot write, as -EINVAL in rax.

**Host teeth.** `tests/linux_personality_host_test.c` 42 → **52 checks**
(the census's own measured `0x47a1a8` must pass its own gate; the
all-ones value must not; the predicate needs BOTH words). Guard 29 →
**36 clauses** in that run (set L: single writer, gate baseline, slot
clear, switch-in, the stage/apply ordering *with the write strictly after
the deliver*, the pure bounds, the sidecar arm) and smoke 18 →
**25 passed** in that run (seven new teeth t18–t24 — gutted writer,
dropped baseline, deleted clear, deleted switch-in, deleted apply, cmd
word dropped, bound widened to any u64). Three host tests that link
`process.c` gained the weak `user_write_fs_base` stub in
`tests/process_host_stubs.h` (the
established pattern — their compile failure was the mechanism working).

**Live proof** (`evidence/e7_fs_base_shipped.log`, shipped ISO, twice per
boot — initial POSIX and its watchdog respawn):

```
[E7] linux: num=0000009E  ok          ← 158 arch_prctl granted by the sidecar
[E7] linux: num=000000BB  -> ENOSYS   ← the LATCH: %fs:0 == the direct read, so the MSR moved
[E7] linux: num=000000E7  exit_group  ← clean reap — not the segfault the failure path leaves
```

with zero MARKER 393 lines (the wrong-place tooth) and the only FAULT
in the log being irqtest's own storm kill. **The live boot taught the
fixture two lessons worth their own lines:** the resume clobbers
caller-saved registers (the first run held `_start` in r8 and faulted on
the kernel's leftover scratch — fault addr 0x16, then 0x10: two boots,
two garbage values), so the address now rides r15, park_ctx's preserved
set; and the %fs operand is displacement 0, because linear = FS_BASE +
disp — adding `_start` twice would ask for the non-canonical
`0x8000_0000_0000` by construction. *(The first lesson got its
kernel-level answer at increment 13 — §10.13's register wall: the
round trip now preserves those registers, so the r15 workaround
stopped being load-bearing. It stays, because it is still correct.)*

**One build-system defect, fixed at the root this time.** The header
edit repeated the `checkpoint_delta.h` incident from the Makefile's own
comment: only the four edited `.c` files rebuilt, `cap.c` still read the
OLD `ProcessDescriptor` layout, and init's first create panicked
`[CS] CAP_EINVAL parent pid=0` — the same phantom that cost this session
its first diagnosis. The Makefile now carries named prerequisites for
`kernel/process.h`, `kernel/linux_abi.h` and `arch/x86/user_paging.h`
over every kernel object (`$(X86_KERNEL_OBJS)`), in the same spirit as
the `checkpoint_delta.h` line above it; `touch kernel/process.h` +
`make -n kernel/cap.x86.o` proves the dependency fires.

**What this increment is NOT.** `ARCH_GET_FS`/`SET_GS` are answered
ENOSYS honestly (not in the census; a GET's value would have to travel
back through a reply only the kernel can fill — a future arm, not a
silent gap). The GDT question §5.3 asks to confirm rather than assume is
answered by construction for the measured candidate: user data is `0x1B`
(GDT slot 3), there is NO descriptor at `0x2b` (slot 5 is the TSS), and
the census binary's musl TLS path loads no FS selector — `%fs`
addressing runs off the MSR, which is what this increment writes. No
`brk`/`mmap` budget (§5.4 — the plan's 6, since the fd class took 5), no
§8 checkpoint half, no
boot-guard script — and §3.7's round trip remains unmeasured: serial
lines still carry no timing.

### 10.10 What has landed — the plan's increment 5 (the fd class: the kernel copy + the sidecar's fd table)

§5.6's first row — "`read`, `write` | the copy's bulk plus the console;
sidecar fd table" — has been the one row whose obstacle was named but
never built: the bytes live in the CHILD's address space (a separate cr3
by §3.5), so the sidecar that owns every fd decision cannot read them,
and the kernel that can must not decide anything. This increment is
exactly that crossing, in both halves, with the split §3.3 step 6
requires: **the kernel copies, the sidecar's fd table performs.**

**The plan (kernel/linux_abi.c, pure — the host test drives every
branch).** `linux_fd_write_plan(num, args)` is arithmetic over the
captured registers: a non-write number plans nothing (the rest of the fd
class still forwards as the plain 72-byte description it was),
`count == 0` plans nothing *before* canonicality is consulted —
`write(fd, NULL, 0)` is legal and inventing `-EFAULT` there would be a
rule no kernel the candidate was compiled against enforces, the same
discipline that lets 0 pass §5.3's bound — and a span above
`LINUX_FD_WRITE_CHUNK` (1024) clamps. **The clamp rides IN the
description**: `args[2]` is rewritten to the byte count *before*
`linux_syscall_describe`, so header, payload and the rax the task will
read are one truth rather than three, and a short write — POSIX-legal,
and handled correctly by std's `write_all` loop — is what the task sees.
A span that leaves the user-canonical range (or wraps) refuses
`-LINUX_EFAULT` **before the post**: a first-trap refusal with no channel
and no arm, and EFAULT 14 is returned directly rather than through §5.7,
because it is the task's truth about the task's own pointer, not a CAP
code.

**The copy (same file, also pure over a root the caller supplies).**
`linux_user_copy_out(dst, root, va, n)` walks four levels **read-only**:
present at every level, the USER bit at every level, no huge page (PS at
the PDPTE/PDE — bit 7 of a 4 KiB PTE is PAT and is not refused), then
copies from the identity-mapped frame (boot.asm's own claim: "the
physical addr = virtual addr"), re-walking all four levels from the PML4
for each page so a span crossing a page boundary validates and copies
both. The walker this deliberately is *not* is
`arch/x86/walk_page_tables_x86.c`, whose `get_or_create` ALLOCATES a
missing table — over a tenant-supplied address that would be a memory
lever, not a copy; guard clause M4 pins "allocates nothing" against the
source. The USER bit is the security argument, stated as a property:
**the copy can read exactly what ring 3 could read itself**, so
forwarding the bytes to the sidecar exposes nothing the task did not
already hold, and every refusal lands as an errno into rax — never a page
fault in ring 0 over a tenant pointer.

**The message widened by exactly one dimension.** `k_linux_forward`
now takes `(const void *msg, uint32_t msg_len)` — the 72-byte header
plus attached bytes — validates `msg_len >= sizeof(request)` as
`CAP_ERR_PROTO`, reads the park's wake cookie byte-wise (the same
no-alias discipline `apply_reply` applies to channel payloads), and posts
`msg_len` rather than a hard-coded size. The arithmetic that keeps this
inside the channel: `1024 + 72 <= CAP_MSG_MAX_PAYLOAD (4096)`, pinned by
guard clause M1 as a computation across two headers, so a future chunk
edit that oversizes the pool reddens the guard instead of failing
silently at post time — only for big writes, where nothing else would
notice.

**The fd table (sidecar, linux.rs).** `FdSlot { used, kind }` per task,
`LINUX_MAX_FDS` = 16, **born with the task** in `track()`: fds 0, 1, 2
are the console (a tty is bidirectional — Linux does not make `write(0)`
an EBADF). `answer()`'s new `1 =>` arm resolves the descriptor through
`fd_kind` (pure over the slice — guard M5's) and answers:
console slot → `Answer::Write`, unknown descriptor → `EBADF` with
`CAP_EBADF` pinned at −2 so §5.7 delivers 9. That EBADF is the *whole
truth* at this increment, not a shortcut: `open` was still ENOSYS, so no
slot beyond the born three could exist. **Superseded since — see §10.13:**
increments 17–18 (`4fbe386`, `baf0469`) landed the path class, and the
sidecar's fd table grew `FdSlot`'s `File` kind holding the VFS fd `open`
returns, so the born three are no longer the whole table. `service()` grew
the second half of the honesty: the recv buffer carries `72 + 1024`, and
for exactly one number the attached length must equal `args[2]` **and** sit
under the chunk's mirror `FD_PAYLOAD_CAP` (1024) — a violation is the
malformed arm's num=0 reply the kernel's echo check refuses `-EPROTO`, so
bytes the task did not write can never be performed. The perform half is
`console.write` on the entry loop's own CharNode
(`service(&RealKernel, &booted.console)`), and the loop's existing pump
drains it to the kernel console channel — no second path to serial.

**The probe proves the whole seam on the real machine.**
`fixtures/e7_linux_probe.S` (now 213 bytes) writes a fixed string to fd 1
— `E7FD-WRITE-OK` — and requires `rax == len`; then writes the same
buffer to descriptor 0x77 (which cannot exist) and requires `rax == -9`
exactly. Either wrong issues **MARKER 394** (0x18A), asserted ABSENT in
the 391/392/393 discipline. Evidence, committed as
`evidence/e7_fd_write_shipped.log` (the shipped ISO, default entry): the
string appears on serial twice — the bytes walked child→copy→message→
fd table→console→pump→kernel→serial — `num=00000001 write ok` is the
sidecar's perform line, the bad-fd attempt's `num=00000001 ok` is its
answered EBADF reply, and **markers 391–394 occur zero times** (the
absence of 394 *is* the proof that both rax checks passed; the bad-fd
line is still num=1 because the syscall was write — 0x77 was its fd
argument). Two complete probe cycles appear in the log, every marker
clean in both, with §5.3's latch (`9E ok` → `BB -> ENOSYS`) and
`exit_group` intact behind the new block.

**Teeth.** Host test 67 checks in that run (+15: seven plan cases including the
count-0-before-canonicality rule and the wrap-around span, eight copy
cases over fake 4 KiB-aligned tables — each flag refusal named).
Guard clause set M, 43 clauses total in that run (+7: contracts, the cross-header
chunk arithmetic, the dispatcher's plan→describe→copy→arm→forward
order, the forward's message path, the copy's three boundaries plus
"allocates nothing", the fd table's born stdio and pinned EBADF, the
sidecar's payload invariant and console hand-off). Smoke 32 in that run (+7 teeth:
oversized chunk, detached copy, dropped clamp, a send that hard-codes 72,
the USER check deleted, drifted E_BADF, dead-coded payload check), plus
the updated I1/K teeth for the widened forward and the handed console.

**What this increment is NOT.** `read` — the copy-IN — had deliberately
not landed: its bytes travel the other way, which means payload on the
REPLY, and the reply is exactly 72 bytes as a pinned security property
(`apply_reply`'s size check, host-tested and smoke-toothed as the
property "a payload that is not exactly 72 bytes is not a reply").
Loosening that for one syscall is a §10.7-class decision, so read got
its own increment with its own teeth, alongside the console-input buffering
that decides what a blocking stdin even means — landed at increment 12
(§10.13's step 3). `open`, `close`, `lseek` and the rest of the fd class
were ENOSYS here — the file half is Phase 2 §3-§4's VFS work, and until
`open` landed the fd table could contain nothing but its born stdio, which
was what made the EBADF arm above complete rather than provisional.
**Superseded since — see §10.13:** the file class landed at increments
17–18 (`4fbe386`, `baf0469`), so the table carries `File` slots. No mem class
(§5.4, now superseded by §10.11) and no `clock_gettime` child-buffer write
then — the time seam landed at increment 19 (§10.14). §3.7's round-trip
measurement remains unmeasured.

### 10.11 What has landed — the plan's increment 6 (the mem class: brk's budget span + the W|X refusal)

§5.4's first half — "**`brk` as a bump pointer inside a reserved span**
and `mmap` as sub-allocations of the same budget; both refused with
`ENOMEM` when the budget is exhausted. The hard ceiling is the
partition's frame quota, kernel-enforced" — is now mechanism. The split
is the design's own: the sidecar decides *whether* the break moves (the
budget is its policy — it authored the manifest's `BUDGET` record), the
kernel provides the frames, and the kernel re-checks the grant *at the
map* against the span it stamped itself — the §5.3 posture one level up,
where the `wrmsr` is replaced by a page-table write.

**The span, stamped at create.** `cap_create_sidecar_in_personality()`
(`kernel/cap.c`) stamps three fields on the descriptor for a
`PROC_PERSONALITY_LINUX` child, beside the personality itself:
`linux_heap_base` (directly above the child's stack),
`linux_heap_limit` (base + the `BUDGET` record's `mem_bytes`,
page-rounded) and `linux_brk_cur` (starts at the base — nothing above
the stack is mapped until a `brk` grants it). `mem_stage_{num,a0,valid}`
carry the requested break across the park (the first trap's frame is
abandoned by the park — the increment-4 lesson: the stage lives on the
descriptor), and `proc_clear_resume_state()` zeroes all six beside
personality and TLS. An SLS child gets the zero span, so a brk-shaped
stage on an SLS slot has no span to grant against.

**The verdict, at the reply.** `linux_mem_brk_verdict()`
(`kernel/linux_abi.c`, pure, host-tested) decides what the resume arm
does with a reply, over the kernel's own span, the staged request and
the reply's `rax`:

- `rax == brk_cur` — the denial echo, which is **Linux's own brk
  failure shape**: a denied brk returns the *current break*, never
  `-ENOMEM`, and libc compares the return against the request. Not
  malformed; nothing maps. Over-budget asks and shrinks both arrive
  here, and so does the no-op `brk(cur)`.
- `rax == req` inside `(brk_cur, limit]` — a grant: the verdict
  computes `[align_up(brk_cur), align_up(rax))`, the exact pages no
  grant has backed yet — the page *containing* the old break was mapped
  by whatever moved the break into it, and a re-map would leak the
  frame underneath and zero the bytes on it.
- anything else — malformed: the break stays, nothing maps, the reply
  is logged. A "granted" shrink and a grant that escaped the stamped
  span both land here; the kernel never maps a page because a grant
  said so.

The arm then maps each page with
`allocate_physical_ram_frame_for_partition()` — the hard ceiling §5.4
names, quota-checked and owner-tagged — **zero-filled before the task
can read it** (the pool recycles frames across tasks and partitions, so
an unzeroed frame would carry its last tenant's bytes into a fresh
heap) and non-executable (`USER_PTE_NOEXEC`: W^X by construction —
the mprotect refusal below is the policy half of the same rule). Frame
exhaustion mid-batch *unwinds*: `linux_user_page_frame()` reads each
mapped leaf back under the copy's own boundaries (present, USER, no
huge page; allocating nothing — deliberately not the allocating walker
`arch/x86/walk_page_tables_x86.c` is), the pages are unmapped and
returned to the partition, and the break does not move. x86-64 never
caches a not-present translation (SDM Vol. 3A §4.10.4.1), so the fresh
maps need no `INVLPG` for the task resuming on this same cr3 — the
posture `cap_arch_map_page`'s runtime maps already rely on.

**The sidecar's ledger, and both W|X ends.** `linux.rs` grew
`MemBrk { base, limit, cur }` per task, born in `track()` from the span
`e7_probe.rs` derives from the manifest it authors — the mirror of
cap.c's layout (image pages, guard page, stack pages, then
`mem_bytes`), pinned by guard clause N2 because the Rust side cannot
include `kernel/linux_abi.h`. `answer()`'s new 12 arm grants a growth
inside the span and answers the unchanged current break for everything
else (the denial shape is a *value*, never an errno). The new 10 arm
refuses write+execute (`prot & 0x2 & 0x4`) `EPERM` — `CAP_EPERM`
pinned at −12 so §5.7 delivers 1 — the twin of the kernel's first-trap
refusal, which lands before the post like the write plan's `-EFAULT`:
a prot word is a property of the request, not of any object, so no
channel is needed to say no, and both ends exist so neither alone is
the load-bearing refusal.

**The probe proves the span on the real machine.**
`fixtures/e7_linux_probe.S` (now 420 bytes): `brk(0)` must return a
page-aligned, nonzero break; `brk(base+0x2000)` must echo the request;
the fresh page must **read zero**; `"E7MEM-BRK-OK\n"` built *in the
heap* and `write(1, page, 13)` must return 13 — the bytes crossing
through increment 5's seam *from the newly-mapped heap itself*, which
is what proves the mapping is real; `brk(base+128 KiB)` (past the
64 KiB budget) must come back as the **unchanged break**, not a
negative; `mprotect(heap, 0x1000, PROT_WRITE|PROT_EXEC)` must be
exactly −1. Markers 395–398 issue on each wrong outcome and are
asserted ABSENT (the 391/392 discipline). Evidence, committed as
`evidence/e7_mem_brk_shipped.log` (the shipped ISO, default entry): two
complete probe cycles, each with `E7MEM-BRK-OK` on serial — the bytes
built in a page the kernel mapped for this task at its own brk grant,
then crossed child→copy→message→fd table→console→pump→kernel→serial
through increment 5's seam; `num=0000000C ok` three times per cycle
(the query, the granted growth, the over-budget denial — a *value*, so
an ok line and never an errno line); the kernel's own
`mprotect prot=0x6 refused before post` line once per cycle with **no**
`num=0000000A` behind it — the refusal is first-trap, before any post,
so the sidecar never sees the request; and `E7FD-WRITE-OK`, §5.3's
latch (`9E ok` → `BB -> ENOSYS`) and `exit_group` intact behind the
new block. **Markers 391–398 occur zero times** — the absence of 397
and 398 is the proof that the denial returned the unchanged break and
the W|X refusal returned −1; no malformed-grant or frame-exhaustion
line appears, so every grant the sidecar made was one the kernel's own
span agreed with.

**Teeth.** Host test 86 checks in that run (+19: the W|X predicate's total
branches, the verdict's every arm — denial echo, no-op, grant, the
exact-limit grant, the unaligned grant, the live-page-never-remapped
rule, past-limit, shrink, foreign `rax`, below-base — and the frame
reader against fake tables). Guard clause set N, 52 clauses in that run (+9: the
contracts; the slot-reuse clear; the span's two derivations keyed on
the personality; W|X at both ends; the stage/apply seam through the
verdict; partition-charged, zero-filled, NX frames; the unwind; the
refusal shape; the fixture's own teeth). Smoke 42 (+10: an
unconditional stamp, a dead-coded first-trap refusal, a dead-coded
sidecar twin, a dead-coded malformed branch, un-charged frames,
unzeroed frames, a gutted unwind, an errno-shaped refusal, a deleted
positive marker, a dropped slot-reuse clear).

**What this increment is NOT.** `mmap`/`munmap` — §5.4's
sub-allocation half — were ENOSYS by name here: they need the sidecar to
*choose* addresses (and `munmap` to free frames back through the
partition), a second seam worth its own teeth. **Superseded since — see
§10.13:** the anonymous-map half landed at increment 16 and `munmap` at
increment 25 (`evidence/e7_munmap_live.log`). `mprotect` implemented
only the W|X refusal here: a real permission change would rewrite PTEs the
sidecar cannot see — since landed as soft-protected pages (§10.15,
`evidence/e7_firstuser_guard_live.log`). `read`'s copy-IN was the named
next increment alongside them (§10.10's reasoning unchanged) — landed at
increment 12 (§10.13's step 3). brk shrink is refused —
the unchanged break, v1 grows only, and no page is ever unmapped by a
grant. And §3.7's round trip remains unmeasured: serial lines still
carry no timing.

---

### 10.12 What has landed — the plan's increment 7 (the image class: the real candidate, §5.1/§5.2)

§5.1's "**the kernel parses [the ELF image], maps segments at their
linked virtual addresses, and enters at `e_entry`**" and §5.2's initial
stack are now mechanism — and, the whole point of the increment,
OBSERVED rather than argued: a real `ET_EXEC` binary is loaded by the
tree's ONE mapper and runs its entire syscall census on the machine.

**One mapper (§5.1).** The ELF64 structs, the gates and the PT_LOAD loop
moved out of `loader.c` into `kernel/elf64_load.{h,c}`, so the uploaded-
program path and the Linux-personality create share one truth about
segment flags, BSS zero-fill, partition charging and the image contract.
Gates refuse by name BEFORE the first frame: not-ELF64, `ET_DYN` (there
is no bias to give it), bounds, non-user-canonical vaddrs. The magic —
and only the magic — picks the path (image format is an image property,
never a personality inference); the entry becomes `e_entry`, never the
flat mapper's `base+offset`.

**The §5.2 stack, and what the measurement caught.** The Linux child's
stack is ONE contiguous partition-charged region;
`linux_initial_stack_build()` writes the argc/argv/envp/auxv image into
it, with a new `region_vaddr` parameter translating every pointer in the
image — and the returned `%rsp` — into the CHILD's address space. The
image stops one page below the region's top so step 9's unconditional
BIB write cannot clobber it (both truths survive: the probe still finds
its BIB at the stack-top page and never reads `%rsp`; a libc child owns
everything below it), an 8 KiB floor names the BIB-page-plus-image
minimum, and an unseeded entropy pool REFUSES the create
(`CAP_ECONFLICT`, region returned) rather than shipping a zero-filled
`AT_RANDOM`.

Two real bugs this increment's own measurement found, both pinned:

1. **The untranslated image** — pointers built from the host/phys region
   address. The `.flat` probe never reads `%rsp`, so it could not see
   this; a libc dereferences `argv[0]` on its first line. Caught by the
   cap host test before boot (`region_vaddr` is the fix, byte-identical
   under identity, pinned by clause O3 / tooth t44).
2. **The unsafe walk** — a real static binary links its segments LOW
   (0x400000), squarely inside the child's SHARED kernel identity map
   (supervisor 2 MiB huge pages, cloned by pointer). `user_map_page()`'s
   walk treated the huge-page PD entry as a table pointer and wrote the
   leaf into the kernel's own frames while the child's fetch still
   resolved through the supervisor page. Measured on the FIRST census
   boot: `[FAULT] Ring-3 #PF error=0x15 addr=0x400000 rip=0x400000`
   with `[LOADER] ELF segment ... flags=R-X` printed above it — the
   mapper entered the right address and the very first instruction
   fetched non-executable. The mapper now routes segments through
   `cap_arch_map_page()`'s safe walk (the fix create_sidecar's MEM caps
   already had: re-point the CHILD's own path, replicate the shared
   huge page at 4 KiB so the kernel keeps visibility of the rest).
   Clause O1 / tooth t48 pin the routing.

**The measurement — the census run.** The fixture
(`user/sidecar/fixtures/e7_candidate.elf`, the probe source linked
non-PIE; `fixtures/build_candidate.sh` reproduces it byte-exactly) is
embedded and planted by `user/sidecar/src/e7_candidate.rs` and spawned
beside the `.flat` probe — a CONTROLLED PAIR: identical machine code,
identical sequence, only the image format differs. On the E3 ISO
(`make x86-iso-e3`, 150 s serial capture):

* **first run** (before the safe-walk fix): both candidates ENTER —
  `rip=0x400000` proves the magic dispatch, the mapper and `e_entry` —
  and die at their first instruction fetch (bug 2 above); the two
  `.flat` probes complete the census (2× each marker);
* **second run** (after): **4/4 children complete the whole census** —
  `E7MEM-BRK-OK` ×4, `E7FD-WRITE-OK` ×4, the `0xBB` `fs_base` latch ×4,
  `218` echoed, `39`/`40` mapped to `-ENOSYS`, `arch_prctl` applied and
  read back through `%fs:0`, the fd-class byte crossing (success and
  exact `-EBADF`), brk's span (query/grant/heap-write/over-budget echo),
  `mprotect(W|X)` refused as `-EPERM`, `exit_group` reaped — and MARKER
  391–398 all ABSENT (the 391/392 discipline), zero E7 Ring-3 faults.

(One `[FAULT] Ring-3 ... error=0x0` in the same boot belongs to the
irqtest applet suite's own p4-storm phase deliberately killing its
target (observed: the system posix, code=134) — independent of E7; every
census sequence completed around it.)

**Where the census was too loud — measured, and the scope it earned.**
The first scope (a pair from EVERY POSIX environment) turned the
census into serial load, and the E3 multi-environment boot measured
it: four POSIX instances, each pair's `[LOADER]` lines, markers and
`[E7]` klogs riding the one UART — and riding it DURING the irqtest's
serial-loopback window, whose deferred-TX ring is bounded. The kernel
said so on the wire: `[serial] loopback window overflow: 0x16e0
byte(s) dropped` — and what it dropped included the tenants' own
drop-proof `[POSIX] aero state=` lines. `e3_multi_env_boot_check.sh`
then failed `live rootfs: 2/3` on boots where every environment had
actually come up (all spawn lines and all four census completions
present in the same log): a regression this increment introduced, not
the check's old lossy-marker flake. The pair is now spawned only by
the environment that OWNS hardware — the system POSIX profile mints
`nic0.bar0` (`CAP_TYPE_DEV`) while the tenant profile carries no
hardware caps at all (`env_manager`'s tests pin `uart`, `irq.timer.0`
and `nic0.bar0` absent from every tenant manifest) — so one boot
carries one census (the system POSIX, plus its watchdog respawn),
each tenant's wire stays as quiet as it was before increment 7, and
the runs recorded above are exactly this scope.

**Teeth.** Clause set O in `tests/linux_personality_check.sh` — O1 the
gates + the safe walk, O2 the magic dispatch, O3 the §5.2 contract
(child-vaddr pointers / BIB-page reservation / 8 KiB floor), O4 the
entropy refusal, O5 the candidate's wiring — with teeth t42–t48 in the
smoke (gate inverted, dispatch deleted, phys pointers, BIB clobber,
entropy dead-coded, unsafe walk, spawn arm deleted). Host side:
`cap_create_sidecar_host_test.c` gained L1 (the image through the real
create, read back THROUGH the child's page table), L2 (the unseeded
refusal returns the region to the partition) and E7c (the candidate's
segments, flags, entry and AT_PHDR/PHENT/PHNUM truthfulness) — 377
checks, plus the builder's 40 under `region_vaddr` identity.

**Verified in this increment:** guard 57 clauses (exit 0 in that run) with clause
set O added; smoke 49/49 in that run including O's seven teeth (gate inverted,
dispatch deleted, phys pointers, BIB clobber, entropy dead-coded,
unsafe walk, spawn arm deleted), each reddening the clause it names;
the cap host test green end to end (375+ checks in that run, including
the three new sections); the stack-builder host test 40/40 in that run
under the `region_vaddr` translation; `tests/run_all.sh` over every
`*_host_test.c` green (the cap-linking family's build lines now also
link `kernel/elf64_load.c`/`kernel/entropy.c`/`kernel/sha256.c`,
`simi_info` its `linux_abi.c` half — the loader delegation and the
entropy gate must be linkable everywhere cap.c/loader.c is);
`tools/syntax_check_all.sh` 129/129 — the script's own arithmetic over
the Makefile's `X86_C_SRC` (`:46`), counted as it checks (`:55`) and
printed as `$((count - fail))/$count` (`:77`), so the figure tracks the
source list at run time rather than recording a result, and no
committed output of that run exists — a committed transcript would
settle it; the conventions guard green after fixing the index-level
debt it surfaced (four scripts committed non-executable; the `.flat`,
the candidate `.elf` and the raw `evidence/*.log` serial captures now
carry the `binary` attribute they always needed);
`env_recycle_boot_check.sh` green standalone; the sidecar archives
re-packed (`make selfhost-bootimage`) after the `user/` changes
invalidated their stamps. The e3 batch failures were
NOT absorbed as flake: they reproduced the census's serial overflow
(the measurement above), and scoping the census to the owning
environment is what fixes them — the re-run with that scope in place
is the verification of this paragraph: `tests/run_checks.sh` over the
whole tree exited 0 with **46 PASS / 0 FAIL / 7 SKIP**, the seven
skips being the runtime guards that need a live cluster a build host
does not have (`run_checks.sh` itself names them), and
`e3_multi_env_boot_check.sh`, `linux_personality_check.sh` (clause
set O), `sidecar_stamp_check.sh` and `stack_frame_budget_check.sh`
among the 46.

**What this increment is NOT.** The candidate is the probe's SOURCE
linked as an `ET_EXEC` ELF — a controlled pair, not the designated
first user: `aerobackup`'s musl binary had still never executed under
the shim, and its census was still the host measurement (`strace`,
`tools/linux_syscall_census.txt`). **Superseded since — see §5.4 and
§10.14:** increment 16's run is the first in which the program's own
`main` executes and increment 19's run is the work half, while
`open`/`read` landed at increments 17–18 and `mmap`/`munmap` at 16 and 25,
so the ENOSYS surfaces left are only the names those records still list. argv/envp
cross on §5.2's environment-crossing record (`SIDECAR_TAG_ARGENV`) —
landed after this increment: the record carries argv and envp, the
create copies its strings into the stack image with child-vaddr
pointers beside the v1 argv, and an ABSENT record keeps the v1
fallback (`argv = { name }`, an empty environment) so every pre-record
manifest runs byte-identically. Pinned by guard clauses O6/O7 (teeth
t49–t52), the cap host test's L3 (the crossing read back through the
child's own page table) and L4 (every over-bound or malformed record
refused by name, no process consumed), and `manifest.rs`'s
`argenv_wire_bytes_golden`. `ET_EXEC` only: no PIE, no interpreter, no dynamic linking
(§12 untouched; §5.1 refuses the rest by name). The 8 KiB stack floor
is a floor, not a measurement; §11 Q2 records the gate's measured
headroom (3,488 bytes below the entry %rsp). There is no vDSO by
decision, and §11's Q5 (rseq/membarrier at start-up) was still open when
this increment landed — the census has since settled it
(§11). `mmap`/`munmap` remain the named gaps of §10.10/§10.11; the
reply payload's copy-IN landed at increment 12 (step 3's section
below), and `read` rides that same machinery as step 4's arm.

### 10.13 What has landed — the plan's increment 8 (the reply payload and the file class) and the increments after it

**Every increment this section scoped has since landed**, and its run
record is below. The scope text is kept as written, to increment 1's own
discipline — the contracts before any mechanism (§10.5) — so each
increment can still be judged against the contract it was planned under;
where an increment diverged from that contract, its own record says so.
The two gaps §10.10 named — `read`'s
copy-IN and the fd class that stayed ENOSYS beside it — are one
increment because they are one boundary: increment 5 taught the forward
to carry bytes OUT of the child, and this increment makes the reply
carry bytes BACK and the paths out. (§10.11's `mmap`/`munmap` join only
conditionally, as step 1 below — the diagnosis decides.)

**What the increment must produce.** Two seams and one measurement: (1)
the reply payload, host-tested on both sides; (2) the file class
answered end to end; (3) the designated first user running with its
REAL argv — `--storage /tmp/e7-census/sls_storage.img --backup-dir
/tmp/e7-census/backups --kind hourly --retain 4`, `CANDIDATE_ARGS` as
`tools/linux_abi_candidate.conf` records it — crossing on §5.2's ARGENV
record, through its file work to `exit_group(0)`, every trap line of
the run attributable and any remaining refusal named by the log line
that proves it. That run is the gate's first half (§8).

**The reply payload (the copy-IN), seam by seam.** Every place is named
before it exists — and increment 12 consumed each name in order (step
3's DONE section below):

- **`linux_fd_reply_plan(num, args)`** — the first-trap twin of
  `linux_fd_write_plan` (`kernel/linux_abi.c`): per copy-IN number it
  validates the CHILD's destination span (canonical, inside the user
  range — the `(span_end - 1) > MAX` shape the write-plan host tests
  already pin), clamps the count to a per-number chunk no larger than
  `FD_PAYLOAD_CAP`, and refuses `-LINUX_EFAULT` before any post.
  `read`'s count-0 rule is write's own, mirrored: `read(fd, NULL, 0)`
  plans nothing BEFORE canonicality, because inventing -EFAULT there
  would be a rule no kernel the candidate was compiled against has.
- **The staged destination.** The copy-in aims where the FIRST trap
  said, never where the reply says: the plan's (buffer VA, clamped
  len) are staged in `struct ProcessDescriptor` beside `fs_base_stage`
  (`kernel/process.h`), set before `k_linux_forward`, consumed at the
  apply, cleared at every refusal and at slot reuse beside
  `proc_clear_resume_state()`'s existing clears. `park_req` cannot
  carry it — it holds the expected num as a VALUE precisely because
  the first-trap frame died (§10.7), and `CapParkCtx` saves only
  sysret-state registers. The stage is the value-shaped path, and its
  lifecycle is four places where a stale destination would aim a
  sidecar payload at a reused slot's successor — which is what makes
  it clause work, not implementation detail.
- **`linux_user_copy_in(dst, root, va, n)`** — the mirror of
  `linux_user_copy_out` over the same four-level walk, and STRICTER
  where it must be: every page present, USER **and writable**, in two
  phases (validate the whole span, then write), allocating nothing.
  Writable, not merely user: copy-out only needs readable, but copy-in
  must never write a byte into a page the child itself could not have
  written — or the sidecar would launder writes through the child's
  read-only pages. That asymmetry is the new security property, and
  its host test is M4's family extended to refusals-before-mutation.
- **`k_linux_deliver`'s recv** (`kernel/chan.c`) — today
  `k_chan_recv(… sizeof reply)` and `out.len != sizeof reply →
  -CAP_ERR_PROTO`; it becomes a local of `72 + FD_PAYLOAD_CAP`
  accepting exactly three shapes: 72 bytes (unchanged), `72 + n` where
  `n` is echoed by the header's `ret` AND bounded by the staged len
  (apply, copy in, `rax = n`), and anything else `-CAP_ERR_PROTO`.
  The frame grows ~1 KiB on the resume path, so
  `tests/stack_frame_budget_check.sh` is the teeth — and the fallback
  if it reddens is NOT a static buffer: deliver runs concurrently on
  SMP, each on its child's own resume frame, and the per-frame local is
  what keeps that safe.
- **`service()`'s bound** (`user/sidecar/src/linux.rs`) — the mirror
  over the answer: a reply-payload number's payload must equal the
  forwarded `args[2]`'s clamp (the clamp rides IN the description, as
  in increment 5), returned through a new `Answer::ReplyBytes(ret,
  bytes)` beside `Answer::Write`.

**The paths (the forward's second shape).** `open`, `stat`, `lstat`,
`unlink`, `mkdir` and `rename` carry a pathname OUT of the child:
`linux_fd_path_plan` mirrors the write plan — copy-out of a
NUL-terminated string bounded by `LINUX_PATH_CAP`, the twin of
`FD_PAYLOAD_CAP` (1024), a span with no NUL within the cap refusing
`-LINUX_ENAMETOOLONG` at the first trap. Named divergence: Linux's
`PATH_MAX` is 4096; this shim refuses above 1024 by name, and the
trigger to raise it is raising `FD_PAYLOAD_CAP` and both recv buffers
together — not a quiet edit. `rename`'s two paths ride back to back,
two NUL-terminated strings in one payload, split at the first NUL by
the sidecar.

**The §10.7 property changes here, by widening and not by relaxing.**
"A payload that is not exactly 72 bytes is not a reply" stays TRUE for
every number that planned no reply payload; the new truth is a second
legal shape — 72 bytes plus a payload this request's own first trap
allowed, bounded by the child's own clamp, echoed by `ret`, copied only
where the child could write. The M-clause teeth that pin "exactly 72"
are rewritten, not deleted, to pin both shapes, and every new refusal
arm gets its own: payload with `n` beyond the staged len → `-EPROTO`;
`ret != n` → `-EPROTO`; payload on a number with no reply plan →
`-EPROTO`; a stage surviving an apply, a refusal or a slot reuse → its
clause reddens.

**The file class: what lands, and on whose code.** §5.6's class as the
census measured it — `read`(0), `open`(2), `close`(3), `stat`(4),
`lstat`(6), `lseek`(8), `fcntl`(72), `fsync`(74), `ftruncate`(77),
`rename`(82), `mkdir`(83), `unlink`(87), `getdents64`(217): thirteen
numbers. The kernel semantics are this increment's two seams and
nothing more; every DECISION is the sidecar's existing VFS — which is
D1 surviving its own file class: `user/vfs` already implements
`open(task, path, flags, mode)`, `close`, `lseek`, `read`, `write`,
`stat(path)` and `read_dir(path)` over `/` (aerofs-lite), `/dev` and
`/tmp` (ramfs), mounted at boot (`user/sidecar/src/boot.rs`) and
already exercised by the shell's redirects
(`user/sidecar/tests/boot_tests.rs`). The new work is the BRIDGE, and
it is small by construction:

- `FdSlot` grows the File kind carrying the VFS fd and the open flags
  it must echo (`F_GETFL`); `answer()` routes thirteen arms to the VFS
  under the Linux task's VFS task id. An unknown kind keeps answering
  ENOSYS — increment 5's rule, unchanged.
- The flags need almost no translation: `user/vfs/src/vfs.rs` defines
  `O_RDONLY/O_WRONLY/O_RDWR/O_CREAT/O_EXCL/O_TRUNC/O_APPEND` at
  Linux's own octal values. What does not fit is named — the flag
  word is `u16`, and `O_DIRECTORY`/`O_CLOEXEC` cannot fit in it — so
  those bits are refused at `open` by name (trigger: widen the flag
  word), never silently dropped.
- `fcntl` answers exactly four commands — `F_GETFD`/`F_SETFD` (the
  fd's own cloexec, which the VFS already tracks for `close_cloexec`)
  and `F_GETFL`/`F_SETFL`; every other command is ENOSYS with the cmd
  word logged, because a fabricated answer to a command nobody
  measured is the placeholder failure in a new shape.
- The struct forms are format references in `user/proto`, with golden
  tests beside `argenv_wire_bytes_golden`: `struct stat` at musl's
  x86-64 layout (144 bytes, field offsets pinned golden and proved
  on-target by the probe reading back the fields it wrote) and
  `struct linux_dirent64` (`d_reclen` 8-aligned, `d_name` NUL-padded,
  records bounded by the reply payload).
- `fsync` on a ramfs-backed slot answers 0 — the shmem-faithful
  answer, since Linux's own tmpfs fsync is a no-op; durability of core
  memory across a host failure is claimed by neither, and across
  restore it is v0.2's CONTENTS question, not this one. A
  device-backed slot answers ENOSYS until the cache has a flush entry
  point to call — named, and unreachable from the census's single
  `fsync` row, which lands on `/tmp`.

**These runs are not committed.** Every E3 boot this section quotes from step
0 on — step 0's two, step 1's, step 2's three halves, step 3's and step 4's —
was run through `e3_multi_env_boot_check.sh`, and none has a serial under
`evidence/`. The one committed artifact from that harness is an earlier
increment's run: `evidence/e7_e3_multi_env.log` holds four
`[E7] probe: spawned` lines and three `num=000000DA ok` round trips with their
`ENOSYS` refusals, and no `e7.linux.user.0` (or `e7.linux.cand.0`) line at all
— it shows the flat probe, not a firstuser. Settling this section takes one
committed serial per step, carrying what its block prints: the loader fix
reaching `main` (step 1); `pxor` and `abort`'s tail (step 2's SSE half); the
first `tkill` attributed with no `[FAULT]` and the two identical firstuser runs
(step 2's signal half and its poll coda); the `oldact`/`oldset` payload
crossing back (step 3); and step 4's run.

**Step 0 — executed, and the diagnosis names the loader, not `mmap`.**
The instrument (step 0.5) landed: `service`'s line now carries the
child's own name — `[E7] linux: num=0000009E child=e7.linux.user.0
ok` — with `child=?` on the one arm that has no task context (reply's
send-failure path), so a missing name looks missing rather than like a
parsing accident. Two boots, the watchdog respawn reproducing the
first exactly:

```
e7.linux.probe.0   21 trap lines (two boots)  -> full sequence, exit_group
e7.linux.cand.0    20 trap lines (two boots)  -> full sequence, exit_group
e7.linux.user.0     4 trap lines (two boots)  -> 158, 218 — then nothing
```

So the firstuser earns exactly TWO traps per boot — `arch_prctl` (158,
granted) and `set_tid_address` (218, echoed) — and then no further
trap at all: no `open`, no `brk`, no `mmap`, no `clock_gettime`, no
`exit_group`. **This corrects this section's earlier reading.** The
startup `brk`/`write` lines it attributed to "three of each" belong to
the probe and the candidate; the counts were unattributable, and the
inference drawn from them was wrong. Both boots end `[FAULT] Ring-3
#PF  error=0x15  addr=0x0000000000000028  rip=0x0000000000000028
rdi=0x000000000800d860`.

`error=0x15` is a user-mode **instruction fetch** from a **present**
page: control was transferred TO 0x28, it did not fetch through a NULL
object's slot — which retires the "failed allocation or skipped
initialization" reading this section guessed. `rdi` names the site's
own proof: `0x800d860` is `main`, a 39-byte FUNC in the committed
firstuser ELF, so the death is inside musl's start path, which holds
`main` in `rdi` from `_start` onward and clobbers it only at
`libc_start_main_stage2`'s `call *%rbx`. The one indirect transfer in
that path which preserves `rdi` is `__libc_start_init`'s `call
*(%rbx)` — its `.init_array` loop, exactly one entry. `rbx` =
`0x80773a0`, whose file bytes are `00 ae 00 08 00 00 00 00` =
`0x800ae00` (`__do_init`). The child read back **`0x28`** — which is
the file's bytes at offset `0x76710`: `.init_array`'s own value,
shifted forward by `0x370`.

The shift is `elf64_map_blob`'s unstated assumption. It copies each
LOAD into per-page frames from frame offset 0 and maps the page
*containing* `p_vaddr + p*4096`, so a segment whose `p_vaddr` is not
page-aligned lands `p_vaddr & 0xFFF` bytes early in vaddr space and
every read inside it returns the file that many bytes further on. The
firstuser's RW LOAD is `vaddr=0x8077370` — the boot's own `[LOADER]
ELF segment` line — and it is the only unaligned LOAD in either
image: the candidate's two are `0x3ff000` and `0x400000`, which is why
increment 7's census passed and this stayed invisible until a binary
with a real libc linked a RW segment at a non-aligned address.

**Step 1 — DONE, and it carried the firstuser past `main`.** The fix
anchors each LOAD's frames at its **page** base and copies from the
segment offset that vaddr implies; both are zero for an aligned
segment, so every image that already worked is unmoved. The hazard the
fix makes possible is refused by name before the first frame — two
LOADs covering one page would be mapped twice through the one frame a
page gets, the second silently discarding the first's bytes and
permissions. Host teeth: a new **E8a** section in
`tests/cap_create_sidecar_host_test.c` maps a synthetic image whose RW
segment sits 0x370 into its page and asserts the bytes at their linked
vaddr, the page's leading bytes zero, the BSS tail zero, the flags
intact and the shared-page refusal — it **FAILs three ways against the
old mapper and passes with the fix** (403 checks in that run). Guard clause
**O8**, teeth **t53/t54**.

The measurement — E3 boot, `e3_multi_env_boot_check.sh` RC=0:

```
[E7] linux: num=0000009E child=e7.linux.user.0 ok                arch_prctl (158)
[E7] linux: num=000000DA child=e7.linux.user.0 ok                set_tid_address (218)
[E7] linux: num=00000007 child=e7.linux.user.0 -> ENOSYS         poll (7)
[E7] linux: num=0000000E child=e7.linux.user.0 -> ENOSYS         rt_sigprocmask (14)
[E7] linux: num=000000C8 child=e7.linux.user.0 -> ENOSYS         tkill (200)
[E7] linux: num=0000000E child=e7.linux.user.0 -> ENOSYS         rt_sigprocmask (14)
[E7] linux: num=0000000E child=e7.linux.user.0 -> ENOSYS         rt_sigprocmask (14)
[PROC] PID 111 'e7.linux.user.0' exited (code=134).
```

Seven traps instead of two, no `rip=0x28`, and `main` is reached:
the loader was the whole wall. The child is now inside the Rust
runtime, asks for `poll`/`rt_sigprocmask`/`tkill`, gets ENOSYS for
each, and aborts. (The `num=00000007` line was first annotated
"munmap" here — wrong, and corrected at increment 11 below: Linux's
number 7 is `poll`, while the census row `11 munmap 7` puts its
`7` at the COUNT position. The same binary's reference trace has
`poll` as its third syscall and its first `munmap` eighteen calls
later; munmap is never trapped in this run at all.)

**What this run names next — two gaps, each by its own line.** (1)
The death: `[FAULT] Ring-3 fault  cs=0x23  error=0x0
rip=0x00000000080525b0`, and `0x80525b0` is `pxor %xmm0,%xmm0` —
musl `abort`'s FIRST SSE instruction, after a `__lock` that is integer
only. This is the general #UD/#GP/#SS/#NP handler's line, and `#UD`
carries no error code. The tree writes **no `CR4.OSFXSR` anywhere**, and
`arch/x86/lazy_fpu.c` ships no `xsetbv` — `kernel/vecstore.c` says so in
its own words. (Corrected against the code at step 2: the vector-7 gate
was NOT missing — `idt.c` has installed `isr7_stub` for #NM since SIMI
Phase 10 — so the wall was `CR4.OSFXSR` alone; `vecstore.c`'s comment,
and this section's first reading of it, are stale about the gate.) So
**a ring-3
task takes #UD on any SSE instruction**, which is every real libc and
every Rust binary: a gate in front of the gate, since nothing in §5.6
can be measured on a child that cannot execute SSE. (2) The three
numbers refused above, each its own increment: `poll`(7) — the zero-
timeout readiness probe Rust std's `lang_start_internal` makes before
it installs any signal handler (mislabelled `munmap` above; corrected
at increment 11, whose increment it became); and
`rt_sigprocmask`(14)/`tkill`(200) — the signal seam, which §11 Q5's
policy already covers (ENOSYS with a logged name) but which `abort()`
needs before it can die cleanly instead of faulting.

**Step 2's SSE half — DONE, measured: the firstuser now EXECUTES the
vector code that killed it, and the death moved into `abort`'s tail.**
The gate is `fpu_enable_sse()` (`arch/x86/lazy_fpu.c`), armed on the
BSP in `kernel.c`'s 4b block BEFORE `syscall_gate_init()` opens ring 3
at all. Its bits live pure in `arch/x86/fpu_enable.h` so a host test
pins them against the SDM rather than against a comment:
`CR4.OSFXSR` (bit 9) and `OSXMMEXCPT` (bit 10) set with every other
CR4 bit preserved, `CR0.MP` set and `EM`/`TS` cleared with the rest
preserved, CPUID.1:EDX bits 25/26 gating the whole sequence — a CPU
without SSE gets a refusal line instead of a CR4 write it would #GP on
(a triple fault under `-no-reboot`, i.e. a silent reset) — then
`fninit` and the 0x1F80 `ldmxcsr` (FNINIT does not touch MXCSR, so the
separate `ldmxcsr` is what defines the SIMD state). The ORDER is
load-bearing and is itself tested: `ldmxcsr` is an SSE instruction, so
`OSFXSR` must already be set when it runs — the exact #UD the step-1
run died on.

What the gate deliberately does NOT do: arm `CR0.TS`. TS is the lazy
switch's trigger (`switch_lazy.asm` sets it on a switch-in,
`lazy_fpu.c`'s `clts` + xsave/xrstor services it); that path has no
caller — `perform_lazy_context_switch` is referenced by nothing — and
its xsave would need `CR4.OSXSAVE`, never set. So #NM never fires, the
machinery stays dormant, and XMM state is NOT saved per task across a
switch: a named gap, stated in both files rather than papered over.
The vector-7 chain is nonetheless kept intact (`idt.c` → `isr7_stub` →
`handle_device_not_available_fault` → `clts`), because an #NM with no
handler is the same silent-triple-fault class the #UD diagnosis
depended on avoiding.

Host teeth: `tests/fpu_enable_host_test.c`, 40 checks in that run, green
— the bit arithmetic over 4000 seeded inputs plus the SDM's literal
values; the enable's EMITTED order read back from `gcc -O0 -S` of the
real `lazy_fpu.c` (CR4 write before CR0 before `fninit` before `ldmxcsr`,
the 8064 = 0x1F80 immediate present); and the wiring (the `kernel.c`
call ahead of `syscall_gate_init`, the vector-7 chain end to end, the
dormancy claim). Mutations bite: deleting the CR4-write assignment
reddens the order check; moving OSFXSR to bit 8 reddens three checks;
deleting `kernel.c`'s call reddens two. Guard clause **Q**, teeth
**t70–t75** — numbered after P's reserved `t55+`, so the
reply-payload family's reservation stands. Smoke 61/61 in that run.

The measurement — same E3 harness, `e3_multi_env_boot_check.sh` RC=0:

```
[FPU] SSE/SSE2 enabled for ring 3 — CR4.OSFXSR|OSXMMEXCPT, CR0.MP; EM/TS clear, CR0.TS not armed
[E7] linux: num=0000009E child=e7.linux.user.0 ok                arch_prctl (158)
[E7] linux: num=000000DA child=e7.linux.user.0 ok                set_tid_address (218)
[E7] linux: num=00000007 child=e7.linux.user.0 -> ENOSYS         poll (7)
[E7] linux: num=0000000E child=e7.linux.user.0 -> ENOSYS         rt_sigprocmask (14)
[E7] linux: num=000000C8 child=e7.linux.user.0 -> ENOSYS         tkill (200)
[E7] linux: num=0000000E child=e7.linux.user.0 -> ENOSYS         rt_sigprocmask (14)
[E7] linux: num=0000000E child=e7.linux.user.0 -> ENOSYS         rt_sigprocmask (14)
[E7] linux: num=0000000D child=e7.linux.user.0 -> ENOSYS         rt_sigaction (13)
[E7] linux: num=000000C8 child=e7.linux.user.0 -> ENOSYS         tkill (200)
[E7] linux: num=0000000E child=e7.linux.user.0 -> ENOSYS         rt_sigprocmask (14)
[FAULT] Ring-3 fault  cs=0x23  error=0x0  rip=0x000000000805260c  — killing process.
[PROC] PID 111 'e7.linux.user.0' exited (code=134).
```

Ten attributed traps — `rt_sigaction` (13) newly among them — and
`0x80525b0`, `pxor %xmm0,%xmm0`, NOW EXECUTES (with
`movaps %xmm0,0x10(%rsp)` behind it). The death moved 0x5C bytes to
`0x805260c`, which is `hlt`: the unconditional instruction after
`abort`'s final `rt_sigprocmask`, followed by `raise(SIGKILL)` and
`_Exit(127)`. `hlt` at CPL 3 is #UD with no error code — the same
handler line as before, a different instruction. And it is reachable
ONLY because nothing dies earlier: on a real system `abort`'s first
`raise(SIGABRT)` terminates the task, so the whole tail is dead code.
Here `tkill`/`rt_sigaction`/`rt_sigprocmask` all answered ENOSYS,
`raise` returned, and `abort` walked to its guard instruction. The
remaining wall was therefore exactly the signal seam this section
already named as the next increment, with a falsifiable shape — and the
shape was met. **Superseded since — see §10.13's step 2 and Appendix B:**
increment 10 answers all three, signal frames and delivery landed at
increments 26–35 (§10.16–§10.22), and the firstuser dies at its FIRST
`tkill` with **no `[FAULT]` line at all**, `exited (code=134)` being an
attribution rather than the fault path's fixed `process_exit(134)`
(`kernel/stubs.c`). (The log's second FAULT —
`rip=0x400000015067`, PID 104 — is `[irqtest] p4`'s own storm kill,
byte-for-byte present in `boot_cap.log` from before this increment:
pre-existing, not this gate's.)

Suite after the change: `run_all` 127 passed / 0 failed / 2
pre-existing skips in that run (the new host test among them; the glob
holds 142 `*_host_test.c` files today); personality guard
all clauses hold including Q1–Q4; smoke 61/61 in that run;
`script_conventions_check` 0 violations; `stack_frame_budget_check`
PASS at 234 files (238 today); `make x86-iso-e3` RC=0.

**Step 2's signal half — DONE, measured: `abort`'s first `raise(SIGABRT)`
now KILLS the task inside the delivering syscall, and the run ends with
no `[FAULT]` line at all.** The seam is a three-part split. The KERNEL
owns the byte crossing and nothing else: `linux_sig_copy_plan`
(`kernel/linux_abi.{h,c}`) plans `rt_sigaction`'s 32-byte `act` and
`rt_sigprocmask`'s 8-byte `set` out of the child through the same
read-only USER-bit walker the fd class's writes use, and refuses at the
FIRST trap — before any channel post — exactly three ways: a
`sigsetsize` other than 8 is `-EINVAL` (Linux's own answer to a width
the kernel-ABI sigset does not have), an `oldact`/`oldset` out-pointer
is `-ENOSYS` (§10.10's copy-IN gap, refused BY NAME rather than answered
0 — answering 0 would leave the caller's buffer full of stack garbage
it believes is an answer; increment 12 below retires this refusal —
the span is planned as a reply payload instead, measured), and a
non-canonical or max-crossing span is
`-EFAULT` (the bound checked on the WHOLE span, inclusive at
`LINUX_USER_ADDR_MAX`'s last byte). The dispatch
(`kernel/syscall_dispatch.c`) consumes the plan before its post, logs
the refusal by name, and merges the span into the forward; 13/14 are
classed `LSC_SIG` in the census table. The SIDECAR owns every semantic
decision (`user/sidecar/src/linux.rs`): a per-task `SigState` (tid,
mask, pending, dispositions); 13 records DFL/IGN only — a handler
install is ENOSYS by name before any mutation, because v1 has no signal
frames to deliver one on — with SIGKILL/SIGSTOP unchangeable (EINVAL,
Linux's own rule); 14 does the BLOCK/UNBLOCK/SETMASK arithmetic and then
a REVEAL pass over the pending set: a revealed IGN (or
ignore-by-default) signal is discarded — that IS its delivery — a
revealed default-terminate signal runs the kill RIGHT THERE with no
reply, which is exactly where musl's `raise()` dies on real Linux, and
a default-stop signal refuses the call before anything moves, not even
the mask; 200 matches the tid against the `set_tid_address` echo at u32
width (ESRCH otherwise — cross-task signals are never silently
re-targeted), treats sig 0 as the existence probe, pends a blocked
signal for the unblock arm above to deliver, and otherwise runs the
default action. Every kill converges on one answer, `Answer::SignalKill`,
whose service arm logs the number, reaps through exit_group's own path
(same name→pid liveness, same immediate teardown, same no-strand
refusal) and replies nothing — on real Linux the process dies inside
the delivering syscall and never returns to its caller.

Host teeth on both halves: `tests/linux_personality_host_test.c`, **98
checks green** — the plan's two named refusals, their precedence (width
before pointer), both EFAULT bounds including the inclusive-max
boundary, both lengths, and the total number space; and
`user/sidecar/src/linux.rs`'s unit tests, **11 green** —
`expected_req_len`'s twins (72+32 / 72+8 / 72 for a NULL act, tkill and
out-of-class), DFL and IGN recording, the handler-install refusal,
SIGKILL's EINVAL, all three mask operations, the full SIGABRT sequence
(block → tkill pends → 0 → unblock reveals → `SignalKill`), and the tid
mismatch answered ESRCH. Guard clause **R** (R1–R6) with teeth
**t76–t83**: the plan's EINVAL silenced, the dispatch's refusal return
deleted, the tkill arm renamed away, a default-terminate arm answering
success (the silent lie of the whole clause set), the handler-install
refusal answered 0, tkill's tid scope deleted, `rt_sigprocmask` out of
the class table, the plan's host-test section deleted. Smoke **69/69** in
that run.

The measurement — same E3 harness, `e3_multi_env_boot_check.sh` RC=0,
both of the boot's firstuser runs (the irqtest storm's kill of the
system POSIX restarts the instance; both runs are identical):

```
[E7] linux: num=0000009E child=e7.linux.user.0 ok                    arch_prctl (158)
[E7] linux: num=000000DA child=e7.linux.user.0 ok                    set_tid_address (218)
[E7] linux: num=00000007 child=e7.linux.user.0 -> ENOSYS             poll (7)
[E7] linux sig syscall 14 refused before post: oldact/oldset copy-back not landed (trigger: reply payload copy-IN)
[E7] linux: num=000000C8 child=e7.linux.user.0 sig default-action -> kill      tkill (200)
[PROC] PID 111 terminated.
[TORE] PID 111 teardown: 2 cap(s) dropped, 0 object(s) destroyed, 0 arena frame(s) returned, table 13 unbound
[TORE] address space 0x0000000013129000 destroyed: 148 frame(s) freed
```

Five lines and a reap — against the SSE run's ten traps, an ENOSYS wall
and a `[FAULT]` at `hlt`. The `oldset` refusal firing by name is the
seam refusing exactly what it cannot honestly serve, with its trigger
in the log (the reply payload's copy-IN); and the death is an
ATTRIBUTION (`terminated.`, frames returned to the partition), not the
fault path's `exited (code=134)` — the falsifiable gate this section
set, met at the first `tkill` with no `[FAULT]` line anywhere in the
firstuser's run. What remains ENOSYS in that run is `poll` (7) alone
(the line first annotated `munmap` here; corrected at increment 11
below — Linux's number 7 is poll, and munmap never fires in the run).
Suite: `run_all` 127 passed / 0 failed / 2 pre-existing skips in
that run;
personality guard held in that run (70 clauses); smoke 69/69 in that run;
`script_conventions_check` 0 violations; `stack_frame_budget_check`
PASS at 234 files (238 today); `make x86-iso-e3` RC=0; the sidecar crate's tests
11/11 in that run on the new suite.

**Step 2's poll coda — DONE, measured: the run's last ENOSYS ANSWER
retires, and the firstuser's first output crosses the fd class.** The
line this section had annotated `munmap (7)` is `poll` — Linux's
number 7, Rust std's `lang_start_internal` polling fds {0,1,2} with a
ZERO timeout before it installs any signal handler. The correction is
triangulated rather than asserted: the kernel's own class table carries
`{ 7, LSC_FD, 0 }, /* poll */` with munmap at 11; the census artifact
(`tools/linux_syscall_census.txt`) carries `7 poll 1` and
`11 munmap 7` — the annotation took the row's COUNT for the number —
and the same fixture traced under `qemu-x86_64 -strace` in WSL makes
`arch_prctl`, `set_tid_address`, `poll` its first three calls, the
run's `9E`/`DA`/`07` order exactly, while its first `munmap` comes
eighteen calls later, behind `mmap`s this shim has never answered.
**munmap (11) is never trapped in the firstuser's run at all**, so the
run's last ENOSYS could never have been its; §5.4's second half stays
the named gap it was, waiting for the anonymous-map increment.

The answer is now the whole call, not a refusal (increment 24 closes the
waiting half the coda used to name). A poll copies the caller's pollfd
array IN, scans it against the task's fd table and the console, and
copies the rewritten array back into the SAME span: a zero-timeout poll
is the snapshot the firstuser's std init calls (`poll(fds {0,1,2}, 0)`),
a ready descriptor answers at once with its POLLIN/POLLOUT/POLLNVAL
bits, and a timed poll PARKS the request until readiness or its own
deadline — a timeout answers zero revents, never an invented readiness.
POSIX's -1 parks with no deadline. The array is capped at
`LINUX_POLL_MAX_FDS` (16) so one call cannot grow either frame
unbounded; a NULL array with nfds > 0, a non-canonical span, or nfds
above the cap is a first-trap refusal. The SIDECAR owns readiness and
the wait; the KERNEL owns both copies. A blocking console read takes
the same shape: no buffered input parks the request (`Answer::ReadWait`)
until typed input or the console's close, instead of EAGAIN.

The deadline is real, not a spin: `SYS_SLS_NOW_NS` (329) exposes the
kernel's monotonic tick counter, a parked poll stores an absolute
deadline, and `linux::next_wait_ns` gives the entry loop the nearest
finite one so `Kernel::wait` wakes at that timeout. The clamp that
carries a write's count in the description is WRITE-only: poll's
`args[2]` is its timeout, and an unconditional clamp would answer a
5 s poll on the array's byte count (24 ms for the std probe's three
fds), not on its timeout.

Host teeth: `tests/linux_personality_host_test.c`'s poll section — both
crossings (in/out), nfds 0 as a pure sleep, the cap, the NULL array, the
span crossing the user max, and the reply shape — and
`user/sidecar/src/linux.rs`'s unit tests, **27 green** (the waiting
tests: park without readiness, serve on input, a real deadline,
POLLNVAL, ignored negative fds, a pure sleep, and the events-mask /
revents split). Guard clauses **S, S1–S4** with teeth **t84–t89 and
t121–t122**: the array plan neutered, the write clamp eating poll's
timeout, the sidecar arm renamed away, the wait answered 0 immediately,
a blocking read back to EAGAIN, an expiry that never fires, the entry
loop's deadline dropped, and the host test's reply plan deleted.

The measurement — same E3 harness, `e3_multi_env_boot_check.sh` RC=0,
both of the boot's firstuser runs identical:

```
[E7] linux: num=0000009E child=e7.linux.user.0 ok                    arch_prctl (158)
[E7] linux: num=000000DA child=e7.linux.user.0 ok                    set_tid_address (218)
[E7] linux: num=00000007 child=e7.linux.user.0 ok                    poll (7)
[E7] linux sig syscall 13 refused before post: oldact/oldset copy-back not landed (trigger: reply payload copy-IN)
[E7] linux: num=00000001 child=e7.linux.user.0 write ok              write(1) — the run's first output
[E7] linux sig syscall 14 refused before post: oldact/oldset copy-back not landed (trigger: reply payload copy-IN)
[E7] linux: num=000000C8 child=e7.linux.user.0 sig default-action -> kill      tkill (200)
[PROC] PID 111 terminated.
```

**The run now goes further than it ever has, and what stops it has a
name.** With `poll` answered, std's init walks past its own SIGPIPE
setup refusal and the task WRITES — the fd class performs the bytes
(`write ok`), and the payload drained onto the serial is Rust's own
verdict about the remaining wall:

```
fatal runtime error: assertion failed: signal(libc::SIGPIPE, handler) != libc::SIG_ERR, aborting
```

`signal(SIGPIPE, …)` is `rt_sigaction` (13) with an `oldact`
out-pointer; the copy-IN gap refuses it by name, `SIG_ERR` comes back,
the assert fires, `abort` runs — and `raise(SIGABRT)` meets the same
gap at 14 before the kill lands at the first `tkill`, attribution
unchanged. **Zero sidecar ENOSYS answers remain in the run**: every
ENOSYS the task still sees is a first-trap refusal printed beside its
trigger, and both triggers are one sentence — §10.10's copy-IN gap,
whose landing (step 3's `linux_user_copy_in` and the reply payload) is
now the single MEASURED wall between this run and the workload's own
code. Suite: `run_all` 127 passed / 0 failed / 2 pre-existing skips in
that run;
personality guard held in that run (74 clauses); smoke 75/75 in that run;
`script_conventions_check` 0 violations; `stack_frame_budget_check`
PASS at 234 files (238 today); `make x86-iso-e3` RC=0; the sidecar crate's tests
green in that run (12 of them `linux::tests`).

**Step 3's reply payload — DONE, measured: the oldact/oldset refusals
retire, and the SIGPIPE assert is gone from the run.** The copy-IN
lands as the contracts above name it, split the same way the OUT
direction was: the FIRST trap validates and stages, the DELIVER copies
within the stage, the SIDECAR decides the bytes.

The kernel's three pieces (`kernel/linux_abi.{h,c}`):
`linux_fd_reply_plan` is the write plan's mirror over the IN
direction — per copy-IN number it turns a non-NULL out-pointer into a
(dst, clamp) span (32 for rt_sigaction, 8 for rt_sigprocmask; NULL
plans nothing, because nothing is owed back) and refuses a
non-canonical or max-crossing span `-EFAULT` at the first trap, before
any post; `linux_user_copy_in` is copy_out's mirror over the same
four-level walk, STRICTER where it must be — present, USER **and
writable** at every level (the sidecar must never launder a write
through a page the child could not have written), in two phases
(validate the WHOLE span, then write), so a refusal anywhere mutates
NOTHING; and `linux_reply_shape_ok` keeps header, payload and rax one
truth — a count-truth number (read, whose ret IS the count) must echo
n, the sig numbers must answer 0, and a ret the number contradicts is
`-EPROTO` before anything is copied. The sig plan's out-pointer ENOSYS
is gone with it (guard R1 rewritten: two refusals AND the ENOSYS's
absence).

The STAGED DESTINATION (`kernel/process.h`, beside `fs_base_stage`):
`reply_stage_{num, va, len, valid}` is the contract's value-shaped
path — `park_req` cannot carry it (§10.7), so its lifecycle is the
four places where a stale one would aim a sidecar payload at a reused
slot's successor: cleared at the TOP of every first-trap block,
STAGED immediately before the arm (after every other first-trap
refusal has had its say), CONSUMED at the deliver (read into locals
and cleared before any branch, and only when the stage's num is this
request's), and cleared at slot reuse beside the other stages.

The deliver (`kernel/chan.c`) accepts exactly the contract's three
shapes, over a per-frame `72 + FD_PAYLOAD_CAP` buffer (an exactly-72
buffer would make a payload reply `CAP_ERR_BUFSZ` forever under the
no-loss rule — a wedge, not an error; the ~1 KiB frame is
`stack_frame_budget_check`'s to measure, and a STATIC buffer is
deliberately not the fallback — SMP delivers concurrently, each on its
own resume frame): **1.** 72 bytes — the plain reply, unchanged,
EXCEPT that a success (status 0) on a request that staged an owed
payload is refused `-EPROTO` — answering 0 while the caller's
out-pointer keeps stack garbage is the silent lie this seam exists to
prevent, and an errno reply (which owes no payload) passes untouched.
**2.** 72+n — the stage must belong to this request, n within the
staged clamp, the header echoing this num with status 0 and a
shape-legal ret: then apply, then copy n bytes in through the
two-phase walk, then rax (0 for the sig numbers, n for read when it
lands). **3.** anything else `-CAP_ERR_PROTO`: payload on a number
with no reply plan, n beyond the clamp, payload on an errno reply, a
contradicting ret, a missed echo. A copy refusal is `-EFAULT` with
apply's value discarded — two-phase means nothing was written, and the
task hears the truth about its own pointer.

The sidecar's twin (`user/sidecar/src/linux.rs`): a new
`Answer::ReplyBytes(ret, len, bytes)` beside `Reply`, and its bound
lives in `service()` — a payload answer goes out only when the
FORWARDED out-pointer asked for one and len equals that number's
clamp, else it is re-sent as num=0 → the kernel's echo refuses
`-EPROTO` (neither end load-bearing alone — the same posture as
every seam here). The 13 arm answers a QUERY (act NULL, oldact set)
and a SUCCESS with the OLD disposition captured BEFORE any mutation;
the 14 arm likewise carries the mask as it WAS; every refusal arm
(EINVAL, handler-install ENOSYS, stop-reveal ENOSYS) stays a plain
72-byte errno reply — an errno owes no payload, which is the
deliver's shape-1 rule on the other end. The bytes themselves are the
truth of what this state records: handler word (DFL 0 / IGN 1),
everything else ZERO — sa_flags/sa_restorer/sa_mask were never stored,
and zero IS that fact rather than a default invented for the reply.

Teeth: host test **131 checks** in that run (+26: the reply plan's branches, the
two-phase copy's bytes-unchanged refusals — read-only leaf, read-only
mid-level, supervisor, absent, huge, and the cross-page case where the
SECOND page refuses so the FIRST must be untouched — and the
ret-shape rule both ways); guard clause **set T** (T, T1–T6) with
**R1 rewritten** (the sig plan's two refusals plus the retired
ENOSYS's absence) and teeth **t90–t99**: the plan's refusal deleted,
the stage never staged, the consume deleted, the slot-reuse clear
deleted, the clamp dropped from the shape gate, the writable check
deleted, the sidecar bound inverted, the payload never sent, the
host-test section deleted, and the retired ENOSYS re-added. Smoke
**85/85** in that run; the sidecar crate's `linux::` tests **12/12** in that
run (41 `#[test]` functions in `linux.rs` today; the oldact
and oldset twins rewritten to their payload shapes, the query branch,
and the capture-before-mutation case).

The measurement — E3 harness OK (`e3_multi_env_boot_check.sh`, both
tenant environments, done-marker seen), firstuser's run:

```
[E7] linux: num=0000009E child=e7.linux.user.0 ok                    arch_prctl (158)
[E7] linux: num=000000DA child=e7.linux.user.0 ok                    set_tid_address (218)
[E7] linux: num=00000007 child=e7.linux.user.0 ok                    poll (7)
[E7] linux: num=0000000D child=e7.linux.user.0 ok + payload          rt_sigaction (13) — signal(SIGPIPE, …) with oldact
[E7] linux: num=0000000D child=e7.linux.user.0 ok + payload          rt_sigaction (13) — the second install
[E7] linux: num=0000000E child=e7.linux.user.0 ok                    rt_sigprocmask (14)
[FAULT] Ring-3 #PF  error=0x5  addr=0x0000000000000091  rip=0x0000000008054bdf  rdi=0x00000000131c15d8 — killing process.
[PROC] PID 111 'e7.linux.user.0' exited (code=139).
```

**The SIGPIPE assert retires, and the run's new wall has a name.**
Counts over the whole log: zero `oldact/oldset copy-back` refusal
lines, zero `fatal runtime error` / `SIG_ERR`, and zero ENOSYS
answers for this child — six trap lines, every one `ok` (two with
payload). `signal()` now gets the old disposition back (SIG_DFL 0, not
SIG_ERR), the assert passes, and Rust std's init walks PAST the place
that ended increment 11's run. What stops the run next is a `#PF`
on a near-NULL field (`addr=0x91`) at `rip=0x8054bdf` — the same
image whose entry the spawn logged (`0x800ab76`), so the rip is this
child's own code — with attribution as a fault: `exited (code=139)`,
not abort's tail. Which symbol holds that NULL+0x91 field, and which
init step dereferences it, was the next increment's first diagnosis
question (the run hands it the rip) — ANSWERED at increment 13
(below): `__libc_sigaction+0x8b`, reading `act->sa_flags` through
`r8`, returned as kernel scratch by the round trip. What THIS
increment owns is the seam behind it: 13/14 answer, payload crosses,
refusals by name are nothing left in the run.

**Suite for this increment.** `run_all` 127 passed / 0 failed / 2
pre-existing skips in that run; personality guard held in that run (81
clauses); smoke **85/85** in that run; host test **131/131** in that run;
`stack_frame_budget_check` PASS at 234 files (238 today);
`sidecar_stamp_check` PASS (archives repacked from these
sources); `script_conventions_check` 0 violations; `make x86-iso-e3`
RC=0; the sidecar crate's tests 12/12 in that run; and `tests/run_checks.sh`
**45 PASS / 1 FAIL / 7 SKIP** in that run (75 `*_check.sh` guards
exist today). The one FAIL is
`linux_abi_census_check.sh` — environmental and pre-existing this
increment, exactly as increment 11 recorded it: the census pins the
Oct-17 aerobackup artifact's sha256, that binary was rebuilt Oct 19,
and the refresh (`tools/linux_syscall_census.sh --run`) needs `strace`,
which this host does not have — the census ROWS are the same trace and
unchanged. The seven SKIPs are the runtime cluster guards (including
`webapp_served_check`) that need a live kernel a build host does not
run. Every other guard in the set — `e3_multi_env_boot_check`,
`linux_personality_check` (clause set T), `stack_frame_budget_check`,
`sidecar_stamp_check`, `unified_boot_check`, `kernel_image_end_check`,
`script_conventions_check` — is green in that same run.

**What this increment is NOT.** `read`'s ARM — the file class's
copy-IN perform — was still step 4 here: the machinery it needed (the
reply plan, the two-phase copy, the count-truth ret rule) landed and was
host-tested in this increment, but no fd number staged a payload yet, and
the path class (`open`/`stat`/`unlink`/…) rode the OUT direction's plan as
step 4's bridge. **Superseded since — see §10.13's step 4 and Appendix B:**
increments 17–18 (`4fbe386`, `baf0469`) landed the path class and `read`'s
arm. A user HANDLER was still refused ENOSYS by name here —
this increment writes the old disposition BACK, it does not create
signal frames (§10.13 step 2's rule stands); the frames landed at
increment 26 and delivery at 27–35 (§10.16–§10.22). The waiting half of the
input class has since landed with increments 23–24: a read with no buffered
input parks, and a timed poll parks against readiness with a real deadline
(clause S).
And the payload bound is exact — the deliver's clamp and service()'s
`len != want` arm refuse every size a first trap did not allow;
`FD_PAYLOAD_CAP`'s widening (read's count) was step 4's decision to
make with both recv buffers, never a quiet edit.

**Step 4's first diagnosis question — ANSWERED, and the wall it named
is down (increment 13): the round trip preserves the caller-saved
registers.**

The diagnosis, exactly as the run handed it over. `rip=0x8054bdf`
resolves through the spawn's own entry (`0x800ab76` —
`aerobackup.musl.elf`'s ELF entry point, matched to the digit) to
`__libc_sigaction+0x8b` in the image, and the instruction there is
`mov 0x88(%r8),%eax` — a field read through `%r8`. `%r8` was loaded
from `%rsi` (the `act` pointer) at function entry (`0x8054b6e`) over a
read that SUCCEEDED; the only event between that load and the fault
is the unmask `rt_sigprocmask` at `0x8054bd3`. The fault address is
`r8+0x88`: **0x90 on one boot, 0x91 on the next** — two boots, two
 garbage `r8`s, the same lesson increment 4's fixture learned at
`0x16`/`0x10` — and `rdi=0x131c15d8` at the fault, where two blocks
earlier sat `mov $1,%edi`, proves the clobber is not one register but
the whole caller-saved set: **nothing on the return path restores
them**, so ring-3 comes back from every syscall holding whatever the
kernel last left there.

That is the stub's own documented contract ("Caller-saved regs … NOT
preserved"), and for the kernel's SLS consumers it is legal — every
in-repo inline asm lists them as clobbers, and `sls.h` says so. For a
Linux binary it is a broken promise: `syscall` changes only rax
(result), rcx and r11, and musl's inline asm declares exactly `rcx`
and `r11`, so `__libc_sigaction` keeping `act` live in `%r8` across
its unmask call is a CORRECT reading of the ABI this shim advertises.
Increment 4 worked around it inside the FIXTURE (its address rides
r15 now); the designated first user cannot be worked around — so the
round trip is fixed, at the four places a register could leak:

- **capture** (`kernel/process.c`): `proc_capture_entry_regs` now
  snapshots `linux_args[6]` — the entry stub's `[gs:0x50..0x80)`
  block — into `park_ctx` beside the pushed set. The fields live at
  byte offsets **72..112** of `CapParkCtx` (`kernel/process.h`,
  `p[9..14]`).
- **both resumes re-stamp**: `cap_recv_resume` and
  `cap_sysret_resume` write the six back into the per-CPU block from
  `park_ctx` before the re-run and before the jump into the return
  path — neither runs the entry stub, so without this the block holds
  the LAST entry's values, possibly another task's on a shared core.
  The same re-stamp fixes the latent half: the resume re-run's own
  `proc_read_linux_args()` was reading that stale block.
- **restore** (`arch/x86/syscall.asm`): `syscall_return_path` loads
  all six from the block between the pops and the `swapgs` — and
  never touches `rax`, the syscall's result (pinned both ways).
- **layout pinned**: the cap_create host test asserts `user_rsp`@64,
  `linux_args`@72, the last register @112 and the 120-byte total, so
  the resume asm's `72(%1)…112(%1)` reads are a host test rather than
  a fault address.

One build lesson worth its own line: the first version gave the
capture **15 `"=r"` outputs**, impossible at `-O0` where a fixed
`rbp` leaves 14 registers — the -O2 kernel build was green while the
three host tests that `#include process.c` went red with "operand has
impossible constraints". The argument half now reads through one
scratch register into memory outputs. The host suite caught its own
first attempt, which is exactly what the suite is for.

Teeth: guard clause set **U** (U, U1–U5), **81 → 87 clauses** — the
six restores by register and offset, the return block's `rax`
untouched, the capture's snapshot, the two-by-two re-stamp counts,
the struct field, the host pins; smoke **85 → 91** (t100–t105:
restore deleted, capture read deleted, re-stamp load deleted, struct
field dropped, layout pins deleted, a restore written through `rax`);
the cap_create host test **407 checks in that run** (+4, the P1 layout pins);
`stack_frame_budget_check` **PASS at 234 files (238 today)**.

The measurement — E3 harness RC=0 (`e3_multi_env_boot_check.sh`, both
tenant environments, done-marker seen), the firstuser's run on the
final binaries — every line after `rt_sigprocmask` is new ground past
the old wall:

```
[E7] linux: num=0000009E child=e7.linux.user.0 ok                    arch_prctl (158)
[E7] linux: num=000000DA child=e7.linux.user.0 ok                    set_tid_address (218)
[E7] linux: num=00000007 child=e7.linux.user.0 ok                    poll (7)
[E7] linux: num=0000000D child=e7.linux.user.0 ok + payload          rt_sigaction — signal(), oldact back
[E7] linux: num=0000000D child=e7.linux.user.0 ok + payload          rt_sigaction — the second install
[E7] linux: num=0000000E child=e7.linux.user.0 ok                    rt_sigprocmask
[E7] linux: num=0000000D child=e7.linux.user.0 -> ENOSYS             a REAL handler install — refused by name (step 2's rule)
[E7] linux: num=0000000D child=e7.linux.user.0 ok + payload          rt_sigaction
[E7] linux: num=0000000D child=e7.linux.user.0 -> ENOSYS             refused by name
[E7] linux: num=0000000C child=e7.linux.user.0 ok                    brk (12) — increment 6's heap arm  ×2
[E7] linux mprotect prot=0x6 refused before post: write+execute is refused by the shim (§5.4)  ×2
[E7] linux: num=00000009 child=e7.linux.user.0 -> ENOSYS             mmap (9) — §10.10's anonymous-map gap, by name  ×2
[E7] linux: num=00000001 child=e7.linux.user.0 write ok              ×4
[E7] linux: num=0000000E child=e7.linux.user.0 ok + payload          rt_sigprocmask carrying the mask as it WAS
[E7] linux: num=000000C8 child=e7.linux.user.0 ok                    tkill (200) — the signal PENDS (clause R5)
[E7] linux: num=0000000E child=e7.linux.user.0 sig default-action -> kill
[PROC] PID 111 terminated.
```

**Zero `0x8054bdf`, zero `fatal runtime error`, zero oldact
refusals, and no `[FAULT]` for this child at all** — the workload's
death is a SIGNAL death, not a fault: a pended signal's default
action fires at the unblock arm, inside the delivering syscall —
exactly where R4/R5 converge ("where real Linux dies") — reaped as
`terminated`, not `exited (code=139)`. Why the DEFAULT still applies
is named by the two `-> ENOSYS` lines: the handler installs were
refused by name (step 2's rule — no signal frames yet), so the
disposition never moved. Two more walls are named in the same trace:
`mmap`(9) refused by name twice (§10.10/§10.11's anonymous-map gap,
now VISIBLE in the run rather than predicted from it).

**The killing signal is NAMED (increment 14): `sig=6` — SIGABRT.**
The log carries the number on BOTH of its lines now — `tkill`'s ok
prints the sig it was asked for, and the kill line prints the signal
it is delivering, carried on `Answer::SignalKill(u64)` itself so the
line proves the number instead of the arithmetic implying it (the
same rule that put `child=` on every refusal — a count that fits
three children is not a line that proves one). Measured on the final
binaries, E3 harness RC=0:

```
[E7] linux: num=0000000E child=e7.linux.user.0 ok + payload     rt_sigprocmask, the mask as it WAS
[E7] linux: num=000000C8 child=e7.linux.user.0 ok sig=6         tkill(6) = raise(SIGABRT), blocked → PENDS
[E7] linux: num=0000000E child=e7.linux.user.0 sig=6 default-action -> kill
[PROC] PID 111 terminated.
```

The flow is exactly the one `raise_flow_block_tkill_unblock_kills`
drives host-side: musl's raise() blocks SIGABRT, `tkill` pends it,
the restore unmasks, and the unblock arm's reveal runs the default
action INSIDE `rt_sigprocmask` — the number on the line is what
turns "a signal killed it" into "SIGABRT's default action, delivered
at the unblock". Why abort() at all: zero `fatal runtime error`,
zero panic lines — and the refusals immediately before it are the
two `mmap`(9) ENOSYS answers, so the candidate reading is Rust's
alloc-failure → `abort()` → `raise(SIGABRT)` (named as a READING,
not a measurement: proving it is the next instrumentation question,
and the fix for it either way is §10.10's anonymous-map gap or the
handler class that would have caught SIGABRT — both already scoped).
*(PROVEN at increment 15, below — every link of that reading now
sits on a child-tagged line.)*

**On purpose, no behavior changed.** Every arm's answers are
byte-identical — only the LOG grew teeth (the two numbers, an
`Answer` payload and a no-alloc digit loop). The `fmt_sig_line`
composer puts `sig=` at the FRONT of every line it
makes so `enosys_log`'s 72-byte cap can never truncate the number
that identifies the signal; `R7` pins both call sites and tooth
t106 hardcodes zero in each (the exact regression: a line that
prints `sig=0` forever reads as an identity).

**Suite for this increment.** guard all **88 clauses** held in that run (R4's
greps track the new variant shapes, R7 new); smoke **92/92** in that run (t106;
t79's sed updated so its mutation still lands); the sidecar crate's
`linux::` tests **12/12** in that run (the two `SignalKill(6)` pins);
`make selfhost-bootimage` and `make x86-iso-e3` RC=0 (user/ changed,
archives repacked); E3 harness OK on the final binaries;
`tests/run_checks.sh` **45 PASS / 1 FAIL / 7 SKIP** in that run (the same
environmental census FAIL and cluster SKIPs, `script_conventions`
and `sidecar_stamp` green inside it).`run_all` was not re-run — this increment changes no C — last green at
127/0/2 in increment 13.

**The abort reading is PROVEN (increment 15): every link sits on a
child-tagged line.** The instrument exists because of what increment
14's evidence could NOT say: console output drains as ONE merged
stream in FLUSH order, so `memory allocation of 24 bytes failed` in
the drain belonged to any child of the environment, and the mmap
refusals were bare numbers with no request behind them. Two lines
grew teeth: a write now carries `len=` plus a 24-byte excerpt of the
child's own bytes (printable as-is, everything else as `.` — a short
line's first words identify it, and no control byte can break the
log line), and an mmap refusal carries the request it refused
(`len`/`prot`/`flags`). Measured — both boots identical, E3 harness
RC=0:

```
[E7] linux: num=00000009 child=e7.linux.user.0 -> ENOSYS mmap(len=4096, prot=0, flags=50)
[E7] linux: num=00000009 child=e7.linux.user.0 -> ENOSYS mmap(len=4096, prot=3, flags=34)
[E7] linux: num=00000001 child=e7.linux.user.0 write ok len=21 |memory allocation of |
[E7] linux: num=00000001 child=e7.linux.user.0 write ok len=2 |24|
[E7] linux: num=00000001 child=e7.linux.user.0 write ok len=14 | bytes failed.|
[E7] linux: num=00000001 child=e7.linux.user.0 write ok len=78 |note: run with `RUST_BAC|
[E7] linux: num=000000C8 child=e7.linux.user.0 ok sig=6
[E7] linux: num=0000000E child=e7.linux.user.0 sig=6 default-action -> kill
[PROC] PID 111 terminated.
```

**The chain, link by link.** Two mmap requests from the FIRSTUSER —
`prot=0 flags=50` (0x32 = FIXED|ANON|PRIVATE: a guard page) and
`prot=3 flags=34` (0x22 = ANON|PRIVATE: the RW arena) — refused by
name (§10.10's gap), so the allocator has no arena to grow into; the
SAME child's very next output, in three writes, is Rust's own
`memory allocation of 24 bytes failed` plus its backtrace note — the
workload's OWN bytes, on its OWN lines, immediately after its own
refusals — and then `tkill(6)`: `abort()` → `raise(SIGABRT)` →
blocked → pending → the unblock arm delivers SIGABRT's default
action → `terminated`. Refused, reported by the victim itself,
raised, delivered, reaped — five links, five lines, one child.

**What this increment is NOT.** The excerpt is 24 bytes — enough to
identify a line, not a transcript; longer output is still read in
the drain (now cross-checkable against the attributed heads). The
instrument logs the syscall, not its CALLER: "mallocng's arena
pair" is read from the request shape (guard + RW arena), not from a
stack the shim cannot see — the proven links are the ones above.
And no behavior changed: same answers, same bytes, only the two
lines richer — clause **R8** (89 total) pins both halves and tooth
t107 strips them (excerpt clamped to zero, request dropped from the
refusal).

**Suite for this increment.** guard **89 clauses** in that run; smoke
**93/93** in that run; the sidecar crate's `linux::` tests **12/12** in
that run; `selfhost-bootimage` and `x86-iso-e3` RC=0 (user/ changed,
archives repacked); E3 harness
OK on the final binaries (the trace above); `tests/run_checks.sh`
**45 PASS / 1 FAIL / 7 SKIP** in that run — the environmental census
FAIL and
the cluster SKIPs, every boot guard green inside it (personality at
its 89 clauses, E3, stamps, conventions, frame budget, unified
boot).

**What this increment is NOT.** No signal frames at this increment: a
user handler was still refused ENOSYS by name, and this increment changes
no arm — it makes the registers SURVIVE, which is why the run could reach
its own handler code and be refused there honestly. **Superseded since —
see §10.16–§10.22:** the frame landed at increment 26, delivery at 27,
and §10.19's live run is a handler executing in ring 3. The in-repo SLS asm
clobber lists are untouched — they remain the correct declaration of
the mid-syscall window. `rax`/`rcx`/`r11` are unchanged by design
(the Linux rule itself). The `syscall_regs[8]` offsets stay frozen;
the argument block is the sibling §3.4 always said it was. The park
posture (one dead frame per park), the E3 gates and the frame budget
are untouched.

**Suite for this increment.** `run_all` 127 passed / 0 failed / 2
pre-existing skips (the three tests that `#include process.c` back to
green under the constraint fix); personality guard held in that run (87 clauses);
smoke **91/91** in that run; the cap_create host test
**407 checks in that run** (+4);
`stack_frame_budget_check` PASS at 234 files (238 today);
`sidecar_stamp_check` PASS
(archives repacked — `sls.h` is in the pack's source set);
`script_conventions_check` 0 violations; `make selfhost-bootimage`
and `make x86-iso-e3` RC=0; the E3 harness OK on the final binaries;
and `tests/run_checks.sh` **45 PASS / 1 FAIL / 7 SKIP** in that run — the one
FAIL being the environmental `linux_abi_census_check` staleness that
increments 11 and 12 both recorded (the census pins the Oct-17
aerobackup artifact's sha256, that binary was rebuilt Oct 19, and the
refresh needs `strace` this host does not have), the seven SKIPs the
runtime cluster guards. Two earlier reds were this host's transient
OOM under a build running alongside — the smoke's t16/t17 seed copies
beside `make`, and those three `process.c` compiles beside parallel
qemu+gcc — green on rerun with the machine's RAM to themselves.

**On the 87-clause figure.** It is this increment's own run, not a total
later than the 88 and 89 records above it: the guard only grows, and
87 clauses with smoke 91/91 is the set-U increment's pair (81 → 87
clauses, smoke 85 → 91), listed here after the two later increments.
History cannot check it either way — increments 1–16 land in one
commit, so no revision of `tests/linux_personality_check.sh` holds 87
clauses to count.

**The anonymous-map gap closes (increment 16).** §10.10's last
anonymous wall: the two `mmap` requests that killed the firstuser's
allocator are ANSWERED, from the same budget span brk lives in, at
both ends, with neither end load-bearing alone. The contract, before
the mechanism — exactly where brk's was (§5.4):

- **Anonymous + private only.** `MAP_ANONYMOUS|MAP_PRIVATE` required;
  file-backed, shared, and unknown flag bits are refused by name at
  BOTH ends (the census's own discipline: a shape the shim does not
  serve says its name on the answer line). `MAP_FIXED` is honored;
  `MAP_NORESERVE` and `MAP_STACK` are accepted and ignored — both are
  documented no-op hints on x86-64, so ignoring them IS Linux's
  behavior, not a shortcut.
- **W|X is refused EPERM** at the first trap — mprotect's own §5.4
  rule over a prot word, twin at both ends. `PROT_EXEC` alone is
  refused ENOSYS by name: executable anonymous memory is its own
  increment and no measured shape needs it.
- **The span is the truth, twice.** A `MAP_FIXED` address outside the
  stamped span `[heap_base, heap_base+mem_bytes)` is refused ENOMEM at
  the first trap — the budget shape §5.4 names — and a non-FIXED
  address is picked by the sidecar's ledger, a cursor descending
  from the span's top, whose grant the kernel's verdict re-checks
  against its OWN cursors at the reply: a forged or drifted grant
  maps nothing and answers ENOMEM.
- **Two cursors, both ends.** `MemBrk` grows `mtop` beside `cur`;
  the descriptor grows `linux_mmap_top` beside `linux_brk_cur`. brk's
  ceiling is `min(heap_limit, mtop)` at both ends: an arena a mmap
  granted is a page a brk growth may never map over (a re-map leaks
  the frame and zeros live bytes), and a non-FIXED mmap may never
  land under the break.
- **MAP_FIXED replaces; PROT_NONE maps no frames.** The measured
  guard — `mmap(base, 4096, PROT_NONE, FIXED|ANON|PRIVATE)` landing
  on the page brk already mapped — is Linux's own semantics: the old
  page's frame returns to the partition, the new protection is
  installed, and — the one place in this tree where a replaced
  translation WAS present and ring-3 HAS run on it — `invlpg` for
  every touched page. A PROT_NONE mapping consumes no frames and
  every access faults; that is PROT_NONE's whole observable
  contract. A granted anonymous map is zero-filled: partition-
  charged frames, RW-NX or read-only, mapped eagerly — no demand
  paging anywhere, so nothing lazy can be wrong.
- **A failed FIXED replace leaves a hole, as Linux does.** If frame
  exhaustion unwinds a granted FIXED map midway, the pages already
  replaced stay replaced and already-mapped pages are returned to
  the partition: the reply is `-ENOMEM` either way. That is the
  honest failure shape — the kernel does not keep a shadow of the
  mappings it destroyed.

**What this increment is NOT.** `munmap` stayed refused by name here —
frames returned through the partition at the task's teardown
(the mechanism §10.11 already measured for brk) and unmapping
through the channel was its own seam. **Superseded since — see §10.13:**
increment 25 answers `munmap` (11) through the same first-trap/verdict
discipline, freeing every present USER leaf back to the partition
(`evidence/e7_munmap_live.log`). File-backed and shared
mappings are still the file class's own half of the path plan.
`mprotect`'s real permission changes stayed ENOSYS by name here — the PTE
rewrite is the sidecar-invisible half this increment deliberately
did not widen; **Superseded since — see §10.15:** soft-protected pages
landed with their own live check (`evidence/e7_firstuser_guard_live.log`).
The cursor-vs-FIXED overlap resolves the way Linux
itself resolves it — last map wins — and only when the span is
nearly consumed; the exhaustion case is the budget refusal either
way. Executable anonymous memory and `PROT_GROWSDOWN`-class bits were
untouched here, and the time seam, the handler class, threads and the
path plan have since landed (§10.14 increment 19, §10.16–§10.22,
§10.31/§10.32, increments 17–18).

Clause set **V** with teeth **t108+** in
`tests/linux_personality_check.sh`/`_smoke.sh`: the first-trap
refusals (W|X, flag allowlist, the FIXED span bound), the stage
carrying the whole request, the verdict's two cursor re-checks, the
replace path's frame return and `invlpg`, and the fixture's
E7MEM-MMAP block with its markers asserted ABSENT.

**Measured — both boots identical, E3 harness RC=0.** The probe's
whole map block, link by link on its own lines:

```
[E7] linux: num=00000001 child=e7.linux.probe.0 write ok len=13 |E7MEM-BRK-OK.|
[E7] linux: num=00000009 child=e7.linux.probe.0 ok mmap -> 0x0000400000015000
[E7] linux: num=00000001 child=e7.linux.probe.0 write ok len=14 |E7MEM-MMAP-OK.|
[E7] linux: num=00000009 child=e7.linux.probe.0 ok mmap -> 0x0000400000006000
[E7] linux mmap addr=0x0 len=4096 prot=6 flags=0x22 refused before post: write+execute is refused (§5.4)
[E7] linux: num=00000009 child=e7.linux.probe.0 -> ENOMEM mmap(len=1048576, prot=3, flags=34)
```

The arena (5h) lands at the span's TOP page — the cursor's own pick,
aligned and inside the 64 KiB span; the page reads zero and carries
`E7MEM-MMAP-OK` (14 bytes) out through increment 5's seam FROM THE
MAPPED PAGE, the brk twin; the guard (5j) echoes the heap base
`0x…06000` EXACTLY (FIXED replaces the brk heap's first page, moves no
cursor); the W|X twin (5k) is refused -EPERM at the FIRST TRAP with
the request on the line; the 1 MiB ask (5l) — 16x the span — answers
-ENOMEM with the request on its refusal line. **Markers 399–403:
zero occurrences.**

The firstuser — the measurement this increment exists for:

```
[E7] linux: num=00000009 child=e7.linux.user.0 ok mmap -> 0x00004000000ab000
[E7] linux: num=00000009 child=e7.linux.user.0 ok mmap -> 0x00004000000ea000
[E7] linux: num=0000000B child=e7.linux.user.0 -> ENOSYS
[E7] linux: num=00000009 child=e7.linux.user.0 ok mmap -> 0x00004000000e9000
[E7] linux: num=00000009 child=e7.linux.user.0 ok mmap -> 0x00004000000e8000
[E7] linux: num=00000001 child=e7.linux.user.0 write ok len=64 |[backup] Copying sls_sto|
[E7] linux: num=00000004 child=e7.linux.user.0 -> ENOSYS
[E7] linux: num=00000001 child=e7.linux.user.0 write ok len=17 |[backup] FAILED: |
[E7] linux: num=00000001 child=e7.linux.user.0 write ok len=15 |sls_storage.img|
[E7] linux: num=00000001 child=e7.linux.user.0 write ok len=65 | not found (run from the|
[E7] linux: num=00000001 child=e7.linux.user.0 write ok len=1 |.|
[E7] linux: num=0000000B child=e7.linux.user.0 -> ENOSYS
[E7] linux: num=0000000B child=e7.linux.user.0 -> ENOSYS
[E7] linux: num=000000E7 child=e7.linux.user.0 exit_group
[PROC] PID 111 terminated.
```

**The allocator crossed mmap — and the workload ran.** The guard
page lands on the heap base (`0xab000`, echoed exactly), three RW
arenas descend the cursor (`0xea000` → `0xe9000` → `0xe8000`, never
re-handing a range), `munmap` refuses by name (frames still return
through the partition at teardown), and then — for the FIRST time in
any measured run — the program's own `main` executes: aerobackup
copies its header to the console, fails honestly on the storage image
that does not exist in the guest (`stat` refused by name on the line
above it), and calls `exit_group`. No `[FAULT]`, no `tkill(6)`, no
`memory allocation of 24 bytes failed`: increment 15's abort chain is
replaced by the workload's own real behavior, and the run's every
remaining wall is a NAME on a line (`munmap`(11), `stat`(4),
handler installs (13)) rather than a crash.

**Two bugs the instrument caught on the way — each read off its own
line, none inferred.** (1) The fixture's first draft put mmap's
flags in `%rcx`; `syscall` itself clobbers rcx, so the kernel
captured `flags=0x0` — the refusal line printed the request
(`addr=0x0 len=4096 prot=3 flags=0x0 refused before post: shape not
served`) and named the bug at boot: the psABI's fourth syscall
argument is `%r10`, the fixture is fixed, and the header now says so
where the next fixture will read it. (2) The mmap apply's `else if`
was first chained one brace too deep — inside the brk verdict's
`map-pages` arm — where it COMPILES and is unreachable for
`LINUX_MMAP`: the arena grant returned an address with nothing
mapped and the first write faulted (`#PF error=0x6 addr=0x…ea000
rip=0x8053af1` — `mov %rbp,(%rsi)`, musl linking its fresh arena).
The compiler cannot catch that class (both forms are valid C), so
V2 now pins the else's LEVEL as a whole line and tooth t120
reproduces the mis-hang.

**Suite for this increment.** guard **98 clauses** in that run (V, 9 new);
smoke **106/106** in that run (t108–t120); the sidecar crate's `linux::` tests
**17/17** in that run (+5: the cursor's descent, the FIXED echo, the word-shape
ladder, both cursors against each other, the hex instrument);
`linux_personality_host_test` **161 checks** in that run (+56: the ladder's
totality, every forged-grant arm of the verdict, the brk cap);
`run_all` **127 passed / 0 failed / 2 pre-existing skips in that run**;
`selfhost-bootimage` and `x86-iso-e3` RC=0 (user/ changed, archives
repacked); E3 harness OK on the final binaries (both traces above);
`tests/run_checks.sh` **45 PASS / 1 FAIL / 7 SKIP** in that run — the
environmental census FAIL (the Oct-17 artifact's sha256, unchanged
since increment 11) and the seven cluster/runtime SKIPs, every boot
guard green inside it (personality at its 98 clauses, E3, stamps,
conventions, frame budget, unified boot).

**Sequence.** 0: DONE — the attribution instrument and the `rip=0x28`
diagnosis, measured (above). 1: DONE — the loader's `p_vaddr`
alignment fix, host-tested (E8a) and guarded (O8, t53/t54), measured
past `main` (above). 2: DONE — the SSE gate, the signal seam and the
poll coda are all landed and measured (above); nothing ENOSYS remains
in the run as a sidecar ANSWER — `munmap`(11) never fires before the
kill (the line read as it was `poll`, measured), and the only ENOSYS
returns left are 13/14's by-name copy-IN refusals, step 3's own wall
now named by the run itself. 3: DONE — `linux_user_copy_in`,
`linux_fd_reply_plan`, the three deliver shapes and the `service`
bound landed and measured (above): the SIGPIPE assert is gone from
the run, 13/14 answer with their payloads, and the NEW wall is a
named rip (`0x8054bdf`, `addr=0x91`, `code=139`) — DIAGNOSED AND DOWN
at increment 13 (above): `__libc_sigaction`'s `act` in `r8` returned
as kernel scratch, the round trip's register wall. 4: the path plan,
the VFS bridge, the thirteen arms — with the copy-IN machinery above
already in place for `read`'s reply, and the run's remaining named
walls `mmap`(9) ENOSYS (§10.10 — RETIRED at increment 16 above: the
anonymous-map seam landed and the firstuser now runs its workload to
a clean `exit_group`, so the abort that named SIGABRT no longer
fires) and the handler class (step 2's
signal frames — the terminating signal NAMED at increment 14: SIGABRT,
`sig=6`, raised by the workload's own abort and delivered at the
unblock). 5: the two format goldens. 6: the fixture probe on-target — a
`fixtures/` file-class sequence (mkdir, open, write, lseek, read-back,
stat, getdents, rename, unlink, close) ending in a marker line in the
E7MEM/E7FD family, beside the probe/candidate pair. 7: the real-flags
run — the measurement. Guard clause set **P** with teeth **t55+** in
`tests/linux_personality_check.sh`/`_smoke.sh`; the census guard
re-verified — its 27 rows stay classified, because classes are
dispatch and the reply-payload capability is the plan's own
per-number table, host-tested, not a new column the census check must
understand.

**The measurement, and its named risks.** The fixture sizes scale to
the partition budget — the census stays the host measurement at its
64 MiB fixture — and the gate reads the OPERATION, not a byte-identical
histogram: the snapshot appears under `--backup-dir`, the rename
lands, the retention count holds, the directory lists, exit 0 with
zero unattributed traps. Two risks are named NOW rather than
discovered. `clock_gettime` (228): the no-vDSO proof row (§5.5) says
the first user makes this call once, and NO time source exists across
the sidecar's ABI (verified against `kabi.rs` and `linux.rs` — there
is none), so if that call panics the workload, the run's last ENOSYS
line IS the evidence and the time seam is the NEXT increment — a
shared change (`aerosls-proto`'s `kabi` is shared by every sidecar,
with the gate that implies) whose three candidate sources are a
kernel-anchored manifest record beside ARGENV, CPUID+rdtsc for the
monotonic half, or widening ARGENV itself. `mmap`(8)/`munmap`(7)
mid-run: if the run reaches malloc's large allocations, the same
anonymous-map question answers itself from the run's own ENOSYS
lines. `execve`(1) stays refused by name, as below; `poll`(1)'s
zero-timeout probe is now answered (the coda above) and its WAITING
half refused by name.

**What this increment is NOT.** `execve` — the spawn class. (The
paragraph that stood here about `poll`'s waiting half is retired:
increment 24 landed the rewritten array, console readiness and the
timed park, so a poll that blocks is answered by readiness or its own
deadline, not refused.)
`clock_gettime` — the time seam named above, since landed at increment 19
(§10.14). File-backed `mmap`.
Permissions reported but never enforced — mode comes from the VFS's
own metadata, and the first refusal a real workload meets is where
enforcement gets scoped, with its trigger. Symlinks — neither
filesystem has them. `chmod`/`chown`/`utimens`/`flock`/`dup`/`pipe` —
ENOSYS, and absent from the census, which is the census's own
discipline for staying out. Sockets — `devfs`'s refusal unchanged.
brk shrink — still §10.11's refusal. Threads (TG-1 I1–I5, §10.31/§10.32),
signal delivery (§10.16–§10.22) and the checkpoint half (§10.14) have since
landed, each with its own Appendix B row; Appendix B's OPEN rows are the
tracked list of what remains, and the two this paragraph's subjects leave
are §10.31's six shared flags and `clone3`'s `set_tid`.
§11's Q2, Q4 and Q5 are untouched here.

---

### 10.14 What has landed — the E7 gate run (increments 19–22) and its four arms

**This section began as a contract for increments 19–22 and is now a record of
them.** All four have their run records below: 19 the work half, 20 the
capture, 21 the replay that resumes the tenant at its captured `rip`/`rsp`, and
22 the harness that makes the run one invocation — with the three live breaks
that turn its failure side from an assumption into an observation. The gate's
two halves have each now been observed on the real machine (19 the work, 21 the
work continuing through a cycle) and 22 makes that observation re-runnable from
one command; and the LIVE run is automated as well — `--live`, `--teeth` and
`--selfkill` are each their own step in `kernel-guards`
(`.github/workflows/ci.yml`), each building its own image (§8). The harness's source clauses and the committed recording's
replay now run on every guard sweep (§10.14's check-harness paragraph), while
the `fs_base` break is armed only by the teeth profile, never by the default
image. The contract it was scoped against is kept as written. It takes as
given the file class landed at increments 17–18 (`4fbe386`, `baf0469`) — the
thirteen census numbers crossing through the VFS, the flag contract measured
from the real opens, the reply payload's STAT/DENTS kinds (§10.13's plan text
predates those two commits; the code and its tests are the state this section
builds on) — and the firstuser fixture at
`user/sidecar/fixtures/aerobackup.musl.elf`. It does not re-open the file
class's syscall surface. What it now describes is the run that makes §8's two
halves one observed fact.

**§8's gate, made concrete.** One harness invocation contains the whole
run: a cold boot, a tenant environment created through the environment
manager, the firstuser running the backup operation with its real argv, a
checkpoint taken while the copy holds open descriptors and a live heap
buffer, a reboot against the same NVMe, the restore replay, the same task
continuing rather than restarting, and the workload's clean completion.
The cycle is a reboot, not a migration: P3 already has its own live
guards.

| Piece | Contract |
|---|---|
| **Environment** | One **tenant** environment, not the system POSIX and not `PARTITION_SYSTEM`. The tenant profile keeps its no-hardware rule; the gate is selected by a marker cap and a create-profile bit, not by minting a DEV cap. |
| **Storage** | `/tmp/e7-census/sls_storage.img`, **512 KiB**: a 4 KiB non-zero marker at offset 0 and another at 256 KiB, zeros elsewhere. Six old backups named `sls_storage-20260101-000000.img` through `...20260106...`; the clock is pinned to **2026-01-07** so the new name cannot collide. |
| **Argv** | `e7.linux.user.0 --storage /tmp/e7-census/sls_storage.img --backup-dir /tmp/e7-census/backups --kind hourly --retain 4` — **9 entries including argv[0]**; the binary and the command line are the designated ones, not a gate-only variant. |
| **Checkpoint** | After the **third 64 KiB read**, at the next sysret: source fd and destination fd open, the 64 KiB buffer live, the partial file 64 KiB, source offset 192 KiB, destination offset 64 KiB. |
| **Restore** | Reboot against the same NVMe, let the environment replay through the existing create path, resume the same Linux task at the captured `rip`/`rsp` with the captured `fs_base`, brk/mmap cursors, fd table and heap pages. |
| **Pass** | Exactly one live `[backup] Copying`; the pre/post task line carries the same `rip`, `rsp`, `fs_base`, `brk`, `mmap`, fd numbers and buffer vaddr; one `[backup] Done: ... (524288 bytes, 6 sparse holes, 4 kept)`; three `pruned` lines; `exit_group(0)`; the restored source and destination byte-identical. No second firstuser spawn, no `[FAULT]`. |

The expected counts are not a histogram; they follow from the staged
image and `copy_sparse`'s 64 KiB chunk (`backup/aerobackup/src/lib.rs:206`).
Eight chunks, two non-zero and six all-zero, give `bytes=524288` and
`holes=6`. Seven backups exist after the new one, so retaining four
prunes three and leaves `kept=4`. The new name is
`sls_storage-20260107-0000<ss>.img`: the epoch pins the day, the tick may
advance the seconds, and the harness matches the pattern rather than one
literal name.

The gate line is part of the contract, not an implementation detail:

```
[E7-GATE] checkpoint seq=<N> task=e7.linux.user.0 form=user
          rip=<...> rsp=<...> fs_base=<...> brk=<...> mmap=<...>
          fds=3,4 buf=<...> src_off=196608 dst_off=65536
[E7-GATE] restore    seq=<N> task=e7.linux.user.0 form=user
          rip=<same> rsp=<same> fs_base=<same> brk=<same> mmap=<same>
          fds=3,4 buf=<same> src_off=196608
```

`form=user` is the first gate's chosen capture form (see the decisions
below). The pre/post equality is the proof that the descriptors and the
heap came back, not merely that the workload eventually produced a file:
the source fd (3) and destination fd (4) are the captured
`FdSlot`/`vfs_fd` pair, the buffer vaddr is the `Vec` inside the
partition-charged arena, and the source offset is the `FileObj` position
the copy had reached. A restart would print a second `Copying`, reopen and
truncate the partial, and lose those values.

**What is already true.**

- The file class is landed on this branch: thirteen census numbers, the
  measured open-flag contract, path/stat/dirent reply plans, the sidecar
  fd table, and the VFS's `open_dir`/`read_dir_at`/`truncate_at`/`fsync`.
  Its evidence is host/unit tests and the `strace` measurement; **it has
  not opened a real file in a guest yet**.
- The firstuser runs from `_start` through crt/TLS/auxv to
  `exit_group(0)`, but with `argv = { name }` only. Increment 16's log is
  the binary printing its header and failing `stat` on a storage image
  that does not exist — not the workload.
- P1a already captures the two sidecars' pages, park state and console,
  and replays them through the existing create. Its live guard proves a
  file and a shell variable survive a reboot. The Linux task is the one
  task that path deliberately skips.
- `tests/env_checkpoint_restore_check.sh` already owns the right harness
  shape: a 10G NVMe, the unified boot, create → checkpoint → reboot →
  replay → console read-back, with `--replay` validation. The gate
  extends it; it does not invent a second restore path.

**The blockers, one per increment.** The mapping is deliberately
one-to-one so a partly finished gate always names what is missing.

| ID | Blocker | Retired by |
|---|---|---|
| **B1** | The firstuser spawns only in the hardware-owning system POSIX, which is `PARTITION_SYSTEM` and is never frozen by the capture. The tenant profile has no hardware caps, so a normal environment never runs it. | 19 |
| **B2** | `MAX_ARGV` is 8; the real command line is 9 entries including argv[0]. `ArgEnv::new` asserts, so the sidecar would panic before the task exists. | 19 |
| **B3** | `clock_gettime` (228) has no source and answers ENOSYS. The real argv reaches `is_file()` and then stops at `SystemTime::now()`. | 19 |
| **B4** | No storage image is staged. The host setup's 64 MiB image cannot fit the tenant's 4 MiB POSIX heap; the firstuser reports `StorageMissing`. | 19 |
| **B5** | The tenant's three regions are 1,344 frames and the Linux task's image, stack and heap (roughly 152 + 16 + 64) are charged on top. The placement pre-flight counts only the 1,344; the firstuser spawn is logged, never fatal, so a create can succeed and leave no task. | 19 |
| **B6** | The checkpoint record's `EnvCkptTask` is identity-sized; the payload skips `ENV_CKPT_TASK_LINUX` in all three loops, walks only the sidecars' CR3s, and has no Linux register frame, page range, cursors or per-page permissions. | 20 |
| **B7** | Init registers only the two sidecar names, so `n_tasks` is always 2. There is no place for the Linux task in `ENV_REGISTER`, and the restore's identity comparison assumes the create named every task. | 20 |
| **B8** | Restore has no adoption path: `e7_firstuser::spawn` runs unconditionally at every sidecar boot, the sidecar's `LinuxTask` table carries boot-local channel ids, and nothing maps/copies the captured pages or restores the register frame. | 21 |
| **B9** | The partition pause does not by itself define the Linux task's capture form. A parked forward leaves a request/reply in a kernel channel queue the payload does not carry; a running task's `ring3_ctx` may be stale if it is the current task. | 21 |
| **B10** | There is no gate harness or teeth. The existing guard has no E7 clauses, no byte-equality check (`cmp`/`sha` applets are absent), and no proof that a restart, a missing fd, or a missing heap page reddens. | 22 |

**B1 and B5 — where the first user may live.** `user/sidecar/src/entry.rs:454`
gates the E7 spawn on `census_host = nic0.bar0`; the tenant profile
deliberately carries no hardware caps (`user/init/src/posix_manifest.rs`,
`env_manager.rs:850`), so the only firstuser is the system POSIX's. The
system POSIX is created by init without a target partition and therefore
inherits `PARTITION_SYSTEM`; `env_ckpt_quiesce_for_capture` explicitly
never freezes that partition (`kernel/env_ckpt.c:410`), and
`env_ckpt_quiesce_partition` refuses it for the same reason
(`env_ckpt.c:478`). A checkpoint of the one place the firstuser runs is
therefore not a checkpoint of an environment at all.

Increment 19 adds an opt-in gate marker to the tenant POSIX manifest.
The first form tried was a MEM cap; the create refused it as an overlap
with the tenant's own budget object (measured), and any other cap class
would either add authority or fail to resolve. The marker is therefore
a manifest FLAGS bit (`SIDECAR_MANIFEST_FLAG_GATE`) that the create
copies into the BIB as `BOOT_INFO_FLAG_GATE`: no authority added, no
overlapping object, and the hardware gate stays untouched. The sidecar
spawns the firstuser when the bit is present, not when `nic0.bar0` is.
One environment keeps the serial volume that forced the `census_host`
scope in the first place.

The frame arithmetic is the other half of B1. `env_manager.rs:126` sizes
the placement pre-flight at `RD_HEAP_FRAMES + RD_STORAGE_FRAMES +
POSIX_HEAP_FRAMES` = 64 + 256 + 1024 = 1,344 (`env_manager.rs:35-37`).
The Linux task's image is 620,200 bytes (152 pages), its stack 16 pages,
and its brk/mmap span up to 64 pages; those frames are partition-charged
by the create and by the reply arms that follow. The gate profile must
either reserve them in the placement question or prove post-create
headroom before the run. A spawn refused `ENOMEM` is already non-fatal
and logged; the gate must treat that log as a red, not as "the task will
show up later."

**B2 — one entry over the bound.** `MAX_ARGV` is 8
(`user/proto/src/manifest.rs:83`; `kernel/cap.h`'s
`SIDECAR_MANIFEST_MAX_ARGV` moves with it), and `ArgEnv::new` asserts
`argv.len() <= MAX_ARGV` (`manifest.rs:252`). The designated command line
is eight tokens **plus argv[0] = nine**. This is not a naming preference:
the `--storage/--backup-dir/--kind/--retain` tokens are the census's
`CANDIDATE_ARGS` (`tools/linux_abi_candidate.conf:143`), and dropping
argv[0] would hand the binary a different stack image. Increment 19
raises both bounds to 12, updates the parser's over-bound refusal test,
and keeps the nine-entry call as the real one. The extra headroom is for
a future `--now` or a second path, not for the gate.

**B3 — the time seam.** `backup/aerobackup/src/lib.rs:325` calls
`SystemTime::now()` before the copy. The census predicts
`clock_gettime` (228); the no-vDSO decision makes it unavoidable, and
`user/sidecar/src/linux.rs:870` answers it `ENOSYS` (the module header at
`:79` names it the next wall). The staging fixes the `is_file()` wall
first, so the real argv would now stop at the clock instead.

Increment 19 adds the seam: a first-trap copy plan for the 16-byte
`timespec`, a sidecar answer, and a pinned epoch. The kernel supplies a
tick or the sidecar asks the kernel for one; `CLOCK_REALTIME` reads
`1767744000 + ticks/100`, `CLOCK_MONOTONIC` reads the tick. The epoch is
2026-01-07 00:00:00 UTC, deliberately the day after the six staged old
backups. The host teeth cover the out-pointer, the two clock ids, the
error path, and the `tv_nsec` range.

**B4 — the image the guest can hold.** `/tmp` is a ramfs inside the
tenant POSIX's 4 MiB budget (`user/sidecar/src/boot.rs:280`; 1 MiB
request-buffer arena, ~3 MiB heap). The candidate's host setup uses a
64 MiB image (`tools/linux_abi_candidate.conf:136`), which cannot fit and
was never intended to: the guest fixture scales to the partition budget.
The 512 KiB source plus the 512 KiB destination, the six tiny old
backups and VFS metadata is about 1.1 MiB, inside the heap. The staging
runs in the sidecar before the task is allowed to start, and the source
and destination are part of the captured heap so the restore sees them.

The other constraint is the firstuser's 1 MiB image reserve at the top of
the sidecar budget (`e7_firstuser::USER_RESERVE`). Staging must keep the
bump heap below that reserve, or the spawn must be held until staging and
the image copy are complete. The run records the heap headroom it
actually had; if 512 KiB cannot clear the reserve, the fallback is
256 KiB with the same marker layout (four 64 KiB chunks, three holes) and
a correspondingly adjusted `Done` line.

**B6 and B7 — the task must be in the record, and the state must be in
the payload.** `struct EnvCkptTask` (`kernel/env_ckpt.h:94`) carries
name, kind, `cap_count`, `entry` and stack bounds. The record is held to
one 4 KiB frame for eight records (`env_ckpt.c:16`); its task entry is
identity-sized, and that is the right shape. The Linux register frame,
cursors, page range and permissions belong in the 8 MiB payload slot
(`env_payload.h:96-105`), not in the record. The record already accepts
`ENV_CKPT_TASK_LINUX` as a kind (`env_ckpt.c:76`); the comment's "hook
E7 fills" is the slot this increment fills.

The payload does not accept it yet. `env_payload_capture_all` skips
`ENV_CKPT_TASK_LINUX` in its task loop (`env_payload.c:413`), the
image-window list skips it (`:308`), and the parked wait skips it
(`:739`). The capture walks only the named sidecars' CR3s, so the Linux
task's image, stack, heap and mmap pages are never read. `EP_MAX_PAGES`
is 2,048 (`:65`), but the real ceiling is the six-page index zone
(`:66`): the current sidecar footprint plus the Linux task must fit that
index, and the gate must print its page count before the pour rather than
discover the overflow after it. The run record below is exactly that
discovery: 31,012 bytes, refused by name, then sixteen frames.

`EnvPayloadTask` (`env_payload.h:188`) is sidecar-shaped. Its `park[9]`
is `r11, rcx, r15..rbp, user_rsp`; a Linux `CapParkCtx` also carries
`linux_args[6]` at offsets 72..112, and a user-space preemption needs the
full `ring3_ctx`, not those nine words. The task record needs `fs_base`,
`brk_cur`, `mmap_top`, the page range, and a per-page permission or kind:
the image is RX, the stack/heap RW-NX, and `PROT_NONE` guard pages have
no frames at all. A vaddr+CRC list is not enough to map them safely.

`kernel/env_service.c:284` builds `entries[ENV_CKPT_MAX_TASKS]` and
`:287` resolves only `reg.task_name[i]` from init's registration. The
Linux task is not in that body. Increment 20 settles the registration
order: either the sidecar spawns the task before the identity marker and
the kernel adds it to the `ENV_REGISTER` body (or scans the partition for
a `PROC_PERSONALITY_LINUX` task), or an explicit task-add reaches init
before the record is written. The restore's identity comparison must
then see the same task list the create produced; an allowance for "the
Linux task arrived late" is a second create/restore path by another name
and should be avoided.

**B8 — the restore must adopt, not re-run.** `e7_firstuser::spawn` runs
again at every gate-profile sidecar boot (`user/sidecar/src/entry.rs:530`). On replay that
creates a new task at `_start`; the payload's pages would be orphaned and
the workload would restart, printing a second `Copying` and truncating
the partial. The sidecar's `LinuxTask` table (`user/sidecar/src/linux.rs:815`)
holds `ch_r`/`ch_w`, and its `FdSlot` table (`:880`) holds `vfs_fd` plus
the Linux flags. The heap and image pages that contain both tables are
captured, and the VFS `FileObj` offsets are captured with them, so the
descriptors can survive. The channel ids cannot: they are boot-local.

Increment 21 creates the task from the payload (preferred) or adopts the
fresh spawn before it runs; maps the captured pages with their captured
permissions; restores `ring3_ctx`/`park_ctx`, `fs_base` and the cursors;
and rebinds the sidecar's captured table to the new endpoints by task
name. The gate spawn is skipped on a replay, or held until the pour. The
first post-restore syscall must be the continuation, not `_start`.

**B9 — one capture form, named.** The partition pause makes the
environment consistent, but it does not by itself save a Linux task in a
form the payload carries. A task caught in a forwarded syscall has a
request or reply in a kernel channel queue; the payload has no channel
queue state. A task caught in user space may still be the current task,
so its `ring3_ctx` is whatever the last preemption wrote, not necessarily
this instant.

The first gate chooses `form=user`: arm a one-shot at the third copy
`read`, checkpoint at the next `sysret`, before the task enters another
syscall. No message is in flight, the fd table and heap are live, and
`ring3_ctx` plus the page table is the whole state. The sidecars must be
parked, exactly as P1a requires; `env_payload_wait_parked` gains the
Linux task's form check rather than skipping it. The alternative — park
the task and re-post its request — matches §8's claim but needs the
request, expected reply and queue state added to the payload. That is a
larger seam and not the first gate's job.

**B10 — the harness and its teeth.** `tests/env_checkpoint_restore_check.sh`
already does the expensive part. Increment 22 adds the gate clauses:
the gate profile's create, the firstuser spawn, the `Copying` marker, the
third-read trigger, the payload's page count, the reboot/replay, the
pre/post task line, the `Done` line, and the byte comparison. The
vacuity control and the named teeth are the point: force a restart and
the second `Copying` reddens; drop the task record and `task=...` is
missing; drop the fd table and the continuation answers EBADF; drop a
heap page and the buffer's next read faults or the bytes diverge; skip
`fs_base` and the TLS access reddens. Each tooth must redden on the
clause it names, not on a blanket crash.

The console makes the "exactly one `Copying`" clause easy to get wrong:
the captured console bytes are part of the payload and may be replayed
after the boot. The harness cuts the log at the restore marker and counts
the live tail, or clears the console before the checkpoint. The
workload's own output after the restore is the authority, not a replayed
prefix.

**Increments 19–22.**

| # | Scope | Acceptance |
|---|---|---|
| **19** | **Work half.** Raise `MAX_ARGV`/`SIDECAR_MANIFEST_MAX_ARGV` to 12; add the gate profile marker and create-profile bit; add `clock_gettime` REALTIME/MONOTONIC with the 2026-01-07 epoch; stage the 512 KiB image and the six old backups; pass the real argv; run the workload to completion. | Guest serial shows the real file-class syscalls, one `Copying`, one `Done: ... (524288 bytes, 504 sparse holes, 4 kept)` — the 1 KiB-chunk hole count of the staged fixture, not a six-chunk shape — three `pruned` lines, `exit_group(0)`, no `[FAULT]`. This is the gate's **first half** and is reported separately; it is also the measurement of the copy window and the sidecar heap headroom. |
| **20** | **Task identity, capture and registration.** Put the Linux task in the record's existing third task slot (name, kind, entry, stack, its two messenger caps); put its state in `EnvPayloadTask` (full context including `linux_args[6]`, `fs_base`, cursors, page range, per-page permissions); walk the Linux CR3; add the task to the record before the write; settle registration so the replay's create names the same task list. | A running gate environment checkpoints with `tasks=3`; the payload's third task has the expected page count and permission kinds; a host round-trip restores its bytes; the sidecar-only path is unchanged. |
| **21** | **Restore/adopt.** Create the Linux task from the payload (or adopt the fresh spawn before it runs); map the captured pages with their permissions; restore the context and cursors; rebind the sidecar table's endpoints; keep the captured VFS/fd table; skip the gate spawn on replay or hold it until the pour. | Live reboot: the task resumes at the captured `rip`/`rsp`; the first post-restore syscall is the continuation at `src_off=196608`; fds 3/4 and the buffer vaddr are unchanged; no second `_start`; no `[FAULT]`. |
| **22** | **The gate harness and teeth.** Extend `env_checkpoint_restore_check.sh` or add `tests/e7_gate_check.sh`; one invocation; the pre/post task line, the `Done` line and a byte comparison (`cmp` applet or a gate-owned CRC). Add the restart, no-task, no-fd, no-heap and stale-`fs_base` teeth. | One invocation produces the full evidence chain and the teeth redden on their named clauses. The run is reported as one line only when both halves are green in it. |

**Decisions to settle before coding.**

- **Capture form.** `form=user` at the next sysret (recommended for the
  first gate: no channel queue state) versus `form=park` with a re-posted
  request (closer to §8's claim, larger payload). The gate line carries
  the chosen form so the evidence is unambiguous.
- **Registration order.** Spawn the firstuser before the sidecar's
  identity marker and let the kernel add it to the registration, or add
  an explicit task-add before `ENV_REGISTER`. A restore-time allowance
  for a late Linux task is a second identity path and is not preferred.
- **Gate profile.** A MEM/CHAN marker in the tenant manifest plus a
  create-profile bit; the default tenant profile and the hardware gate
  stay unchanged.
- **Sizing.** 512 KiB image, epoch `1767744000`, six old backups. The
  fallback is 256 KiB if the staged heap cannot stay below the 1 MiB
  image reserve.
- **Page permissions.** Capture the PTE bits or a kind per page; never
  map every Linux page RWX because the payload only carried a CRC.
- **Console replay.** Count only the live post-restore output, or clear
  the console before the checkpoint; the captured console bytes are not
  a second run.

**What this section is NOT.** It is not a run report, and no part of the
gate is claimed as observed. It is not a second create or restore path:
the gate rides `env_service_create`, `env_ckpt` and `env_payload` exactly
as P1a does. It is not a workload adaptation; the binary and
`CANDIDATE_ARGS` are unchanged, and every gate hook (the profile marker,
the staging, the trigger, the log line) lives outside the binary. It is
not the P3 migration path; the cycle is a reboot. It does not enlarge the
default tenant profile, add hardware caps, change threads/dynamic
linking/ARM64, or claim the file class is guest-proven before increment
19 runs.

**The first run is the work half.** Increment 19 is small enough to land
and run on its own; it gives the first guest evidence that the file class
carries a real backup, and it measures the window and the heap that the
checkpoint trigger needs.

**Run record — increment 19, the work half (2026-10-31).** The image was
built with `make x86-iso-e3 E3_INIT_FEATURES=e3_envs,e7_gate` and booted
under QEMU (`-cdrom sls_operating_system_e3.iso -display none -m 4G
-no-reboot -net none -serial file:<log>`); the serial capture is
`evidence/e7_gate_workhalf.log`. The gate tenant staged the 512 KiB image
(`[E7-GATE] stage00080000 bytes`) with sidecar heap used `0x18B74D` and
free `0x1748B3` — 477,363 bytes above the 1 MiB image reserve, so staging
did not need to be held for the spawn. The gate image is also the only
build that passes `--quiet-init`: with the demo applets' IRQ storm in
`/etc/init.rc` the tenant faulted before its first syscall (`[FAULT]
cs=0x23 rip=0x400000015357`), and the flag is derived from
`E3_INIT_FEATURES` so the shipped image and the default E3 image keep
the full script. The real nine-token command line
crossed under the raised 12-entry bound (the paths in the guest's own
output are the designated ones), the workload printed exactly one
`Copying`, three `pruned` lines (2026-01-01..03), one `Done: ...
(524288 bytes, 504 sparse holes, 4 kept)` and `exit_group status=0`, the
capture contains no `[FAULT]`, and the teardown returned 172 frames. The
`20260107-000000` in the filename is the pinned epoch read through the
clock seam, not the host clock.

The run also settled three things the scope could only predict. A `read`
at end-of-file answers zero bytes, which the shape-1 rule read as "success
with no payload" and refused `-EPROTO` (the copy died on its last read);
`linux_reply_zero_ok` now names the two count-truth numbers whose zero IS
the answer — read and getdents64 — and the host test pins read as one and
stat/clock as not. The tenant's environment console has no reader in this
run, so the gate profile mirrors the child's bytes to the serial log (its
mirror lives in the Linux write arm, `user/sidecar/src/linux.rs`); without
that, the workload's lines are buffered and the run looks silent. And a MEM
marker cap is refused as an overlap with the tenant's budget object, so the
profile rides the manifest flags bit into the BIB instead — no authority
added, no overlapping object.

**The console-mirror rule, and why the plain drain is narrower (2026-12-05).**
A plain (non-gate) environment's console is mirrored to the serial log only
when the sidecar carries an identity (`caps.identity.is_some()`) — that is,
only for a tenant, whose console is the environment's own and has no other
reader. The mirror sits in the sidecar's console drain, ahead of the send
into the environment's console channel, so the serial order matches the
attach order. A *system* POSIX sidecar (`aerosls.posix.0`, identity absent)
is not mirrored: its console already reaches the kernel's own serial
transcript, so mirroring it at the drain would print every byte twice in
the boot shapes that run one. The gate profile is unchanged: its mirror was
never in the drain — it stays in the Linux write arm — and the gate branch
of the drain still prints only the identity line. `tests/e7_gate_check.sh`
clause G11 pins both halves (the identity guard, a single mirror placed
before the channel send, and a gate branch free of mirrors); the gate's own
live run passes all 20 clauses with the clause in place.

This is the work half only: no checkpoint, restore or byte comparison was
attempted, and increments 20–22 remain the owners of the cycle and the
harness. The hole count is 504 because the copy reads through the 1 KiB
`FD_PAYLOAD_CAP`: the fixture is two 4 KiB data runs (offset 0 and the
256 KiB marker) inside 512 KiB. Increments 20–21 make the cycle half true;
increment 22 makes it observed. Until 22, a checkpoint of an environment
with a Linux task restores the sidecars and loses the task — that is a
named failure, not a gate attempt. The gate is one harness invocation,
but "one run" means one invocation containing the reboot, not one QEMU
boot.

**Run record — increment 20, the capture half (2026-11-01).** The gate image
was rebuilt (`make x86-iso-e3 E3_INIT_FEATURES=e3_envs,e7_gate`) and booted
with the P1A live arm's machine shape — a 10 GiB NVMe image, `-m 1G -smp 2`.
The first attempt used `-m 4G` and could not checkpoint at all: the
controller's 64-bit BAR landed at `0xc000000000`, which the kernel's NVMe
bring-up refuses by design (`kernel.c` accepts only MMIO below 4 GiB), so
`POST /api/checkpoint` answered `{"status":2}` (`CKPT_STATUS_NO_NVME`). At
1 GiB the BAR is `0xfebb0000`, the admin and I/O queues come up, and the
checkpoint answers `{"status":0,"seq":1,"count":1}`. That is a machine
configuration fact, not a code defect; the live arm now uses the same 1 GiB
the P1A checkpoint guard does.

The partition was created through the control plane and its environment at
index 1 — the gate profile — registered with `tasks=3`. The sidecar's spawn
stamped the third slot (`entry=0x800ab76`,
`stack=0x40000009b000..0x4000000ab000`, `caps=2`, i.e. the messenger pair),
and the capture then walked the Linux CR3:

```
[ENV_PAYLOAD] linux task 'e7.gate.user.0' pages=165 rx=91 rw=46 other=28 form=2 image=0x8000000..0x807d000 heap=0x4000000ab000..0x4000000eb000
[ENV_PAYLOAD] captured partition=1 index=1 tasks=3 pages=1858 console=0 bytes=7647232 slot=0 seq=0
```

The tenant was caught in user space (`form=2`, `ENV_PAYLOAD_FORM_USER`), so
the blob carries its full `ring3_ctx` — rip, rsp and the six argument
registers — plus `fs_base` and both cursors, rather than a park frame. Of
its 165 pages, 91 are RX (the linked image's text), 46 are RW (stack and
heap) and 28 are neither exactly RX nor exactly RW: the permission word
distinguishes them, which a vaddr+CRC list could not. The other 1,693 pages
are the sidecars' window and region pages, captured exactly as before; the
sidecar-only path is unchanged.

The first capture of this environment was refused by name: `index zone
31012 exceeds the 24576-byte ceiling`. Six frames was the sidecar-only
size; three `EnvPayloadTask` records (408 bytes each, the Linux one
included), the region headers and 1,858 page entries at 16 bytes put the
index at 31,012. `EP_STAGE_BYTES` is now sixteen frames, which
keeps the ceiling above the slot's own limit: a 16-frame index leaves 2,031
data pages in the 8 MiB slot, and the slot check refuses a larger capture by
name before the index can outgrow the buffer. That is the only code change
the run itself forced; the capture, the record stamp and the registration
were already in the tree.

Two seams are named rather than hidden. The pre-freeze wait still reports
`announced=0` for this environment: the gate profile's sidecar never writes
its `[env-id]` line, so `env_console_identity_seen()` is false and the
capture burns the bounded 30 s before proceeding on the posture it finds.
The wait's other half — both sidecars parked — is what P1a needs; the
announcement is a create-path property this profile does not have, and
increment 21's replay, being a create, will announce normally. And the
payload's `seq=0` is the record's registration sequence, not the
checkpoint's `seq=1`: the payload check is against the record it belongs to,
which is the identity the restore starts from.

The acceptance was "a running gate environment checkpoints with `tasks=3`;
the payload's third task has the expected page count and permission kinds; a
host round-trip restores its bytes; the sidecar-only path is unchanged."
The two capture lines above prove the first two live; `tests/env_payload_host_test.c`
(146 `CHECK` sites) proves the round trip, the permission refusal and the
parked-form refusal against the real file;
`tests/env_ckpt_host_test.c` (145 `CHECK` sites)
proves the stamp and the three-task identity; and
`tests/linux_personality_check.sh`'s W1–W6 clauses pin the wiring. The serial
capture is `evidence/e7_gate_capture.log`. Increment 21 owns the resume;
nothing here claims a restored task.

**Run record — increment 21, the resume half (2026-11-01).** One harness
invocation (`.e7g_reboot.sh`, the arm now committed as
`tests/e7_gate_check.sh --live`), two boots of the same image and the same
10 GiB NVMe device: boot 1 creates the gate environment, stops the tenant at the copy
continuation and checkpoints; boot 2 replays the record and the tenant finishes
the copy from its captured rip. The image is
`make x86-iso-e3 E3_INIT_FEATURES=e3_envs,e7_gate`; the machine is
`-m 1G -smp 2 -accel tcg`, the shape increment 20 established (4 GiB puts the
NVMe BAR above the kernel's MMIO window and the checkpoint can never start).

Boot 1 stopped the tenant where the plan says it must — at the sysret that
closes the reply which crosses 192 KiB (the third 64 KiB read, at the
sidecar's 1 KiB granularity: `ret=1024`), with the fourth read's `syscall`
still unexecuted:

```
[E7-GATE] held at the copy continuation: pid=105 'e7.gate.user.0' src_off=196608 rip=0x8057ab7 rsp=0x4000000a9778 ret=1024 -- the next read is the one the payload resumes INTO
  [api] -X POST http://127.0.0.1:32001/api/checkpoint -> HTTP 200 (body: {"status":0,"seq":1,"count":1})
[ENV_PAYLOAD] capture: task 2 'e7.gate.user.0' kind=2 form=3 park_syscall=0 nchans=0 user_rip=0x8057ab7 user_rsp=0x4000000a9778
[ENV_PAYLOAD] linux task 'e7.gate.user.0' pages=161 rx=91 rw=42 other=28 form=3 image=0x8000000..0x807d000 heap=0x4000000ab000..0x4000000eb000
[ENV_PAYLOAD] captured partition=1 index=1 tasks=3 pages=1854 console=25 bytes=7630848 slot=0 seq=0
```

The capture's form is `3` (`ENV_PAYLOAD_FORM_ENTRY`), not the increment-20
`form=2`: the stop is the one parked-looking posture whose whole state is the
frame, so the blob carries the sysret's own 20 words rather than a timer-saved
context. `pages=1854` is the tenant's 161 (91 RX text, 42 RW stack/heap, 28
neither exactly RX nor exactly RW) plus the sidecars' 1,693.

Boot 2 adopted it, held the fresh child until the pour, and released it at the
captured instruction — not `_start`:

```
[ENV_CKPT] Restored 1 environment checkpoint record(s) (0 partition(s) re-paused).
[ENV_RESTORE] record (partition 1, index 1) replayed through create: env 1 -> 1, identity intact
[SIDECAR] PID 105 'e7.gate.user.0' HELD for the restore pour — runs only after the payload adopts it (BIB at 0x00004000000aa000, entry 0x000000000800ab76)
[ENV_PAYLOAD] linux task 'e7.gate.user.0' adopted at rip=0x8057ab7 rsp=0x4000000a9778 fs_base=0x807c208 brk=0x4000000ad000 mtop=0x4000000d8000 form=3 held=1 stop=spent
[SIDECAR] PID 105 'e7.gate.user.0' released after the restore pour — first instruction rip=0x8057ab7 rsp=0x4000000a9778
```

`POST /api/env/restore` answered `{"ok":true,"pending":1,"replayed":1,
"refused":0,"remaining":0,"payloads":1,"payload_skips":0}`. The replay's
create maps only what a spawn maps, so the pour walked the tenant's pages and
allocated frames for the heap pages the original run had grown lazily
(`[ENV_PAYLOAD] mapped a missing Linux page task=2 vaddr=0x4000000e5000
perm=0x5 …`), charged to the child's partition, before writing a byte.

The continuation is the evidence, not the register dump: the sidecar's
restored fd offset resumes at `0x30000` and the reads run to `0x80000`, i.e.
the remaining 320 KiB of the 512 KiB image, with **zero** `[backup] Copying`
lines in boot 2 — the workload did not restart, it continued. The tenant's own
last act is the bytes it was told to produce, written through the console
descriptor it held before the reboot:

```
[E7-GATE] read off=00030000        (first read after the restore)
[E7-GATE] read off=0007FC00
[E7-GATE] read off=00080000
[backup] Done: /tmp/e7-census/backups/hourly/sls_storage-20260107-000000.img (524288 bytes, 504 sparse holes, 4 kept)
[E7] linux: num=00000001 child=e7.gate.user.0 write ok len=118
[E7] linux: num=000000E7 child=e7.gate.user.0 exit_group status=0
```

So the three claims the scope asks for hold live: the task resumes at its
captured rip/rsp, its descriptors are the ones it held (fd 3 at the captured
offset, fd 1 still writable — `524288 bytes` is the whole answer, no re-read of
the first 192 KiB — and the retention half then runs through the same captured
directory descriptors: three `pruned` lines before the `Done`), and its heap is
the captured heap (the resumed run grows nothing, faults nothing, and `[FAULT]`
is absent from both boots).

**The run forced one code change, and it is the increment's own one-shot rule.**
The first attempt resumed correctly and then hung: the replay's create is built
from the same `FLAG_GATE` manifest, so the fresh descriptor came back with the
stop ARMED (`gate_profile=1, gate_bytes=0`) while the sidecar's fd offset came
back at 196,608. The resumed copy read another 192 KiB and `[E7-GATE] held at
the copy continuation … src_off=196608` fired a second time — the task parked
against a sidecar waiting for it, with no `Done`. The stop belongs to one
instant, so the pour now spends it: `FORM_ENTRY` sets `gate_profile = 0` and
`gate_bytes = PROC_GATE_SRC_OFF`, and the adopted line says `stop=spent`.
`tests/env_payload_host_test.c` grew to 74 checks to pin exactly that (the
replay's create arrives armed; the pour disarms; the resumed read is
forwarded).

**The run also forced a second fix, in the resolve the resumed exit depends
on.** The first passing run resumed and completed, and then could not reap the
tenant: `exit_group` answered `NOT-FOUND (reap refused)`, so boot 2 had no
`[TORE] address space … 172 frame(s) freed` line where the work-half run (its
environment in partition 0) reaped the same profile normally. The cause was
the request-partition reading in `sys_sls_sidecar_pid`, not the replay: a 0
partition meant PARTITION_SYSTEM, while a sidecar records 0 for its own Linux
children (they are spawned with `target_partition` 0 = inherit, so they live
where the sidecar lives). In a tenant partition the lookup therefore searched
the wrong partition and answered 0. A 0 partition now means THE CALLER'S OWN —
the reading every other request partition in this ABI already has
(`alloc_region_in`, `free_region_in`, `create_sidecar_in`'s target) — so the
tenant's exit resolves its child where the child is. The old reading was also
looser than the E2 scoping it stood for: a tenant that passed 0 searched
PARTITION_SYSTEM's names. `tests/cap_create_sidecar_host_test.c` gained both
halves of the clause (a tenant resolves the child it spawned through 0; 0 still
does not reach another partition's name), and the re-run's boot 2 ends:

```
[E7] linux: num=000000E7 child=e7.gate.user.0 exit_group status=0
[PROC] PID 105 terminated.
[TORE] PID 105 teardown: 2 cap(s) dropped, 0 object(s) destroyed, 0 arena frame(s) returned, table 7 unbound
[TORE] address space 0x0000000012925000 destroyed: 172 frame(s) freed
```

**A third failure, from a discarded run in that same sequence, was in the wait
rather than the replay.** One attempt refused the pour by name
(`payload_skips:1`): the pre-pour wait's fixed 30 s deadline expired while
`drv.ramdisk.1` was still RUNNING — being scheduled, serving the replay's own
boot I/O. Nothing was wrong with the environment or the capture; the clock was
wrong, and the transcript read as if the contents could not come back.
`env_payload_wait_parked` now bounds QUIET rather than elapsed time:
`EP_WAIT_TICKS` (3,000) is a stall window restarted by any observed progress —
a switch-in on one of the record's sidecar tasks, or the `[env-id]`
announcement landing — with `EP_WAIT_CEIL_TICKS` (18,000, ~3 min, sized under
failover's 600 s migration grace, which already covers a restore on the
sweep) as the absolute stop. The progress signal is small and new:
`proc_build_resume_frame`, the one frame builder every switch path honours,
bumps `ProcessDescriptor.switches`, so "this environment is still being
scheduled" is a fact the kernel keeps rather than a guess the wait makes. The
pour is untouched — it still checks the posture once, in its straight line,
and still refuses by name when it is not there, so none of this makes a wrong
capture look right.

`tests/env_payload_host_test.c` (146 `CHECK` sites) pins the three
outcomes: a task
still being scheduled past the old bound is waited for until it parks and the
pour lands; one that stops being scheduled ends at the stall window; one that
never stops being scheduled is answered at the ceiling. The re-run above
took its posture on the first pass — its boot-2 serial has no `wait ended`
line and the restore reports `payloads:1, payload_skips:0` — so what it proves
live is the success path, not the extension: the flake it fixes does not
reproduce on demand (it was seen once in four boots).

**The extension is now exercised live, by making the flake to order.** The
drill build compiles `e7_slow_boot` into the POSIX sidecar (`E7_SLOW_BOOT=1`,
nothing a shipped image contains), and the gate profile's boot runs a pure
compute burst after staging and before it spawns the tenant: 45G iterations of
a serial
multiply-add chain, ~5,700 ticks (~57 s) measured — long enough that the old
fixed bound lands on a sidecar that is RUNNING, which is the posture run 12
measured (`drv.ramdisk.1` serving the replay's own boot I/O). The burst is
sized in iterations rather than time because the guest has no clock to read.
`tests/e7_gate_check.sh --live` owns the whole invocation: it builds that drill
image (`E7G_DRILL` defaults to 1, into a drill-only name so a run never
replaces the plain gate image), boots it twice, and asserts the gate's clauses
and the drill's in one pass. The gate clauses are B1–B7 (payload landed;
adoption form and spent stop; resume offset; one completion; no fault; address
space returned; the stack's high-water at both boots with its headroom floor);
the drill clauses are D1–D2 — the stretch ran, the wait outlived the old bound
with a sidecar RUNNING, the wait never answered, and the pour still landed.
Boot 2 of the run:

```
[E7-GATE] stretch-start0000AFC8 Miters
[ENV_PAYLOAD] wait: outlived the fixed bound (partition=1 index=1): 3003 ticks
              elapsed, quiet 0, announced=0, running=1/2 -- still being
              scheduled, so the window was extended, not expired
[E7-GATE] stretch-done0000AFC8 Miters
[ENV_PAYLOAD] restored partition=1 index=1 env=1 pages=1854 console=25 bytes
```

**That block is quoted from the capture this paragraph names.** An earlier
draft had it say `3005` ticks and added a `(45G iterations)` annotation; the
committed log prints `3003` ticks
(`evidence/e7_gate_stall_drill.log:7220`) and `stretch-start0000AFC8 Miters`
with no annotation (`:6876`), and the block above now matches it. The other
committed boot of this shape, the adaptive drill, fired at `3001`
(`evidence/e7_gate_drill_adaptive/boot2.log:653`) — which is why the figure is
read from the log rather than remembered. The burst end below (`~6,300 ticks`)
remains this run's account: no committed line states a total tick count.

At the 3,003 ticks the log records, the old fixed bound would have
answered, and the pour would have refused by name — the exact failure the
hardening exists to prevent:
`aerosls.posix.1` was **RUNNING**, not parked (`running=1/2`), still booting,
and `quiet 0` is the wait's progress ledger printing the truth — it had been
switched in on the tick the old deadline would have fired. The wait ran on to
the burst's end at ~6,300 ticks, saw the posture, and the pour landed
(`payloads:1, payload_skips:0`); the tenant adopted at the same
`rip=0x8057ab7 rsp=0x4000000a9778 stop=spent`, the copy resumed at
`off=0x30000`, one `Done (524288 bytes, 504 sparse holes, 4 kept)` with no
second `Copying`, no `[FAULT]`, and the reap returned `172 frame(s) freed`.
The serial capture is `evidence/e7_gate_stall_drill.log`.

The drill's shape was itself corrected by runs. Its first version paced the
sidecar with 100 ms timed waits interleaved with short bursts, and the run
passed the wait-extended check — but at the bound the sidecar was parked, so
the pour would have landed under the old code too; it proved the extension,
not the refusal. The second version used the pure burst at 6.0G iterations,
which spanned ~900 ticks on this host and ended before the bound: the drill's
`outlived` assertion caught it, and 45G is that measurement scaled to ~5,700
ticks. The drill now pins the posture (`running=[12]/2` at the bound) and uses
the pure burst, so a future re-run that lands in a parked moment, or a host
fast enough to finish the burst early, is a red rather than a pass.

**Run record — increment 22's teeth, and the fourth arm (2026-11-01/02).**
This retires B10. The gate's clauses were asserted positively and their
failure side was unproven: a harness that has never watched a broken
environment redden is a claim. The run is one invocation over one capture and
five replays — three breaks at increment 22, the fourth added with `fs_base` —
and it is the first time the gate's own clauses were made to fail on purpose.

*The arms are a build profile, never a shipped one.* Four fault-injection
arms live behind `E7G_TOOTH` in `kernel/env_payload.{h,c}` and
`kernel/syscall_dispatch.c`, selected per restore by the route's body
(`{"tooth":"descriptor"}`) and compiled only by
`make x86-iso-e3 ... E7_TOOTH=1`. `E7_TOOTH` joins `AB_DEFS`, so the define is
part of the build-config stamp: flipping it rebuilds (the objects do not track
their own flags, so without the stamp a "teeth" run would silently relink the
previous build's objects and be the control wearing a different filename).
Every other build refuses a named tooth by name — `this image was not built
with the gate teeth` — and refuses a misspelt one too (`unknown tooth
(descriptor|no-fd|no-heap|fs_base)`), so a request can neither arm a shipped
kernel nor fall back to the control and look green. The route reports `tooth:<name>`, and
the recording carries it in `facts`, so a `--replay` of a tooth run is judged
under the expectation it was produced with rather than against the green set it
was made to redden.

*One capture, five replays.* `tests/e7_gate_check.sh --teeth` captures the gate
environment exactly as `--live` does (boot 1: create, workload to the copy
continuation, checkpoint), then replays it five times over
`cp --sparse=always` copies of the post-checkpoint NVMe image: the control (no
tooth, which must be fully green — the arms do not fire unselected) and the
four breaks. The clause probes, the expectation table and the recording
format are shared with `--live` and `--replay`, so the three recording modes
cannot drift. `--selfkill` is the exception by design: its boot takes no
checkpoint, so it has its own five clauses rather than a recording. Each tooth
declares the clauses it MUST redden and, by omission, the ones it MUST leave
green; a tooth that reddens outside its set fails the run, which is what keeps
a tooth from passing by breaking everything.

*Every replay gets its own copy, and a refused pour is never a tooth's red.*
The first attempt to fold this into one invocation hit the P1a posture window on
one replay — the pour was refused before any tooth fired, so that boot proved
nothing about the tooth it was meant to break. Boot 2 mutates the image it runs
on (`[backup]` writes the checkpointed storage image and prunes three generations
of it), so an attempt cannot simply be run again on the same disk: each replay is
`--sparse=always`-copied from the capture immediately before it runs, and a
refused attempt is repeated from the capture, printed as
`note: <tooth> attempt N got no pour (payloads=..., payload_skips=...) — <the
refusal the boot recorded>; retrying on a fresh copy`. The repeat is bounded at
three, and each one is reported as it happens and then counted in a line the
run prints before its closing verdict; a tooth whose pour refuses every attempt
fails the invocation (`no attempt got the payload poured — the run cannot measure
this tooth`) rather than being retried into a pass. A restore that poured
nothing also stops the harness waiting: `payloads=0` means there is no resumed
tenant whose conclusion could be waited on, so the attempt powers off and
retries instead of sitting out the workload window. The pre-fix four-tooth invocation
below needed two repeats, both restore refusals — the first a create that
outran the round trip's fixed 300-tick bound while init was still building the
environment, the second the P1a posture window — each printed with its
recorded reason, and neither counted as a tooth's red.

*The first of those refusals was misdiagnosed by its own text.* The create
round trip carried a fixed 300-tick (~3 s) deadline, and the refusal recorded
`the create for record 1 failed (status 0)` — where `0` is the kernel's "no
reply" placeholder, not a manager status. Instrumenting the RPC on 2026-11-02
(eight replay boots of the captured image) showed the manager was never
missing: sends did not fail, successful creates answered in 57–284 ticks, and
one create was still running at 945 ticks when the deadline expired — the
next log lines were that create's own `drv.ramdisk.1` and `aerosls.posix.1`
being wired, so init was mid-create when the pass stopped listening. The same
boot saw the sibling `ENV_REGISTER` go unanswered for 344 ticks against a
3-tick norm. The round trip is now a quiet window (`ENV_RPC_STALL_TICKS`,
1,200 ticks) that restarts on every switch-in of the manager process
(`ProcessDescriptor.switches`, the P1a payload wait's own progress signal),
with an absolute ceiling (`ENV_RPC_CEIL_TICKS`, 6,000 ticks), and it takes
one last look at the reply after the final yield. The refusal's status field
is unchanged, but a timeout now logs which bound expired and how long the
manager had been quiet, so the transcript no longer reads as a manager
answer. `tests/env_service_wait_host_test.c` pins all three outcomes: a
manager that answers at 900 ticks (past the old bound) is answered, one that
stops being scheduled is bounded at 1,200 ticks, and one that keeps running
without answering is stopped at the ceiling.

*The gate itself was then re-run with the fix in place.* The four-tooth
invocation of 2026-11-02 (`evidence/e7_gate_teeth_stallfix.log`) ended with ten
clauses red across `descriptor`/`no-fd`/`no-heap`/`fs_base`, each exactly where
its tooth says, and the control green. It still retried three replays —
`control`, `descriptor` and `no-heap` — because those attempts' restore poured
nothing (`payloads=0, payload_skips=1`); every retry poured on its fresh copy
(`payloads=1, payload_skips=0`). The retry count therefore did not fall, but
the old cause is gone: no boot in the run recorded `create for record`, and no
wait logged `no reply to ty`, so the round trip's bound refused nothing. The
three retries are pour-side refusals. That run could not name their reason,
and both causes were in the harness, not the kernel: a withheld pour is
rendered by `env_service.c` as `[ENV_PAYLOAD] contents not restored for
(partition P, index I): <why> -- ...`, while the retry note read only
`[ENV_RESTORE] last refusal:` — a line that reports RECORD refusals and is
absent when only the contents were withheld — and the retry's `rm -rf` of the
attempt directory replaced the transcript that carried the first line. The
harness now closes both gaps: `gate_replay` echoes an empty attempt's
`[ENV_PAYLOAD] contents not restored` and `[ENV_RESTORE] last refusal:` lines
into the run's log, and `replay_for_tooth` reads the named reason with
`pour_refusal()` and keeps the attempt's `boot2.log`, `facts` and
`restore.json` (plus a `reason` file) under `teeth/refused/<tooth>.r<try>/`
before the next copy's directory replaces it. The retry note now reads the
kernel's sentence (for example `the capture caught a sidecar mid-compute, not
parked ...`), and its fallback is `no refusal line in the transcript` rather
than the old "a restore refusal, not this tooth", which asserted a category
the note had not read. The host test remains the deterministic regression;
this run is the boot-level confirmation that a slow create no longer looks
refused; a withheld pour now names itself in the run log and keeps its
transcript.

*The first invocation after that change retried nothing.* A second four-tooth
run on 2026-11-02 (`evidence/e7_gate_teeth_retry_named.log`, 608 lines) — made
after the harness change and with no kernel edit — recorded `payloads=1,
payload_skips=0` for all five replays (`control`, `descriptor`, `no-fd`,
`no-heap`, `fs_base`), each on its **first** attempt. The run printed no
`note:` line, no `create for record` and no `no reply to ty`, and
`teeth/refused/` was never created. The verdict was unchanged: ten clauses red
across the four teeth, each exactly where its tooth says, and the control
green. So the pour refusal that cost the previous run three replays did not
recur, and there was none for the harness to name; the kept-attempt path is
verified by the stubbed-arm exercise (a named pour refusal printed, the
transcript and facts kept before the retry, an empty transcript printing no
header), not by a live refusal. Both runs' invocation logs are under
`evidence/`.

| Tooth | The break | Must redden | Must stay green (the specificity) | Named evidence |
|---|---|---|---|---|
| `descriptor` | the payload's Linux task record is dropped at the pour: no adoption, no pages, no context; the sidecars pour normally | B2 (no adopted line), B3 (first read `0x0`), B4 (a second `Copying`) | B1 `payloads=1, skips=0`, B5, B6 | `[E7-GATE] tooth descriptor: ... is DROPPED`; the released child restarts from `_start` and copies 512 KiB again (513 reads, `exit_group status=0`, 172 frames freed) |
| `no-fd` | the continuation's `read(3)` is forwarded with fd 120, which the sidecar's 16-slot table does not carry, so the REAL lookup answers `-EBADF` | B3 (the read never reaches the VFS: no offset line), B4 (no `Done`) | B1, B2 (adopted, `stop=spent`), B5 (no fault), B6 | the forward line names fd 120; the tenant's own error names EBADF (`Bad file descriptor`), `exit_group status=1`, 168 frames freed |
| `no-heap` | the reply's destination page — the child's own 64 KiB copy buffer — is unmapped just before the read is forwarded | B4, B5 (a `#PF` inside the withheld page) | B1, B2, B3 (the read IS issued at `off=0x30000`) | the forward line names the page; the deliver refuses the bytes `-EFAULT`; the tenant's `free` of that buffer then takes the `#PF` at `addr=0x...d803d`, `rip=0x8052f39` (`__libc_free`) |
| `fs_base` | the record's TLS base is re-stamped one page off the capture's, into the page below it chosen from the record's own page list and admitted only with a writable captured grant | B2 (the adopted line's `fs_base=` is not the capture's), B4, B5 (the stale TCB kills the tenant in the next phase) | B1 `payloads=1, skips=0`, B3 (the first read IS at `0x30000` and the copy reads through `0x7FC00`), B6, B7 | the tooth line names `capture=0x807c208 restored=0x807b208`; the adopted line carries `restored`; the first post-restore read is `0x30000`; the fault is `#PF error=0x5 addr=0x34 rip=0x80530b3`, after the whole copy and before any `[backup]` line |

The increment-22 control's clauses were all green and its three teeth reddened
exactly seven clauses between them — `7 clause(s) red across
descriptor/no-fd/no-heap, each exactly where its tooth says, the control green`
(`evidence/e7_gate_teeth.log`). The pre-fix four-tooth invocation of 2026-11-02 is the
same shape with `fs_base` added: ten reds across the four teeth, the control
green, and two restore refusals retried rather than counted
(`evidence/e7_gate_teeth_fsbase.log`).

**The teeth corrected a gate clause, which is the point of having them.** B3
used to assert that SOME read at `off=0x30000` appears in the replay boot. The
`descriptor` tooth's restart walks the whole file from zero and therefore
passes through `0x30000` on its way: the clause would have been green on a run
whose first post-restore read was `0x0`. B3 now asserts the FIRST read after
the restore is `0x30000`, and the descriptor tooth reddens it by name. The
consequence is also written down in the table: a lost task record produces a
restart, so B3/B4 are the clauses that show it; B2 is the one that names it
(the adoption line is absent).

**The heap tooth's chain is the honest one, and the harness asserts it end to
end.** The deliver's two-phase copy refuses the 1 KiB payload `-EFAULT` without
writing a byte, so this kernel does not fault; the tenant's read returns
`-EFAULT`, and unwinding drops the 64 KiB `Vec` whose allocator header sits in
the page's last bytes — so the tenant's own `free` takes the `#PF` inside the
withheld page. B5 is therefore red FOR THIS TOOTH (and the tooth's T clause
matches the fault's page number against the tooth's own line), while `no-fd`
stays fault-free and B5 green. That pair is the signature the harness needed:
B3 green + B5 red-at-the-page is "the read happened and the page was gone";
B3 red is "the read never happened".

The expectation machinery itself was checked against negatives before the live
run: a tooth recording that leaves its clause green fails, one that reddens
outside its set fails, and one naming an unknown tooth is refused rather than
judged. The same checks ran on the five real recordings through `--replay`.

**The shipped build has no arms, proven two ways.** `make x86-iso-e3 ...
E7_TOOTH=` (the default) rebuilt the plain gate image with an EMPTY config
stamp; the plain ISO contains zero occurrences of `tooth no-fd` where the teeth
ISO contains one. Booted, the plain image answered
`{"ok":"false","error":"this image was not built with the gate teeth",
"tooth":"descriptor"}` to a named tooth, `unknown tooth` to a typo, and the
ordinary restore report (`{"ok":"true",..."tooth":"none"}`) to `{}`.

The teeth named here are four of the five B10 lists. The restart tooth is
not a separate arm: `descriptor` produces a restart as its consequence and
B3/B4 are asserted on it. The fifth is `fs_base`, armed below.

**The gate's check harness has five modes, so the gate is checked even where
QEMU is not.** Its default mode is the G1–G7 source clauses — the drill is a
build-time feature inside the gate branch; the wait's two bounds and the
switch-in ledger; the outlived line gated on an open window and naming the
running posture; the designated tenant, staged image and continuation; the
wait-before-repause and pour-after ordering with the report's counters; and the
teeth's build profile, four arms, route gate and report — and those run in the
ordinary `tests/*_check.sh` sweep, with no build and no QEMU. `--live` adds the
drill build and the two boots; `--teeth` adds the teeth build, one capture and
five replays; `--selfkill` adds the self-kill build and one boot that observes
the deferred teardown; `--replay DIR` re-runs the exact assertion function the
live arm ends with, over a recording, and that function has teeth: a recording with
`payloads=0` reddens B1, one with the outlived line removed or `stretch-done`
deleted reddens D1, one with a `wait ended` line injected reddens D2, and a
tooth recording is judged against the tooth it names — each with its own
message and a non-zero exit, not a generic failure.

**The committed recording is replay-checked on every push.**
`tests/e7_gate_evidence_check.sh` is a source-only guard over
`evidence/e7_gate_drill_adaptive/`: it invokes the harness's `--replay` and
requires the GREEN verdict line, not merely exit 0, because a tooth recording
is a legitimate exit-0 outcome with expected reds. It is picked up by the same
`tests/*_check.sh` sweep as the harness, so the adaptive wait's D1–D2 evidence
and the gate's B1–B7 assertions are re-derived from the committed boot logs and
`facts` on every guard run. The live boots remain manual; what this closes is
the gap between "the recording passed once" and "the committed recording is
still what the clauses accept." The guard's failure side is exercised on EVERY
run: it copies the committed recording, flips `payloads=1` to `0`, and
requires B1 to redden — a guard that accepts an empty replay cannot pass by
doing nothing. `E7_EVIDENCE_DIR` remains the path override for an external
check.

The wait's own line is part of the change, not just the drill: a wait that
crosses 30 s while still being scheduled now says so once, because the
difference between "extended" and "expired" was otherwise only the absence
of a refusal — which is also what a wait that never ran looks like.

172 frames is the count the work-half run returned for the same profile — the
resumed tenant's address space comes back whole and goes back whole. The
serial capture is `evidence/e7_gate_reboot.log` (both boots plus the harness
transcript).

**Run records — B7 under the teeth (2026-11-02, two runs).** The first run
(build id 20261102150403) put the clause over the teeth for the first time: one
invocation and no retries, the capture, then the control and the three breaks.
All seven expected reds landed where increment 22 put them (`descriptor`
B2/B3/B4, `no-fd` B3/B4, `no-heap` B4/B5), the control stayed green, and B7 was
green on all four recordings — with a different reading in each. The control
measured 3,488 bytes below the entry `%rsp` with 57,424 untouched (the stop's
2,648 plus 840 from the resumed tail). `descriptor` never adopted the tenant, so
B7 validated the restarted child's own exit scan (byte-identical to the
control's, because it re-runs the same workload) and did not compare it to the
stop. `no-fd`'s adopted tenant exited exactly as deep as the stop, which the
clause accepts because the monotonic check is `>=` — a faithful restore cannot
be shallower than the capture, but it need not go deeper. The run also exposed
the one gap: `no-heap` left by fault through `process_exit`, whose teardown the
exit report did not ride, so B7 could check only the stop and name the missing
scan.

The report now sits at every teardown — `process_kill` for a non-running
target, `schedule_ring3`'s deferred branch and its sweep of targets that parked
before the tick (scanned where the kill is carried out, not at the request, when
the stack could still grow), and `process_exit` for a fault — always before
`proc_clear_resume_state()` drops the poison identity. The second run (build id
20261102153754) is otherwise the same invocation: rc=0, the same seven reds,
the control green. The `no-heap` recording now carries `stack hwm (exit): …
deepest=2648`, exactly as deep as its stop, B7 compares it like any adopted
tenant (tail 0 deeper), and every recording carries exactly one exit line — the
clause counts them, so a task that reported twice would redden rather than be
read as one. B7's fault carve-out is gone: a recording whose adopted
tenant has no exit line reddens by name, which was checked against the first
run's `no-heap` recording and a control with its exit line removed. Each tooth
directory carries the capture's `boot1.log` and replays standalone. None of
these recordings reaches the deferred branch — the tenant is parked when the
sidecar kills it — so that site has its own live case, below. Evidence:
`evidence/e7_gate_teeth_b7.log` (first run),
`evidence/e7_gate_teeth_exitpass.log` (fault-path scan).

**Run record — the deferred teardown, observed (2026-11-02).** Every recorded
run above kills a parked task, so the deferred branch had only ever been
compiled. `tests/e7_gate_check.sh --selfkill` builds the one image whose gate
stop asks for the running tenant's death (`E7_SELFKILL=1`, compiled out of
every other build) and takes no checkpoint. The transcript, in order: the
stop's stack line; `[E7-GATE] self-kill: process_kill(pid=105) requested while
RUNNING`; `[PROC] PID 105 terminated.`; `[PROC] PID 105 kill deferred (running)
— teardown at next schedule`; then the scheduler's `[PROC] PID 105
'e7.gate.user.0' deferred teardown (killed while running)` immediately followed
by `[E7-GATE] stack hwm (exit): … deepest=2648`. The deferred scan re-measures
the same span (60,912 bytes) and the same deepest point as the stop (2,648,
88.9% headroom), exactly once, and no `[backup] Done:` appears — the tenant was
taken down mid-copy. The sweep this needed is part of the change: a deferred
kill is a property of the kill, not of which task the timer happened to
interrupt, so a target that parks before the tick is torn down on the next
pass instead of waiting to be scheduled. Evidence:
`evidence/e7_gate_selfkill.log`.

**Run record — the `fs_base` tooth, and the consequence it measured
(2026-11-02).** B10's fifth tooth had no arm. It is a restore-time rewrite like
the other three, but it cannot pick its page by hope: a TLS block is written as
well as read, so the arm chooses the shifted base from the record's OWN page
list and requires the captured grant to be writable
(`ep_page_recorded_writable`), printing both values. The run — the same ISO,
`E7G_BUILD=0`, one capture, five replays — carries the sample line
`[E7-GATE] tooth fs_base: the record's fs_base 0x807c208 is re-stamped
0x807b208 (capture=0x807c208 restored=0x807b208) …`; the adoption then reports
`fs_base=0x807b208`, and B2 reddens by name because the capture's boot-1 line
carries `fs_base=0x807c208`. What the tooth measured is more than this design
predicted: the continuation read is issued at `0x30000` and the copy reads
through the file to its `0x80000` EOF probe, and the tenant then dies in the next phase at
a pointer musl read out of the wrong TCB (`#PF error=0x5 addr=0x34
rip=0x80530b3`), before any `[backup]` line. The tooth's declared reds are
therefore B2 and the B4/B5 consequences of that death, with B3 green — which is
exactly what separates it from `descriptor`, where the tenant never adopts and
the copy restarts at `0x0`. The design pass expected the tenant to survive; the
run corrected that expectation rather than the clause, because the fact B2
certifies is the base, and the tenant's death is what a wrong TCB does. All
five recordings replay standalone under the same expectation (`--replay`),
which is how the corrected set was checked without a second boot. The
invocation itself needed two repeats for restore refusals (above), neither a
tooth's red.

**Increment 23 — console read, the first half of the input class
(2026-11-08).** `answer_file` now takes the entry loop's `CharNode`, and a
console descriptor drains bytes that loop has already pushed from the
kernel's console channel. An empty buffer is still `EAGAIN`; a closed
channel is EOF; `read(fd, buf, 0)` succeeds without consuming anything. The
arm is deliberately non-waiting — it never holds the sidecar's single
service thread — so `poll` with a timeout, and a blocking read, were refused
by name at both ends. **Superseded since — see §10.13's poll coda:**
increment 24 landed the timed park and the pending read, guard clause S.
The kernel already stages fd reads and copies the reply payload under its
first-trap clamp, so this is a sidecar-only increment. The new unit test
drives buffered bytes, empty/EAGAIN, zero-length success and close/EOF. It
has not yet been exercised by a live boot; the gate's console writers are
unaffected.

**Increment 25 — `munmap`, the memory class's last seam (2026-11-08).**
`munmap` (11) now crosses the same channel brk and mmap use. The kernel's
first trap refuses a zero or overflowed length, an unaligned address, a
range outside the create's stamped span, or one that starts below the
current break — `-EINVAL` before any post, with the request's words on the
line. A pass stages `addr`/`len`; at the reply the pure verdict re-runs
that ladder against the kernel's OWN span and break and names the page
range, and the apply walks it: every present USER 4 KiB leaf is unmapped,
its translation shot down with `invlpg`, and its frame returned to the
partition. An absent page is already unmapped (a double unmap is success),
and neither `brk_cur` nor `linux_mmap_top` moves — v1 never re-hands a
freed virtual range, so the range waits for teardown while the frames
return. The sidecar's 11 arm is the ladder's twin (guard clause X), answers
0 or `EINVAL`, and keeps no mapping ledger: the kernel's page tables are
the truth. The host test drives every refusal branch, the negative-reply
no-op and the non-zero malformed reply; the sidecar unit test drives the
span/break/alignment/overflow shapes and asserts both cursors stand still;
the probe munmaps the granted arena twice, requires `-EINVAL` below the
break, writes `E7MEM-MUNMAP-OK\n` and marks any other outcome 404 (asserted
absent). Guard clause X/X1–X6 and teeth t123–t128 pin the first trap, the
verdict, the apply, the sidecar arm, the host test, the fixture and both
instrument lines.

**Measured (2026-11-08).** The E3 image was rebuilt (`make x86-iso-e3`) with
the 888-byte payload and booted through `tests/e3_multi_env_boot_check.sh`
(RC=0; 4 live-rootfs lines, no serial drops). The probe's sequence is on the
wire twice — the system POSIX and its watchdog respawn: the arena's first
`munmap` frees one page, the second reports `0 page(s) freed, 1 already
absent`, the below-break call is refused before the post, and the 16-byte
write carries `E7MEM-MUNMAP-OK`. The same boot's real firstuser
(`e7.linux.user.0`) also unmaps its own pages one at a time, and
`E7MEM-MMAP-OK` still appears. No marker-404 line (`num=00000194`) exists.
Evidence: `evidence/e7_munmap_live.log`.

**Run record — the drill's tenant-spawn wait follows host progress
(2026-11-08).** The default `--live` drill could reach D1–D2 only once the
tenant spawned inside the harness's fixed 120 s window. On a slower host
the 45G gate-boot stretch was still RUNNING at that bound — 318,476 serial
bytes and growing — so the harness stopped before the drill could exercise
the wait it exists to test: a host-speed false failure, not a posture that
never came. The drill's spawn wait is now progress-bounded. Any growth in
`boot1.log` restarts a 120 s no-progress stall, and a 900 s absolute ceiling
still bounds a boot that never spawns (`E7G_SPAWN_STALL_S` and
`E7G_SPAWN_CEIL_S`, defaults 120/900). The plain gate keeps its original
fixed 120 s total, so a plain boot that never spawns still fails promptly.
This changes the harness that reaches the drill, not the kernel wait under
test: D1–D2 still exercise the pre-pour wait, whose old fixed bound was
30 s and whose `running`/`wait ended` semantics are unchanged.

The full default `--live` run then passed. The harness printed the extension
note, the stretch completed, the tenant spawned and reached the copy
continuation, and the gate returned to the same boot-2 assertions:

```
note: drill tenant-spawn wait extended past 120s — guest still progressing
(318476 log bytes); stall=120s ceiling=900s
[E7-GATE] stretch-done  0000AFC8 Miters
[E7] firstuser: spawned 0000000B
ok:   D1. the wait outlived the old fixed bound with a sidecar RUNNING (running=1/2)
ok:   D2. the wait never answered (no 'wait ended' line) and the pour still landed
```

B1–B7 stayed green, `payloads=1` and `payload_skips=0`, and a replay of the
same recording passed all clauses. Evidence:
`evidence/e7_gate_drill_adaptive/`; commit `f3c1d19`.

---

### 10.15 Implementation — soft-protected pages for real `mprotect`

**Status.** The representation, checkpoint v3, first-trap/apply path and
sidecar arm below are implemented and built. Before this increment the tree
answered every non-W|X `mprotect` with `ENOSYS` (and W|X with `EPERM`); it now
performs the transition. The live probe has RUN (2026-11-09): the flat probe
and the ELF candidate each mprotected a present brk page to `PROT_NONE`,
wrote `E7MEM-SOFT-OK`, and then took a Ring-3 #PF at that same address with
`error=0x5`. The kernel's line names `1 page(s) soft-protected (P=1 U=0)`;
the task's `exited (code=139)` is the observation, because this shim has no
signal frames to return to. Neither MARKER 405 (mprotect refused) nor 406
(the read succeeded) appeared. The transcript excerpt is
`evidence/e7_soft_mprotect_live.log`. That transcript's firstuser did not
reach its own guard-page call; the dedicated live check now does
(`tests/e7_firstuser_guard_check.sh`, 2026-11-09, exit 0): the real
`aerobackup.musl.elf` issues `sigaltstack(NULL, &old)` (131 answered with
`SS_DISABLE`), so Rust std falls through to its guard-page `mmap` +
`mprotect(page, 4096, PROT_NONE)`, and the kernel soft-protects the page. The
ordered serial lines are `num=00000083 … ok + payload` → `mmap ->
0x00004000000e8000 len=12288 prot=3` → `num=0000000A … ok` → `mprotect
addr=0x4000000e8000 len=4096 prot=0x0: 1 page(s) soft-protected (P=1 U=0)`,
with no firstuser `mprotect … -> ENOSYS`; the mmap line carries the
request's own three-page RW shape before the one-page carve-out, and the
transcript is `evidence/e7_firstuser_guard_live.log`.

The first live run also exposed a second wall on the same path:
`arch/x86/syscall.asm`'s number chain routed rax=131 to `.do_sls_svc_crash`
BEFORE `do_syscall`'s personality branch, so the query became `svc crash:
Service '(null)' not found`, the old `stack_t` stayed zeroed, and std returned
early. 131 is now absent from that chain; SLS still reaches the same handler
through `do_syscall`'s `SYS_SLS_SVC_CRASH` arm, and clause set **R9** keeps it
that way. The live check's own mutation test
(`tests/e7_firstuser_guard_check_smoke.sh`) replays the committed transcript,
a CRLF-serialized copy of it (pinning the serial-line strip), and twenty-one
mutants: one whose firstuser 131 line is `-> ENOSYS` with the guard
mmap+mprotect removed; one where 131 is answered but the guard `mprotect(0xA)`
line is `-> ENOSYS`; one where the mprotect is granted but the kernel's
`soft-protected` apply line is removed; one where the mprotect grant line is
moved before its 131 query, so every line succeeds but the causal order is
wrong; one where the apply line names a different page from the guard mmap
base, so every request succeeds but the page protected is not the page the
mmap reserved; one where the apply names the right page but covers only half
of it; one where the apply protects the page writable (`prot=0x2`) instead of
PROT_NONE; one where the apply omits its `prot` field entirely; one where the
apply keeps addr/len/prot but drops the kernel's
`soft-protected (P=1 U=0)` claim; one where the apply omits its `len` field
entirely; one where the apply carries a non-hex address and must be rejected
as unparseable; one where the firstuser's guard mmap base line is removed,
leaving the apply with no base to match; one where the mmap base carries a
non-hex digit and must be rejected as unparseable; and one where the guard's
mprotect grant line is removed, leaving the apply without a preceding grant; one where both firstuser 131
lines are removed, so the grant and apply remain but the query that must
precede them is gone; one where that same missing-query transcript is
serialized with CRLF, so the named failure must survive both conditions
together; and one where a probe's soft-protect line follows the firstuser
grant and the firstuser apply is gone, so the address assertion must reject
the foreign page; one where the guard mmap is two pages (`len=8192`);
one where it is read-only (`prot=1`); one where the grant line omits its
`len` field; and one where it omits its `prot` field. The checker must fail
each by name, so the assertions cannot rot into "any transcript passes."

**The representation is a present, supervisor-only leaf.** A page made
inaccessible with `mprotect(PROT_NONE)` keeps its frame and its present PTE,
clears the user bit, and sets one of the PTE's software-available bits:

| PTE field | normal user page | soft-protected page |
|---|---|---|
| bit 0 `P` | 1 | 1 |
| bit 1 `W` | from `PROT_WRITE` | 0 |
| bit 2 `U/S` | 1 | 0 |
| bits 3–4 `PWT/PCD` | preserved | preserved |
| bits 5–6 `A/D` | preserved | preserved |
| bit 7 `PS` | 0 (4 KiB leaf) | 0 (4 KiB leaf) |
| bit 9 `SOFT_NONE` | 0 | 1 |
| bits 12–51 | frame | the **same** frame |
| bit 63 `NX` | `!PROT_EXEC` | 1 |

The new constant is `USER_PTE_SOFT_NONE = (1ULL << 9)`; bits 9–11 are
documented as software-available for 4 KiB PTEs, and bit 9 is the one this
design claims. `SOFT_NONE` is a state bit, not a frame bit: the frame mask
never sees it.

**Why this state, and why not the obvious alternatives.** Clearing `P` would
make the frame invisible to the three walks that must still find it:
`env_payload`'s capture (`ep_resolve_ex`), `user_destroy_page_table`'s
teardown, and the `linux_user_page_frame` read-back used by `munmap` and
the brk/mmap unwinds. A side table of protected frames would duplicate page
table state, need its own capture/restore format and teardown path, and
could drift from the PTE. Keeping `P=1` and clearing `U` is the x86
mechanism that denies every Ring-3 access while leaving the frame owned and
walkable by the kernel. There is no read-disable bit on x86, so `U=0` is
also the only honest representation of `PROT_NONE`; `W=0` and `NX=1` make
the state explicit rather than relying on the fault path to infer it.

**Invariants.**

1. A soft leaf is `P=1`, `U=0`, `W=0`, `NX=1`, `SOFT_NONE=1`, `PS=0`.
2. A normal user leaf is `P=1`, `U=1`, `SOFT_NONE=0`; `W` and `NX` are the
   requested protection.
3. `SOFT_NONE` appears only on a 4 KiB leaf, never on an intermediate table.
4. The leaf's frame is unchanged across every `mprotect`; no frame is
   allocated, freed, zeroed, or re-owned by the transition.
5. `USER` and `SOFT_NONE` are mutually exclusive on a captured page.
6. A transition validates the whole range before changing the first PTE; a
   missing, huge, or foreign page leaves every byte of the range unchanged.
7. `mmap(PROT_NONE)`'s no-frame reservation is **not** a soft page. It has no
   PTE, and a later `mprotect` over it returns `ENOMEM` in v1 rather than
   inventing frames the reservation never owned.

**Transitions.** `mprotect` is a page-table transition, not a mapping. The
valid `prot` words map as follows (bits outside 0x7 are `EINVAL`):

| `prot` | leaf after the change |
|---|---|
| `0` (`PROT_NONE`) | soft leaf: `U=0`, `W=0`, `NX=1`, `SOFT_NONE=1` |
| `1` (`R`) | `U=1`, `W=0`, `NX=1` |
| `2` (`W`) | `U=1`, `W=1`, `NX=1` (x86 makes it readable) |
| `3` (read+write) | `U=1`, `W=1`, `NX=1` |
| `4` (`X`) | `U=1`, `W=0`, `NX=0` |
| `5` (read+execute) | `U=1`, `W=0`, `NX=0` |
| `6`/`7` (write+execute) | refused `-EPERM` at the first trap, both ends |

The soft→normal transition clears `SOFT_NONE`, sets `U`, and installs the
requested `W`/`NX` bits; the frame returns unchanged. Normal→soft preserves
the frame and contents, so a later `mprotect(R)` is not a remap and does not
lose data. Each changed page gets one `user_invlpg`; the task is parked in
this trap on this CPU with its CR3 loaded, the same single-CPU posture the
MAP_FIXED replace already relies on.

**Ownership walks.** Three existing readers must learn the new state without
loosening the two copy walks:

- `user_destroy_page_table`'s leaf test becomes `USER || SOFT_NONE` for a
  present leaf; intermediate tables keep their existing user-bit test. The
  soft frame is freed exactly once, by the same `user_frame_refused` and
  frame-owner checks as any other leaf.
- `linux_user_page_frame` (and the brk/mmap unwind's read-back) must accept a
  soft leaf: it is the ownership read, not a copy. It should use a dedicated
  owner walk, or an `accept_soft` parameter, and never become the walk the
  copy plans use.
- `linux_user_copy_out`/`linux_user_copy_in` and `linux_path_measure` keep
  their `U=1` requirement at every level. A soft page is not a buffer the
  sidecar may read or the kernel may write; `U=0` is the security boundary,
  and loosening the copy walk would turn `PROT_NONE` into a decorative bit.

**The page-table helper.** The transition is
`int user_protect_page(uint64_t* pml4, uint64_t va, uint64_t flags)`: a
present-child walk, no allocation, 4 KiB leaves only, returning 0 after
changing one leaf and -1 for a missing or huge page. The caller walks the
whole range once to validate and again to apply, then `user_invlpg`s every
changed page. The helper is deliberately separate from `user_map_page`:
`user_map_page` may allocate intermediate tables from a tenant-supplied
address, while this path must never turn a permission check into a memory
lever.

**The syscall split.** The first trap validates the request words and stages
`addr`, `len`, and `prot` in the existing `mem_stage_*` fields; no new
request struct is needed. It refuses zero/overflowing lengths, an unaligned
address, unknown prot bits, and W|X before any post. The sidecar's 10 arm
repeats the shape and W|X policy and answers success for a valid transition;
it does not choose an address, allocate a frame, or move `MemBrk.cur` or
`MemBrk.mtop`. Unlike mmap, there is no address choice to delegate: the
kernel's page tables are the only truth about which pages exist, so the
reply's apply walks them, requires every page to be a present 4 KiB page in
the task's image, stack, or heap window, and refuses with `ENOMEM` before
mutating anything if one is absent or outside those windows. A negative
sidecar reply passes through unchanged. The sidecar therefore remains the
policy half for W|X and prot shape, while the page-table walk is the
mechanism half; neither end alone can grant a page the other would refuse.

**Checkpoint and restore.** The page-permission word grows one bit:
`EP_PAGE_PERM_SOFT = 0x8`, with `EP_PAGE_PERM_MASK = 0xf`. `ep_perm_of`
records `SOFT` from the leaf and records `USER` only when `U=1`;
`ep_resolve_ex` accepts a present leaf whose leaf is `USER` **or** `SOFT`.
The capture therefore includes a soft page's bytes and records `0x8`
(no `USER`, no `WRITE`, no `EXEC`). The restore's missing-page mapping
sets `USER_PTE_SOFT_NONE` and does not set `USER` when the bit is present;
a blob that sets `SOFT` together with `USER`, `WRITE`, or `EXEC` is a format
refusal, and the live-permission comparison includes `SOFT`, so a replay
cannot silently turn a protected page back into a normal one.

The blob version becomes **3**. The writer emits 3; the reader accepts 2
and 3, because a v2 environment has no soft pages and its existing
permission words remain valid. A v2 reader then refuses a v3 blob by
version rather than misreading it. The directory header and the blob head
must be bumped together, and the existing gate evidence (v2) must still
replay.

**Tests the design requires before it is called landed.**

- Host tests over the pure transition table: every `prot` 0–7, W|X, unknown
  bits, zero/overflow lengths, unaligned addresses, and the soft→normal and
  normal→soft directions with the frame unchanged.
- Fake-page-table tests for `user_protect_page`: present leaf changed,
  missing leaf refused without allocation, huge page refused, soft leaf
  found by the owner walk, and the copy walkers still refusing `U=0`.
- A teardown test that creates a soft leaf and proves its frame is freed
  once; a second teardown of a normal page must be unchanged.
- Capture/restore tests for `EP_PAGE_PERM_SOFT`: v3 round trip, v2 replay,
  soft page mapped `U=0` on a fresh page table, a soft+W/X or soft+USER blob
  refused by format, and a live permission mismatch refused by name.
- Sidecar unit tests for the 10 arm: valid non-W|X grant with no cursor
  movement, W|X EPERM, unknown prot EINVAL, and malformed range EINVAL.
- A live probe task that `mprotect`s a mapped page `PROT_NONE`, observes
  success, and proves a subsequent access faults rather than reading. **Done
  (2026-11-09):** both the flat probe and the ELF candidate wrote
  `E7MEM-SOFT-OK` after the transition and then took a Ring-3 #PF at the
  same address with `error=0x5`; the kernel logged the soft state by name.
  The probe is disposable: this shim has no signal frames, so the task's
  death is the observation, not a handler invocation. **The real firstuser's
  guard call is observed separately** (`tests/e7_firstuser_guard_check.sh`,
  2026-11-09, exit 0): its 131 query and install are answered, its guard-page
  `mprotect(PROT_NONE)` is granted, and the kernel soft-protects the page;
  `evidence/e7_firstuser_guard_live.log`. Source clause set **Y** in
  `tests/linux_personality_check.sh` (and its three smoke teeth) names the
  soft state in the source, and the live transcript names it in the kernel
  line — not merely "mprotect returned 0."

**Implementation order.** (1) the PTE bit, `user_protect_page`, and the owner
walk; (2) teardown and the copy-walk regression tests; (3) the v3 checkpoint
permission bit and restore mapping, with v2 compatibility; (4) the mprotect
first-trap plan, sidecar arm, reply apply, and `invlpg`; (5) the probe, source
clause set Y, and the live evidence. No step is safely reordered: the checkpoint
and teardown must understand the state before the syscall can create it,
or a crash after a real `mprotect` would leak the frame it is supposed to
preserve.

**Coverage added with this implementation.** `tests/user_map_identity_host_test.c`
drives `user_protect_page` in both directions, proves the frame is unchanged,
and refuses a missing leaf without allocation. `tests/env_payload_host_test.c`
captures a soft heap page and restores it after removing its leaf, proving the
pour allocates a frame and installs `P|NX|SOFT_NONE` rather than `USER`. The
sidecar's `mprotect` arm has shape, W|X and no-cursor-movement tests, and the
same host test proves teardown frees a soft leaf's frame exactly once. The checkpoint host test now covers a soft-free v2 replay, a v2 blob claiming the
v3-only soft bit, and soft+USER / soft+W|X permission words with a valid index
CRC. `tests/linux_personality_check.sh` clause set **Y** now pins the contract,
the first trap, the all-pages prewalk/apply, the page-table helper, the sidecar
twin, both host tests and the probe's marker/fault pair; its three new teeth
remove the positive marker, the success-path jump to the soft case, and the
`user_protect_page` call. The live probe has run (transcript above), and the
real firstuser's own guard-page call is verified by its dedicated boot
(`tests/e7_firstuser_guard_check.sh`, exit 0,
`evidence/e7_firstuser_guard_live.log`); clause set **R9** keeps 131 out of
the asm number chain that had been deciding it before the personality branch.

---

### 10.16 What has landed — increment 26 (the signal frame, P1-C's first half)

Increment 10's seam recorded dispositions and refused to run them, because
there was no frame to run a handler in. Increment 26 lands the frame itself as
a **pure function**, and nothing else — the split is deliberate, because the
layout is the one artifact a guest's libc reads unaided and a wrong number in
it fails in the handler rather than here.

- **The contract** (`kernel/linux_abi.h`): `LINUX_RT_SIGRETURN` 15 (named, not
  yet classified), the 952-byte `rt_sigframe` (440-byte prefix plus the 512-byte fpstate) at the kernel's own offsets
  (pretcode 0, ucontext 8, sigcontext 48, sigset 304, siginfo 312), the
  sigcontext's internal offsets (rip at 128, eflags at 136, cs at 144, fpstate
  at 184, reserved1 192..256), and four decisions: `linux_sig_frame_build`,
  `linux_sig_frame_restore`, `linux_sig_default_action` (Linux's action table,
  0..64 total), `linux_sig_delivery_needed` and `linux_sig_park_is_eintr` —
  Linux's EINTR rule (install, not blocked, no `SA_RESTART`) as a predicate
  rather than an inline condition, so increment 27's park flag and the
  sidecar's answer have one named rule to agree on.
- **The mechanism** (`kernel/linux_abi.c`): the builder applies Linux's own
  `align_sigframe` arithmetic (`rsp % 16 == 8` at handler entry), picks the
  alternate stack only for a usable, enabled one under `SA_ONSTACK` (and
  records `SS_ONSTACK`), composes the handler's mask as
  `blocked | sa_mask | the signal` minus `SA_NODEFER`, writes `cs = 0x33`,
  and fills `siginfo`'s `si_signo`/`si_code`/`si_addr` (a real crash reporter's
  three fields). It refuses — `-EINVAL`, before any write — a short buffer, a
  signal outside 1..64, a `SIG_DFL`/`SIG_IGN` handler, a zero restorer (a
  handler that cannot return), and a stack with no room. Restore refuses a
  short frame and one whose `cs` is not `0x33` — the one field a forged frame
  cannot pick correctly.
- **The layout is pinned by the compiler, twice**: a mirror of `sigcontext`,
  `ucontext` and `rt_sigframe` in the .c plus twelve `_Static_assert`s tying
  each field to the published offset. That is not ceremony: the sigset has
  two live numbers and the tree keeps them apart by name — the frame's is
  `LINUX_SIGFRAME_SIGMASK 304u` (pretcode 0, ucontext 8, sigcontext 48, its
  256 bytes, then the sigset), while the assert *inside* the ucontext reads
  `offsetof(struct LinuxUContextMirror, uc_sigmask) == 296` in
  `kernel/linux_abi.c` — 304 − 8, the ucontext's own offset. Tooth **t132**
  is that distinction as a guard: it edits the frame literal 304 → 296 and
  demands clause **P** redden (`tests/linux_personality_check_smoke.sh`).
  What the tree does not carry is the build log behind the recollection that
  increment 26's *first* build failed on this assert: the assert's text, both
  numbers and the tooth are checkable, the order of events is not, and
  establishing it would need that revision's compile output committed under
  `evidence/`.
- **Named limits, in the header where they cannot be missed**: increment 37
  closed `fpstate` for the legacy FXSAVE set (frame is 952 bytes, pointer rsp +
  440, fxsave at delivery and fxrstor at rt_sigreturn with MXCSR masked; AVX/
  xsave state and per-task XMM switching are still absent), and increment 26's
  **no delivery** — nothing writes a user stack, touches CR2 or hooks
  return-to-user, and `rt_sigreturn`'s table row stays absent until a real
  census run (increment 27) rather than being added on belief.
- **Evidence**: `tests/linux_sigframe_host_test.c` (71 `CHECK` sites: offsets as
  literals, the entry shape, `cs` both ways, altstack plus its disabled/tiny
  fallbacks, the mask with and without `SA_NODEFER`, the build/restore round
  trip, the EINTR/`SA_RESTART` split, and the deliberate-absence assertion);
  `tests/linux_personality_check.sh` clauses **P–P4**; four new teeth in
  `tests/linux_personality_check_smoke.sh` (offset edited, rip assert dropped,
  entry-align case removed, dispatch smuggled in) — 139 teeth in that run, all
  biting. `make x86-iso` still builds.

**What increment 27 needs before a live arm is worth wiring**: the
return-to-user delivery hook (frame write through the validated copy path, RIP
handed to the handler), the `rt_sigreturn` row *with* its census trace, the
sidecar's `-EINTR` answer on the parked forward, and `CR2` for `SIGSEGV`.
Until those land, clause **P4** refuses the increment being read as delivery.

---

### 10.17 What has landed — increment 27 (the delivery's mechanism)

Increment 26 built the frame; this one gives it somewhere to go, and gives
the park a way to end. Four pieces, all of them mechanism, none of them a
claim that the live arm works:

- **The request** (`struct LinuxSigDeliverReq`, 80 bytes): the sidecar's act
  words — signo, code, addr, handler, restorer, flags, mask, the thread's
  blocked set, the altstack — decoded from a fixed reply payload by
  `linux_sig_deliver_req_parse`. Exactly 80 bytes: 79 is truncated and 81 is
  a different message, and neither is repaired. The struct's size is pinned
  to the wire length by a `_Static_assert`, and the decoder refuses a signo
  outside 1..=64, a `SIG_DFL`/`SIG_IGN` handler and a zero restorer before the
  write path exists to be reached.
- **si_addr from the fault, not from habit** (`linux_sig_si_addr`): CR2 for
  SIGSEGV and SIGBUS, RIP for SIGFPE and SIGILL (CR2 is stale on those), the
  sidecar's own address for a software-sent signal, and — the case that makes
  the function worth having — `cr2 == 0` for a NULL deref is returned as an
  *answer*, not mistaken for "no address".
- **The hook's core** (`linux_sig_deliver`): build the frame from the
  interrupted context plus the request, then write those frame bytes through
  `linux_user_copy_in` against the task's own cr3, returning the handler's
  entry context (RIP = handler, rsp = frame, RDI = signo) and the mask to
  install. The copy is two-phase, so a read-only or unmapped stack is
  `-EFAULT` with the guest's bytes untouched — asserted by sentinel in the
  host test. **Registers are not applied here**: the return-to-user caller
  owns that, which is what keeps this half host-testable against fake tables.
- **The park's wake** (sidecar): `park_interrupt` — arrived-and-unblocked, a
  `DISPO_HANDLER`, and no `SA_RESTART` — answers a parked console read or
  poll with `-EINTR` and clears the pending bit. A restartable handler leaves
  the park alone (Linux restarts the syscall). Its code is `CAP_EINTR (-33)`,
(-21..-32 are M1's network frontier, so the family moved past it),
  mapped to `-EINTR` through §5.7 like every other code: it is *not* EAGAIN's,
  because a caller retries an EINTR and must not retry a would-block.

**What this is still missing, and it is the load-bearing part of "live":**
nothing calls `linux_sig_deliver` yet. The reply that would carry the 80-byte
request has no shape in `chan.c`'s deliver (a tkill stages no payload, so the
bound would refuse it), the sidecar's tkill arm still answers `E_NOSYS` to a
handler instead of emitting the request, and the dispatcher's reply-apply has
no arm that installs the returned entry context into the task. Until those
three land, a handler still does not run — and the guard says so: **P4** pins
that the only writer is the validated copy, **P5** that the EINTR rule is one
rule in two languages, and `rt_sigreturn` remains `LSC_UNKNOWN` with no
dispatcher mention (clauses P2, P4), which is the one thing this increment is
not allowed to fake.

**Evidence**: `tests/linux_sigdeliver_host_test.c` (32 checks in that
run — the decoder's three refusals, six si_addr cases, and a real delivery
through fake page tables: entry shape, pretcode, sigcontext, `cs = 0x33`,
the composed mask `0x406` with and without `SA_NODEFER`, `-EFAULT` on a
read-only and on an unmapped stack with the sentinel untouched); the sidecar's
`a_parked_forward_is_woken_only_by_a_handler_without_sa_restart` (six cases,
one per branch of the rule); guard clauses **P4–P8**; teeth t143–t148
(EAGAIN code, map row deleted, si_addr case nudged, length refusal loosened,
second writer, sentinel assertion removed).

---

### 10.18 What has landed — increment 28 (the delivery, wired)

Increment 27 built the mechanism and said plainly that nothing called it.
This one connects the three ends, and a handler is now entered by the same
reply channel the rest of the shim already uses — no new protocol, no
second queue:

- **The plan** (`linux_fd_reply_plan`): tkill stages `LINUX_STAGE_SIGFRAME`
  with **no user destination** (dst 0) and a bound of exactly 80 bytes — the
  bytes are the kernel's instruction, not something owed to a pointer — and
  `linux_reply_shape_ok` demands `ret == 0 && n == 80` for that number, so a
  short or padded answer is refused before anything is built.
- **The sidecar** (`LINUX_TKILL`'s handler arm): instead of the old
  record-only `E_NOSYS`, it answers `Answer::SignalFrame` with the 80-byte
  request, moving its own mask to `blocked | sa_mask | the signal` (minus the
  signal under `SA_NODEFER`) *before* the reply, and sending it through
  `reply_bytes` so the kernel sees 72 + 80 with a zero status and an echoing
  num. The old contract's test is retired and replaced by two: the request's
  field-by-field contents, and "a handler never falls back to its default".
- **The kernel's arm** (`chan.c`): the SIGFRAME branch bypasses the pointer
  copy path entirely and calls `linux_sig_reply_apply`, which decodes the
  request, reads the interrupted context out of the park context, calls
  `linux_sig_deliver` (frame built, written through the validated copy), and
  installs the entry context back into the park context. **A second writer
  still does not exist**: the only store into a user page is
  `linux_user_copy_in`.
- **The entry** (`cap_resume_linux_sig`): the return path rebuilds its frame
  from `park_ctx`, so installing RIP at word 1, the frame's rsp at word 8 and
  the signo at word 9 *is* the jump into the handler. It is
  `cap_sysret_resume`'s push-and-sysret — the code the boots already
  validated — with `do_syscall` removed (the syscall has been answered) and
  **no `swapgs`**: this runs inside `do_syscall`, already in the kernel view.
  `CapParkCtx`'s size is asserted at 120 bytes where the layout is defined.
  Every refusal (bad request, builder refusal, `-EFAULT`, failed install)
  returns an errno with the task's memory untouched and the park intact.

**What a live arm will and will not do**: a task that raises a
handler-disposed signal will now *enter* its handler. It will not get out of
it — the handler returns through the restorer, which issues `rt_sigreturn`,
and that number is still `LSC_UNKNOWN` (clauses P2/P4): the sidecar answers
`-ENOSYS` and the return path breaks there. That row needs a real census
trace, not a belief, and it is the next increment's whole subject. Two
smaller named gaps: `linux_cr2` is not yet captured by the page-fault path,
so a `SIGSEGV` delivery names the request's address (a software-sent signal
is exact; a fault-derived one is not yet), and the *reveal* path —
`rt_sigprocmask` unblocking a pending handler-disposed signal — still refuses
by name rather than delivering from inside that syscall.

**Evidence**: `tests/linux_sigdeliver_host_test.c` now 49 checks (the park
bridge's read/install round trip, both short-context refusals, and the
install-by-offset assertions); sidecar 77 tests; guard clauses **P9–P11**
(the wire's three ends agreeing on one length, the install's offsets and the
resume's absent `swapgs`, and one mask in two languages with the resume
reachable only after a successful install); teeth t149–t152 (plan bound
narrowed, sidecar back to record-only, install word nudged, chan.c's branch
deleted). `make selfhost-bootimage` and `make x86-iso` both exit 0.

---

### 10.19 The live proof — a handler actually runs in ring 3

Increment 28's wiring was asserted from source: host tests, a guard clause
and teeth, with the honest note that no boot had entered a handler. This is
the boot.

The fixture is the probe that already ran at every boot
(`fixtures/e7_linux_probe.S`, spawned by `entry.rs` through the real
`create`), extended at the end of its flow rather than beside it. The
cheapness is the point: no new fixture, no new spawn hook, no new archive
variant, no new QEMU recipe — the existing probe now also measures the
delivery.

- **Order, and why it is this order.** The probe's last step was already
  terminal: it soft-`mprotect`s a page to `PROT_NONE`, writes its marker and
  then *reads* the page, which must `#PF` and kill the task (that death is
  the mprotect's proof). A handler that cannot yet return is equally
  terminal, so the two compose: the probe arms the soft page, installs
  `SIGUSR1 -> .Lhandler`, raises it with `tkill`, and **the handler** writes
  `SIGHAND-OK` and then performs the soft case's marker write and its
  fault. Nothing the probe proved before was dropped, and the fault at the
  end now happens in ring-3 code the kernel jumped to.
- **What the boot shows** (`tests/linux_signal_probe_check.sh`, which copies
  its serial log to `/tmp/e7_signal_probe_boot.log` on every run; that copy
  is machine-local and uncommitted, and `evidence/` holds none, so the lines
  below record the increment's boot rather than a committed transcript — a
  copy of that log under `evidence/` is what would commit them):

  ```
  [E7] sig 10 (code 0) -> handler 400000000427, frame 400000004c98, mask 200
  [E7] linux: num=00000001 child=e7.linux.probe.0 write ok len=11 |SIGHAND-OK.|
  ```

  The first line is the kernel's own — a frame was built at
  `0x400000004c98` and the handler's mask is `0x200`, which is bit 9:
  SIGUSR1's own bit, the number the sidecar computed and the kernel
  installed. The second is the fd class logging the **handler's** write,
  attributed to the probe's task (`e7.linux.probe.0`) — the bytes
  `SIGHAND-OK` are only in `.Lhandler`, so the code that ran is the code
  the kernel jumped to. Markers 409 (the `tkill` returned), 410 (the install
  refused) and 411 (a handler returned into the restorer) were all absent,
  and the probe's earlier markers were all present in the same run.
- **What it still does not show, by construction**: the handler finishes the
  soft case and dies instead of returning — `rt_sigreturn` still has no
  table row, so a handler that returned would forward 15 and come back
  `-ENOSYS`. Marker 411 exists to make that failure loud if anyone changes
  the handler's tail before the row lands.

### 10.20 The return trip — a handler that comes back, and the row's trace

Increment 29 closes the gap 10.19 named. Two things had to be true first: the
number had to be *measured* rather than assumed, and the frame had to hold the
right mask.

- **The census.** §5.6's rule is that a table row is built from a measured
  trace. The candidate's own artifact (`tools/linux_syscall_census.txt`) was
  the wrong instrument here: the backup operation never returns from a
  handler, so 15 never appears in it. `tools/linux_rt_sigreturn_census.sh`
  measures the flow the row exists for — a two-function program that installs
  a handler, raises it, and lets it return, traced with `strace -f`,
  entry-counted, in the same columns and with the same provenance block
  (method, binary sha256, host, date) as the candidate artifact. Result:
  `tools/linux_rt_sigreturn_census.txt`, one row — `15 rt_sigreturn 1` — and
  the program exits 0, which is the return landing. The table cites the
  artifact by path; guard clause P13 asserts the row, its provenance columns
  and its presence in both the table and the host test, and tooth t154
deletes the row to prove the clause reddens.
- **The mask the frame had to carry.** Increment 26's builder stored the
  *handler's* mask (`blocked | sa_mask | the signal`) at `uc_sigmask`
  (offset 304). That is the wrong field: Linux's frame setup copies
  `current->blocked` there *before* adding `sa_mask` and the signal, and
  `rt_sigreturn` restores from it. A frame storing the handler's mask leaves
  the signal blocked forever after one return — the exact defect the P11
  test could not see, because both ends agreed on the wrong number. The
  builder now writes `spec->blocked`, the host test asserts that the frame's
  mask and the entry mask are *different numbers* (`0x2` vs `0x406`), and the
  boot below shows the restored mask as `0`.
- **The restore, split by what each side owns.** The handler's restorer is
  its own guest code (`mov $15, %eax; syscall`). The number is classified
  `LSC_SIG` and forwarded like the rest of the sig class — the sidecar owns
  the mask, so it puts back the `saved_mask` it captured when the delivery
  happened, and refuses a 15 with no handler entered (`-EINVAL`, nothing
  mutated). The frame is *not* the sidecar's: only the kernel can walk the
  task's page tables, and the frame address is whatever `rsp` the handler was
  entered with (`park_ctx.user_rsp`). So `linux_sig_return_apply()` reads 440
  bytes through `linux_user_copy_out` against the task's own cr3 (a frame the
  task unmapped is `-EFAULT`, never a ring-0 fault, and a forged `cs != 0x33`
  is refused by name), restores the registers and the mask, clears
  `linux_sig_active`, and resumes into the interrupted context.
- **RAX had to join the context.** `cap_resume_linux_sig` hardcoded
  `xor %eax, %eax` — correct for a delivery (nothing was returned) and wrong
  for a return (the interrupted syscall owes its caller the value it had).
  The park bridge gained word 15 (`CapParkCtx` is 128 bytes, asserted where
  it is defined), the resume loads `120(%1)`, and a delivery installs 0 there.
  Guard P15 and tooth t156 pin it.
- **The boot** (`tests/linux_signal_probe_check.sh`, whose
  `/tmp/e7_signal_probe_boot.log` copy is the same uncommitted one §10.19
  names; `evidence/` holds none). The probe's handler now ends by jumping
  to its restorer instead of into the soft case's death, and the code after
  the `tkill` is where the return lands:

  ```
  [E7] sig 10 (code 0) -> handler 400000000441, frame 400000004c98, mask 200
  [E7] linux: num=00000001 child=e7.linux.probe.0 write ok len=11 |SIGHAND-OK.|
  [E7] rt_sigreturn: restored rip 400000000415 rsp 400000004e60 rax 0 mask 0
  [E7] linux: num=00000001 child=e7.linux.probe.0 write ok len=10 |SIGRET-OK.|
  ```

  Four lines, four different authors: the kernel's delivery (frame at
  `…4c98`, handler mask `0x200`), the handler's own bytes from ring 3, the
  kernel's restore (`rip 0x415` is the instruction after the `tkill`, `rsp`
  back at `0x4e60`, mask `0` = the pre-handler set), and finally the probe's
  `SIGRET-OK`, written by code that only runs if the interrupted context came
  back. Markers 409/410/411 stay absent; the probe still ends in the soft
  `PROT_NONE` death, which is now the flow *after* a completed return.
- **Named remainders.** The alternative stack (`sa_restorer` on the guest's
  own `SA_ONSTACK` stack) is still the kernel's synthetic frame, not the
  guest's trampoline; `rdx`-carried `ucontext` details beyond `uc_sigmask`
  are not restored; and a signal delivered *during* a restorer's single
  instruction window is still not restartable. None of them are reachable
  from the flows measured so far.

### 10.21 What has landed — increment 29b (the return trip's gate)

Increment 29 split the return trip by ownership — the sidecar restores its
mask, the kernel restores the frame — and then gated the kernel's half on the
wrong question: `chan.c` restored unless the apply had answered `-EPROTO`. But
`-EPROTO` is "the reply was not the request struct", not "the sidecar said
yes"; the sidecar's own refusal of a 15 with no handler entered (`-EINVAL`,
nothing mutated) passes that test and was therefore *restored anyway*, with its
errno discarded. Two effects, both silent: the task resumes into a frame whose
mask the sidecar never unwound, and the caller is handed a context instead of
the error Linux would have faulted on.

The gate is now the sidecar's answer, named once:

- **The contract** (`kernel/linux_abi.h`, `linux_abi.c`):
  `linux_sig_return_reply_ok(num, rax, status)` — pure, and deliberately three
  questions rather than one. `num == 15` because the gate belongs to
  rt_sigreturn, not the sig class (a successful `rt_sigprocmask` must not
  resume through a frame nobody pushed); `rax != -EPROTO` because a reply that
  never applied leaves `status` at `describe`'s zero, which is *not* the
  sidecar's; and only then `status == 0`, which is the one status its 15 arm
  sends after putting `saved_mask` back.
- **The mechanism** (`kernel/chan.c`): the branch is `if (15) { if (!gate)
  return rax; …restore }` — a refusal falls through to the rax the §5.7 map
  already produced, so the task hears `-EINVAL` with its frame untouched. The
  old `rax != (uint64_t)(int64_t)(-LINUX_EPROTO)` shape is gone by name, and
  clause P16 fails if it comes back.
- **The checks.** The host test drives all four answers (open, sidecar
  refusal, never-applied, wrong number) before it drives the restore itself;
  clause P16 pins the predicate's three lines, the call site and the removal
  of the old condition; tooth `t158` rewrites the gate to `0 && …`, which
  restores on any applied reply — the exact defect — and reddens P16.

What this does *not* change: the boot's success path. `status == 0` was already
the only reply the 15 arm sent on a real return, so the live flow still ends in
`[E7] rt_sigreturn: restored …` and `SIGRET-OK`; what is new is that the
refusal branch now has a named condition, a host test and a tooth instead of
riding on a negative.

### 10.22 What has landed — increment 29c (the refusal, on a boot)

29b's refusal branch was proven only where the tree can see it: the host test
drove all four gate answers and tooth `t158` reddened P16 when the gate was
rewritten to restore anything. Neither shows what a boot shows — that a real
ring-3 task issuing 15 with no handler entered hears `-EINVAL`, keeps running,
and sees no restore.

The probe now measures it, in the same boot as the return trip. Before it
installs SIGUSR1 (the new head of `.Lsig_try` in
`user/sidecar/fixtures/e7_linux_probe.S`), it issues `rt_sigreturn(15)` with
nothing delivered: the install is later in the same flow, so "no handler
entered" is a property of the program's order rather than a claim. The
sidecar's 15 arm refuses by name (`E_INVAL`, nothing mutated), the gate
declines to restore, and `chan.c` falls through to the rax the §5.7 map
produced — so the task must see exactly `-22` (`-EINVAL`). It then writes
`SIGRET-NOHAND-OK` through increment 5's fd seam, a marker that can only
appear if the syscall returned as an errno and the task continued at the
instruction after it, and goes on to arm the soft page and run the delivery
and return trip that end the boot.

What the check asserts (`tests/linux_signal_probe_check.sh`): the marker is
present; the boot carries **exactly one** `[E7] rt_sigreturn: restored …`
line — the handler's own return — so a second one can only be the refused 15
restoring anyway; the marker precedes that line; and MARKER 412 (the refusal
answered with anything but `-EINVAL`) is absent. Clause P17 pins both halves
of that binding, and tooth `t159` widens the expected errno to `-1`, which
leaves the boot silent but reddens P17 — the check names the number, so the
number cannot drift unnoticed.

What this does *not* prove: that a 15 carrying a *forged* frame in a task
that never had a delivery is refused by the kernel too. The kernel's own
`linux_sig_active` guard in `linux_sig_return_apply` refuses that shape after
the gate, and this boot's refusal never reaches it because the sidecar answers
first. This section rests on the same uncommitted boot: the check leaves
`/tmp/e7_signal_probe_boot.log` (§10.19) and `evidence/` holds no copy, so
the one-restore-line and marker-order claims are the increment's record of
that run; a committed copy of the log would evidence them.

### 10.23 What has landed — increment 30 (the thread-exit glue)

The thread group could create a sibling and let it exit, but nothing observed
the exit the way a pthread does: `CLONE_CHILD_CLEARTID` was *deliberately
absent* from the clone allowlist, `set_tid_address` was "stored and ignored",
and `set_robust_list` did not exist. So `pthread_join` could only hang and a
robust mutex could only lie, however correct the group substrate was.

This increment adds Linux's two exit duties, both kernel-local for the same
reason futex is (the word lives in the group's page table, which the sidecar
does not have, and the waiter is a descriptor this scheduler parks):

- **The contract** (`kernel/linux_thread.h`): `LINUX_CLONE_CHILD_CLEARTID` in
the allowlist with the plan carrying its word; `LINUX_SET_ROBUST_LIST` (273),
the 24-byte head, Linux's 2048-entry walk bound, `FUTEX_OWNER_DIED|tid` and the
tid mask; and three pure decisions — `linux_ctid_ok`,
`linux_robust_list_ok`, `linux_robust_died_word`, `linux_robust_word_addr`
(incl. the negative-offset-underflow and canonicality refusals).
- **The mechanism** (`kernel/process.c`): `linux_thread_exit_glue(pd)`, called
once at the top of a thread's own exit while the group's root is alive. It
writes 0 into the clear-TID word through `linux_user_copy_in` and wakes that
futex; then reads the robust head, walks entries (bounded, stopping at the head
or the first unreadable entry), and for every word the dead thread still owns
writes `FUTEX_OWNER_DIED|tid` and wakes one waiter. A word it does not own is
left alone; the next pointer is read before the word is touched.
- **The seam** (`kernel/syscall_dispatch.c`): clone passes `args[3]` into the
plan; `set_tid_address` (218) is still answered by the sidecar (that arm is
where `tkill`'s tid echo is recorded), but the kernel captures the word at the
first trap; `set_robust_list` (273) is answered wholly in the kernel and
refuses anything but the 24-byte canonical head.
- **The census.** 273's row is not belief: `tools/linux_robust_list_census.txt`
is a strace trace whose count is **2** for a one-call program — glibc registers
its own robust head at start-up before `main`, then the program registers its
own. That is the measured version of §6.1's claim that a libc asks for this
before any application code runs.

What is deliberately not promised, and named: `CLONE_PARENT_SETTID` and
`CLONE_CHILD_SETTID` stay refused (a parent's write is a different promise), a
mutex being locked at the instant of death (`list_op_pending`) is not marked,
and the `exit_group` path runs no per-thread clear (a whole-group exit leaves
nobody to join).

**The checks.** `tests/linux_clone_host_test.c` grew from 34 to 44 checks — the
flag accepted, its word carried, a non-canonical word refused *before* the
child exists, the owner/mark arithmetic, both offset directions and the two
refusals. `tests/linux_syscall_table_host_test.c` gained 273 (54 checks). The
increment also reports one thing it walked into: increment 29 added the 15 row
to the table but not to that test's `want[]`, so the length clause —
`linux_syscall_table_len == sizeof(want) / sizeof(want[0])`, still the clause
at that test's end — would have reddened on any run between the two. The
mechanism is checkable and checked; the history is not. Today both sides are
48 and the 15 row is in `want[]`, and this repository's E7 work lands as one
squashed commit (`cf73abd`), so no revision of the test records the red. The
"since then" is the increment's account; a pre-fix run of that host test is
what would settle it. Clause **Z6** pins every half above and tooth
**t160** drops the owner check, which would mark a live sibling's mutex dead.

**The live arm** is the existing two-thread probe, now pthread-shaped at
syscall level: clone carries `CLONE_CHILD_CLEARTID` with the shared tid word,
the parent stores the child's tid there and parks on it, and the child
registers a robust list owning one word and exits with `exit(60)`. The parent
then reads back `0` and `FUTEX_OWNER_DIED|tid` and prints `E7TG-CTID-OK` /
`E7TG-ROBUST-OK` — markers only the joiner can write after the words changed —
and the check reads the kernel's own `[E7] clear-TID:` and
`[E7] robust list: TID … walked 1 entries, released 1` lines beside them.
The join accepts a wake (rax 0) or an already-cleared word (`-EAGAIN`) because
a preemptible probe can lose the wake to the timer between releasing the child
and parking; the state it verifies is the same either way.

The pass is unrecorded: no serial under `evidence/` carries `E7TG-CTID-OK`,
`E7TG-ROBUST-OK`, a `[E7] clear-TID:` line or a robust walk, and
`tests/linux_thread_probe_check.sh` keeps its log only on failure (`:219`).
A committed transcript of a green run — both markers beside the kernel's
clear line and its one-entry walk — is what would evidence the arm; the
tree holds none.

### 10.24 What has landed — increment 30b (the clear on every death)

30's glue ran from `linux_thread_exit()` alone, which is `exit(60)`'s path. A
thread that died any other way — a fault, a kill, `exit_group` — never cleared
its TID word, so a joiner parked on it would wait forever, and the robust list
it still held stayed owned by a dead thread. Linux clears in `do_exit`, on
every path.

The hook moved to the three sites every Linux death actually passes through:

- **`linux_descriptor_release()`** — the descriptor-level death: `exit(60)` and
the deferred-kill sweep. The call is placed *before*
`proc_clear_resume_state()`, which is what zeroes the very words being
honoured; `linux_thread_exit()` keeps no call of its own.
- **`process_exit()`** — the fault path's own call: the glue runs here before
`proc_clear_resume_state()`, which would otherwise zero the words it honours,
so a #PF death does not reach the group teardown with nothing left to take.
The comment at the call records the measured bug: a #PF'd thread's joiner
stayed parked because the teardown found nothing to clear.
- **`linux_group_release_all()`** — the group-fatal teardown behind
`exit_group`, a kill, and a sibling's fault: every member runs the glue while
`g->cr3` is still alive, before `linux_group_destroy()`. The wakes there are
no-ops by construction (a private futex is keyed by group and no member
survives), so the state change is what the path owes.

The sites overlap — a faulted thread runs `process_exit`'s own call and then
the group teardown in the same function, and the last thread of a group runs
the descriptor funnel and then the group funnel — so the promise is made
idempotent structurally: `linux_thread_take_exit_words()` hands the two words
out once and clears them,
and the glue returns early when it is owed nothing. `tests/linux_clone_host_test.c`
drives that directly (70 `CHECK` sites): both words taken once, the **second call
takes nothing**, one-word-only still counts as work, a thread that registered
neither owes nothing, a NULL descriptor is not a fault, and the call leaves
the tid/cr3/pid alone so a dying thread stays resolvable.

Clause **Z7** pins the shape by site rather than by hope: three glue calls
in `process.c` — the descriptor funnel's, the fault path's own in
`process_exit` (before the clear that would drop the words), and the group
funnel's member loop — the first two above their `proc_clear_resume_state`
calls, and none left in `linux_thread_exit`; tooth
**t161** deletes the group-teardown call, which leaves the fault and
`exit_group` paths silent again — precisely the defect this increment fixes.
The `exit(60)` live arm from §10.23, `tests/linux_thread_probe_check.sh`,
keeps its I5 half: the parent writes `E7TG-CTID-OK` / `E7TG-ROBUST-OK` only
after reading back the cleared word and the `FUTEX_OWNER_DIED` mark, and the
check also reads the kernel's own `[E7] clear-TID: TID <tid> word 0x…`
line and its one-entry robust walk. `a110bec` did edit this file, but only
to add the P1-A forward marker (+16 lines, no I5 assertion touched). A boot
cannot say which call site the glue reached, though:
`linux_thread_exit_glue()` prints the clear line itself
(`kernel/process.c:1359`), so every caller writes the same line, and only
Z7's source pins tell the funnels apart. The pass is unrecorded —
`evidence/` holds no serial log from this arm, and the check keeps its log
only when a check fails (`tests/linux_thread_probe_check.sh:219`). A
committed transcript of a green run (both markers, the clear line, the
robust walk) is what would evidence it; nothing in the tree does.

### 10.25 What has landed — increment 30c (the joiner those paths wake)

Calling the glue on the fault and `exit_group` paths was necessary but not
sufficient. `linux_group_release_all()` ran `linux_futex_forget_group()`
*before* its member pass, so on exactly those two paths the clear wrote 0 and
its futex wake found nobody: the word went away but no joiner was released,
and a `[E7] clear-TID … joiner woken` line would have claimed otherwise. The
teardown now runs, in order:

1. **every member's glue** — while the root is alive *and* the group's waiters
   are still registered, the order Linux's `do_exit` gives (clear, wake, then
   the rest of the group);
2. `linux_futex_forget_group()` — after the wakes, before any descriptor is
   released, so no descriptor is ZOMBIE with a live waiter and no tick between
   here and the destroy can resume one whose stack is about to be freed;
3. the release pass (reports, resume state, syscall stacks, ZOMBIE) and the
   one destroy.

Nothing is scheduled between 1 and 3 — the whole teardown runs inside the
fault/kill/exit dispatch with IF=0 — so a woken member cannot execute before
it is released. The clear line now reports what it did (`… cleared, joiner
woken (n=%u)`): a boot can tell a real wake from a silent one, and the count
is what the live arm asserts.

**Two live arms** (`tests/linux_thread_death_check.sh`), both spawned by
`e7_thread_death.rs` through the real create path:

- `e7.tdeath.fault.0` (`fixtures/e7_thread_fault_probe.S`) — one cloned thread
  registers a robust list owning one word, a second cloned thread parks on the
  first one's CLEARTID word, and the first dies by reading a `PROT_NONE` page
  (Ring-3 #PF, no handler). Required lines: the #PF, the clear of `0x…78` with
  `n≥1`, the same word's `futex wake … woken=1`, `walked 1 entries, released
  1`, one group teardown *after* the clear, and **no** `thread exit: TID n`
  line — the thread never took exit(60).
- `e7.tdeath.group.0` (`fixtures/e7_thread_groupexit_probe.S`) — the same two
  words owed, but the leader calls `exit_group` (231) with both threads alive;
  the same five lines are required for its `0x…58` word, with the exit_group
  request line present.

The two arms use different word offsets (`0x78` / `0x58`) so a boot log
identifies which path produced a clear without guessing from ordering alone.

Building the arms found three more real defects, all fixed here:

- **The fault path dropped its own words before the glue.** `process_exit()`
  calls `proc_clear_resume_state()` — which zeroes `linux_clear_tid` and
  `linux_robust_list` — before the group teardown. A thread killed by a #PF
  therefore had nothing left to clear: the boot showed the #PF, the group's
  one teardown and no `clear-TID` line at all. The glue now runs in
  `process_exit()` immediately above that call, while the pages are mapped;
  the teardown that follows is the no-op the consumption rule buys.
- **The arms had to be created from the event loop, not at boot.** A
  synchronous create at boot answers `-EAGAIN` ("group cap or resources
  exhausted"): `PROC_MAX` is 16 and the probe fleet already holds every slot,
  while each arm needs three descriptors. They are now created from the
  sidecar's loop, retrying every few passes until the same real create path
  succeeds, and each fixture retries an `EAGAIN` clone the way glibc does.
- **The fault's own delay was too short to arm the wake.** With the faulting
  thread driving a 20 ms window, the joiner was cloned but never scheduled
  inside it, so the clear woke nobody (`n=0`) and the arm failed for a
  scheduling reason instead of testing its claim. The leader now waits for
  both children's flags, settles for 200 ms and only then releases the fault,
  so the wake always has a parked waiter to find.

Those three observations are the increment's account: each came from an
intermediate boot of uncommitted work, and `evidence/` holds no log from
any of them; `tests/linux_thread_death_check.sh` copies its boot log only
on failure (line 226), to `${E7TD_LOG:-/tmp/linux_thread_death_boot.log}`,
so a green run leaves nothing behind. What the tree does show is the
corrected shape each account names: the glue in `process_exit()` above the
clear (`kernel/process.c:1595`, the clear at 1601), the create loop that
retries every fourth pass with its `-EAGAIN` rationale in the comment
(`user/sidecar/src/entry.rs:1090`), and the 200 ms settle in the fixture
(`user/sidecar/fixtures/e7_thread_fault_probe.S:138`). A committed pre-fix
boot log — the #PF, the group teardown, no `clear-TID` line — is what
would settle the first, and a boot-time `-EAGAIN` line plus an `n=0` clear
the others; nothing in the tree records any of the three.

Clause **Z8** pins the ordering (glue loop < forget < release pass), the wake
count in the line, both fixtures, the module, both spawn sites and the live
check; tooth **t162** re-inserts a `forget_group` call *before* the glue loop,
which leaves every word cleared and every joiner parked — the exact silent
shape this ordering removes, and invisible to Z7.

### 10.26 What has landed — increment 31 (P1-C: the fault's own delivery)

A ring-3 fault was the last signal source with no delivery. `tkill` reaches the
sidecar and comes back as an 80-byte request the kernel turns into a frame; a
`#PF` has no syscall behind it and cannot be parked, so it killed the thread
whatever its disposition said. Worse, `pd->linux_cr2` — the value every
delivery's `si_addr` is computed from — was declared and read but never
assigned, so even a delivered `SIGSEGV` would have named address 0.

**What landed.**

- **A kernel copy of the four fault signals' actions.** `struct LinuxFaultAct`
  (`handler`, `flags`, `mask`, `restorer`) for `SIGILL`(4), `SIGBUS`(7),
  `SIGFPE`(8) and `SIGSEGV`(11), recorded at `rt_sigaction`'s first trap from
  the same 32 bytes the forward already carries, through the same validated
  walker. It is per descriptor and cleared with the rest of the slot state, so
  a reused slot cannot run its predecessor's handler.
- **A pure planner.** `linux_fault_sig_plan()` answers `0` for every "no frame"
  case (`SIG_DFL`, `SIG_IGN`, a blocked signal, no restorer — this path has no
  pending queue), `1` with the built frame, the handler's entry context and the
  mask to install, and `-EINVAL` for a builder refusal (a stack with no room).
  `si_addr` comes from the existing `linux_sig_si_addr`, so `SIGSEGV`/`SIGBUS`
  name CR2 and `SIGFPE`/`SIGILL` name the faulting instruction. The `#PF` error
  code's P bit picks `si_code`: `SEGV_MAPERR` for an unmapped page,
  `SEGV_ACCERR` for one protection refused.
- **The capture site.** `handle_page_fault()` writes
  `fcur->linux_cr2 = faulting_address` before any decision, so both the
  delivered frame and the kill line carry the real address.
- **A full-register trap frame.** `isr14_stub` now saves all 15 GPRs above the
  user's `rbp`; the C struct that reads them and the push order that writes them
  are one decision, pinned against each other by clause **AA**.
- **The redirect.** A delivery copies the frame through `linux_user_copy_in`,
  sets `linux_sig_mask`/`linux_sig_active`, and rewrites the saved GPRs plus the
  iretq frame's `rip`/`rsp`. The stub's epilogue is unchanged — popping and
  `iretq`'ing *is* the jump into the handler — and the attributed kill
  (`process_exit(139)`, the `[FAULT] … killing process` line) is still the path
  taken when there is no handler.

The boot shows both answers in one run, which is what makes the arm a
difference and not a coincidence:

```
[FAULT] Ring-3 #PF  error=0x4  addr=0x0000400000015000  rip=0x… — killing process.
[E7] fault sig 11 (code 1) addr 0x400000015000 -> handler 4000000000dd, frame 400000004cc8, mask 400 (not a kill)
E7FH-OK
```

The first line is `e7.tdeath.fault.0` (no handler, still dies). The second is
`e7.fault.handler.0`, the same `PROT_NONE` read with `SIGSEGV` installed;
`E7FH-OK` is written **by the handler** only when `si_signo == 11`, `si_code`
is `MAPERR`/`ACCERR` and `si_addr` equals the page the program mapped — checked
against `r13`, a register the frame restored, so a frame recording the
handler's own context or an address invented from `rip` writes `E7FH-BAD`
instead. `mask 400` is bit 10: `SIGSEGV` blocked inside its own handler.

**What that block is.** The lines and the check that grades them are in the
tree; the recording is not. `tests/linux_fault_sig_check.sh` boots the ISO,
asserts the delivered-frame line, `E7FH-OK` and the handlerless attributed
kill, and copies its boot log only on failure — `:112` when the two arms never
reached their set-up markers, `:180` after a graded failure — to
`/tmp/linux_fault_sig_boot.log`. `evidence/` holds no fault-signal log, and no
committed file contains `E7FH-OK`, so the block above is the arm's expected
output rather than a committed transcript. Settling it takes one committed
boot copy carrying both of that run's answers: the delivered frame with
`E7FH-OK`, and the same boot's handlerless `[FAULT] ... killing process` line.

**Evidence.** `tests/linux_fault_sig_host_test.c` (45 checks, links the real
`linux_abi.c`): the four-signal table, the recording, every "no frame" answer
(with the frame buffer proven untouched), the handler entry (rip, rsp % 16 == 8,
the frame fitting below the interrupted rsp, `sa_mask | the signal`), the
`SA_SIGINFO` arguments and `si_addr == cr2`, the decode back through
`linux_sig_frame_restore` equalling the *interrupted* registers, `SA_NODEFER`,
`SIGILL` naming the instruction, a NULL-pointer fault reporting 0 rather than a
substitute, and the no-room refusal. `tests/linux_fault_sig_check.sh` boots the
ISO and reads the lines above. Clause **AA** pins the whole chain (word order,
capture-before-decision, struct/push agreement, the plan before the kill line,
the live arm's two answers); tooth **t163** stops the fault path asking the plan,
which leaves CR2 captured, the kill working and a handler that never runs.

**A defect this increment walked past, named rather than fixed.** The tree's
signal-action word order is `{handler, flags, mask, restorer}`: the sidecar
records the 32 bytes as `sa_handler, sa_flags, sa_mask, sa_restorer`
(`user/sidecar/src/linux.rs`), `linux_fault_act_record` reads `act+16` into
`mask` and `act+24` into `restorer` (`kernel/linux_abi.c`), and every probe
builds its act by hand in that same order — the fault probe stores the
restorer at `24(%rsp)` (`user/sidecar/fixtures/e7_fault_handler_probe.S`).
x86-64's kernel `struct sigaction` is
`{handler, flags, restorer, mask}`, so a real musl `sigaction` — which sets
`sa_restorer` — writes bytes this tree reads with the two swapped: the
restorer's address lands in the recorded mask and the caller's mask bitset
becomes the frame's `pretcode`, so a handler delivered from such an act
returns into an address that is not code, with the address taken for a signal
set. The increment's own path is consistent because both of its readers share
the order; the guest is the one that does not.

**What backs that, and what is missing.** The order itself is checkable and
checked — the three sites above. The *swap* is argued from the uapi's struct
and is not measured. No test writes a uapi-ordered act:
`tests/linux_fault_sig_host_test.c` builds the tree's order deliberately
("The tree's wire order: handler, flags, mask, restorer"), so it pins what the
tree does, not what the ABI says — and the comment over
`linux_fault_act_record` in `kernel/linux_abi.h` still calls those same bytes
"(kernel-ABI order: handler, flags, restorer, mask)". Two comments on one
function state opposite orders, and nothing exercises the difference. Settling
it needs, cheapest first:

1. a host-test case handing `linux_fault_act_record` uapi-ordered bytes and
   asserting the swap by name — mask gains the restorer address, restorer the
   mask bitset — deterministic, no boot;
2. a musl-linked guest that installs a `SIGSEGV` handler through libc's
   `sigaction` with `SA_RESTORER` and then faults: the swap appears as a
   `pretcode` that is a bitset rather than an entry, or as the no-restorer
   refusal; the same guest reading `oldact` back shows the two words exchanged
   on the return path. A committed transcript, since `/tmp` does not survive;
3. only then the fix, which changes the sidecar, the probes and the SIGRET arm
   together — its own increment, and the header comment is one of the places
   to make true rather than the only place the ABI's order is written down.

**Still open, by name.** A fault-delivered handler cannot return through
`rt_sigreturn`: the sidecar never entered it, so its 15 arm answers `EINVAL`.
A handler that `longjmp`s or exits is the shape this serves, which is exactly
the acceptance program §1 of the P1 plan names. The kernel's `linux_sig_mask`
tracks deliveries, not `rt_sigprocmask`, so a guest that blocks `SIGSEGV` after
a delivery is not seen at the fault. The altstack and full siginfo payload
remain P1-C remainders; legacy fpstate landed at increment 37 and bounded
real-time queueing at increment 41.

### 10.27 What has landed — increment 32 (P1-C: the fault handler's return)

§10.26 named this as its remainder: a fault-delivered handler could not
return, because `rt_sigreturn` (15) is answered by the sidecar, and the
sidecar never entered that handler. Its `sig.handler_active` is false, so its
15 arm answers `-EINVAL` — "no handler was entered" — which is **true for its
own bookkeeping** and was the last word on a return the kernel owes.

**Why the answer was not to teach the sidecar.** The delivery has no
round trip to ride: a `#PF` is a trap, not a reply. The sidecar's mask was
not moved by that delivery either (it moved nothing, so a return owes it
nothing), which means the refusal is not lying about state — it is simply not
the authority for a frame it never built. The kernel built the frame, holds
it, and is the only half that can read it out of the task's pages. So the
kernel takes exactly that one return, and
`linux_sig_fault_return_ok()` names how narrow "that one" is — four
questions, each fail-closed:

1. **is a frame installed at all?** No frame means nothing to restore, and
   `-EINVAL` is right — the sigret probe's `SIGRET-NOHAND-OK` arm depends on
   it and still passes.
2. **did that frame come from the trap?** A sidecar-delivered frame keeps
the old gate: if the sidecar ever refuses its own delivery, that refusal is
   the task's answer.
3. **was the answer a refusal?** `status == 0` is a consent and belongs to
   the gate above (which also runs its `-EPROTO` check); taking it here would
   skip both.
4. **is the errno the task would have heard exactly `-EINVAL`?** A different
   refusal — a crashed sidecar, a refused class — stays the task's answer by
   name.

**The frame's address is recorded, not inferred.** The tkill path could
always recover the frame's address from `park_ctx.user_rsp`, because its
delivery installed the handler's entry context there. A trap never parks:
give the return a stale park context and it restores a frame that is no
longer behind it. `pd->linux_sig_frame_rsp` is therefore written at whichever
delivery built the frame, and read by `linux_sig_return_apply`. On the tkill
path the two are the same number (`linux_sig_park_install` put it there), so
nothing changes there; on the fault path it is the only true answer.

**What this buys, concretely.** A handler can FIX its fault the way real
ones do — rebuild the faulted mapping, or, as the live arm does, rewrite the
interrupted register in its own `ucontext` — and the kernel resumes at the
instruction that faulted with that fix in place. That is the first time in
this shim that a faulting instruction makes progress after a handler ran.
The tree has one path that can return a trap frame —
`linux_sig_fault_return_ok()` (`kernel/linux_abi.c:1654`), called from the
15 arm at `kernel/chan.c:1089`, applying the frame at
`kernel/process.c:3478` — and only the fault-return fixture writes
`E7FR-OK` from the resumed program rather than its handler
(`user/sidecar/fixtures/e7_fault_return_probe.S:236`). "First" is a
claim about every earlier revision, though, and this repository's E7 work
lands as one squashed commit (`cf73abd`), so no revision records the state
before it. The block below is the arm's expected output, not a committed
transcript: `evidence/` has no fault-return log, and the check keeps its
boot log only on failure (`tests/linux_fault_return_check.sh:215`,
`/tmp/linux_fault_return_boot.log`). A committed pre-fix boot (the 15
answered `-EINVAL`, the faulting instruction not re-executed) plus a
green `E7FR-OK` boot is what would settle it; nothing in the tree does.

Evidence, one boot (`tests/linux_fault_return_check.sh`):

```
[E7] fault sig 11 (code 1) addr 0x… -> handler …, frame …, mask 400 (not a kill)
[E7] rt_sigreturn: restored rip … rsp … rax … mask 0
E7FR-OK
```

`E7FR-OK` is written by the **resumed** program, not the handler: after the
return the retried `movl (%r13), %eax` must read `0xfeedface` and `r13` must
equal the pointer the handler wrote at `80(%rdx)` (its `ucontext`'s
`gregs[REG_R13]`). The handler counts its own entries and writes `E7FR-LOOP`
on the second, so a return that restored nothing is a named line rather than
a silent hang — the failure mode a fault loop otherwise has. `E7FR-BAD`
covers the rest (a wrong context, a bad `si_addr`, or the restorer's 15
coming back with an errno). The same boot still shows increment 31's
`E7FH-OK` (a handler that exits, unchanged) and the handlerless attributed
kill.

**Evidence.** `tests/linux_fault_return_host_test.c` (29 checks, links the
real `linux_abi.c`): the gate's whole truth table — trap frame + `-EINVAL`
returns 1, a sidecar frame / no frame / a consent / `-ENOSYS` / `-EPROTO`
all return 0 — and the frame's journey, including that `uc + 40 +
REG_R13*8` **is** the frame offset of r13 (the number the live arm's
`80(%rdx)` depends on), that a handler's write there comes back through the
decoder with every other register untouched, and that the frame address is
the entry rsp and not the interrupted one. Clause **AB** pins the wiring and
the order that makes it reachable (the kernel gate runs *before* the
sidecar's). Teeth: **t164** (a fault delivery that no longer marks itself as
the trap's — increment 31 stays green, the return dies), **t165** (the
return reads `park_ctx` again), **t166** (the live handler stops returning).

**Still open, by name.** No restart window, no `fpstate`, no `sigaltstack`,
and no async preemption remain the P1-C remainders they were. (The mask split
this section named — the kernel holding the handler's set while the sidecar
still held the pre-delivery one — is closed by §10.28.)


## 10.28 E7 increment 33 — the mask inside a trap-delivered handler

Increment 32 ended with a named disagreement. A handler entered by a ring-3
`#PF` runs under the handler's set — the kernel's `linux_sig_mask` is the
blocked set | `sa_mask` | the signal — while the sidecar, which entered
nothing and was told nothing, still held the **pre-delivery** set. So an
`rt_sigprocmask(14, NULL)` from inside such a handler reported the narrower
mask, and a `SIG_BLOCK`/`SIG_UNBLOCK` there did its arithmetic on the wrong
base. The `tkill` path never had the split: its 14 arm moved the sidecar's
copy to that same number *before* it answered, which is the one decision
clause P9 holds both ends to.

**Why the kernel answers instead of forwarding.** There is no round trip to
ride: a trap has no syscall behind it, so nothing can carry this delivery's
mask to the sidecar. Rewriting the forwarded request would fix the reading
half, but it would leave the sidecar's copy at the handler's last value after
the return instead of at the pre-handler set the frame restores — a
divergence moved, not removed. So for exactly the window in which a
TRAP-delivered frame is active, the kernel is the mask's authority: it
answers 14 itself, out of `pd->linux_sig_mask`, posts nothing, and writes the
oldset back through the same validated copy every reply uses.

**The arithmetic is the sidecar's own.** `linux_sig_mask_step()` — BLOCK is
union, UNBLOCK is difference, SETMASK is replacement, `how` outside 0..2 is a
refusal that moves nothing, and no KILL/STOP bit is filtered because the
sidecar's arm filters none. The host test replays that arm's own worked
example (`0b101`/`0b010`/`0b001`) rather than inventing a second set of
numbers, so the two languages cannot drift in silence. A query (`set` NULL)
never reaches it: Linux ignores `how` then and so does the arm it mirrors,
and the identity that matters is that the answer is the handler's 0x400, not
the sidecar's stale 0.

**The gate is two questions.** `linux_sig_mask_fault_owned(sig_active,
fault_active)` — a frame installed *and* delivered by the trap. Whose copy is
stale is decided by who built the frame, not by "a handler is active":
`linux_sig_reply_apply` clears `linux_sig_fault_active` precisely because the
sidecar entered that frame and moved its own mask, so the `tkill` path keeps
the forward it always had — its mask was never the kernel's to answer.

**What the window does not do, by name.** The sidecar's pending *reveal* — the
unblock that delivers a blocked `tkill` — is itself a delivery and needs the
sidecar, so an unmask here answered the mask and left the reveal for after
the return (closed by §10.29, which forwards a tagged probe for exactly that
half). A nested delivery inside such a handler still nests two frames:
unchanged by this increment. At the return the two agree again for free — the
kernel restores `uc_sigmask`, the pre-handler set, and the sidecar never left
that value.

**The prerequisite §10.29 needed, recorded here because §10.28 is where it
bit.** `pd->linux_sig_mask` moved only at DELIVERIES, so a guest that blocked
or unblocked a signal between two signals was invisible to the fault path:
the frame it built carried the wrong mask, and a trap handler could not free a
bit the kernel never knew was blocked. Every forwarded 14 now stages the
mask it moved to and the reply hook commits it on a consent only — the
sidecar still answers every unblock it answered before, and the kernel's
copy finally follows the thread's own blocks.

**Evidence.** `tests/linux_sig_mask_host_test.c` (22 checks in that run,
links the real `linux_abi.c`): the gate's four corners — trap frame
answers, a
sidecar-entered frame and a bare task do not — and the arithmetic, including
the two bases disagreeing (`BLOCK` of 0x2 is 0x402 from the handler's set and
0x2 from the stale one), a foreign `how` leaving the output untouched, and
`SETMASK ~0` keeping the KILL bit the way the sidecar does. Clause **AC**
pins the wiring and its order: the branch sits after every first-trap refusal
and before the forward's describe (nothing is posted), the oldset is written
**before** the new mask is committed (a bad pointer refuses with nothing
moved), and the gate reads both flags while `reply_apply` still clears the
fault one. The live arm's handler now asks for its own mask
(`rt_sigprocmask(SIG_SETMASK, NULL, &old, 8)`) before it fixes the fault and
requires `old == 0x400` — its frame's whole set — writing `E7FR-MASK` if it
is handed the narrower one, and the boot's own account of the same answer is
`[E7] rt_sigprocmask in a fault handler: oldset 400 -> 400`. Teeth: **t167**
(the answer is never committed, so later BLOCK/UNBLOCK compute on a stale
base), **t168** (the gate stops asking whether the frame came from the trap,
so the sidecar's own delivery is answered by the kernel).

**What that boot line is.** It is the line the check grades, not a committed
recording: `tests/linux_fault_return_check.sh:169` asserts
`[E7] rt_sigprocmask in a fault handler: oldset 400 -> 400`, and the script
copies its log only on failure — `:132` mid-run, `:215` after a graded
failure — to `/tmp/linux_fault_return_boot.log`. No committed file contains
that line, so it and the block §10.27 prints come from the same unrecorded
boot; one committed copy carrying both `E7FR-OK` and this line is what would
settle them.

---

## 10.29 E7 increment 34 — the reveal an unmask owes

Increment 33 answered a trap handler's `rt_sigprocmask` out of the kernel's
mask, which closed the *reading* half. An unmask has a second half that is
not arithmetic: a signal that was BLOCKED and is now UNBLOCKED must be
**revealed** — discarded if its disposition is IGN, terminated if its default
action terminates, refused if this v1 cannot perform it — and what that means
depends on the PENDING set and the dispositions, both of which live in the
sidecar. Answering locally therefore left the bit pending until after the
handler returned, where a tkill-delivered handler's unmask has always
revealed it *inside the call*.

**The stage this needed first.** `pd->linux_sig_mask` used to move only at
deliveries, so a block made between two signals never reached the fault path:
the frame carried the wrong mask, and a handler could not free a bit the
kernel did not know existed. Every forwarded 14 now stages the mask it moved
to (`linux_sig_mask_stage_*`) and the reply hook commits it **only on a
consent** — a refusal moves nothing, exactly as the sidecar's own arm leaves
it. With that, a signal blocked before a fault is in the frame's mask and can
be freed from inside the handler at all.

**The second thing the arm found: a pending `tkill` was `-EPROTO`.** The
stage's 80-byte delivery request belongs to a handler disposition alone, but
the kernel arms that stage for EVERY forwarded `tkill` — the disposition is
the sidecar's to read, so the kernel cannot know which answer it will get —
and the shape-1 rule refuses a *payloadless* success on a staged number.
Every pending, ignored and `SIG 0` tkill therefore came back `-EPROTO` to a
task that asked for no protocol, and the live arm's own `tkill` step is where
it surfaced: the bit was pending (the sidecar said so) and the call still
reported failure, so the fixture went to its `E7RV-FAIL` line instead of the
fault. `linux_reply_zero_ok()` now names tkill beside read and getdents64 —
a payloadless success is the 0 Linux answers — while a delivery answer that
arrives WITHOUT its frame is still refused: that reply is 80 bytes and
shape 2, where `linux_reply_shape_ok` holds `n` to the exact bound, so
Increment 28's P9 clause keeps its teeth (t149's narrowed bound is still
caught).

**The probe.** `linux_sig_mask_reveals(old, new)` names when a call frees a
bit — `old & ~new`, not `new & ~old`, or every BLOCK would read as a reveal.
`linux_sig_mask_fault_plan()` is the one decision the dispatch makes for a
14: the new mask plus whether it owes a reveal. When it does, the forward
stops being the child's call and becomes a tagged **control request**:
`SIG_SETMASK` (a shape the arm already parses), no set and no oldset
pointers, no payload, the mask the kernel computed in `args[4]` and
`LINUX_SIG_REVEAL_TAG` in `args[5]`. The sidecar's `reveal_verdict()` — the
same ladder the ordinary arm calls, lifted out so the two cannot drift —
runs over its own `pending` and dispositions, and its tagged arm deliberately
leaves `sig.mask` alone: the kernel owns that for the window and restores the
frame's at the return, so moving it here would recreate the divergence §10.28
closed. The answer is a verdict, not a value: status 0 commits the staged
mask (writing the oldset through the validated copy first), and anything else
is the refusal the task hears with nothing moved.

**Whose call is whose.** The whole window is gated on the TRAP flag, so a
tkill-delivered handler's unmask is untouched — it still goes to the sidecar,
whose copy it moved at the delivery, and whose answer the child has always
heard. The control request exists only where the kernel answers the mask and
the sidecar answers the reveal, and the two must not be swapped.

**What stays open.** The nested-delivery limit from §10.28 is unchanged (a
delivery inside a trap handler still nests two frames), and `pending` is
still a bitmask; increment 38 adds `kill`/`tgkill` as producers beside `tkill`, increment 39 resolves another task row (child or sibling) by pid or tgid/tid, increment 40 resolves process-group `kill` targets (negative pid and pid 0) through inherited pgids, and increment 41 adds bounded real-time queueing, and increment 42 adds `rt_sigqueueinfo`/`rt_tgsigqueueinfo` with per-instance siginfo payload queueing (si_code, sender pid, si_value) for signals 32..=64; increment 43 retains one payload for blocked standard signals while they still collapse to one pending instance, and si_uid is the shim's root identity.

**Evidence.** `tests/linux_sig_mask_host_test.c` (39 checks then — 22 from
§10.28, 17 here): the reveal predicate both ways, the live arm's own numbers
(SIGTERM blocked before the fault, freed from a 0x4400 handler mask), BLOCK
and identity owing no probe, a `SETMASK` that drops blocked bits owing one,
a foreign `how` writing neither output, and the tag being one number for both
ends. Clause **AD** pins the crossing and its order (the stage is armed
before the describe, the commit sits after the payload copy, the sidecar's
ordinary arm has `sig.mask = new_mask;` (the epoll temporary-mask arm
landed at increment 54 is the other writer)).
`tests/linux_personality_host_test.c` (249 checks in that run; 313
`CHECK` sites today) carries the prerequisite
the arm needed: tkill's three payloadless successes are 0-byte successes
alongside read and getdents64, while a staged struct number still refuses
one.
The live arm `e7.fault.reveal.0` blocks SIGTERM, pends it with `tkill`, faults
into its handler, and unblocks it there: the sidecar's ladder must kill the
task inside that call, so the boot shows
`[E7] fault handler unmask: forwarding the reveal, mask 400` and then
`sig=15 default-action -> kill` after `E7RV-ARM`, with the handler's own
`E7RV-AFTER` the named failure (`tests/linux_fault_reveal_check.sh`). Teeth:
**t169** (the probe is never tagged), **t170** (the sidecar stops recognising
it), **t171** (the kernel commits without the sidecar's consent).

**What that boot shows.** Those two lines are what the check grades, not a
committed recording: `tests/linux_fault_reveal_check.sh:169` asserts the
`forwarding the reveal, mask` line, `:146` waits for it beside
`sig=15 default-action -> kill`, and the script copies its log only on failure
— `:131` mid-run, `:208` after a graded failure — to
`/tmp/linux_fault_reveal_boot.log`. No committed file carries `E7RV-ARM`,
`E7RV-OK` or the reveal line, so the account above is the arm's expected
output. Settling it takes one committed boot copy with the reveal line between
`E7RV-ARM` and the kill, and no `E7RV-AFTER`.

### 10.30 Increment 35 — the frame a handler leaves instead of returning from

**The hole.** §10.27–§10.29 close the mask window at `rt_sigreturn`:
`linux_sig_return_apply` restores `uc_sigmask`, clears `linux_sig_active`,
`linux_sig_fault_active` and `linux_sig_frame_rsp`. A handler that leaves by
`longjmp` never sends that 15. `siglongjmp` does restore the mask first —
through a 14, which the window answers — and then pops `rsp` back to the
`sigsetjmp` caller; nothing tells the kernel. Both flags therefore stay set
for the rest of the task's life, and every later 14 is still answered out of
`linux_sig_mask` by a kernel the sidecar has stopped informing: the split
§10.28 closed, now permanent and impossible to close from the sidecar's side.

**The predicate.** The delivery's geometry is the whole test. A handler is
entered with `rsp` equal to the frame's address (the builder writes
`[rsp, rsp + 440)` and the stub's epilogue `iretq`s there), and a handler's
stack only grows **down**, so a handler still inside its frame makes every
syscall with `rsp <= frame_rsp`. `siglongjmp` restores `rsp` to the
`sigsetjmp` caller — the interrupted context's side of the frame, strictly
above it. `linux_sig_frame_abandoned(frame_rsp, user_rsp)` is that one
comparison, pure: `1` when a frame address is recorded and `rsp` is above it,
`0` otherwise, including no frame at all (an ordinary task). A tkill-delivered
frame **does** record its address — `linux_sig_reply_apply` stores
`linux_sig_frame_rsp` for that path too — so the predicate is not what excludes
it; the gate is, because `fault_active` is 0 for a frame the sidecar entered.
A `longjmp` copies
nothing back into the frame, so the frame's **bytes** cannot answer this — the
address comparison is the only structural fact a syscall can see. The current
`rsp` is read the way every other late read is: `proc_read_user_rsp()` reads
`[gs:0]`, the word `syscall_entry_stub` stored before any call signalled.

**What closes, and to what mask.** The dispatch asks the predicate at the head
of its 14 branch, before the window's ownership is read — otherwise the very
call meant to survive the dead window would be answered from the stale copy.
On a hit it restores the mask to the number **both ends agree on**: the
frame's own `uc_sigmask`, which the builder filled from `spec->blocked`, the
thread's PRE-delivery set. The sidecar's copy still holds exactly that number
(it never moved during the window, and every 14 outside the window stages what
it moved to), so the two copies are identical again without a round trip. It
then clears `linux_sig_active`, `linux_sig_fault_active` and
`linux_sig_frame_rsp`, so the task's next 14 is the sidecar's call again and a
later 15 answers `-EINVAL` instead of restoring a frame that is behind the
task. The read is the validated walker: a frame the task unmapped leaves the
copy where it was, and the next consented 14's reply commit realigns it — the
window is dropped on that path too, which is the part that matters.

**What is dropped, by name.** A handler that changed its mask and *then*
abandoned its frame loses that change: the frame's recorded set is the only
number both ends can reach without telling the sidecar, and the alternative —
keeping the kernel's copy — is precisely the silent divergence this
increment exists to prevent. The sanctioned exit is exact rather than lossy:
`siglongjmp`'s own `__sigprocmask` put the kernel on that same set through
this very number before the jump.

**The predicate's one false positive.** A handler that runs on a stack
*above* its frame — `makecontext`/`swapcontext` switching to a context whose
stack sits higher in the address space, or a handler that copies its ucontext
to such a stack and jumps there — makes a 14 with `rsp > frame_rsp` while the
frame is still live. The predicate reads that as an abandonment and closes the
window early: the mask is realigned to `uc_sigmask`, the frame is dropped, the
handler's later 15 answers `-EINVAL`, and any mask edit it made after the
switch is lost. Named rather than solved: the geometry cannot tell "the frame
is behind me" from "I am above it", and no syscall-visible state distinguishes
the two. The ordinary shapes — the ladder below the frame, `siglongjmp` above
it — are the ones this increment is for.

**The tkill path.** Untouched, and doubly so: the whole branch is gated on
`linux_sig_fault_active`, which `linux_sig_reply_apply` clears for a frame the
sidecar entered — that frame's address *is* recorded (both delivery paths
write `linux_sig_frame_rsp`), so the flag, not a missing address, is what keeps
that path's 14s on the forward the sidecar answers. And the mask, too: the
sidecar moved its copy to the handler's set before it entered, so there is no
divergence there to close.

**Live arm.** `e7.fault.abandon.0`
(`user/sidecar/fixtures/e7_fault_abandon_probe.S`, spawned by the sidecar like
the other fault arms) blocks SIGTERM before the fault — a forwarded 14, so
both copies hold `0x4000` and the frame **records** it — then reads a
PROT_NONE page. The handler blocks SIGUSR1 inside the window (the kernel's
copy moves to `0x4600`, the sidecar is told nothing), writes `E7AB-LEAP` and
leaves the way `siglongjmp` does: pop `rsp` to the saved setjmp caller, above
the frame. The first 14 after the jump is the call under test. It must log
`[E7] fault handler abandoned the frame at … : mask window closed at 4000`,
return the **frame's** recorded `0x4000` (not the dead handler's `0x4600`,
which is what an open window would answer — `E7AB-MASK`), and leave the task
on the sidecar's forward, so the rt_sigreturn(15) that follows answers
`-EINVAL` instead of restoring the frame — `E7AB-RET` names a restore and
`E7AB-LOOP` a faulting load that ran again. `E7AB-OK` is written only when
the mask and the refusal both hold, and the boot check requires the
abandoned line to sit between `E7AB-LEAP` and `E7AB-OK`
(`tests/linux_fault_abandon_check.sh`).

**What that arm's account is.** It is a requirement the check grades, not a
recording, and this section does not claim otherwise:
`tests/linux_fault_abandon_check.sh` asserts `E7AB-LEAP`, the abandoned-frame
prefix, `: mask window closed at 4000` (`:190`, `:194`) and the
LEAP < abandoned < OK order (`:198`), and copies its boot log only on failure
— `:141` when `E7AB-ARM` never appears, `:225` after a graded failure — to
`/tmp/linux_fault_abandon_boot.log`. No committed file carries `E7AB-OK`,
`E7AB-LEAP` or the abandoned-frame line, so the arm's live half has no
transcript in `evidence/`. Settling it takes one committed boot copy with that
order and the `0x4000` mask, beside the `E7FR-OK` and `E7FH-OK` lines the same
check requires of the arms it shares a boot with.

**Evidence.** `tests/linux_sig_mask_host_test.c` (44 checks now — five here):
`rsp` exactly at the frame is the entry point, `rsp` below it is a live
handler (the case every ordinary 14 of a handler takes, which must NOT close
the window), one word above is an abandonment, no recorded frame is nothing
to abandon, and the live shape (`siglongjmp` 0x40 above). Clause **AE** pins
the predicate, the `[gs:0]` accessor, the check's place **before** the
ownership read, the `uc_sigmask` restore, the three clears, and the live
arm's wiring (fixture, spawn function, entry point and the boot check's own
`0x4000` assertion). Teeth: **t172** (the gate stops asking whether the frame
was the trap's), **t173** (the frame is dropped but the dead handler's mask is
kept), **t174** (the arm's handler stops popping `rsp` above its frame) and
**t175** (the sidecar stops spawning the arm, so the closure is never reached
on a boot).

---

### 10.31 What has landed — increment 36 (P1-B: the settid words, `clone3`, `list_op_pending`)

This is the P1 remediation plan's P1-B remainders, landed as one increment
because all three are halves of machinery that already existed: the clone
validator, the exit glue, and the robust walk.

- **`CLONE_PARENT_SETTID` / `CLONE_CHILD_SETTID`** (`kernel/linux_thread.h`,
  `kernel/linux_thread.c`, `kernel/process.c`): both join the allowlist and
  each is validated as a canonical **non-zero** user word — zero with the flag
  set is refused, because a set-flag names a write and the flag's absence is
  Linux's "no write". `linux_clone_thread()` performs both writes through
  `linux_user_copy_in` (never a ring-0 store) after the child joins the group
  and **before** it becomes schedulable, so "the parent's word before clone
  returns" and "the child's word before it runs" are one order here rather
  than two races; a failed copy is named on the console and clone still
  succeeds, which is Linux's own `put_user` posture. `CHILD_SETTID` and
  `CHILD_CLEARTID` name the same word — written at the clone, cleared at the
  exit, which is `pthread_join`'s exact contract.
- **`clone3` (435)** (`kernel/linux_thread.h`, `kernel/linux_thread.c`,
  `kernel/linux_abi.c`, `kernel/syscall_dispatch.c`): a real `LSC_THREAD` row.
  The struct is copied in through the validated read with the caller's `size`
  as the bound (below `CLONE_ARGS_SIZE_VER0` there is no flags word to trust;
  above this kernel's 88 bytes there are fields it cannot read — both refused
  by name, and the tail past `size` is zeroed so a short call cannot smuggle a
  value into a field the planner reads). `pidfd`, `exit_signal`,
  `set_tid`/`set_tid_size` and `cgroup` are refused by name, `stack` +
  `stack_size` folds into the one child-stack top, and the accepted shape
  reaches `linux_clone_plan()` and `linux_clone_commit()` — the same planner,
  the same commit and the same TG-2a identity stamp as clone (56), so the two
  spellings cannot drift.
- **`list_op_pending`** (`kernel/process.c`): the robust walk now marks the
  entry `robust_list_head.list_op_pending` names **first**, before the list,
  with the same validated address arithmetic and the same "only a word this
  thread owns" rule. That is the mutex a thread was inside `lock` on when it
  died — the CAS has taken the word but the entry is not on the list yet — and
  without it a waiter blocked on it waits forever. Zero and a pointer back at
  the head are Linux's "nothing pending"; the line now reports
  `pending %u released %u` beside the list counts.
- **Evidence**: `tests/linux_clone_host_test.c` grew to 66 checks (the settid
  validation both ways, one word for set-and-clear, clone3's size bounds,
  each refused field, `stack`+`stack_size`, and "clone3 does not widen the
  allowlist"); `tests/linux_syscall_table_host_test.c` pins row 435 and the
  new length; `tests/linux_personality_check.sh` clause **Z7** and
  `tests/thread_group_check.sh` **C2b** pin the shapes at source; the host
  suite and `tools/syntax_check_all.sh` (133/133) are reported as passing,
  but neither run is recorded here. The 133 is the script's own arithmetic,
  not a stored result: it extracts `X86_C_SRC` from `make -pn` (`:46`),
  counts the list as it checks it (`:55`) and prints
  `$((count - fail))/$count` (`:77`), so the figure tracks whatever the
  Makefile lists when it runs — 133 entries in the current one.
  `tests/run_all.sh` likewise globs `tests/*_host_test.c` (142 files now) and
  ends with `$pass passed, $fail failed, $skip skipped`. Neither script's
  output is under `evidence/`; a committed transcript of both runs is what
  would settle the sentence.

**Named limits, unchanged by this increment**: the six shared flags are still
required together (per-bit acceptance is P1-B item 2, still open), `clone3`'s
`set_tid` list is refused rather than honoured (no PID namespaces), and the
settid writes are validated for canonicality, not for writability — a
canonical-but-unmapped word is reported and skipped exactly as Linux's
`put_user` skips it.

### 10.32 What has landed — P1-A: one forward pair per thread, and the lease's retirement

**The hazard.** Every thread of a group resolves to the leader's capability
table (`cap_table_index`, §10.29), so the environment had exactly one channel
pair, and two forwards in flight on it raced for one reply — the echo check
would have turned the loser into `-EPROTO`. Increment I4 answered that with a
*lease*: one owner at a time, a per-slot waiter mask, and a restart of the
loser at its own `syscall` instruction. Correct, and the wrong shape: a thread
parked on a slow forward (a console read, a bounded poll) held the group for
as long as it was parked, so a *blocked* sibling stopped every other thread's
I/O. That is the "blocked sibling stalls the group" row in the remediation
plan, and it cannot be scheduled around — it has to be deleted.

**The pair.** `clone` now mints a pair between the group pair's far end — the
pid the create stamped on the group (`fwd_peer`) when it minted that pair, so
a respawned sidecar still resolves and the value cannot drift from the pair it
describes — and the NEW tid:
`cap_linux_thread_pair()` (`kernel/cap.c`), two ends into the sidecar's table
and two into the group's shared one. The thread's two slots are stored on its
descriptor (`linux_ch_w`/`linux_ch_r`, `kernel/process.h`) and flagged by
`linux_pair_owned` — a flag, not a sentinel, because every descriptor is
zeroed at create and slot 0 is a valid handle, so a sentinel would make a
leader look like it owns slot 0's channel. `cap_linux_find_channels()` returns
those slots for a cloned thread; for the leader it now finds the pair by
*endpoint* (`cap_linux_group_pair()`), because after the first clone the
count-based shape rule would see N+1 pairs — that rule stays what it was, a
create-time check.

**The registration.** The sidecar can only poll channels it has heard of, and
the new pair is not one of them. So `clone` posts one request on the GROUP
pair — the channel the sidecar is already polling — tagged
`LINUX_THREAD_PAIR_TAG` ("LTP1", deliberately not a syscall number) and
carrying the sidecar's two ends. It is answered with nothing: a reply would
carry that tag into a parked forward's expected-num match and could never
match it.

**The sidecar's forward table.** `LinuxTask` now owns
`fwd: [Forward; 12]`, entry 0 being the environment's own pair and the rest
filled by registrations. Every request is answered on the pair it arrived on,
and — the part that matters — the parked exchange (`pending`, its tag, count,
array and deadline) moved from the TASK to the PAIR. With one `pending` per
task, a leader parked in a console read would still have starved a sibling's
forward inside `service()`, which would have left the whole change cosmetic.
`service()` iterates the task's forwards; `append_wait()` and `next_wait_ns()`
do the same; a pair's close drops only that pair, while the environment's own
pair still drops the row, its VFS task and its fd/brk ledger with it.

**The checkpoint.** `EnvPayloadTask` carries `fwd_pair` in the byte that used
to be padding (so the v5 size — and the stride a restore walks — is
unchanged), and capture reads the fact off the descriptor being captured. The
restore mints a fresh pair per restored sibling in
`linux_restore_group_siblings()`, refusing the whole restore if one cannot be
minted: handles are boot-local, so what a payload can honestly carry is the
fact, never an index. Without this a restored group would come back as one
working thread and N mute ones.

**The lease, deleted.** `fwd_busy`/`fwd_owner_tid`/`fwd_wait_mask`, the six
`linux_group_fwd_*` transitions, `linux_forward_lease_wait/release`, the
`SYS_LINUX_LEASE_RESUME` restart and the dispatcher's acquire are gone, not
disabled. `tests/thread_group_check.sh` clause F1 now pins their ABSENCE — a
fence that is merely never taken is not retired — and F2..F9 pin each half of
the replacement, including the probe marker below.

**The boot proof.** `fixtures/e7_thread_probe.S`'s child performs a forwarded
`write(1)` after the parent has stored the tid word and set `go` — the last
step before it parks in `FUTEX_WAIT` on that word — and prints
`E7TG-CHILD-FWD-OK`. The parent's join cannot return until the child exits,
and the child exits only after that line, so the line is unreachable unless a
cloned thread completed a forward on its own pair while the leader was
blocked in the kernel.

**Named limits.** A thread's pair lives in the group's table until the group
is destroyed (an exited thread's slots are not reclaimed individually), the
sidecar's table holds 12 pairs per task, and a registration that finds no free
slot is logged and dropped — the kernel side still works, but that thread's
first forward would park with nothing polling it.

**The degradation, measured and closed.** The first live build degraded one
environment: the E7 gate tenant's clones all finished `CAP_ETABLEFULL` (peer
pid 104) and forwarded on the group pair again. Two causes, each fixed at its
source rather than covered by a larger table.

*The peer was re-derived.* `cap_linux_peer()` used to scan the leader's
`CHAN_R` slots for a channel with the leader as an end — a scan that cannot
say which channel is the group pair once the manifest's console pair is wired
into the same table. The create now stamps the pid it minted the group pair
towards (`linux_group_stamp_forward_peer`, `kernel/linux_thread.c`, called
from `cap.c` step 8) and `cap_linux_peer()` reads that stamp
(`linux_group_forward_peer`) — never an endpoint. Guard clauses F4b/F4c pin
both halves.

*The near end had no table yet.* `clone` minted before publishing the new
descriptor, and `cap_table_index()` redirects a member to the group's table
only through `proc_group_cap_owner()`, which skips inactive descriptors. An
unpublished tid therefore bound a **private** cap table (16 exist for the
whole system, `CAP_TABLE_MAX`) instead of a slot in the group's shared one,
and after a handful of clones there was no table left to bind: every mint
returned `CAP_ETABLEFULL`. `clone` now publishes the slot right after the
group join — `active`, `PROC_SUSPENDED` — before minting, exactly as the
restore's siblings already were: findable by pid and by the group, schedulable
by nothing.

**The boot, re-measured.** Default image, `-accel kvm`: 14 `clone: TID … joins
group …` lines over 10 groups, **14** `pair registered` lines, **zero**
`DEGRADED` lines, **zero** `CAP_ETABLEFULL`, and the cloned thread's own
forwarded write still prints (`write ok len=18 |E7TG-CHILD-FWD-OK.|`) while
its leader is parked in the join futex.

**The gate tenant, re-measured.** That default boot has no gate tenant in it,
and the environment that degraded was the E7 gate tenant, so the gate tenant
was booted too — the TG-2d group gate build
(`E3_INIT_FEATURES=e3_envs,e7_gate E7_GROUP_CKPT=1`), whose gate tenant is the
two-thread fixture, `-accel kvm`, created through the harness's
`POST /api/partition/{id}/env`. Its sidecar is **PID 104 — the
`peer 104` the failure named** — and its clone now lands in the group's table
with its own pair: `clone: TID 106 joins group 105 (leader 105)`, then
`num=4C545031 child=e7.gate.user.0 tid=106 pair registered` — **zero**
`DEGRADED`, **zero** `CAP_ETABLEFULL`, **zero** "pair minted but the sidecar
was not told". The cloned thread's own forwarded write is answered
(`G2-WORKER-READY`), the signature it inherits reads back
(`G2-SHARED-WRITE=0x5a17c0de`), and the kernel parks both members:
`[E7-GATE] group barrier: group=105 threads=2 uaddr=0x41319c all futex
waiters`. The plain gate image (no `E7_GROUP_CKPT`) cannot measure this at
all: its gate tenant is the single-threaded backup binary
(`e7.gate.user.0`), the whole boot has **zero** `clone:` lines, and a zero
`DEGRADED` count there would be vacuous rather than a passing measurement.

**The two gate arms, run end to end.** The group arm (`--group` on the
`E7_GROUP_CKPT=1` image, `-accel kvm`) passes all 20 clauses: the kernel sees
`group barrier: group=105 threads=2`, both members are captured `kind=2
form=4` (threads 0 and 1), the replay builds `created 1 held sibling(s) on one
root` under the leader's group and adopts both contexts on distinct stacks
(`rsp=0x400000021e10` and `0x413140`), `released 2 held threads together`
precedes the worker's re-armed timeout, the pre-barrier write survives
(`G2-SHARED=1`, `G2-WORKER-WAKE w=1`), the resumed copy finishes with its
expected FNV-1a (`G2-COPY=65536`, `G2-SUM=0xa97a7a6074da2325`) and the group
tears down exactly once, and the wait for that teardown follows the
`[E7] group exit:` line itself rather than a fixed delay after `G2-DONE` (see
the limits below). Boot 1 carries one clone and one `pair registered`; boot 2
carries **zero** clones and the restore's fresh `pair registered`, and G2.2b
now reads that registration instead of trusting the log: one
`num=4C545031 … tid=106 pair registered` line per held sibling, matched on the
tid the `HELD sibling … thread=1 tid=106` line itself names — the pair is keyed
on tid, and the kernel does not promise that a sibling's tid equals its
descriptor PID, so the clause reads the tid rather than inferring it from the
PID — with the count equal to the number of `HELD sibling` lines
— a restore that fell back to the group pair leaves the transcript otherwise
identical, so without the clause the only trace was the missing line.

The drill arm (`--live`, `E7_SLOW_BOOT=1`) passes all 19 clauses too: B1 (pour
`payloads=1`, `payload_skips=0`), B2 (adopted `form=3 stop=spent` at
`fs_base=0x807c208`), B3 (first resumed read at `off=0x30000`), B4
(`[backup] Done:` with no second `Copying`), B5 (no `[FAULT]`), B6
(`frame(s) freed`), B7 (deepest 3488 bytes at exit, 2648 at the stop), D1
(`outlived the fixed bound` with `running=1/2`) and D2 (no `wait ended`). The
pour landed on the first attempt, so the retry arm was not exercised. The
resumed workload's wait now has the stop's shape: `E7G_WORKLOAD_S` (default
900 s) is a no-progress stall restarted by the copy's next `read off=` line,
`E7G_WORKLOAD_CEIL_S` (default 1800 s) is the absolute ceiling, and a bound
that ends the wait names itself in the log — so a slower host extends the wait
instead of having B4/B6/B7 reddened for the bound. Measured 2026-12-04, before
that change: on a host at load average ~21 the resumed copy was still at
`read off=0x6EC00` when the fixed window expired, and at `E7G_WORKLOAD_S=2400`
the same image finished (`read off=0x80000`, then `[backup] Done:` and
`frame(s) freed`) and all seven B clauses passed. Rerun on the current commit
— after the HELD line gained the `tid=` field the group clause matches and with
this wait progress-bounded — the drill arm passed all 19 clauses at the default
window (exit 0). That rerun finished the copy inside the 900 s stall, though, so
it showed the shape of the wait rather than the extension firing. Rerun again
with the stall deliberately small — `E7G_WORKLOAD_S=60` under an 1800 s ceiling
— on a host at load average ~11: the resumed copy ran ~330 s across 321
`read off=` lines from `0x30000` to `0x80000`, so the loop had to restart more
than five times; no bound note appeared (neither the stall nor the ceiling ended
the wait, and the copy concluded on its own with `[backup] Done:`), and the arm
passed all 19 clauses (exit 0). The extension is therefore measured, not only
asserted: at a 60 s stall a wait that did not extend would have cut the copy
mid-stream and reddened B4/B6/B7.

The other direction was measured too, and reaching it changed the wait. At
`E7G_WORKLOAD_S=1` under deliberate host contention — twelve busy loops on six
cores, load average ~15 — the harness printed its bound line, powered off with
the copy at `read off=0x39400` after 38 reads, and reddened exactly those three
clauses: B4 `the workload did not resume cleanly (Copying=0, Done=0)`, B6 `no
address-space teardown after the tenant's exit`, B7 `the resumed tenant's
teardown has no exit scan` — 16 ok / 3 FAIL, exit 1, while the replay itself
stayed sound (B1 `payloads=1, payload_skips=0`, B2 `form=3 stop=spent`, B3
`first read off=0x30000`, B5 `no [FAULT]`). But the same 1 s stall on an idle
host passed 19/19 with no note at all, and two defects made the bound reachable
only by starving the copy. The wait dated its samples with `date +%s`, so a
window below a second could not be expressed (at 1 s it needed a whole second
with no new byte); and its progress signal was any growth in the serial log,
while the kernel keeps printing between the copy's reads — measured 2026-12-04
on boot 2, 2328 of 2494 lines were not reads — so growth restarted the window
faster than any sub-second stall could expire. Both are fixed: the wait samples
milliseconds (`date +%s%N`, whole seconds as the fallback), both knobs take a
fraction of a second, and progress is the resumed copy's own `read off=` line
rather than total log bytes. The stall is armed on the copy's first read, so it
cannot cut the boot before B3 has an offset to judge, and the ceiling stays
absolute, so a guest that never starts still ends. Rerun on an idle host at
`E7G_WORKLOAD_S=0.2` under a 60 s ceiling, with no load generators: the bound
fired after the first read — `note: 0.2s with no resumed read (1 read(s), 48756
log bytes) — powering off mid-workload; B4/B6/B7 judge that recording` — the
copy stopped at `read off=0x30400`, and B4/B6/B7 reddened (16 ok / 3 FAIL, exit
1) with B3 still green at `0x30000`. The review lesson is worth keeping: a
progress signal that is really "the machine is still talking" cannot express
the copy's own silence, and a whole-second clock cannot express a window that
is shorter than its guest's print cadence.

**Neither gate arm above is committed evidence.** Both ran in the harness's
own `/tmp` directories, and nothing under `evidence/` carries either: no
committed log holds `group barrier`, `HELD sibling`, `G2-SHARED`, `G2-COPY` or
`G2-DONE`, and none holds these runs' `outlived the fixed bound` line — the
drill boots that are committed (`evidence/e7_gate_drill_adaptive/boot2.log`,
`evidence/e7_gate_stall_drill.log`) show the D1 shape, not this arm's run. The
clause totals are the harness's account; the rerun below counts one more
clause per arm (G11). Settling them takes a committed serial per arm plus its
`facts` file: the group arm's two boot transcripts with the `group barrier`
line naming two threads and one `pair registered` per `HELD sibling`, and the
drill arm's B1–B7/D1–D2 verdicts with its bound note.

**All four arms, rerun on the harness that carries G11 (2026-12-05).** The
tenant-only console mirror changed the sidecar's plain drain, so each arm was
rerun rather than inferred from the earlier green runs. `--live` rebuilt the
drill image (`E7G_BUILD=1`) and passed all 20 clauses — the 11 source clauses,
including G11, then B1–B7 and D1–D2 — with exit 0 and no `FAIL`; its `facts`
file and both boot transcripts match the previous run (`payloads=1`,
`payload_skips=0`, `form=3 stop=spent` at `fs_base=0x807c208`, first resumed
read `off=0x30000`, one `[backup] Done:`). `--teeth` built with `E7G_DRILL=1`
and finished at 50 ok / 10 declared red / 0 FAIL, exit 0: the control replay
green, and the four teeth reddening exactly their declared clauses
(descriptor B2/B3/B4, no-fd B3/B4, no-heap B4/B5, fs_base B2/B4/B5), each with
its own `T.` line naming the break. `--group` on the `E7_GROUP_CKPT=1` image
passed all 21 clauses — the 11 source clauses and G2.1a–G2.8 — with 0 red and
0 FAIL, exit 0. `--selfkill` on the `E7_SELFKILL=1` image passed all 16
clauses — the 11 source clauses and S1–S5 — with 0 red and 0 FAIL, exit 0: the
kill was requested while the tenant was RUNNING and `process_kill()` deferred
it (`group 105 kill deferred (member 105 running)`), the scheduler's deferred
branch tore it down and scanned it exactly once at that teardown (a single
`stack hwm (exit)` line, line 2403 after the deferred-teardown line at 2401),
the deferred scan re-measured the same stack (deepest 2648 below the entry
`%rsp`, the same 2648 the stop reported, 58264 of 65536 untouched), and the
tenant was taken down mid-copy — no `[backup] Done:`, so the kill landed on the
running workload rather than after it had finished. So the four arms stand at
20 / 50 ok with 10 declared reds / 21 / 16 on one harness, and each count
includes G11 rather than predating it. The artifacts are the harness's own
directories (`/tmp/e7-live15`, `/tmp/e7-teeth14`, `/tmp/e7-group14`,
`/tmp/e7-selfkill1`).

None of those measurements is committed evidence. The default-image and
gate-tenant boots, the 2026-12-04 knob reruns and the 2026-12-05 four-arm
rerun were recorded in the harness's own `/tmp` directories
(`/tmp/e7-live15` and its siblings), which this tree does not carry, and
no `[E7] clone:` line or `G11` clause count appears under `evidence/`.
What `evidence/` does hold is earlier drill and stall boots
(`e7_gate_drill_adaptive/boot2.log`, `e7_gate_stall_drill.log`) whose
`outlived the fixed bound … running=1/2` lines are the D1 shape, not
these runs. The tree still prints every line the counts read:
`[E7] clone: TID … joins group …` (`kernel/process.c:1054`, the
`DEGRADED` alternative at :1032) and `pair registered`
(`user/sidecar/src/linux.rs:3288`). Settling them takes a committed
serial log and the arm's `facts` file: the default image's 14 clone /
10 group / 14 registration lines with zero `DEGRADED`; the gate-tenant
boot's `peer 104`, `TID 106 joins group 105` and registration lines;
each `E7G_WORKLOAD_S` run's bound note and `read off=` span; and the
four arms' clause counts with G11. No committed transcript carries any
of them.

**Named limits.** A thread's pair lives in the group's table until the group
is destroyed (an exited thread's slots are not reclaimed individually), the
sidecar's table holds 12 pairs per task, and a registration that finds no free
slot is logged and dropped — the kernel side still works, but that thread's
first forward would park with nothing polling it. The mint failure is still a
DEGRADATION rather than a refusal (the thread joins with
`linux_pair_owned = 0`, forwards on the group pair and says so in one line):
refusing there would turn any future table exhaustion into an environment
that cannot clone at all, which is the worse tree. The restore path still
refuses, because a restored group that silently came back single-threaded is
the failure mode this increment exists to prevent.

The group arm's end is a bounded wait too, but a different one from the
stop's: after `G2-DONE` the harness keeps polling for the
`[E7] group exit:` line for up to `E7G_TEARDOWN_CEIL_S` (default 20 s) and
names the ceiling in the log when that — not the teardown — ended the wait.
The bound only ends the wait; it cannot make G2.7 pass, since a boot that
reaches it without the line still reddens. Measured 2026-12-04: the earlier
fixed 2 s power-off after `G2-DONE` cut one recording mid-word
(`…headroom=122304 deep`) with the teardown line never flushed, so G2.7
reported `found 0` on a boot that had in fact torn down once.

**A tenant's exit took the control plane with it.** A unified boot whose gate
tenant exited stopped answering `/api/partitions` — `000` on every retry, at
every vCPU count, with no `kplane` STRAND line to blame. The teardown's
membership test was the fault: `linux_group_release_all()` asked
`pd->group_index == gi` and nothing else, and a zeroed `ProcessDescriptor`
carries `group_index 0`, which *is* group-table slot 0 — the first tenant's
group. An instrumented gate-tenant exit (2026-12-05) printed the three active
slots that second pass decided over: 15/PID 1 (the control plane), 0/PID 99
(the boot parent) and 6/PID 105 (the tenant's own thread). It deactivated all
three, so `control_plane_desc()` returned NULL and the unified boot's HTTP
loop was never resumed: `cptick` printed before the teardown and never after
it, with zero control-plane yields.

The fix (commit `2882204`, `kernel/process.c` +37/−9, `kernel/boot_image.c`
+2) resolves membership once, through `linux_group_of()`, into a
`members[PROC_MAX]` snapshot that the clear/robust, cap-release and release
passes all consume — the same steady set even after `linux_group_destroy()`
clears `g->used` and a later `linux_group_of()` pass would match nothing — and
stamps `LINUX_GROUP_NONE` (`0xFFFFFFFF`) on the control plane
(`proc_control_plane_init()`, `kernel/process.c`) and on the boot parent
(`boot_plant_parent()`, `kernel/boot_image.c`), so neither can be mistaken for
a member of whatever group owns slot 0. Measured after the fix, on the same
`-smp 1` boot: **110 control-plane yields after the teardown**, and
`/api/partitions`, `/api/partition/{id}/env` and the console route each answer
**200 in 0.013 s with `dropped=0`** — the figures the fix's commit body
records.

**What that measurement rests on.** The cause and the fix above are tree
facts: `linux_group_release_all()` resolves membership once through
`linux_group_of()` into `members[PROC_MAX]` (`kernel/process.c:1469`), and both
non-tenant planters stamp `LINUX_GROUP_NONE` -- the control plane at
`kernel/process.c:2101`, the boot parent at `kernel/boot_image.c:485`. The
*measurement* is not. The instrumented teardown's three active-slot lines
(15/PID 1, 0/PID 99, 6/PID 105), the `cptick` that never printed again and the
zero control-plane yields, the 110 yields after the fix, and the three routes'
`200` in 0.013 s with `dropped=0` are recorded only in commit `2882204`'s body
and in that session's own run directory, which this tree does not carry: no log
under `evidence/` contains `cptick`, a control-plane yield count or a route
timing. Settling it takes a committed transcript of one `-smp 1` unified boot
that exits a gate tenant -- the instrumented active slots at the teardown,
`cptick` on both sides of it, and each route's status with its `dropped=`
field. Nothing under `evidence/` holds one.

**All four arms, rerun on the fixed tree (2026-12-04 23:13–23:44 −05:00).**
Each arm rebuilt what it booted (the `E7G_BUILD` default; every log carries
its own `xorriso … 593 files added` line), so no count here predates the fix.
`--group` on the `E7_GROUP_CKPT=1` image passed all 21 clauses, 0 red, 0 FAIL,
exit 0 (`/tmp/e7-group15`). `--live` passed all 20 clauses — G1–G11, B1–B7,
D1–D2 — 0 red, 0 FAIL, exit 0 in 9m22s (`/tmp/e7w/arms/live`):
`payloads=1 payload_skips=0`, `form=3 stop=spent` at `fs_base=0x807c208`, first
resumed read `off=0x30000`, one `[backup] Done:`, no `[FAULT]`, frames freed,
and the stack measured at 3,488 bytes deepest below the entry `%rsp` (87.6 %
untouched). `--selfkill` passed all 16 clauses — G1–G11 and S1–S5 — 0 red,
0 FAIL, exit 0 in 3m39s (`/tmp/e7w/arms/selfkill`): the kill asked for while
the tenant was RUNNING was deferred, swept and scanned exactly once after the
teardown line, at the same 2,648-byte depth the stop reported, and the tenant
died mid-copy with no `Done:`.

`--teeth` finished at **45 ok / 10 declared red / 0 FAIL, exit 0** in 17m10s
(`/tmp/e7w/arms/teeth`), the control replay green and the four teeth reddening
exactly their declared labels: `descriptor` B2/B3/B4, `no-fd` B3/B4, `no-heap`
B4/B5, `fs_base` B2/B4/B5 — ten reds, each with its own `T.` line naming the
break. That run's ok count is five below the 50 this section records for the
earlier teeth arm, and the difference is clause count, not coverage: `--teeth`
defaults `E7G_DRILL=0` (`tests/e7_gate_check.sh`, the knob's own comment),
where the drill clauses are inapplicable and only D1 is recorded — visible
here as `D1. the drill clauses are not applicable: the recording says drill=0`
in all five blocks — while the earlier 50-ok run was built with `E7G_DRILL=1`
and evaluated a D2 in each block. The source half is identical in both: all
three of these logs carry their own 11 `G` clauses (`G1`–`G11`), so the fix
removed no clause, and the ten declared reds are the same ten.

Those four counts and durations are the increment's account, not committed
evidence: the runs' own directories (`/tmp/e7w/arms/{live,selfkill,teeth}`,
`/tmp/e7-group15`) are not in the tree, and no log under `evidence/` carries
a `G11` clause, these totals (21 / 20 / 16 / 45 ok with 10 red) or their
runtimes. Two of the numbers are independently recorded: the earlier
drill's committed boots give the same stack figures — `deepest=2648` at the
stop in `evidence/e7_gate_drill_adaptive/boot1.log:8438`, `deepest=3488`
and `headroom=57424` at the exit in `boot2.log:3252`, and 87.6 % in that
run's `harness.log` — but that is the pre-G11 drill, not this rerun.
Settling the rest takes a committed copy of each arm's log and its `facts`
file; nothing in `evidence/` holds them.

---

### 10.33 E7 increment 38 — self-target kill and tgkill

**What landed.** `kill` (62) and `tgkill` (234) join the signal class and the
syscall table. The kernel stages the same 80-byte `LINUX_STAGE_SIGFRAME`
reply bound as `tkill`, accepts a zero-byte success for pending, ignored or
probe answers, and requires exactly 80 bytes when a handler delivery is owed.
The sidecar shares one `sig_self_deliver` ladder across `tkill`, `kill` and
`tgkill`. `kill` accepts pid 0 (own process group) or its own recorded tid;
`tgkill` requires tgid and tid both equal that tid; any other target answers
ESRCH rather than silently re-targeting the sender. Handler delivery, blocked
pending, ignored signals, default kills and existence probes behave exactly
as `tkill` does. Other-process signaling and process groups landed later
(increments 39 and 40); real-time queueing landed at increment 41 and per-instance siginfo payloads at increment 42.

**Tests.** The sidecar unit test
`kill_and_tgkill_self_target_share_tkill_delivery` drives self probes, other
targets, out-of-range signals, handler frames and blocked pending.
`tests/linux_syscall_table_host_test.c` pins both rows and the table length;
`tests/linux_personality_host_test.c` pins both reply plans, the zero-byte
success and the exact-80 shape. Guard clauses R4/R5/R7/P9/P11 follow the
shared helper.

### 10.34 E7 increment 39 — cross-task kill and tgkill

**What landed.** `kill` and `tgkill` now resolve another task row in the
sidecar table instead of answering ESRCH for every non-self target. The
service entry builds each used row's (pid, tid) identity: forked rows use
their recorded pid, root/spawned rows resolve their pid through
`sidecar_pid`. `kill(pid, sig)` matches a positive pid; at increment 39,
`kill(0, sig)` stayed self and negative pid answered ENOSYS, and increment 40
replaces both group arms (below).
`tgkill(tgid, tid, sig)` matches a row only when both the process id and its
recorded tid agree; self keeps the existing `sig_self_deliver` path and
`tkill` is unchanged.

For a target row, `sig_target_decide` applies that row's own disposition,
mask and default action: ignored or existence-probe signals answer 0, a
blocked signal sets the target's pending bit, a handler installs an 80-byte
frame on the target's parked read/poll forward or on its kernel futex park
(otherwise leaving the bit pending), and a default-terminate signal calls
`proc_kill`, retires the target's VFS task and sidecar row, and records the
child zombie plus SIGCHLD for its parent. The sender receives its own normal
reply; the target's frame never comes back on the sender's channel. A
pending handler on a parked read/poll is now delivered for any signal, not
only SIGCHLD. At increment 39 the limits were threads sharing one task row
and one recorded `sig.tid`, with real-time signals still collapsed to one
pending bit; increment 41 adds the bounded real-time queue below, and increment 42 adds a per-instance siginfo payload to each queued instance.

**Tests.** Sidecar unit test
`kill_and_tgkill_target_child_and_sibling_rows` resolves a child row and a
sibling row by pid and by tgid/tid, rejects mismatched ids, and checks the
target row's handler, default-kill, blocked-pending, probe and range
decisions. Guard clause R4 pins the cross-task entry and both lookup
helpers.

**Live proof.** `fixtures/e7_linux_probe.S` adds a cross-task arm after its
self-signal return. A parent forks a child that parks in `poll`; the parent
sends `tgkill(child, child, SIGUSR2)`, the child's inherited handler writes
`XKILL-TG-OK` and exits 0, and the parent's `wait4` records
`XKILL-TG-WAIT-OK` with status 0. A second forked child is targeted with
`kill(child, SIGKILL)`; the parent's `wait4` records
`XKILL-KILL-WAIT-OK` with status 0x900. The sibling-to-sibling arm has the
parent fork a second pair: the target child parks in `poll`, the sender
child inherits the target's pid in `%r12` and sends
`tgkill(target, target, SIGALRM)`, the target handler writes `XSIB-TG-OK`
and exits 0, the sender writes `XSIB-SEND-OK` and exits 0, and the parent's
two `wait4` calls record `XSIB-WAIT-OK`. `tests/linux_signal_probe_check.sh`
boots the ISO and also requires the kernel's own
`[E7] sig 12 (code 0) -> handler` and
`[E7] sig 14 (code 0) -> handler` lines, the absence of
`XKILL-TG-POLL-RET` and `XSIB-POLL-RET`, and the absence of diagnostic
markers 414–426.

### 10.35 E7 increment 40 — process-group kill

**What landed.** Each `LinuxTask` now carries a `pgid`. Root and spawned
rows leave it zero and resolve to their effective pid; a forked child
inherits its parent's resolved pgid. `kill(pid<0, sig)` resolves the
positive pgid from `|pid|`, and `kill(0, sig)` resolves the caller's own
group. `match_pgid_targets` selects every row in that group. `kill_group_answer`
validates that the group has at least one row (otherwise ESRCH) and that the
signal is at most 64 (otherwise EINVAL) before any mutation; signal 0 is an
existence probe, non-caller rows use the same cross-signal path as increment
39, and the caller's own membership still goes through `sig_self_deliver` so
self handler frames and self-kills keep their `Answer` variants. `tgkill`
remains single-task.

**Tests.** Sidecar unit test
`kill_and_tgkill_target_child_and_sibling_rows` now gives a parent, child
and sibling the inherited pgid 100, an outsider pgid 103, and asserts that
group 100 selects exactly rows 0, 1 and 2 while unknown and zero pgids select
none. Guard clause R4 pins `match_pgid_targets` and `kill_group_answer`.

**Live probe.** `fixtures/e7_linux_probe.S` adds a group flow after the
sibling flow: the parent installs a SIGALRM handler, forks two children that
park in poll, resets its own SIGALRM disposition to SIG_IGN, calls
`kill(-getpid(), SIGALRM)`, and wait4s both children. Both children must run
their handler and write `XGRP-TG-OK` (counted twice), the parent must reap
both with status 0 and write `XGRP-WAIT-OK`, and no child may write
`XGRP-POLL-RET`. `tests/linux_signal_probe_check.sh` checks these markers
and markers 427–432 for the new failure points.

### 10.36 E7 increment 41 — bounded real-time signal queueing

**What landed.** `SigState` now carries `rt_count[65]` beside the `pending`
bitmask. Signals 32..=64 (x86-64 real-time range) queue up to 16 instances
per signal number; standard signals 1..31 still collapse to one bit.
`sig_add_pending` increments the RT depth and sets the pending bit, and
returns false when the bounded queue is full so senders answer `EAGAIN` and
change nothing. `sig_consume_pending` removes one instance per handler frame
or parked wake, keeping the pending bit set while more instances remain.
`sig_keep_pending_mask` clears the stored RT depth wherever the mask drops a
pending signal, and `sig_clear_pending` resets both the bitmask and depths
for a forked child. Self signals, cross-task signals, group signals and
parked read/poll/futex deliveries all use these helpers.

**Tests.** Sidecar unit test
`real_time_signals_queue_instances_while_standard_signals_collapse` blocks
SIGRT 32, sends it three times, drains three frames one instance at a time,
checks the standard-signal collapse, checks the 16-instance bound answers
`E_AGAIN`, and checks mask discard clears the stored depth. Guard clause R4
pins `sig_is_rt`, `sig_add_pending`, `sig_consume_pending` and
`sig_keep_pending_mask`.

**Live probe.** `fixtures/e7_linux_probe.S` adds a real-time queue flow
after the process-group flow: the parent installs SIGRT 32 pointing at a
handler that returns through the restorer, forks a child that polls three
times, and sends `tgkill(child, child, 32)` three times. The child drains
one queued instance per handler entry, writes `SIGRET-OK` after each return,
then writes `XRTQ-DONE-OK` and exits 0; the parent writes `XRTQ-WAIT-OK`.
`tests/linux_signal_probe_check.sh` requires `XRTQ-HAND-OK` at least three
times, `XRTQ-DONE-OK`, `XRTQ-WAIT-OK`, and markers 433–436 absent. The
restore count now also includes the exec probe's two witnessed SIGCHLD
handler returns, because the longer queue flow lets those restores land
before the transcript is copied.

### 10.37 E7 increment 42 — per-instance siginfo payload queueing

**What landed.** `rt_sigqueueinfo` (129) and `rt_tgsigqueueinfo` (297) join
the signal class and the syscall table. The kernel's sig copy plan copies the
caller's 128-byte `siginfo_t` behind the request header (`args[2]` for 129,
`args[3]` for 297), refusing a NULL or non-canonical span `-EFAULT` at the
first trap; both numbers share the signal-delivery reply plan and accept
either a zero-byte success or the now 96-byte `LINUX_STAGE_SIGFRAME` reply.
`struct LinuxSigDeliverReq` grows `si_pid`, `si_uid` and `si_value` at offsets
80/84/88; the frame builder writes the non-fault `_kill`/`_rt` union at
`LINUX_SIGFRAME_INFO` +16/+20/+24 (fault codes still write `si_addr` at +16).
`SigState` keeps a FIFO `rt_payload[33][16]` beside `rt_count[65]`; each
queued RT instance stores `si_code`, sender pid and `si_value`, and
`sig_front_payload` feeds the oldest entry into `sig_frame_bytes` when the
next handler frame is built. Sending uses the same kill/tgkill target paths,
so 129 accepts single-process and process-group targets, 297 targets a
(tgid, tid) row, and self delivery keeps its existing ladder. The sidecar
rejects `si_code >= 0` or `si_code == SI_TKILL` with `EPERM`, fills `si_pid`
from the sender's handled pid, and reports `si_uid = 0` because this shim's
single identity is root (`getuid` returns 0). The bounded queue still answers
`EAGAIN` at 16 outstanding instances; standard signals still collapse to one
pending bit, and increment 43 adds one retained payload for the next handler
delivery.

**Tests.** Sidecar unit test
`real_time_payloads_queue_fifo_and_frame_carries_siginfo` queues three
distinct payloads behind a blocked SIGRT 32, drains them in FIFO order and
checks `si_code`/`si_pid`/`si_uid`/`si_value` in each 96-byte request, plus
the 128-byte siginfo decoder's `EPERM`/`EINVAL` refusals. Host tests update
the syscall table (87 passed), delivery decode/encode (49 passed), frame
builder non-fault union (71 passed) and personality plan/shape/copy checks
(296 passed). Guard clause R4 pins the payload helpers.

**Live probe.** `fixtures/e7_linux_probe.S` installs SIGRT 32 with
`SA_SIGINFO`, forks the polling child and sends three
`rt_tgsigqueueinfo(child, child, 32, info)` calls carrying distinct
`si_value` payloads and `si_code = SI_QUEUE (-1)`. The handler checks
`si_signo`, `si_code` and `si_value`, writes `XRTQ-P1/P2/P3-OK` in order and
the existing `XRTQ-HAND-OK`; a mismatch writes `XRTQ-PAYLOAD-BAD`.
`tests/linux_signal_probe_check.sh` requires all three payload markers in
FIFO order, `XRTQ-PAYLOAD-BAD` absent, the existing `XRTQ-DONE-OK` and
`XRTQ-WAIT-OK`, and markers 433–436 absent.

### 10.38 E7 increment 43 — one retained payload for pending standard signals

**What landed.** `SigState` grows `std_payload: [SigPayload; SIG_RT_MIN]`.
`sig_add_pending_with_payload` stores the payload for a standard signal only
when its pending bit was clear; a second send while that bit is already set
is discarded and the first payload is kept, so standard signals still collapse
to one pending instance. `sig_front_payload` returns the retained payload
while the bit is set, and `pending_handler_frame` feeds it into the 96-byte
frame when the next handler delivery runs. Consuming the signal clears the
payload; `sig_keep_pending_mask` and `sig_clear_pending` clear it when the
pending set is discarded. Plain `kill`/`tkill`/`tgkill` sends store
`SigPayload::NONE`; RT queueing is unchanged.

**Tests.** Sidecar unit test
`standard_signal_retains_one_payload_while_pending` blocks SIGUSR1, queues two
distinct payloads, checks that one pending bit and the first payload remain,
drains a frame with `si_code`/`si_pid`/`si_uid`/`si_value`, and checks the
clearing paths. The live probe child installs SIGUSR1 (SA_SIGINFO), blocks
it, queues two `rt_sigqueueinfo` payloads to itself while blocked, then calls
`rt_sigprocmask(SIG_UNBLOCK)` with an oldset pointer. Increment 44 makes the
unblock syscall deliver the handler directly with the first payload. The
probe writes `XSTDQ-OLDSET-OK`, `XSTDQ-HAND-OK`, `XSTDQ-P1-OK`,
`XSTDQ-DONE-OK` and `XSTDQ-WAIT-OK`, and a payload mismatch writes
`XSTDQ-PAYLOAD-BAD`; the check requires one HAND and one P1 marker and no BAD
marker, and includes the new return in its restore accounting. Markers
437–440 cover the new failure arms.

### 10.39 E7 increment 44 — rt_sigprocmask unblock delivers a pending handler

**What landed.** `reveal_verdict` now returns verdict 3 with the signal
number for a pending handler-disposed signal. The ordinary `rt_sigprocmask`
arm keeps that signal's pending bit, drops other revealed bits as before,
moves `sig.mask` to `new_mask`, and calls `pending_handler_frame` to build
the 96-byte frame with `blocked = new_mask`; it replies with the frame marked
by `SIGFRAME_REPLY_STATUS` (LSGF). The tagged fault-window probe still maps
verdict 3 to `E_NOSYS`, so a trap-delivered handler cannot nest another
frame. In the kernel's `chan.c` LSGF reply branch, an `rt_sigprocmask` reply
now writes the oldset from the staged pre-unblock mask (using the reply
plan's destination when the fault-window stage is zero) and clears the mask
stage before calling `linux_sig_reply_apply`. The frame's `uc_sigmask` sets
the handler mask through the normal delivery path.

**Tests.** Sidecar unit tests now expect `Answer::SignalFrame` from unblocking
a pending handler, check the new-frame blocked set and handler-active mask,
verify the tagged handler probe still refuses `E_NOSYS`, and check that a
blocked standard signal's retained first payload reaches the unblock-built
frame. The live probe blocks SIGUSR1, queues two standard payloads to itself,
then calls `rt_sigprocmask(SIG_UNBLOCK)` with an oldset pointer. The syscall
itself delivers the handler; the handler checks `si_code`/`si_value` and
writes the `XSTDQ-*` markers, and the child checks oldset == `0x200` and
writes `XSTDQ-OLDSET-OK`. The probe and check pass all live clauses, with 10
restores matched to returned handlers.

## 11. Open questions for review

1. **The first user: designated, built, and censused.** `AeroSLS-Roadmap-2026H2-v0.1.md` §5 says in bold that there is no named first user, and the tree agreed — no Go source, no `std`-Rust binary, every real operational workload bash or Python (§5.5.1) — so the target was a *decision*. It is now made and carried out: the backup operation, as `backup/aerobackup/` (a static single-threaded Rust rewrite of `backup/backup.sh`'s snapshot-and-retain core, 27 tests, no dependencies), designated in `tools/linux_abi_candidate.conf`, with the census measured and checked in at `tools/linux_syscall_census.txt` (§5.6). **The open question is no longer about the first user; it is whether this candidate is narrow enough to gate on.** Its measured surface is 27 syscalls, and the two that are structurally hardest — `arch_prctl(ARCH_SET_FS)` (§5.3) and the vDSO-backed `clock_gettime` — are both now named rather than discovered. Whether the other three operations follow, and in what order, is a product question this design does not answer.
2. **Stack sizing for Linux tasks — the structure is answered, and the size is now measured.** §5.2 asked for a separate, partition-charged Linux stack decided by measurement rather than by growing `PROC_USER_STACK_PAGES`. The structure is settled and built, since increment 7: a Linux child gets one contiguous, partition-charged region sized from the manifest's `BUDGET` record (`kernel/cap.c`, step 6), because `linux_initial_stack_build()` writes argc/argv/envp/auxv as a single byte span that scattered per-page frames cannot hold. The constant was not grown — `PROC_USER_STACK_PAGES` still sizes `process_create` and `program_spawn_common`, and an SLS child created through the sidecar path keeps its per-page loop. The sizes are policy: the probe and the census candidate ask 16 KiB, the gate's first user asks 64 KiB (`user/sidecar/src/e7_firstuser.rs`), the kernel refuses below two pages by name (the BIB page plus one image page), and the gate log stamps the 64 KiB span it actually got (`stack=0x40000009b000..0x4000000ab000`, `evidence/e7_gate_reboot.log`).

   **Measured.** The gate profile fills `[region base, entry %rsp)` with `0xA5` at create and scans the leading untouched run at the stop and at teardown; the captured pages carry the pattern through the checkpoint, so the teardown scan covers both boots. One plain-image gate run reports the deepest point as **3,488 bytes below the entry %rsp** (`lowest=0x4000000a9050`), leaving **57,424 of the 65,536 bytes untouched** — 8,112 used from the top, 4,096 of them the BIB page. The stop alone saw 2,648 bytes; the resumed tail went 840 bytes deeper, which is why the full-run number is the teardown one (`evidence/e7_stack_hwm.log`). The 64 KiB budget holds with 56 KiB to spare, so the size stays — now recorded instead of assumed, and re-derived on every gate run: clause B7 of `tests/e7_gate_check.sh` reads both lines, checks their own arithmetic and the poisoned span across the reboot, and reddens below a 32 KiB floor.
3. **Where the personality field's setter lives — answered, and built.** §5.6/§3.5 proposed the spawn request, gated on the existing `sidecar_authority`, and increment 2 built exactly that: `SYS_SLS_LINUX_SPAWN` (328) is the same manifest path and request struct as 310 with one argument different, and `cap_create_sidecar_in_personality()` stamps the personality inside the create — before the HELD release, so a schedulable task never carries the wrong one — behind the same E2 authority gate (§10.6), while `proc_clear_resume_state()` clears it on reuse. No new authority bit, and no separate setter that could race the create. The entry stays here as the record of the choice rather than as a question.
4. **The flood bound.** §10.2 requires a measured bound on a syscall-flooding task. Is "parks, and cannot reduce a neighbour's partition share" the right bar, or should the environment have an explicit syscall-rate ceiling as part of its E3 budget?
5. **`rseq` and the other modern start-up syscalls — settled by measurement, and the policy is the recommended one.** The design-pass worry was that musl would call `rseq`, `membarrier`-class calls or `prlimit64` at start-up. It does not: the artifact's 26 traced rows plus the declared `clock_gettime` backstop are the candidate's whole surface (`tools/linux_syscall_census.txt`), and no file in `kernel/`, `user/`, `tests/` or `tools/` names any of the three. What was actually being asked — what happens to a number the census does not cover — was decided at increment 3 and has been exercised live: the kernel describes the number and forwards, and the sidecar's default arm answers `-ENOSYS` with the number logged, visible and cheap, never a silent success (§10.6's branch, §10.7's answer set, and §10.8's boot proof, where `getpid` (39) and `sendfile` (40) were refused that way). A later candidate that does call one falls under the same rule: the census is what gets re-run against a new artifact, while the refusal is the default arm. The entry stays here as the record of the decision rather than as a question.

---

### 10.40 E7 increment 45 — syscall-gap batch: pipe, dup, fcntl, socketpair, uname, gettimeofday, getppid

**What landed.** The first batch of the audit's syscall gaps landed on both
sides of the seam. `getppid` (110) is kernel-local and returns
`cur->parent_pid` (the group id stamped by `linux_fork_process`). The
pre-personality assembly table in `arch/x86/syscall.asm` used to route 110 to
`SYS_SLS_VALLOC`; that route is removed, like 131's, so the number reaches
`do_syscall`'s personality branch and SLS still reaches valloc through its
case arm. `pipe`/`pipe2` (22/293), `socketpair` (53), `uname` (63) and
`gettimeofday` (96) join the table (`LSC_FD`/`LSC_LOCAL`) with kernel reply
plans and sidecar answers: pipe replies raw 2×u32 descriptors over VFS pipes
(`O_CLOEXEC` accepted), socketpair answers AF_UNIX `SOCK_STREAM` pairs backed
by the VFS's new `unix_socket_pair()`, uname fills the 390-byte utsname with
the shim's Linux identity, and gettimeofday fills the 16-byte timeval from
the pinned gate epoch (non-NULL timezone refused `ENOSYS`, NULL tv a
successful no-op). `dup`/`dup2`/`dup3` (32/33/292) and `fcntl`'s
`F_DUPFD`/`F_DUPFD_CLOEXEC` (72) duplicate VFS-backed file slots, copy
stateless console/eventfd slots, and refuse socket/epoll duplication by name.
No `mprotect` W|X change: the pinned W^X refusal stands.

**Tests.** `tests/linux_syscall_table_host_test.c` adds all nine rows and
passes 96/96. Sidecar unit tests pin uname's six fields and NUL termination,
the NULL utsname `EINVAL`, gettimeofday's epoch/timeval, NULL-tv success and
timezone `ENOSYS`; VFS tests pin the connected bidirectional socket pair. The
live `e7_abi_rows_probe.S` now exercises uname, gettimeofday, getppid, pipe,
dup2/dup3/dup, fcntl F_DUPFD/F_DUPFD_CLOEXEC/F_GETFD, socketpair and pipe2,
including write/read round trips and byte checks; `tests/linux_abi_rows_probe_check.sh`
asserts the answers, the nonzero kernel-local getppid with no sidecar
forward, and the 110 collision guard. Guard clause AF pins the rows, arms,
plans, collision guard and live coverage.

**Named remainders.** `nanosleep`/`clock_nanosleep` (35/230),
`sendmsg`/`recvmsg` (46/47), `getsockname`/`getsockopt`/`setsockopt`
(51/55/54), epoll's event source and blocking wait, futex beyond private
WAIT/WAKE, and mprotect W+X remain open; see Appendix B.

### 10.41 E7 increment 46 — syscall-gap batch: nanosleep/clock_nanosleep, sendmsg/recvmsg, getsockname/getsockopt/setsockopt

**What landed.** The remaining timing and socket-call gaps of item #4 landed
on both sides of the seam. `nanosleep` (35) and `clock_nanosleep` (230) are
`LSC_LOCAL` rows with a 16-byte timespec copy-in plan; the sidecar validates
the timespec (`nsec < 1e9`, nonnegative seconds), accepts CLOCK_REALTIME and
CLOCK_MONOTONIC with only `TIMER_ABSTIME`, and parks the forward in a new
`PENDING_SLEEP` state whose deadline participates in `next_wait_ns`. A zero
duration or an absolute deadline already passed is an immediate success; a
signal that reaches the parked wait answers `EINTR` (the `rem` pointer is not
written). `sendmsg`/`recvmsg` (46/47) and `getsockname`/`setsockopt`/
`getsockopt` (51/54/55) are `LSC_NET` rows. The kernel copies the user
`msghdr`/iovec at the first trap: the named v1 shape accepts one iovec, no
destination name and no ancillary data (`ENOSYS` otherwise), stages sendmsg's
bytes in and recvmsg's iovec out, and zeroes `msg_flags` through a new
`LINUX_STAGE_RECVMSG`. getsockname/getsockopt read the caller's in/out length
word at the first trap, clamp it to 128/16 bytes, and stage data plus a
4-byte actual-length trailer through `LINUX_STAGE_SOCKNAME`/
`LINUX_STAGE_SOCKOPT`. On the sidecar, the message arms work over both a VFS
Unix socketpair (`FD_KIND_FILE`) and a `SocketOps` TCP socket
(`FD_KIND_SOCKET`); the option arms use the VFS's new SOL_SOCKET defaults
(SO_TYPE, SO_DOMAIN, SO_PROTOCOL, SO_ERROR, buffer sizes) or the network
trait's `setsockopt`/`getsockopt`, and getsockname reports AF_UNIX (unnamed
socketpair family only, or a bound path) or AF_INET from a new
`SocketOps::local_addr` hook. Non-socket descriptors answer `ENOTSOCK`:
`CAP_ENOTSOCK` (-37), `Errno::ENotsock` (88) and the kernel/Linux errno map
were added as one chain. No `mprotect` W|X change: the pinned refusal stands.

**Named limits.** Message I/O is one iovec with no name or control data and
does not park on an empty socket (nonblocking `EAGAIN`); absolute
`clock_nanosleep` on CLOCK_REALTIME compares against the pinned gate epoch
plus the kernel monotonic base, while CLOCK_MONOTONIC uses that base (the
reported clock_gettime monotonic value remains pinned); a parked sleep
interrupted by a signal returns `EINTR` without a remaining-time write;
getsockopt outside SOL_SOCKET's named options keeps the v1 zero fill;
setsockopt on a Unix socket is accepted as a no-op; `getsockname` for an
AF_INET socket reports the local address SocketOps knows, zero if unbound.

**Tests.** The syscall table host test adds the seven rows; the network
bridge host test drives the new write/reply plans, the ENOSYS message-shape
refusals and the new shape rules; VFS tests pin SOL_SOCKET defaults and the
unnamed socketpair getsockname; sidecar tests pin sleep deadlines, EINVAL
shapes and the request/payload bounds. The live `e7_abi_rows_probe.S` calls
all seven (10 ms relative sleeps, getsockname family/length, SO_REUSEADDR
setsockopt, SO_TYPE getsockopt, a one-iovec "MSG1" sendmsg/recvmsg round trip
with zeroed msg_flags); `tests/linux_abi_rows_probe_check.sh` asserts their
sidecar forwards and answers, and guard clause AG pins both sides and the
live coverage.

### 10.42 E7 increment 47 — thread limits: 8 per group, clone flags all-or-nothing

**Policy.** One Linux thread group holds at most **8 live threads**
(`LINUX_THREADS_MAX` in `kernel/linux_thread.h`), including the leader. A
clone (56) or clone3 (435) request that would add a ninth member is refused
`-EAGAIN` in `linux_clone_thread()` before a child descriptor is made. The six
shared clone flags — `CLONE_VM|FS|FILES|SIGHAND|SYSVSEM|THREAD` — are
**all-or-nothing**: `linux_clone_plan()` requires the whole `LINUX_CLONE_GO_FLAGS`
mask, so removing any one bit fails `-EINVAL`; `clone3` reaches the same
planner and does not widen the rule. Optional `SETTLS`, `CHILD_CLEARTID`,
`PARENT_SETTID` and `CHILD_SETTID` do not relax the mandatory six.

**What changed.** No kernel limit was raised or relaxed: the tree already
carried the 8-thread admission check and the all-or-nothing planner. This
increment pins that policy at source, adds clone3's subset case to
`tests/linux_clone_host_test.c` (and an explicit `LINUX_THREADS_MAX == 8`
check), extends the native probe `user/sidecar/fixtures/e7_thread_probe.S`
with two live arms, pins the whole contract in `tests/thread_group_check.sh`
clauses H1–H4 and `tests/linux_personality_check.sh` clause AH, and marks the
Appendix B row LANDED. The P1 plan's earlier 32-thread and per-bit notes are
superseded by this policy.

**Live probe.** After the existing two-thread flow, the probe sends six clone
requests, each the Go shape with one mandatory shared flag removed
(`0x002D0E00`, `0x002D0D00`, `0x002D0B00`, `0x002D0700`, `0x002C0F00`,
`0x00290F00`) and requires `-EINVAL` with no child for every one, printing
`E7TG-PARTIAL-OK`. It then grows the break, clones seven live spinner threads
with exactly `0x00050F00` so the leader plus seven makes eight, and requires
the next clone to return `-EAGAIN` (`-11`), printing `E7TG-LIMIT-OK`.
`tests/linux_thread_probe_check.sh` waits for both markers, requires the
absence of `E7TG-FAIL`, keeps the existing child-exit/group-teardown checks,
and pins the fixture shapes in its source half. The committed serial is
`evidence/linux_thread_probe_boot.log`; the probe boot and check passed with
0 failures, 68 clone-host checks and 47 group-host checks. Named limits kept in the row:
the sidecar's 12-pair per-task forward table still logs and drops a 13th
registration, and a thread's forward pair is reclaimed at group teardown, not
at thread exit.

### 10.43 E7 increment 48 — no namespaces, no set_tid, no /proc (policy pinned)

**Policy.** Namespaces and `/proc` stay out of scope by name. No PID, UTS,
mount, net, user, IPC or cgroup namespace exists; `clone` (56) and `clone3`
(435) refuse every namespace bit with `-EINVAL`. `clone3` refuses any
`set_tid`/`set_tid_size` list with `-EINVAL` rather than accepting a chosen
TID. There is no `/proc` provider: `/proc/self/stat`, `/proc/self/status` and
`/proc/self/maps` all open with `-ENOENT`, and neither the sidecar nor the VFS
has a `/proc` special case. This supersedes the earlier Appendix B closer
that proposed accepting `set_tid` and adding a procfs provider.

**What changed.** `kernel/linux_thread.h` names the seven namespace/cgroup
bits in `LINUX_CLONE_NEW_FLAGS` while leaving them outside
`LINUX_CLONE_ALLOWED`; the refusal code in `linux_clone_plan()` already
rejected them. `tests/linux_clone_host_test.c` adds all seven bits to the
clone and clone3 refusal checks and pins the allowlist overlap at zero.
`user/sidecar/fixtures/e7_thread_probe.S` adds live arms for all seven
namespace bits on clone (`E7TG-NS-OK`), a namespace bit on clone3
(`E7TG-NS3-OK`), two set_tid list shapes on clone3 (`E7TG-SETTID-OK`), and
three `/proc/self` opens expecting `-ENOENT` (`E7TG-NOPROC-OK`).
`tests/linux_thread_probe_check.sh` asserts both the fixture shapes and the
markers; `tests/thread_group_check.sh` clauses I1–I5 and
`tests/linux_personality_check.sh` clause AI pin the policy at source.
`evidence/linux_namespace_probe_boot.log` keeps the passing serial.

**Named limits.** Real namespace objects (`unshare`/`setns`, PID translation,
per-namespace UTS/mount/net state) remain unimplemented and out of scope.
`clone3` `set_tid` is refused, not accepted; callers get the allocator's own
TID. `/proc` has no files or directories; `openat` on a `/proc/self` path
answers `-ENOENT` through the normal VFS miss.

### 10.44 E7 increment 49 — no vDSO: live proof

**Policy.** The shim ships no vDSO image and omits `AT_SYSINFO_EHDR` (33) from
the initial auxv. `clock_gettime` (228) and `gettimeofday` (96) stay real
Linux traps, so a clock read crosses the syscall seam and reaches the
sidecar's pinned replies. This pins the accepted no-vDSO policy with a
dedicated live probe rather than changing kernel behavior.

**What changed.** `user/sidecar/fixtures/e7_vdso_probe.S` (built by
`fixtures/build_vdso_probe.sh` to the committed `e7_vdso_probe.flat`) walks
its own initial stack to the auxv pairs, fails if type 33 is present, prints
`E7VD-AUX-OK`, then traps `clock_gettime` for `CLOCK_REALTIME` (epoch seconds
`1767744000`, zero nanoseconds) and `CLOCK_MONOTONIC` (`(1, 0)`), traps
`gettimeofday` (same epoch seconds, zero microseconds), prints
`E7VD-CLOCK-OK`, and exits; any mismatch prints `E7VD-FAIL`.
`user/sidecar/src/e7_vdso_probe.rs` spawns it through the real create path as
`e7.vdso.probe.0`, and `user/sidecar/src/entry.rs` tracks it in the E7 boot
probe set. `tests/linux_vdso_probe_check.sh` asserts the fixture and module
wiring, waits for `E7VD-CLOCK-OK`, requires `E7VD-AUX-OK`, absence of
`E7VD-FAIL`, and the sidecar's own syscall log lines
`[E7] linux: num=000000E4 child=e7.vdso.probe.0 ok + payload` and
`[E7] linux: num=00000060 child=e7.vdso.probe.0 ok + payload`, proving both
clock calls crossed the trap seam. Guard clause AJ in
`tests/linux_personality_check.sh` pins the auxv omission, the probe/check
wiring and the claimed log lines at source. `evidence/linux_vdso_probe_boot.log`
keeps the passing serial.

**Named limits.** There is still no vDSO page and no `AT_SYSINFO_EHDR`; every
clock read keeps its trap and sidecar round trip cost. Reopening the decision
would replace this probe's absence check with a vDSO mapping and an auxv entry.

### 10.45 E7 increment 50 — ARM64 userspace is not built: out of scope by decision

**Policy.** The Linux ABI shim targets x86-64 only (D2, §4.1). ARM64 builds
only the SIMI translation-and-scheduling smoke kernel (`sls_arm64_kernel.elf`):
`arch/arm64/boot_arm64.S`, `arch/arm64/{mmu.c,uart_pl011.c,gic.c}`,
`kernel/kernel_arm64.c` and `kernel/simi_arm.c`. There is no ARM64 process
table, partitions, capability table, ELF loader, sidecar or Linux syscall ABI;
the ARM64 userspace OS remains H2 item #1 (2.5-month budget, memory-model gate).
This pins the out-of-scope-by-decision policy with a source guard and a live
boot rather than porting a userspace.

**What changed.** Guard clause AK in `tests/linux_personality_check.sh` pins
the Makefile's `arm64-elf` source list to the smoke kernel only, rejects any
Linux ABI, ELF-loader or sidecar source in the ARM64 build, and requires no
ARM64 ISO or userspace target. CI's `arm64-guards` job builds and boots only
`sls_arm64_kernel.elf`. `tests/linux_arm64_scope_check.sh` (source half plus a
live `qemu-system-aarch64 -M virt` boot) requires the smoke banner, the EL1
drop, the EL0 SIMI result 42, `[M4] issuing PSCI SYSTEM_OFF` with QEMU exit 0,
and the absence of any `[E7]` Linux-personality or sidecar line.
`evidence/linux_arm64_scope_boot.log` keeps the passing serial.

**Named limits.** ARM64 userspace, the ARM64 Linux personality, and an ARM64
ISO or sidecar image remain unbuilt and are not claimed. Reopening this
decision is H2 item #1's port, not a shim increment.

### 10.46 E7 increment 51 — futex WAIT_BITSET/WAKE_BITSET, absolute timeouts and CLOCK_REALTIME

**What changed.** `kernel/linux_futex.h`/`.c` now serve FUTEX_WAIT_BITSET (9)
and FUTEX_WAKE_BITSET (10), with the optional PRIVATE flag; WAIT_BITSET also
accepts CLOCK_REALTIME. WAIT/WAKE remain match-any (0xFFFFFFFF). Every waiter
record stores a 32-bit bitset, and a bitset wake takes only a waiter whose
stored bitset intersects the wake bitset; WAIT/WAKE collect with match-any. A
WAIT_BITSET timeout is absolute: `linux_futex_deadline_abs` converts
CLOCK_MONOTONIC nanoseconds since boot, or CLOCK_REALTIME folded onto the
pinned gate epoch (1767744000), with the same EINVAL, round-up and day clamp
as the relative form; a deadline at or before the current tick answers
ETIMEDOUT without parking. `kernel/syscall_dispatch.c` validates bitset != 0
(EINVAL), dispatches WAKE_BITSET to `linux_futex_wake_threads_bitset`, and
passes the bitset to `linux_futex_block`; `kernel/process.c` enqueues it,
logs `[E7] futex bitset wait` / `[E7] futex bitset wake`, and resumes waiters
as before. PI, requeue, process-shared and CLOCK_REALTIME on other ops remain
ENOSYS by name.

**Guard, tests and evidence.** Guard clause AL in
`tests/linux_personality_check.sh` pins the allowlist, absolute deadline
helper, intersection check, dispatcher/process arms, host-test clauses and
live markers; smoke tooth t177 (`futex-bitset-ignored`) deletes the
intersection check and requires AL to redden. `tests/linux_futex_host_test.c`
adds absolute-deadline and bitset-intersection/zero-bitset checks.
`user/sidecar/fixtures/e7_futex_probe.S` (rebuilt into
`e7_futex_probe.flat` and the sidecar image) adds `E7FX-BITSET-TIMEOUT-OK`
(bitset 0 EINVAL, monotonic and realtime past absolute ETIMEDOUT) and
`E7FX-BITSET-OK`: the parent parks in WAIT_BITSET_PRIVATE bitset 0x2 while
the child's mismatched bitset 0x1 wake returns 0 and its matching bitset 0x2
wake returns 1. `tests/linux_futex_probe_check.sh` asserts both markers and
the kernel's bitset wait/wake lines; `evidence/linux_futex_bitset_boot.log`
keeps the passing serial.

**Named limit.** The v5 checkpoint payload does not carry a bitset, so a
WAIT_BITSET waiter restored from a checkpoint is re-enqueued match-any
(`kernel/env_payload.c`). PI/requeue/process-shared futexes stay refused.

### 10.47 E7 increment 52 — epoll eventfd event source and blocking wait

**What changed.** `kernel/linux_abi.h`/`.c` now plan `epoll_ctl`'s packed
12-byte `epoll_event` input for ADD/MOD (`args[3]`, canonical span checked;
DEL carries no payload), and `epoll_pwait`'s output array (cap 16 events =
192 bytes, `maxevents` 0 EINVAL, NULL buffer EFAULT, RAW copy-out).
`linux_reply_shape_ok` accepts `ret == n/12` with `ret <= 16`, and
`linux_reply_zero_ok` allows the zero-event success.
`user/sidecar/src/linux.rs` gives eventfd a real counter (`write` adds one
LE u64, `read` drains it or answers EAGAIN; other lengths EINVAL, u64::MAX
EINVAL, overflow EAGAIN), stores per-member event mask and data on the
epoll slot, reports eventfd readiness (EPOLLIN when nonzero, EPOLLOUT), and
serves `epoll_pwait` from `epoll_scan`: a ready event answers its 12-byte
records, timeout 0 answers zero events, and a blocking wait parks as
`Answer::EpollWait` / `PENDING_EPOLL` with a `now_ns + timeout` deadline
registered in `next_wait_ns`; `service` re-scans every pass and wakes on
readiness or expiry. `fcntl`-level eventfd flags still record CLOEXEC.

**Guard, tests and evidence.** Guard clause AM in
`tests/linux_personality_check.sh` pins the kernel plans/shape/zero rule,
sidecar counter/scan/parked-wait implementation and live markers; smoke
tooth t178 (`epoll-wait-unparked`) removes the parking answer and requires
AM to redden. `tests/linux_personality_host_test.c` adds epoll input/output
plan, cap, EFAULT/EINVAL and shape checks (307 checks in the run);
`eventfd_and_epoll_answer_the_go_netpoll_startup` in
`user/sidecar/src/linux.rs` covers the counter, registration, ready event,
MOD and parked deadline. `user/sidecar/fixtures/e7_epoll_probe.S` (rebuilt
into `e7_epoll_probe.flat` and the sidecar image) registers an eventfd in
an epoll instance, writes it, checks `E7EP-READY-OK` (EPOLLIN plus the
data word and the drained counter/EAGAIN), then parks in a 20 ms empty
`epoll_pwait` and checks `E7EP-TIMEOUT-OK` / `E7EP-OK`.
`tests/linux_epoll_probe_check.sh` asserts the markers and the sidecar's
`epoll_ctl` payload, `epoll_pwait` payload, `wait (epoll)` and `epoll wake`
lines; `evidence/linux_epoll_probe_boot.log` keeps the passing serial.

**Named limits.** A blocking eventfd `read` answers EAGAIN instead of
parking; eventfd `dup` copies the counter value rather than sharing one
object; epoll_pwait's temporary sigmask landed at increment 54 (§10.49);
`fcntl`, futex PI/requeue/process-shared, `mprotect` W+X, unknown `open`
flags/kinds and non-`SET_FS` `arch_prctl` remain as named in Appendix B.

### 10.48 E7 increment 53 — epoll watches VFS descriptors, sockets, console and nested epoll

**What changed.** `user/vfs/src/vfs.rs` adds `Vfs::epoll_pollable(task, fd)`:
a descriptor backed by a pipe, unix socketpair, PTY, character device or
network socket is watchable; a regular file or directory stays a non-pollable
`FileObj::File` (Linux's EPERM). `user/sidecar/src/linux.rs` widens
`epoll_ctl` ADD/MOD to accept `FD_KIND_SOCKET`, `FD_KIND_CONSOLE` and any
`FD_KIND_FILE` the VFS reports pollable; `epoll_scan` becomes a recursive
scan over member kinds — eventfd counter/write side, console
`read_ready()`, `SocketOps::poll`, the VFS poll closure, and nested
`FD_KIND_EPOLL` instances (inner readiness reports the outer registration's
EPOLLIN, depth capped at 4, a `seen` bitmask stops registration cycles) —
and the parked `PENDING_EPOLL` wake uses the same scan. Regular-file EPERM,
EBADF, EEXIST and ENOENT are unchanged.

**Guard, tests and evidence.** Guard clause AN in
`tests/linux_personality_check.sh` pins the VFS pollability rule, the widened
sidecar arms/scan and live markers; smoke tooth t179 (`epoll-vfs-unwatched`)
removes the `FD_KIND_FILE` pollability arm and requires AN to redden.
`epoll_widens_to_vfs_sockets_console_and_nested_instances` in
`user/sidecar/src/linux.rs` covers the VFS pollable refusal/acceptance, the
SocketOps member, timeout-0 scan ordering, nested epoll reporting, console
readiness and the cycle stop. `user/sidecar/fixtures/e7_epoll_probe.S`
(rebuilt into `e7_epoll_probe.flat` and the sidecar image) adds a
`socketpair` member (`E7EP-SOCK-OK`), a `pipe2` member (`E7EP-PIPE-OK`) and a
nested epoll instance (`E7EP-NEST-OK`) before `E7EP-OK`;
`tests/linux_epoll_probe_check.sh` asserts the new markers and the sidecar's
`socketpair`/`pipe2` lines; `evidence/linux_epoll_probe_boot.log` keeps the
passing serial.

**Named limits.** `epoll_pwait` with a non-NULL sigmask still answers ENOSYS;
a blocking eventfd `read` answers EAGAIN instead of parking; eventfd `dup`
copies the counter value rather than sharing one object; `fcntl`, futex
PI/requeue/process-shared, `mprotect` W+X, unknown `open` flags/kinds,
non-`SET_FS` `arch_prctl`, and the signal/capability remainders remain as
named in Appendix B.

### 10.49 E7 increment 54 — epoll_pwait temporary sigmask and restore

**What changed.** `kernel/linux_abi.c`'s `linux_sig_copy_plan` now plans
`epoll_pwait`'s optional sigmask: a NULL sigmask owes no copy; a non-NULL one
refuses a foreign `sigsetsize` (not 8) EINVAL and a non-canonical span EFAULT
at the first trap, and copies the 8-byte set in. `user/sidecar/src/linux.rs`
applies the temporary mask for the wait: `epoll_pwait` rejects a foreign
`sigsetsize` EINVAL before any change, runs the reveal ladder (default
terminate kills, default stop refuses E_NOSYS, ignored revealed signals are
discarded by `sig_discard_ignored_revealed`), installs `sig.mask = new_mask`
and carries the pre-call mask in `Answer::EpollWait(..., Option<u64>)` and
`Forward::pending_sigmask`. Every return restores the pre-call mask: an
immediate ready or timeout-0 reply, a parked wake, a parked handler frame
(which then uses the restored mask), and a parked signal interrupted only by
the temporary mask (answered EINTR with the signal left pending when the
pre-call mask blocks it). `expected_req_len` expects 72 + 8 bytes when the
sigmask pointer is present with a valid sigsetsize.

**Guard, tests and evidence.** Guard clause AO in
`tests/linux_personality_check.sh` pins the kernel copy plan, the sidecar
mask install/restore and passthrough fields, the host check and the live
marker/check; smoke tooth t180 (`epoll-sigmask-unrestored`) deletes the
saved-mask line and requires AO to redden. `tests/linux_personality_host_test.c`
adds four `linux_sig_copy_plan(LINUX_EPOLL_PWAIT, ...)` checks (NULL, valid
copy, foreign sigsetsize EINVAL, non-canonical EFAULT).
`user/sidecar/src/linux.rs`'s epoll unit test now covers the sigsetsize
EINVAL, a parked wait with `Some(old)` and the temporary mask installed, and
a ready wait; `expected_req_len` checks the 72+8 and 72 shapes.
`user/sidecar/fixtures/e7_epoll_probe.S` (rebuilt flat) adds
`E7EP-SIGMASK-OK`: a mask query is 0, epoll_pwait with sigsetsize 16 returns
EINVAL, a 10 ms wait with `&sigmask` returns 0 and the query shows the mask
restored, and a timeout-0 wait with the sigmask restores it again.
`tests/linux_epoll_probe_check.sh` asserts the marker, the fixture's
`rt_sigprocmask` (14) call, the sidecar's query line and the kernel's
sigsetsize refusal; `evidence/linux_epoll_probe_boot.log` keeps the passing
serial.

**Named limits.** A handler pending at entry is delivered only when the wait
parks (with timeout 0 or ready events it stays pending); a default-action
signal revealed only by the temporary mask is acted on at entry; the
existing eventfd blocking-read, eventfd dup, futex PI/requeue/process-shared,
mprotect W+X, fcntl, open and arch_prctl limits remain as named in
Appendix B.

### 10.50 E7 increment 55 — futex REQUEUE and CMP_REQUEUE

**What changed.** `kernel/linux_futex.h` names `LINUX_FUTEX_OP_REQUEUE` (3)
and `LINUX_FUTEX_OP_CMP_REQUEUE` (4), and `kernel/linux_futex.c`'s allowlist
serves both plain and PRIVATE. `linux_futex_requeue_collect` works on the
(group, source word) key: pass 1 removes up to `nr_wake` source waiters into
the caller's tid buffer, pass 2 moves up to `nr_requeue` remaining source
waiters to `uaddr2` keeping tid, deadline and bitset, and a NULL
`out_requeued` is EINVAL. `kernel/process.c`'s
`linux_futex_requeue_threads` resumes the woken tids, logs
`[E7] futex requeue: group %u uaddr=... to=... nr_wake=... nr_requeue=...
woken=... requeued=...` and returns woken + requeued.
`kernel/syscall_dispatch.c` validates `uaddr2` (NULL or non-canonical EFAULT),
splits the arguments per op (`REQUEUE`: wake `args[2]`, requeue `args[3]`;
`CMP_REQUEUE`: expected word `args[2]` read through the user copy with
EFAULT on a bad word and EAGAIN on a mismatch, wake `args[3]`, requeue
`args[5]`), and returns woken + requeued.

**Guard, tests and evidence.** Guard clause AP in
`tests/linux_personality_check.sh` pins the constants, the allowlist arms,
both passes and EINVAL, the dispatcher compare/arg split and the process
helper/log line; smoke tooth t181 (`futex-requeue-refused`) deletes the
PRIVATE allowlist arm and requires AP to redden. `tests/linux_futex_host_test.c`
updates the allowlist check and adds requeue checks: oldest waiter woken,
remaining waiter moved, other group untouched, `nr_requeue` 0, EINVAL on a
NULL count, and bitset preservation across the move.
`user/sidecar/fixtures/e7_futex_probe.S` (rebuilt flat) adds Phase 4:
CMP_REQUEUE_PRIVATE with expected 1 on a zero word returns -EAGAIN; a retried
CMP_REQUEUE_PRIVATE moves the child's parked wait from `rq_src` to `rq_dst`
and returns 1; WAKE_PRIVATE on `rq_dst` returns 1 and the child's wait
returns 0; REQUEUE_PRIVATE on an empty word with 0/0 returns 0; the probe
prints `E7FX-REQUEUE-OK` before `E7FX-OK`. `tests/linux_futex_probe_check.sh`
asserts the marker, the fixture's op numbers, the kernel symbols and the
`[E7] futex requeue: group $gid ... nr_wake=0 nr_requeue=1 woken=0 requeued=1`
line; `evidence/linux_futex_probe_boot.log` keeps the passing serial.

**Named limits.** Requeue works only within one group's key on the exact
source word and preserves FIFO table order, not priority; futex PI,
process-shared and checkpoint-bitset shapes remain as named in Appendix B.

### 10.51 E7 increment 56 — futex WAKE_OP

**What changed.** `kernel/linux_futex.h` names `LINUX_FUTEX_OP_WAKE_OP` (5),
the `val3` encoding constants (`SET`/`ADD`/`OR`/`ANDN`/`XOR`, the
`OPARG_SHIFT` flag, `CMP_EQ` through `CMP_GE`) and declares
`linux_futex_wake_op_word`. `kernel/linux_futex.c`'s allowlist serves WAKE_OP
plain and PRIVATE, and `linux_futex_wake_op_word` applies the selected op to
`uaddr2`'s word, tests the comparison against the old value and refuses a bad
op, comparison, shift count above 31 or NULL argument with EINVAL without
changing the word. `kernel/syscall_dispatch.c` reads `uaddr2` through the
user copy (bad/canonical/NULL is EFAULT), writes the computed word back, and
calls `linux_futex_wake_op_threads` with `nr_wake = args[2]`,
`nr_wake2 = args[3]` gated by the comparison, `uaddr2 = args[4]`,
`val3 = args[5]`. `kernel/process.c`'s helper wakes up to `nr_wake` waiters
on `uaddr`, up to `nr_wake2` on `uaddr2` when the comparison holds, returns
the total, and logs `[E7] futex wake_op: group ... oldval=... newval=...
nr_wake=... nr_wake2=... woken=...`.

**Guard, tests and evidence.** Guard clause AQ in
`tests/linux_personality_check.sh` pins the constants, allowlist arm, word
evaluator (shift bound, op cases, comparison result), dispatcher read/write
and second-wake gating, process helper/log line, host checks and live
marker/check; smoke tooth t182 (`futex-wake-op-refused`) deletes the PRIVATE
allowlist arm and requires AQ to redden. `tests/linux_futex_host_test.c`
adds a WAKE_OP allowlist check and ten word checks: ADD/OR/ANDN/XOR/SET,
`OPARG_SHIFT`, EQ/NE/LT/LE/GT/GE, and EINVAL on an unknown op, unknown
comparison and a shift count of 32. `user/sidecar/fixtures/e7_futex_probe.S`
(rebuilt flat) adds Phase 5: WAKE_OP_PRIVATE (133) with `ADD 1` on `wo_dst`
wakes the child parked on `wo_src` (retrying until the park is found), a
second WAKE_OP_PRIVATE with `SET 77` on an empty source writes 77 and returns
0, the child's wait returns 0, and the probe prints `E7FX-WAKE-OP-OK` before
`E7FX-OK`. `tests/linux_futex_probe_check.sh` asserts the marker, the
fixture's op number 133, the kernel symbols and the `SET 77` kernel line;
`evidence/linux_futex_probe_boot.log` keeps the passing serial.

**Named limits.** The word operation is single-CPU atomic inside the trap; it
is not a cross-process shared-futex operation. Requeue works only within one
group's key. Futex PI, process-shared futexes and the v5 checkpoint bitset
remain as named in Appendix B.

### 10.52 E7 increment 57 — futex LOCK_PI, UNLOCK_PI and TRYLOCK_PI

**What changed.** `kernel/linux_futex.h` names `LINUX_FUTEX_OP_LOCK_PI` (6),
`UNLOCK_PI` (7), `TRYLOCK_PI` (8), the PI word bits (`TID_MASK`, `WAITERS`,
`OWNER_DIED`) and declares `linux_futex_pi_enqueue`/`linux_futex_pi_collect`;
waiter records carry a `pi` flag, and `linux_abi.h` names `LINUX_EDEADLK` (35).
`kernel/linux_futex.c`'s allowlist serves all three plain and PRIVATE.
PI waiters are skipped by plain wake and requeue, so only UNLOCK_PI's handoff
or expiry takes them. `kernel/syscall_dispatch.c` handles LOCK_PI (optional
absolute CLOCK_REALTIME timeout through the timespec copy and
`linux_futex_deadline_abs`), TRYLOCK_PI (no timeout) and UNLOCK_PI.
`kernel/process.c` reads/writes the user word: LOCK_PI acquires a zero or
OWNER_DIED word with the caller's tid, answers EDEADLK to a self relock,
EBUSY to a contended TRYLOCK_PI, sets WAITERS and parks a contended LOCK_PI
(`[E7] futex pi lock: ... parked`); UNLOCK_PI answers EPERM to a non-owner,
hands the word directly to the oldest PI waiter and resumes it
(`[E7] futex pi unlock: group ... handoff=1 next=...`) or writes 0
(`handoff=0 next=0`).

**Guard, tests and evidence.** Guard clause AR in
`tests/linux_personality_check.sh` pins the constants, allowlist arms, PI
flag skip, enqueue/collect, dispatcher LOCK_PI/UNLOCK_PI arms and process
word/lock/unlock helpers and logs, host checks and live marker/check; smoke
tooth t183 (`futex-lock-pi-refused`) deletes the LOCK_PI_PRIVATE allowlist
arm and requires AR to redden. `tests/linux_futex_host_test.c` adds six PI
table checks: pi=1 flag, plain-wake skip, requeue leaving the PI waiter,
oldest-first handoff, empty handoff plus NULL EINVAL, and finite-deadline
expiry. `user/sidecar/fixtures/e7_futex_probe.S` (rebuilt flat) adds Phase 6:
the parent LOCK_PI_PRIVATE acquires the word, a self relock returns EDEADLK;
the child signals ready and parks in LOCK_PI_PRIVATE while the parent takes a
100 ms wall-clock wait on gate2; the parent UNLOCK_PI_PRIVATE hands the word
to the child, which unlocks and reports done; the parent checks the word is 0,
TRYLOCK_PI_PRIVATE acquires it, UNLOCK_PI_PRIVATE releases it, and the probe
prints `E7FX-PI-OK` before `E7FX-OK`. `tests/linux_futex_probe_check.sh`
asserts the marker, the fixture's op numbers 134/136, the kernel symbols and
the `handoff=1`/`EDEADLK` kernel lines; `evidence/linux_futex_probe_boot.log`
keeps the passing serial.

**Named limits.** There is no scheduler priority boost (priority inheritance
itself), no owner-death handoff on abrupt exit (OWNER_DIED is honoured when
present, not generated), and a PI waiter is not captured as FORM_FUTEX
(`ep_fill_futex_task` refuses it because the payload has no pi flag/owner).
Process-shared futexes and the checkpoint bitset remain as named in Appendix B.

### 10.53 E7 increment 58 — PI futex owner-death handoff

**What changed.** On a thread's exit, `linux_thread_exit_glue` now calls
`linux_futex_pi_owner_died(pd)` before the early return and the clear-TID/robust
walk, so a thread with no clear-TID or robust words still hands off its PI word;
a second glue call for the same dead thread finds the word already handed on. The helper
walks the PI waiter table for this group, reads each waiter's word through the
dying thread's root, and for every word whose owner is the exiting tid takes
the oldest PI waiter, writes `next_tid | LINUX_FUTEX_OWNER_DIED_BIT`, resumes
that waiter with 0 and logs `[E7] futex pi owner died: group %u
uaddr=0x%lx owner=%u next=%u`. `linux_futex_pi_lock` also recovers an
uncontended word whose owner tid names no active task: it writes
`cur->tid | LINUX_FUTEX_OWNER_DIED_BIT`, returns 0 and logs `acquired from
dead owner=%u (OWNER_DIED)`; normal `LOCK_PI`, `TRYLOCK_PI` and `UNLOCK_PI`
keep the earlier increment-57 semantics.

**Guard, tests and evidence.** Guard clause AS in
`tests/linux_personality_check.sh` pins the exit-glue call, the scan and
handoff write, the dead-owner recovery and logs, the `process.h` declaration,
the host bit-layout check and the live marker/check; smoke tooth t184
(`futex-pi-owner-death-unhandled`) deletes the exit-glue call and requires AS
to redden. `tests/linux_futex_host_test.c` adds the PI word-mask check (30
owner bits, `WAITERS` and `OWNER_DIED` bits separate).
`user/sidecar/fixtures/e7_futex_probe.S` (rebuilt flat) adds Phase 7: the child
acquires `od_word` with `LOCK_PI_PRIVATE`, signals ready and parks in a 100 ms
relative wait on `od_gate`; the parent's `LOCK_PI_PRIVATE` parks on the owned
word; the child's timeout fires and it calls exit(60), so the exit glue hands
`od_word` to the parent with `OWNER_DIED` set. The parent checks the bit and
new owner, releases with `UNLOCK_PI_PRIVATE`, prints `E7FX-OWNER-DIED-OK`,
then `E7FX-OK`. `tests/linux_futex_probe_check.sh` asserts the marker, the
fixture's `testl $0x40000000, %eax`, the kernel symbols and the owner-died
line; `evidence/linux_futex_probe_boot.log` keeps the passing serial.

**Named limits.** There is still no scheduler priority boost (priority
inheritance itself), a PI waiter is still not captured as FORM_FUTEX, and
owner death is acted on only for a word with a parked PI waiter or a later
`LOCK_PI`; process-shared futexes and the checkpoint bitset remain as named in
Appendix B.

### 10.54 E7 increment 59 — arch_prctl ARCH_GET_FS

**What changed.** `arch_prctl(ARCH_GET_FS)` (158, cmd 0x1003) is now answered
kernel-local in the dispatcher from the task's own `fs_base`, without a sidecar
round trip. `linux_arch_prctl_is_get_fs()` is the predicate; the arm writes the
eight-byte base little-endian through `linux_user_copy_in` to `args[1]`, logs
`[E7] arch_prctl GET_FS: TID %u base=0x%lx` on success, and returns `-EFAULT`
with a named refusal line for a NULL or non-writable pointer. `ARCH_SET_FS`
keeps the increment-4 stage/grant path; `ARCH_SET_GS` and `ARCH_GET_GS` stay
ENOSYS because this kernel has no GSR.

**Guard, tests and evidence.** Guard clause AT in
`tests/linux_personality_check.sh` pins the predicate declaration and body, the
dispatcher arm and both log lines, the host check, the fixture op/marker and
the live check lines; smoke tooth t185 (`arch-prctl-get-fs-refused`) changes the
predicate's cmd comparison so the call falls through to the sidecar's ENOSYS and
AT reddens. `tests/linux_personality_host_test.c` adds the `is_get_fs`
predicate check. `user/sidecar/fixtures/e7_futex_probe.S` (rebuilt flat) adds
Phase 8: it calls `ARCH_SET_FS` with its data base, then `ARCH_GET_FS` into a
stack slot, requires the value to equal the set base, requires a NULL pointer to
return `-EFAULT`, prints `E7FX-GETFS-OK`, then `E7FX-OK`.
`tests/linux_futex_probe_check.sh` asserts the marker, the kernel base and
NULL-refusal lines, and `evidence/linux_futex_probe_boot.log` keeps the passing
serial.

**Named limits.** `ARCH_SET_GS`/`ARCH_GET_GS` remain ENOSYS (no GSR), and
`ARCH_SET_FS` still requires a user-canonical address.

### 10.55 E7 increment 60 — ioctl TIOCGWINSZ on the console

**What changed.** `ioctl(16)` now answers two requests on the console
descriptor: `TCGETS` (0x5401, the 60-byte raw termios) and `TIOCGWINSZ`
(0x5413, one 8-byte `struct winsize`). The kernel reply plan in
`linux_fd_reply_plan()` stages `LINUX_WINSIZE_BYTES` at `args[2]` for
`TIOCGWINSZ` and refuses a NULL argp with `-EFAULT`; its reply shape rule admits
exactly 60 bytes for `TCGETS` and 8 bytes for `TIOCGWINSZ`. The sidecar's
`payload_bound()` matches the request to its exact length, and the console arm
returns `winsize_payload()` — four zeroed u16 fields (rows, cols, xpixel,
ypixel), the zeroed winsize a tty reports before any size is set, because this
console has no fixed geometry. Any other request, and any non-console
descriptor, still answers `EINVAL`.

**Guard, tests and evidence.** Guard clause AU in
`tests/linux_personality_check.sh` pins the kernel constants, reply plan and
shape rule, the sidecar constants, payload bound, console arm and winsize
payload, the host check, the fixture op/marker and the live check marker; smoke
tooth t186 (`ioctl-tiocgwinsz-number`) changes the sidecar's `TIOCGWINSZ`
constant so the request stops matching and AU reddens.
`tests/linux_personality_host_test.c` checks the 8-byte plan, NULL-argp EFAULT,
the shape rule and an unserved request with no staged reply (plus sidecar unit
bounds and payload checks). `user/sidecar/fixtures/e7_futex_probe.S` (rebuilt
flat) adds Phase 9: it calls `ioctl(1, 0x5413, stack)` with a sentinel, requires
a zero return and a zeroed second eight-byte slot, then requires an unserved
request (`0x5402`) to return `-EINVAL`, prints `E7FX-WINSZ-OK`, then
`E7FX-OK`. `tests/linux_futex_probe_check.sh` asserts the marker and
`evidence/linux_futex_probe_boot.log` keeps the passing serial.

**Named limits.** `ioctl` still serves only `TCGETS` and `TIOCGWINSZ`, and only
on the console; any other request or descriptor answers `EINVAL`.

## Appendix A — Evidence index

Everything this document asserts about the tree, with its source:

| Claim | Source |
|---|---|
| Trap entry, `swapgs`, per-CPU scratch, asm number chain, `.unknown_syscall` → `do_syscall` | `arch/x86/syscall.asm` |
| The real firstuser's Rust std guard-page call crosses the seam: `sigaltstack` (131) answered with `SS_DISABLE` and its install accepted, guard mmap three pages RW, guard-page `mprotect(PROT_NONE)` granted and applied to the guard mmap's base with a one-page length and PROT_NONE, no firstuser `mprotect … -> ENOSYS`; 131 is absent from the asm number chain | `arch/x86/syscall.asm`; `kernel/linux_abi.{h,c}`; `user/sidecar/src/linux.rs`; `tests/e7_firstuser_guard_check.sh` + `tests/e7_firstuser_guard_check_smoke.sh` (the 131, mprotect, missing-apply, ordering, wrong-address, short-length, writable-prot, prot-missing, no-soft-claim, len-missing, malformed-addr, mmap-missing, malformed-mmap-base, grant-missing, no-sigaltstack, foreign-apply, mmap-short, mmap-readonly, mmap-len-missing and mmap-prot-missing replay mutants, plus a CRLF replay and a CRLF missing-sigaltstack replay); `evidence/e7_firstuser_guard_live.log` |
| The errno map is total over both families and the `CAP_NONE` sentinel, with the reverse defined only on unique preimages | `kernel/linux_abi.h`/`.c`; `tests/linux_errno_map_host_test.c` (51 checks in that run; 19 `CHECK` sites over looping tables, §10.5) |
| Every census number — traced and vDSO-declared — has a dispatch class, and the SLS overlaps 105/160/320 are UNKNOWN | `tests/linux_syscall_table_host_test.c` (69 checks: the 53 table rows plus 16 singles) over `tools/linux_syscall_census.txt` |
| The initial stack builder emits the canonical psABI image with §5.2's AT_* set, no `AT_SYSINFO_EHDR`, and refuses by returning 0 | `tests/linux_initial_stack_host_test.c` (46 checks, the current run; 40 before Q2's scan checks) |
| The gate workload's stack high-water, from the gate profile's 0xA5 poison and scan: 3,488 bytes below the entry `%rsp` at its deepest, lowest touched `0x4000000a9050`, 57,424 of 65,536 bytes untouched — green on the control and all three tooth replays, the fault path included (§10.14) | `kernel/cap.c` (the create-time arm); `kernel/process.c` (`linux_stack_hwm_report`, at the stop and at teardown); `tests/linux_initial_stack_host_test.c`; `tests/e7_gate_check.sh` (B7 re-derives both lines and holds the 32 KiB floor); `evidence/e7_stack_hwm.log` |
| A deferred kill's stack is scanned at the teardown, not at the request: the self-kill run's request lands while the tenant is RUNNING, the scheduler sweeps it, and exactly one scan follows the teardown line on the same span (2,648 deep, 88.9% headroom) | `kernel/process.c` (`proc_deferred_teardown`, the `E7G_SELFKILL` stop arm, `schedule_ring3`'s sweep); `Makefile`'s `E7_SELFKILL`; `tests/e7_gate_check.sh --selfkill`; `evidence/e7_gate_selfkill.log` |
| A Linux-personality task's trap describes-and-refuses before any number chain, from arguments captured before any call | `kernel/syscall_dispatch.c` (`do_syscall`'s first branch); `arch/x86/syscall.asm`'s `[gs:0x50..0x80)` stores; `tests/linux_personality_check.sh` clauses C/C1/D |
| The personality is explicit at spawn (328), stamped inside the create, gated by E2's `sidecar_authority`, and reset at every slot reuse | `kernel/cap.c` — `cap_create_sidecar_in_personality()`, `sys_sls_linux_spawn()`; `kernel/process.c` — `proc_clear_resume_state()`; guard clauses E/F |
| The frozen per-CPU offsets are a BUILD error to move, and the request ABI is pinned as literals | `arch/x86/user_paging.h` static asserts; `tests/linux_personality_host_test.c` (242 checks, the current run; 19 at increment 2) |
| SLS ABI: `rax` = num, `rdi` = one request pointer | `kernel/syscall_dispatch.h`; `user/libsls/sls.h`; `user/aerosls/src/syscall.rs` |
| `syscall_regs[8]` at `[gs:0x10..0x48]`, and the live late-read failure | `arch/x86/user_paging.h` |
| Gate: `EFER`, `STAR` (`0x23`/`0x1B`), `LSTAR`, `SFMASK`, GS bases, and since increment 4 an `MSR_IA32_FS_BASE` baseline of 0 — gate init zeroes it once, then `user_write_fs_base()` is the only writer, reloaded on every switch-in and applied on a granted `ARCH_SET_FS` | `arch/x86/user_paging.c` (`syscall_gate_init`, `user_write_fs_base`); `kernel/process.c` (switch-in); `kernel/syscall_dispatch.c` (the grant); `evidence/e7_fs_base_shipped.log` |
| 169 distinct `SYS_` numbers over 172 `#define` lines (three `SYS_SLS_PROC_*` names aliased) and 171 `case` arms (counted 2026-11-01); the design pass counted 165 lines and 165 arms, and the six new arms since are P1b's four `ENV_STORAGE_*`, E7's `LINUX_SPAWN` (328) and P3's `PLACEMENT_CAN_HOLD` (327), plus the non-case token `SYS_LINUX_TRAP_RESUME` | `kernel/` (counted) |
| `SYS_SLS_ALLOCATE` = 105, `SYS_SLS_CHMOD` = 107, `SYS_SLS_SET_USER` = 108 | `kernel/syscall_dispatch.c` |
| `SYS_SLS_PROC_*` 160–162 | `kernel/process.h` |
| `SYS_SLS_ALLOC_REGION` = 320 | `kernel/cap.h` |
| `CAP_EINVAL`…`CAP_EPERM` (−1…−12), `CAP_ERR_PROTO`, `CAP_NONE` sentinel | `kernel/cap.h`; `kernel/chan.c` (`sys_sls_dev_mmap`) |
| ELF64 image loading (gates, `PT_LOAD`, `p_flags`, zero-fill, partition-charged frames, `e_entry`) — the tree's ONE mapper, shared by the uploaded-program loader and the Linux create | `kernel/elf64_load.{h,c}` (extracted from `loader.c`, increment 7); guard clauses O1/O2 (§10.12) |
| A real `ET_EXEC` candidate enters at `e_entry` and completes the whole census; the first measurement caught the unsafe low-vaddr walk (`#PF error=0x15 rip=0x400000`) it now routes around | `user/sidecar/src/e7_candidate.rs`; `user/sidecar/fixtures/e7_candidate.elf` + `build_candidate.sh`; §10.12's two runs; clause O1, tooth t48 |
| Park/resume: `CapParkCtx`, `park_ctx`/`park_req`/`park_syscall`, `resume_sysret`, `cap_recv_resume`, `syscall_return_path` | `kernel/process.h`; `arch/x86/syscall.asm` |
| Per-process address space (`user_clone_page_table`), no thread-group sharing | `kernel/process.c` |
| `sidecar_authority` (E2), tenant profile, zero hardware caps | `kernel/process.h`; `user/init/src/posix_manifest.rs` |
| Sidecar personality tag exists (`SIDECAR_TAG_PERSONALITY 0x0001`; `"aerosls.posix.v1"`) | `kernel/cap.h`; `user/bootimage/src/builder.rs` |
| The sidecar is one trust domain; malicious-process isolation deferred | `AeroSLS-POSIX-Sidecar-Phase2-Design-v0.1.md` §0, §7.4 |
| `checkpoint_trigger()` persists its data regions and tcache, and since P1a the environment region (bit 17): the versioned descriptor array plus each environment's payload — every captured task's mapped pages, park save areas and console bytes — taken under a partition quiesce that restores exactly the pause state it found | `kernel/checkpoint_delta.h:46` (`CKPT_REGION_ENV`, `CKPT_NUM_REGIONS` 18); `kernel/persist.c` (`persist_environments`, line 1139); `kernel/env_ckpt.{h,c}`; `kernel/env_payload.{h,c}`; `tests/env_checkpoint_restore_check.sh`, `tests/env_payload_host_test.c` |
| ARM64 is a translation/scheduling smoke harness, with a bespoke `svc-from-EL0` excursion | `kernel/kernel_arm64.c`; `arch/arm64/{boot_arm64.S,gic.c,mmu.c,uart_pl011.c}` |
| E7's constraints and gate; H2's "on the ARM64 kernel" and Node exclusion | `AeroSLS-Roadmap-2026H2-v0.1.md` §2 item #2 |
| E7's placement, its two questions, the checkpoint prerequisite, the dynamic-linking park | `AeroSLS-POSIX-Environments-Roadmap-v0.1.md` §10, §12, §13, §14 Q5 |
| The first user is named and measured: `backup/aerobackup/` — a static single-threaded Rust rewrite of `backup/backup.sh`'s snapshot-and-retain core, 27 tests, no dependencies — designated in `tools/linux_abi_candidate.conf` with `backup/backup.sh` as provenance, and censused at `tools/linux_syscall_census.txt` | `backup/aerobackup/`; `tools/linux_abi_candidate.conf` (`CANDIDATE_STATE=designated`, `CANDIDATE_PROVENANCE`); `tools/linux_syscall_census.txt`; §5.5, §11 Q1 |
| The four named operations: billing, monitoring, logs, internal tooling | `AeroSLS-Roadmap-2026H2-v0.1.md` §7 |
| A static Linux binary exists in the tree: `user/sidecar/fixtures/aerobackup.musl.elf` (the designated first user's musl build, embedded by `e7_firstuser.rs`) and `e7_candidate.elf` (the controlled `ET_EXEC` probe); the operational workloads themselves remain bash/python, and no Go binary exists | `user/sidecar/fixtures/aerobackup.musl.elf`, `user/sidecar/fixtures/e7_candidate.elf`; `user/sidecar/src/e7_firstuser.rs`; `tools/linux_syscall_census.txt` (the traced candidate and its sha256) |
| The monitoring candidate needs outbound TLS plus a webhook POST | `monitor/health_check.sh` |
| The billing candidate is a *fictional* TSX demo, and metering is already in-kernel | `AeroSLS-Navigator-Parity-Gap-Roadmap-v0.1.md` §118; `kernel/usage_metering.c` |
| Log rotation is configuration of existing tools, not a workload | `AeroSLS-Operational-MVP-Roadmap-v0.1.md` §"Log rotation" |
| The census instrument and its anti-placeholder designation contract | `tools/linux_syscall_census.sh`, `tools/linux_abi_candidate.conf` |
| The census: 26 traced syscalls, and the one declared vDSO backstop | `tools/linux_syscall_census.txt` |
| The vDSO backstop measured: the same binary with no `AT_SYSINFO_EHDR`, row for row | `tools/linux_syscall_census_novdso.txt` |
| The census and its proof, gated on every push, with the guard's own teeth proven | `tests/linux_abi_census_check.sh`; `tests/linux_abi_census_check_smoke.sh` |
| The auxv a static binary is started with, as a literal list that omits `AT_SYSINFO_EHDR` | `tools/e7_stack_launcher.c` |
| The E7 gate's work half ran in the guest to completion: 512 KiB staged, one `Copying`, three `pruned`, `Done (524288 bytes, 504 sparse holes, 4 kept)`, `exit_group(0)`, no `[FAULT]` | `evidence/e7_gate_workhalf.log`; `tests/linux_personality_host_test.c` (the EOF and clock shapes) |
| Steps 5–7 delivered: the post-then-park forward, the arm-before-post resume, a stray resume refused by name | `kernel/chan.c` (`k_linux_forward`/`k_linux_deliver`); `kernel/syscall_dispatch.c`; `kernel/cap.c` (`cap_linux_find_channels`); guard clauses I–K (§10.7) |
| A reply's status reaches `rax` only through the §5.7 map, after size and num-echo are enforced | `kernel/linux_abi.c` (`linux_syscall_apply_reply`); `tests/linux_personality_host_test.c` (242 checks, the current run; 42 at §10.7) |
| The sidecar's first answers: 218 echoed, 231 reaped, everything else ENOSYS with its number logged | `user/sidecar/src/linux.rs`; `user/sidecar/src/entry.rs` (`service`/`append_wait`) |
| The §5.2 image through the real create: child-vaddr pointers (`region_vaddr`), BIB-page reservation, 8 KiB floor, `AT_RANDOM` = entropy or `CAP_ECONFLICT` with the region returned | `kernel/cap.c` (steps 6–7); `kernel/linux_abi.{h,c}`; host tests L1/L2/E7c (377 checks in that run); clauses O3/O4, teeth t44/t45/t46 (§10.12) |
| §5.2's argv/envp cross on the spawn request as the `ARGENV` record, with the empty-environment v1 fallback when it is absent and by-name refusals instead of truncation | `kernel/cap.h`/`cap.c` (`SIDECAR_TAG_ARGENV`, the parse arena, the §5.2 site); `user/proto/src/manifest.rs` (`ArgEnv`, `argenv_wire_bytes_golden`); `tests/cap_create_sidecar_host_test.c` L3/L4; guard clauses O6/O7, teeth t49–t52 |
| The SSE gate: the pure CR0/CR4/CPUID arithmetic at the SDM's own bit positions, the enable's CPUID → CR4 → CR0 → `fninit` → `ldmxcsr` order, the BSP call ahead of `syscall_gate_init`, the intact vector-7 chain, and the lazy path still dormant (no caller of `perform_lazy_context_switch`) | `arch/x86/fpu_enable.h`; `arch/x86/lazy_fpu.c` (`fpu_enable_sse`); `kernel/kernel.c` 4b; `tests/fpu_enable_host_test.c` (40 checks in that run; 47 `check()` sites today); guard clause Q, teeth t70–t75 (§10.13's step 2) |
| The signal seam: the plan's three first-trap refusals (width, out-pointer, span) ahead of any channel post, the sidecar's dispositions/mask/pending with handler installs refused by name and tkill scoped to its own tid, and every default-terminate converging on one attributed no-reply kill | `kernel/linux_abi.{h,c}` (`linux_sig_copy_plan`, `LSC_SIG`); `kernel/syscall_dispatch.c`; `user/sidecar/src/linux.rs` (`SigState`, the 13/14/200 arms, `Answer::SignalKill`); `tests/linux_personality_host_test.c` (242 checks, the current run; 98 at the signal seam) + linux.rs unit tests (11); guard clause R, teeth t76–t83 (§10.13's step 2) |
| The E7 gate's resume half ran in the guest: one invocation, two boots of the same NVMe image, the tenant adopted at `rip=0x8057ab7 rsp=0x4000000a9778` (`stop=spent`), its copy finishing after the reboot — one `Copying`, one `Done (524288 bytes, 504 sparse holes, 4 kept)`, no `[FAULT]` — and its `exit_group` reaped by name (`[TORE] address space … 172 frame(s) freed`, the work-half count) | `evidence/e7_gate_reboot.log`; `tests/env_payload_host_test.c` (146 `CHECK` sites: the one-shot stop, the held replay's page mapping, and the stall-bounded wait's three outcomes); `tests/cap_create_sidecar_host_test.c` (the caller's-partition resolve) |
| The gate's failure side is observed, not assumed: one invocation, one capture and five replays — the control green, `descriptor` reddening B2/B3/B4, `no-fd` B3/B4, `no-heap` B4/B5 (the 64 KiB buffer's `free` faulting inside the withheld page), `fs_base` B2/B4/B5 (the adopted TLS base one page off, the copy running to the end of the file and the tenant dying at a pointer read from the wrong TCB) — with each tooth's own line in the transcript and the shipped image refusing a named tooth by name | `evidence/e7_gate_teeth.log`, `evidence/e7_gate_teeth_fsbase.log`; `tests/e7_gate_check.sh --teeth`; `kernel/env_payload.h`'s `E7G_TOOTH` block and `Makefile`'s `E7_TOOTH` (both compiled out by default) |
| The drill's tenant-spawn wait follows host progress, and the full default `--live` gate passes B1–B7 plus D1–D2 when the 45G stretch crosses the old 120 s bound: the wait extended at 318,476 serial bytes, D1 saw the pre-pour wait outlive its old 30 s bound with a sidecar RUNNING (`running=1/2`), D2 saw no `wait ended` and the pour land (`payloads=1, payload_skips=0`); the plain gate keeps its fixed 120 s total | `tests/e7_gate_check.sh` (`E7G_SPAWN_STALL_S`/`E7G_SPAWN_CEIL_S`); `evidence/e7_gate_drill_adaptive/`; commit `f3c1d19` |
| The committed adaptive recording is replayed on every guard sweep, a tooth recording's exit 0 is not accepted as a passing gate, and the guard's own `payloads=0` counterexample reddens B1 on every run | `tests/e7_gate_evidence_check.sh` (invokes `tests/e7_gate_check.sh --replay` and requires the green verdict line); `evidence/e7_gate_drill_adaptive/` |
| Console reads and poll: buffered input is served, an empty buffer PARKS the read until input or close, poll scans the task's fd table plus the console and rewrites revents, and a timed or infinite wait parks until readiness or a real deadline — a timeout answers zero revents | `user/sidecar/src/linux.rs` (`console_read_answer`, `Answer::{ReadWait,PollWait}`, `poll_scan`, `poll_answer`, `next_wait_ns`, the `PENDING_*` state and `service`'s pending block); `kernel/linux_abi.{h,c}` (the poll IN/OUT plans and reply shape); `kernel/syscall_dispatch.{h,c}` (`SYS_SLS_NOW_NS` 329, write-only clamp); `user/proto/src/kabi.rs`; `tests/linux_personality_host_test.c` (the poll crossings/shape) + linux.rs unit tests (27); guard clauses S/S1–S4, teeth t84–t89, t121–t122 (§10.13's poll coda) |
| `munmap` (11) crosses the channel in a live E3 boot: the probe unmaps its arena twice (1 page freed, then 0 freed/1 already absent), the below-break call is refused before the post, and a 16-byte write carries `E7MEM-MUNMAP-OK`; the real firstuser also unmaps its own pages, and no marker-404 syscall line appears | `evidence/e7_munmap_live.log`; `tests/e3_multi_env_boot_check.sh`; guard clause X |

## Appendix B — Named gaps, each with its destination

**Register checked 2026-12-06, after the open-gap sweep.** The OPEN rows at the end of this table, and the syscall table, thread header and tests they cite, were read against the tree on that date, and then each landed row in turn — its cited files, symbols, clauses, teeth and committed log lines, where the tree can answer them — which corrected two drifting check counts (the personality and syscall-table host tests). Claims that rest on another repository's history or on a run alone, such as the `#58/#62` commits and runtime check totals, are left as their increment reported them. A row's third cell says **LANDED** only when the gap is closed in the tree and the cell names the section, test and evidence that closed it. One remainder stays visible inside a landed row rather than being swept: `xsetbv`/`CR4.OSXSAVE` (§5.3). The gaps still open are the rows marked **OPEN** at the end of the table below — syscall absences and narrowed shapes and the signal remainders. The process lifecycle row is now **LANDED** with its remaining limits named inside the row; the two thread-group remainders sit inside those OPEN rows rather than in a row of their own. Console reads and poll's waiting half (§10.13's poll coda, guard clause S) **LANDED** at increments 23–24, the memory class's last seam (`munmap`) at increment 25 (guard clause X), thread limits **LANDED** at increment 47 (§10.42, guard clause AH) with the 8-per-group cap and all-or-nothing shared clone flags kept as the policy, namespaces/set_tid/`/proc` **LANDED as out-of-scope-by-name policy** at increment 48 (§10.43, guard clause AI), the accepted no-vDSO decision **pinned live** at increment 49 (§10.44, guard clause AJ), ARM64 userspace **pinned as out-of-scope-by-decision** at increment 50 (§10.45, guard clause AK), whose row names H2 item #1 as its destination, and futex `WAIT_BITSET`/`WAKE_BITSET` with absolute timeouts and `CLOCK_REALTIME` **landed** at increment 51 (§10.46, guard clause AL), narrowing the futex row to PI/requeue/process-shared; epoll eventfd readiness and blocking `epoll_pwait` waits **landed** at increment 52 (§10.47, guard clause AM), narrowing the epoll row to its named limits; epoll readiness for VFS descriptors (pipes, unix socketpairs), sockets, the console and nested epoll instances **landed** at increment 53 (§10.48, guard clause AN), and epoll_pwait's temporary sigmask with its pre-call restore **landed** at increment 54 (§10.49, guard clause AO) — each named by its own row below.

| Gap | Consequence if unaddressed | Destination |
|---|---|---|
| No Linux personality field on `struct ProcessDescriptor` | numbers cannot be interpreted at all (§2.2) | **LANDED** — increment 2 (§10.6): `PROC_PERSONALITY_SLS`/`_LINUX` in `kernel/linux_abi.h`, the descriptor's `personality` reset by `proc_clear_resume_state()` and stamped inside `cap_create_sidecar_in_personality()` before the HELD release, so a schedulable task never carries the wrong one; `tests/linux_personality_host_test.c`, guard clauses E/F |
| Six argument registers not captured by the trap path | every forwarded syscall gets wrong arguments (§3.4) | **LANDED** — increments 2 and 13: `PerCPUData.linux_args[6]` at `[gs:0x50..0x80)` is written by `syscall_entry_stub` before its first call with the offsets frozen by `_Static_assert`s (§10.6), and `syscall_return_path` restores all six before `sysret` (§10.13's register wall); `tests/linux_personality_host_test.c` pins the request ABI as literals, guard clauses C/C1 |
| No initial stack/auxv builder | static libc start-up fails before `main` (§5.2) | **LANDED** — increment 7 (§10.12): `linux_initial_stack_build()` writes the argc/argv/envp/auxv image with child-vaddr pointers into one partition-charged region (8 KiB floor, entropy refusal rather than a zero-filled `AT_RANDOM`); `tests/linux_initial_stack_host_test.c` (40 checks at increment 7; 46 `CHECK` sites today), clauses O3/O4 with teeth t44–t46, and the later `ARGENV` record carried the real argv (clauses O6/O7) |
| No `MSR_IA32_FS_BASE` handling | TLS setup fails; musl/glibc binaries die early (§5.3) | **LANDED** — increment 4 (§10.9): `ProcessDescriptor.fs_base` with its stage/grant, `user_write_fs_base()` as the only writer after the gate's zero baseline, loaded on every switch-in and cleared at slot reuse; host test 52 checks at increment 4 (242 CHECK sites today), guard set L (36 clauses in that run) with teeth t18–t24, live proof `evidence/e7_fs_base_shipped.log` |
| No `brk`/`mmap`/`munmap` → budget mapping (`brk` landed, increment 6, §10.11; the anonymous-map half at increment 16; `munmap` at increment 25) | a freed arena would keep its frames until teardown, and a malformed range could walk pages this task never owned | E7, §5.4 — **LANDED**: increment 16 answered the measured allocator's guard page (FIXED PROT_NONE, replace + invlpg) and its RW arenas (the descending cursor, both ends re-checking) from the budget span, and increment 25 answers `munmap` with the same first-trap/verdict discipline — the apply frees every present USER leaf back to the partition, a double unmap is success, and neither cursor moves. The on-target probe block ran in a real E3 boot (the 16-byte marker, with no marker-404 line; `evidence/e7_munmap_live.log`), so no remainder |
| `elf64_map_blob` assumes every PT_LOAD's `p_vaddr` is page-aligned | a libc-linked binary with a non-aligned RW LOAD reads every global in it 0x370 bytes off and dies at `rip=0x28` before `main` — measured, §10.13's step 0 | **LANDED** — increment 8's step 1: page-base anchor + lead-offset copy, host teeth E8a, guard clause O8 with teeth t53/t54, measured past `main` |
| No `CR4.OSFXSR` written anywhere (the IDT's vector-7 gate existed all along — `idt.c`, SIMI Phase 10; `vecstore.c`'s comment saying otherwise is stale), no `xsetbv` | any ring-3 SSE instruction is #UD — every real libc and every Rust binary dies at its first vector op (measured: musl `abort`'s `pxor`, §10.13's step-1 run) | **LANDED** — increment 9: `CR4.OSFXSR\|OSXMMEXCPT` + `CR0.MP` armed on the BSP ahead of the trap gate, `fninit` + 0x1F80 `ldmxcsr`, CPUID refusal by name; host teeth `tests/fpu_enable_host_test.c` (40 checks in that run; 47 `check()` sites today), guard clause Q with teeth t70–t75, measured past `pxor` into `abort`'s tail (§10.13's step 2). **Remainder:** `xsetbv`/`CR4.OSXSAVE` are absent by decision — named, and dormant with the lazy path |
| `rt_sigprocmask` (14), `rt_sigaction` (13) and `tkill` (200) refuse | `abort()` cannot die at its first `raise(SIGABRT)`, so its tail runs and faults on `hlt` (`rip=0x805260c`) — the firstuser's run ends there, ten attributed traps deep (§10.13's step 2; `rt_sigaction` newly visible) | **LANDED** — increment 10: the kernel's copy plan with all three refusals by name at the first trap, the sidecar's dispositions/mask/pending and the `SignalKill` delivery; host teeth (98 + 11 checks in that run), guard clause R with teeth t76–t83; measured: both firstuser runs end at their first `tkill` with the kill attribution and NO `[FAULT]` (§10.13's step 2). §10.10's copy-IN gap then stayed as the named wall — retired at **increment 12**: the reply payload carries oldact/oldset back through the staged destination, measured (§10.13's step 3) |
| No `CAP_E*` → Linux errno table (and a `CAP_NONE` sentinel in returns) | silent wrong errors (§5.7) | **LANDED** — increment 1 (§10.5): `linux_errno_from_cap()`/`cap_code_from_linux_errno()` total over all twelve `CAP_E*`, the `CAP_ERR_*` family and the `CAP_NONE` sentinel, applied only at the reply; `tests/linux_errno_map_host_test.c` (51 checks in that run, exhaustive both ways; 19 `CHECK` sites today), and the flipped-mapping tooth reddens the forward clause |
| Target designated, but no candidate binary and therefore no artifact | the table is still unmeasured; `--check` reports a named skip rather than a pass | **LANDED** — `backup/aerobackup/` (static musl, 27 tests, no dependencies) is designated in `tools/linux_abi_candidate.conf` and censused at `tools/linux_syscall_census.txt` (26 traced syscalls plus the proved vDSO backstop, §5.5); `tests/linux_syscall_table_host_test.c` (69 checks in that run: the 53 rows plus 16 singles) and the source-only `tests/linux_abi_census_check.sh` with its smoke hold the artifact and the anti-placeholder refusals |
| No thread groups / `clone` / `futex` | Go and every threaded runtime are out (§7) | **LANDED** — the substrate, not the Go acceptance gate: `clone` (56), `gettid` (186), `getpid` (39), `exit` (60), `futex` (202) and `openat` (257) closed TG-1's six gaps, and none of them remains (`docs/AeroSLS-E7-Thread-Group-Gate-v0.1.md` §7, TG-1 I1–I5; TG-2d landed the group replay); `clone3` (435) is a real `LSC_THREAD` row (§10.31), and a thread now owns one forward pair with the lease deleted (§10.32). **Remainder, named:** the six shared flags are still required together (per-bit acceptance is P1-B item 2) and `clone3`'s `set_tid` is refused rather than honoured (no PID namespaces), both per §10.31's named limits, which this increment did not move; the Go gate (G1.1–G1.8) remains TG-1's acceptance run |
| No ARM64 userspace OS | E7 cannot run there (§4.1) | **ACCEPTED, out of scope by decision at increment 50 (§10.45, guard clause AK)** — x86-64 first (D2); ARM64 builds only the SIMI smoke kernel (no process table, ELF loader, sidecar or Linux syscall ABI), pinned by guard clause AK and the live `tests/linux_arm64_scope_check.sh` boot of `sls_arm64_kernel.elf` (`evidence/linux_arm64_scope_boot.log`); the destination remains H2 item #1's ARM64 userspace port |
| No environment checkpoint/restore | the inherited gate cannot be passed (§8) | **LANDED** — v0.2 P1a (commits #58/#62): the versioned record, the payload's pages, park state and console, and a partition quiesce that restores its prior pause state; `tests/env_checkpoint_restore_check.sh` proves a file and a shell variable survive a reboot. The Linux task's share rode it at increments 20–21 (§10.14) |
| No Linux task in the checkpoint record or payload | the gate's cycle half restores the two sidecars and loses the first user; its descriptors and heap cannot come back | **LANDED** — increment 20 (§10.14): the record's third slot carries `entry`/stack/caps and the payload's `EnvPayloadTask` carries the 20-word context, `fs_base`, both cursors and every page's permission. Increment 21's live run replays it |
| The Linux tenant resumes at its captured `rip`/`rsp` after a reboot | without it a restore either re-enters `_start` or holds the copy forever, and the cycle half never completes | **LANDED** — increment 21 (§10.14): one invocation, two boots, adopted at `rip=0x8057ab7 rsp=0x4000000a9778 stop=spent`, the copy finishing after the reboot with one `Copying`, one `Done (524288 bytes, 504 sparse holes, 4 kept)` and no `[FAULT]`; `evidence/e7_gate_reboot.log` |
| `sys_sls_sidecar_pid` read a 0 partition as PARTITION_SYSTEM, so a tenant sidecar's name→pid resolve answered 0 for its own child and `exit_group`'s reap refused by name (measured on increment 21's resumed tenant) | a replay that leaks an address space could be counted as a clean cycle, and a tenant could also enumerate PARTITION_SYSTEM's names | **LANDED** — 0 now means the caller's own partition (the ABI's reading everywhere else), which is also tighter than the old scoping; `tests/cap_create_sidecar_host_test.c` pins both halves, and the resumed tenant's exit returns `172 frame(s) freed` (§10.14) |
| The pre-pour wait bounded ELAPSED time, so a sidecar still serving the replay's own boot I/O when a fixed 30 s deadline expired was reported as a posture that never came — a healthy environment reading as one whose contents were refused (measured once in four boots: `payload_skips:1`, `drv.ramdisk.1` running) | a slow-but-working boot is indistinguishable from a wedged one, and the transcript blames the capture | **LANDED** — the bound is a stall window (3,000 ticks, restarted by any switch-in on the record's sidecar tasks or the `[env-id]` announcement) with an absolute ceiling (18,000), and `ProcessDescriptor.switches` is the progress signal; `tests/env_payload_host_test.c` pins all three outcomes, and `tests/e7_gate_check.sh --live` exercises the extension live as part of the gate — the wait outlived the fixed bound at 3,003 ticks (`evidence/e7_gate_stall_drill.log:7220`) with a sidecar RUNNING (`running=1/2`, `quiet 0`, `announced=0`), never answered, and the pour still landed (`payloads:1, payload_skips:0`) (§10.14) |
| No gate harness or teeth: the E7 clauses were asserted positively and their failure side was unproven | a harness that has never seen a broken environment redden cannot say its green run means anything | **LANDED** — increment 22 (§10.14) and the clause/deferred work after it: `tests/e7_gate_check.sh` (source clauses, `--live`, `--teeth`, `--selfkill`, `--replay`), a build-gated tooth profile (`E7_TOOTH`, selected per restore and refused by name elsewhere), and four live breaks whose reds are asserted by name — `descriptor` (B2/B3/B4), `no-fd` (B3/B4), `no-heap` (B4/B5), `fs_base` (B2/B4/B5) — with the control green. B7 re-derives the stack high-water from both boots, requires the exit scan on either teardown path and counts it; `--selfkill` observes the deferred teardown live, and `fs_base` arms the fifth B10 tooth. Evidence: `evidence/e7_gate_teeth.log`, `evidence/e7_gate_teeth_b7.log`, `evidence/e7_gate_teeth_exitpass.log`, `evidence/e7_gate_teeth_fsbase.log`, `evidence/e7_gate_selfkill.log`. No remainder: all five teeth are accounted for (four arms plus `descriptor`'s restart) |
| B2 certified adoption by `form` and `stop` but never compared the TLS base the pour installed with the one the capture carried | a restore could install any `fs_base` and the gate would stay green; the one field of the resumed context the clause exists to check was unmeasured | **LANDED** — the capture line carries `fs_base=0x…`, B2 compares it with the adopted line's, and the `fs_base` arm (gate-only `E7_TOOTH=1`, selected per restore) re-stamps the record's base one page into a page the record says is writable; one invocation, ten reds across four teeth and the control green (§10.14, `evidence/e7_gate_teeth_fsbase.log`) |
| The gate's stack measurement was a quoted number with no clause | a drift in the poison, the budget or the workload's depth would stay invisible in a green run | **LANDED** — B7 in `tests/e7_gate_check.sh`: the stop and exit lines are re-derived (budget, poisoned span, headroom + deepest, the lowest address against a page-aligned base, a 32 KiB floor), the exit scan is required on either teardown path and counted so a doubled report reddens; two teeth runs with the fault path included, plus the duplicated-exit replay that reddens by name (`evidence/e7_gate_teeth_b7.log`, `evidence/e7_gate_teeth_exitpass.log`) |
| A deferred kill's teardown was compiled only — every recorded kill hit a parked task — and a target that parked before the tick could stay pending | the scan-at-teardown claim rested on code that had never run, and a kill could wait indefinitely for the task to be scheduled | **LANDED** — `--selfkill` (gate-only `E7_SELFKILL=1`) makes the stop ask for the running tenant's death; `schedule_ring3` sweeps non-running pending targets and both paths share `proc_deferred_teardown()`; one boot observes the request, the deferral, the teardown and exactly one scan after it (§10.14, `evidence/e7_gate_selfkill.log`) |
| No reply payload: `read` and the file class never cross back (§10.10's named gap) | the first user cannot open, read, stat, list, rename or prune — its file work never leaves the sidecar (§5.6) | **LANDED** — increments 17–18 (§10.13's step 4): the thirteen census numbers cross through the VFS, the measured flag contract, path/stat/dirent reply plans and the sidecar fd table. The guest workload run is §10.14 increment 19 |
| No time source across the sidecar's ABI | `clock_gettime` (228) refuses; the no-vDSO proof (§5.5) shows the first user makes this call | **LANDED** — increment 19 (§10.14): REALTIME/MONOTONIC answered by the sidecar through the 16-byte copy-out with the 2026-01-07 epoch pinned, so the gate's filename is the seam's value and not the host's; `tests/linux_personality_host_test.c` pins the reply shape and that a zero count there is not "success with no payload" (unlike `read`) |
| No console-input state, so a WAITING `poll` cannot answer | a timed `poll` (census ×1) and a read on an empty buffer would either refuse by name or spin the caller's own loop | **LANDED** — increments 23–24: buffered reads plus the pending `Answer::ReadWait`; poll's array IN/OUT plans, `poll_scan`, `Answer::PollWait` with a real deadline (`SYS_SLS_NOW_NS` 329, `next_wait_ns`), and revents rewritten on every reply; guard clause S (§10.13's poll coda) |
| Syscall gaps real runtimes call: increment 45 closed `pipe`/`pipe2` 22/293, `dup`/`dup2`/`dup3` 32/33/292, `socketpair` 53, `uname` 63, `gettimeofday` 96, `getppid` 110 and `fcntl` F_DUPFD/F_DUPFD_CLOEXEC; increment 46 (§10.41) closed `nanosleep`/`clock_nanosleep` 35/230, `sendmsg`/`recvmsg` 46/47 and `getsockname`/`getsockopt`/`setsockopt` 51/55/54 (one-iovec message shape; named limits), leaving the narrowed epoll/futex/mprotect shapes below | a runtime that calls past the census's 26 numbers (nearly all of libc's better half: `pipe`, `gettimeofday`, `uname`) stops at the first such call rather than running | **OPEN, partly closed**: the Python candidate's census (`tools/linux_python_candidate_syscall_census.txt`) closed ten numbers this row used to list — `fstat` 5, `ioctl` 16, `readv` 19, `getcwd` 79, `readlink` 89 and `getuid`/`getgid`/`geteuid`/`getegid`/`getrandom` 102/104/107/108/318 — and their **arms and reply plans landed**: each is a row in `kernel/linux_abi.c` (`LSC_FD` for the file class and path calls, `LSC_LOCAL` for credentials and entropy, which the sidecar owns), with its reply plan there and its routing and answer in `user/sidecar/src/linux.rs`; each is checked in `tests/linux_syscall_table_host_test.c`'s `want[]` and length clause, and the plans and arms are pinned by `tests/linux_personality_host_test.c` (the termios bytes, the `fstat` mode, the count-truth shape rules, the `readv` iovec staging, the `getrandom` flags and zero-length path) and by the sidecar's unit tests. A boot probe (`user/sidecar/fixtures/e7_abi_rows_probe.S`, `tests/linux_abi_rows_probe_check.sh`) measured them live in one committed serial (`evidence/linux_abi_rows_probe_boot.log`). **Named limits:** `ioctl` serves `TCGETS` and `TIOCGWINSZ` on the console; `readv` stages one iovec; `readlink` cannot return a target (the VFS has no symlinks, so it answers `ENOENT`/`EINVAL`); `getrandom` fills from a seeded PRNG, not an entropy source. Increment 45 (§10.40) closed `pipe`/`pipe2` 22/293, `dup`/`dup2`/`dup3` 32/33/292, `socketpair` 53, `uname` 63, `gettimeofday` 96 and `getppid` 110, widened `fcntl` with `F_DUPFD`/`F_DUPFD_CLOEXEC`, and proved them in the live ABI-rows probe plus guard clause AF. The remaining numbers and narrowed shapes stay OPEN: epoll's eventfd event source and blocking wait landed at increment 52 (§10.47, guard clause AM) with sigmask/nested-epoll limits named there, futex still refuses PI/requeue/process-shared (increment 51 added WAIT_BITSET/WAKE_BITSET, §10.46), and mprotect still refuses W+X. The table is the census's, not a wish list, so closing a number starts with a `strace` run over a binary that makes it, then a row plus the length clause, then a boot fixture under `user/sidecar/fixtures/` that calls it and a committed serial showing the answer |
| Rows present but narrowed: `epoll_pwait` serves eventfd, VFS pipe/socketpair, console, socket and nested-epoll readiness with blocking waits, a 16-event cap and a temporary non-NULL sigmask restored on return (increments 52–54, §10.47–§10.49), `fcntl` answers four commands, `arch_prctl` answers `SET_FS` and `GET_FS` and refuses `SET_GS`/`GET_GS`, `futex` serves `WAIT`/`WAKE`/`WAIT_BITSET`/`WAKE_BITSET`/`REQUEUE`/`CMP_REQUEUE`/`WAKE_OP`/`LOCK_PI`/`UNLOCK_PI`/`TRYLOCK_PI` with the private flag, relative WAIT/WAKE timeout, absolute WAIT_BITSET and LOCK_PI timeouts and CLOCK_REALTIME, with PI owner-death handoff, but no process-shared/checkpoint-bitset and no priority boost, `mprotect` refuses W\|X, `open` refuses unknown flags and kinds | a program that assumes `epoll` wakes it, uses `F_DUPFD`, or needs PI/requeue futexes is answered by name instead of working | **OPEN** — futex `WAIT_BITSET`/`WAKE_BITSET` landed at increment 51 (§10.46, guard clause AL; `evidence/linux_futex_bitset_boot.log`) epoll eventfd readiness/blocking wait landed at increment 52 (§10.47, guard clause AM; `evidence/linux_epoll_probe_boot.log`) epoll VFS/socket/console/nested readiness landed at increment 53 (§10.48, guard clause AN; `evidence/linux_epoll_probe_boot.log`) epoll_pwait's temporary sigmask landed at increment 54 (§10.49, guard clause AO; `evidence/linux_epoll_probe_boot.log`) futex `REQUEUE`/`CMP_REQUEUE` landed at increment 55 (§10.50, guard clause AP; `evidence/linux_futex_probe_boot.log`) futex `WAKE_OP` landed at increment 56 (§10.51, guard clause AQ; `evidence/linux_futex_probe_boot.log`) futex `LOCK_PI`/`UNLOCK_PI`/`TRYLOCK_PI` landed at increment 57 (§10.52, guard clause AR; `evidence/linux_futex_probe_boot.log`) PI owner-death handoff at increment 58 (§10.53, guard clause AS; `evidence/linux_futex_probe_boot.log`), and `arch_prctl` `ARCH_GET_FS` at increment 59 (§10.54, guard clause AT; `evidence/linux_futex_probe_boot.log`), leaving process-shared/checkpoint-bitset and the other shapes; each shape is its own increment with its own tooth: `tests/linux_futex_host_test.c` for the futex shapes, `tests/linux_personality_host_test.c` and `tests/linux_syscall_table_host_test.c` for the memory and table refusals, `user/sidecar/src/linux.rs`'s `answer_event` tests for epoll's replies, and a boot arm in `tests/e7_gate_check.sh` or a sidecar fixture showing the new shape answered; the refused shapes' serial lines are already pinned and must keep reddening where they still apply |
| Signal remainders: no async preemption (delivery only on the reply to a syscall the task made or on the 14-unblock reveal, so a spinning task is never signalled), standard signals retain one pending payload in `SigState.std_payload` while collapsing to one pending bit; increment 43 adds that retention and increment 44 lets `rt_sigprocmask` unblock deliver a pending handler directly (oldset staged and written, live `XSTDQ-*` markers); increment 38 added `kill`/`tgkill` rows, increment 39 resolves another task row (child/sibling) by pid or tgid/tid, increment 40 resolves process-group `kill` (negative pid and pid 0) through inherited pgids, increment 41 adds bounded real-time queueing (16 instances per signal 32..=64), and increment 42 adds `rt_sigqueueinfo`/`rt_tgsigqueueinfo` with per-instance si_code/sender-pid/si_value payloads, sender root si_uid and live FIFO proof for three queued SIGRT 32 instances), the legacy FXSAVE `fpstate` is present and restored (increment 37; AVX/xsave and per-task XMM switching are still open), no restart window inside the restorer (`SA_RESTART` never applies), a synthetic restorer rather than the guest's trampoline, and `ucontext` fields beyond `uc_sigmask` unpopulated | Go's GC/preemption path still never runs (no async preemption); another process cannot signal this one; a handler that expects its libc's restorer semantics gets neither restart nor full context | **OPEN — P1-C/P1-D** — the closer is P1-D's acceptance pair: a Go fixture at `GODEBUG=asyncpreemptoff=0` with default `GOGC` spinning in a call-free loop and asserting the runtime's own GC line and exit 0, plus an `os/signal` SIGTERM arm that prints and exits 0; increment 37 added a live XMM-clobber restore check (marker 413) and host FXSAVE round-trip tests in `tests/linux_sigframe_host_test.c`, increment 38 added `kill`/`tgkill` rows, increment 39 added cross-task child/sibling targeting, increment 40 added process-group `kill`, increment 41 added bounded real-time queueing, increment 42 added per-instance siginfo payload queueing with host/unit tests and a live FIFO boot probe check, and increment 43 added retained standard-signal payloads with a live blocked-poll probe, and the live arm runs through `tests/linux_signal_probe_check.sh` with its serial committed |
| No vDSO, by decision (§5.5): the auxv carries no `AT_SYSINFO_EHDR` and no vDSO image is mapped, so `clock_gettime` (228) and `gettimeofday` (96) are real traps | every clock read pays a trap and a sidecar round trip; a libc that assumes the vDSO page must fall back (musl does, so this is a cost, not a wall) | **ACCEPTED, pinned live at increment 49 (§10.44, guard clause AJ)** — the census proof `tools/linux_syscall_census_novdso.txt` is compared row for row by `tests/linux_abi_census_check.sh`; the live `e7_vdso_probe.S` walks its auxv and proves `AT_SYSINFO_EHDR` absent (`E7VD-AUX-OK`) and traps both clock calls (`E7VD-CLOCK-OK`), with sidecar lines `num=000000E4` and `num=00000060` for child `e7.vdso.probe.0` asserted by `tests/linux_vdso_probe_check.sh` (`evidence/linux_vdso_probe_boot.log`); reopening means mapping a vDSO image and supplying `AT_SYSINFO_EHDR`, and the closer is a census of the same binary in which 228 no longer appears because `clock_gettime` resolved in the page |
| No namespaces of any kind: no PID, UTS, mount, net, user, IPC or cgroup namespace; no `/proc` files; and `clone3`'s `set_tid`/`set_tid_size` refused by name (`kernel/linux_thread.c:131`, alongside `pidfd`, `exit_signal` and `cgroup`) | `ps`, `/proc/self` readers, container-shaped tools and any runtime that chooses its own TIDs cannot work; a thread that asks for a chosen tid is refused at the clone | **LANDED — out of scope by name, policy set 2026-12-22 (increment 48, §10.43)** — namespaces, chosen TIDs and `/proc` stay absent by policy. `kernel/linux_thread.h` names all seven namespace/cgroup bits in `LINUX_CLONE_NEW_FLAGS` outside `LINUX_CLONE_ALLOWED`; `tests/linux_clone_host_test.c` refuses each on clone and clone3; `linux_thread.c` refuses every `set_tid`/`set_tid_size` list; the live `e7_thread_probe.S` proves all four markers (`E7TG-NS-OK`, `E7TG-NS3-OK`, `E7TG-SETTID-OK`, `E7TG-NOPROC-OK`) in `evidence/linux_namespace_probe_boot.log`; `tests/linux_thread_probe_check.sh`, `tests/thread_group_check.sh` I1–I5 and `tests/linux_personality_check.sh` AI pin the refusals. Real namespace objects remain unimplemented and out of scope |
| Thread limits: `LINUX_THREADS_MAX` is 8 per group (`kernel/linux_thread.h:43`), the six shared clone flags are all-or-nothing, the sidecar's pair table holds 12 per task and a registration beyond it is logged and dropped, and a pair is not reclaimed until the group is destroyed | a ninth live thread in one group is refused `-EAGAIN`, and any clone (56) or clone3 (435) request missing one of VM/FS/FILES/SIGHAND/SYSVSEM/THREAD is refused `-EINVAL` without creating a child; the 8-thread and all-or-nothing policy is pinned, not a per-bit acceptance or a raised cap | **LANDED** — increment 47 (§10.42): `tests/linux_clone_host_test.c` pins the cap at 8, every missing mandatory flag, and the clone3 subset refusal; `tests/thread_group_check.sh` clauses H1–H4 pin the header cap, all-or-nothing planner, EAGAIN admission and live markers; `tests/linux_personality_check.sh` clause AH; the live `e7_thread_probe.S` sends six partial masks (`E7TG-PARTIAL-OK`), fills a group to eight live threads and requires the ninth clone to return `-EAGAIN` (`E7TG-LIMIT-OK`), observed by `tests/linux_thread_probe_check.sh` with the serial kept in `evidence/linux_thread_probe_boot.log`. Named limits inside this row: a 12-pair sidecar table still logs and drops a 13th registration, and a thread's pair is reclaimed at group teardown, not at thread exit |
| Process lifecycle: `fork` (57), `vfork` (58), `execve` from a running task (59), `wait4` (61) and `waitid` (247) landed, with child exit status and `SIGCHLD` delivery | a program can start, exec, wait for and supervise a child; the live probe forks, execs its own second stage, reaps exit status 7, and checks the futex `SIGCHLD` path | **LANDED — P1-E** — `user/sidecar/fixtures/e7_exec_probe.S` and `tests/linux_exec_probe_check.sh` prove the fork/exec/wait chain (exit status 7), the COW fork parent-write/child-view and child-write/parent-view isolation check (`E7COW-CHILD-OK`, `E7COW-PARENT-OK`), the `vfork` parent suspension cases, the `vfork` shared-cr3 write checks through exec (`E7VF-SHARED-EXEC-CHILD`, `E7VF-SHARED-EXEC-OK`) and exit (`E7VF-SHARED-EXIT-CHILD`, `E7VF-SHARED-EXIT-OK`), the parked `poll`/`read` `SIGCHLD` handler run, and the `SIGCHLD` handler run while the parent is futex-blocked (commit `666c824`); `tests/linux_signal_probe_check.sh` and `tests/linux_personality_check.sh` hold their clauses; the same fixture's sh-shaped fork/exec/wait loop runs three sequential `fork` -> `execve(stage.elf)` -> `wait4(-1)` iterations and requires exit status 7 each time (`E7LOOP-CHILD`, `E7LOOP-WAIT-OK`, `E7LOOP-OK`); the sidecar host test `wait4_and_waitid_pin_wait_status_and_options` in `user/sidecar/src/linux.rs` pins wait status encoding, reaping, pid matching, `WNOHANG`, `waitid`'s `siginfo_t` fields, and `EINVAL`/`ECHILD` refusals directly. **Remaining limits, named:** `SIGCHLD` delivery wakes a parent only when it is parked in `poll`/`read` or blocked in `futex`, not every blocked state or a parent running in userspace; the live COW check (`E7COW-CHILD-OK`, `E7COW-PARENT-OK`) proves a parent write after `fork` does not change the child's view and a child write does not change the parent's view, (`E7COW-UNMAP-CHILD`, `E7COW-UNMAP-PARENT-OK`) proves a child unmap plus exit after `fork` does not corrupt the parent's page or stack, and (`E7COW-STRESS-CHILD`, `E7COW-STRESS-PARENT-OK`) proves four fork/exit/write cycles across 15 touched heap pages keep the parent's bytes intact and let teardown free the shared frames only on the last owner; `munmap`, `brk` unwind, `MAP_FIXED` replace, `exec` and process teardown release a COW-shared frame only on its last owner through `frame_pool_cow_put()` |
| Dynamic linking refused: static, non-PIE binaries only (§5.1); an `ld.so` needs `rseq` 334, `getrandom` 318, `newfstatat` 262, `readlinkat` 267, `prlimit64` 302, `sched_getaffinity` 204 and `mprotect` outside the W\|X refusal for RELRO | any dynamically linked binary is refused at load — which is most distro software, and `dlopen` is impossible for static musl | **LANDED (M2, §6.2)** — `elf64_map_image` maps `ET_DYN` main + `PT_INTERP` interpreter staged in a 1 MiB arena (1 MiB `SLSEXE2` container descriptor, covering a measured musl 1.2.5 `ld.so`); `AT_BASE` is emitted; rows 204/262/267/302/334 landed; file-backed `MAP_PRIVATE\|MAP_FIXED` `mmap` stages file bytes with executable PTEs; the live `tests/linux_exec_probe_check.sh` boot requires `E7DYN-FMAP-OK`, `E7DYN-LIB-OK`, `E7DYN-LDSO-OK`, `E7DYN-SYS-OK`, `E7DYN-BIG-OK`, `E7DYN-MAIN-OK`, `E7DYN-WAIT-OK` in order with exit status 0; the fixture also covers old `open(2)`, `fstat(5)`, `DT_RUNPATH` lookup, `DT_GNU_HASH` and multi-segment file-backed maps (`E7DYN-RUNPATH-OK`, `E7DYN-MSEG-OK`, `E7DYN-GNU-HASH-OK`), and stages the interpreter at the standard `/lib/ld-musl-x86_64.so.1` path (`E7STD-INTERP-OK`, `E7STD-MAIN-OK`, `E7STD-WAIT-OK`). **Named limits:** no full musl/glibc image or toolchain, no `MAP_SHARED`; the minimal guest loader loads a small fixed object set itself |
