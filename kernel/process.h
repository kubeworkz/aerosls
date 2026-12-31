#ifndef PROCESS_H
#define PROCESS_H

#include <stdint.h>
#include <stddef.h>
#include "kernel_stack.h"   /* shared kernel stack geometry */
#include "scheduler.h"   /* struct TaskContext */
#include "linux_abi.h"   /* E7 increment 31: struct LinuxFaultAct, the four
                          * fault signals' acts the #PF path decides from.
                          * linux_abi.h is stdint/stddef-only, so this adds
                          * no dependency cycle. */

/* Phase 5 wait park: the maximum number of channel endpoints one
 * k_chan_wait may poll/park on. cap.h defines the same constant, but it
 * must stay stdint-only by design (see its header comment), so process.h
 * cannot include it — keep the two definitions in sync. */
#ifndef CHAN_WAIT_MAX_CHANS
#define CHAN_WAIT_MAX_CHANS 8
#endif

// ─── Process states ───────────────────────────────────────────────────────────
// Navigator-Parity Gap Roadmap Phase 4: added PROC_HELD as a *distinct* state
// from PROC_SUSPENDED, not a reuse of it. Investigation before writing any
// code here found that PROC_SUSPENDED is NOT an idle "operator hold" state --
// it is the scheduler's own transient "not currently running, but eligible
// for the very next round-robin turn" state, set on every single process on
// every single preemption (schedule_ring3(), process.c) and actively scanned
// for as a scheduling candidate by both pick_next_partition() and
// pick_next_process_in_partition(). The original roadmap draft (see this
// file's own Phase 4 section in the roadmap doc) assumed "schedule_ring3()
// already must skip non-PROC_RUNNING processes, so exposing PROC_SUSPENDED
// per-pid is exposing an existing state transition, not adding a new one" --
// that's factually wrong about what the scheduler does: it does NOT skip
// PROC_SUSPENDED, it actively resumes it. Reusing PROC_SUSPENDED directly for
// an operator-invoked hold would mean the "held" process gets picked up and
// resumed by the very next scheduler tick, defeating the entire point of a
// hold. PROC_HELD is a new, distinct value specifically so every existing
// scheduler check (which all test `state == PROC_SUSPENDED` by exact value,
// confirmed via grep across process.c/syscall_dispatch.c/the host tests
// before this was added) automatically and safely excludes it, with zero
// changes needed to pick_next_partition()/pick_next_process_in_partition()/
// schedule_ring3() themselves.
typedef enum {
    PROC_RUNNING   = 0,
    PROC_SUSPENDED = 1,
    PROC_ZOMBIE    = 2,
    PROC_HELD      = 3,
    PROC_BLOCKED   = 4,   // Seed Kernel Phase 1 (two-party): a process that
                          // spawned a child is blocked inside its syscall until
                          // the child exits — distinct from PROC_HELD (operator
                          // hold); non-schedulable and invisible to
                          // process_find_current()/cap_current_pid() meanwhile
                          // (same exact-value checks that exclude HELD).
} ProcState;

static inline const char* proc_state_name(ProcState s) {
    switch (s) {
        case PROC_RUNNING:   return "RUNNING";
        case PROC_SUSPENDED: return "SUSPENDED";
        case PROC_ZOMBIE:    return "ZOMBIE";
        case PROC_HELD:      return "HELD";
        case PROC_BLOCKED:   return "BLOCKED";
        default:             return "UNKNOWN";
    }
}

// ─── Job priority ─────────────────────────────────────────────────────────────
// Navigator-Parity Gap Roadmap Phase 4: coarse 3-tier priority, matching this
// codebase's "smallest real version first" scoping pattern (same judgment
// call as Phase 3's 3-syscall-then-4 authlist growth) rather than a full
// weighted/decay scheduler. Consulted by pick_next_process_in_partition()
// (process.c): within a partition, ALL runnable HIGH-priority processes are
// offered a turn (round-robin among themselves) before any NORMAL process is
// considered, and all NORMAL before any LOW -- strict priority scheduling
// with round-robin fairness *within* each tier. Every process defaults to
// PROC_PRIO_NORMAL at creation, so a deployment that never touches priority
// behaves identically to the pre-Phase-4 flat round robin (verified by the
// new host test).
typedef enum {
    PROC_PRIO_HIGH   = 0,
    PROC_PRIO_NORMAL = 1,
    PROC_PRIO_LOW    = 2,
} ProcPriority;

static inline const char* proc_priority_name(ProcPriority p) {
    switch (p) {
        case PROC_PRIO_HIGH:   return "HIGH";
        case PROC_PRIO_NORMAL: return "NORMAL";
        case PROC_PRIO_LOW:    return "LOW";
        default:                return "UNKNOWN";
    }
}

// ─── Process descriptor ───────────────────────────────────────────────────────
#define PROC_MAX       64    // room for the boot's sidecar probes + their threads + the E7 arms + the watchdog respawn
#define PROC_NAME_LEN  64
#define PROC_USER_STACK_PAGES  8    // 32 KiB ring-3 stack per process
                                      // (16 KiB could not hold SLSUploadRequest,
                                      //  a 16,457-byte ring-3 ABI struct — see
                                      //  loader.h; the upload syscall was
                                      //  unusable from ring-3 until this grew)

// User register state captured when a blocking cap_recv parks a process
// mid-syscall — the eight values syscall_entry_stub pushed on entry
// (r11 = user RFLAGS, rcx = user RIP, then the six callee-saved regs),
// the user RSP that lives in per_cpu_data[0].user_rsp at park time, and
// (E7 increment 13) the six Linux argument registers the stub captured
// at [gs:0x50..0x80).
// cap_recv_resume() pushes the first nine back onto a fresh syscall
// stack so the stub's syscall_return_path can pop them, re-stamps the
// linux_args half into the per-CPU capture block, and the return path
// restores those so sysret lands with the user's registers intact —
// ALL of them: Linux changes only rax (result), rcx and r11 across a
// syscall, and a real musl binary holds live values across one
// (__libc_sigaction keeps `act` in r8 through its unmask syscall — the
// 0x8054bdf fault wall when it came back as kernel scratch).
// Field order is load-bearing (process.c's resume asm indexes it as
// [0..8] for the pushed set and [9..14] for the argument half).
struct CapParkCtx {
    uint64_t r11;                 /* user RFLAGS (sysret needs R11)  */
    uint64_t rcx;                 /* user RIP (sysret target)        */
    uint64_t r15, r14, r13, r12;  /* user callee-saved               */
    uint64_t rbx, rbp;
    uint64_t user_rsp;            /* [gs:0] at park time             */
    /* E7 increment 13: Linux's syscall argument order — rdi, rsi, rdx,
     * r10, r8, r9 — as syscall_entry_stub captured them. Both resume
     * paths re-write [gs:0x50..0x80) from this before the re-run and
     * before jumping into syscall_return_path (neither runs the entry
     * stub, so without the re-stamp that block holds the LAST entry's
     * values — possibly another process's). Offsets 72..112 are pinned
     * by the resume asm's 72(%1)…112(%1) reads and the cap_create host
     * test's offsetof checks. */
    uint64_t linux_args[6];
    /* E7 increment 29: the value the resumed sysret leaves in RAX. A signal
     * delivery enters a handler with 0 (nothing was returned); an
     * rt_sigreturn restores the interrupted RAX from the frame, because
     * the returning syscall must give its caller the value it had. */
    uint64_t rax;
};
/* E7 increment 28: the bridge in linux_abi.c reads and installs exactly
 * these 15 words; a field added above that moved one of them would be a
 * handler entered with the wrong rsp, so the size is asserted where the
 * layout is defined. */
_Static_assert(sizeof(struct CapParkCtx) == 128u,
               "CapParkCtx is the 15-word park context the signal bridge (linux_abi.c) reads by offset");

struct ProcessDescriptor {
    uint32_t   pid;
    char       name[PROC_NAME_LEN];   // mirrors the SERVICE_PROCESS object name
    uint64_t   object_id;             // FNV-1a of the source SLS object
    uint64_t   cr3;                   // physical address of the process's PML4
    uint64_t   fs_base;               // E7 §5.3 (the plan's increment 4): the live
                                       // MSR_IA32_FS_BASE value for THIS task — the
                                       // kernel's one Linux semantic. Zeroed at slot
                                       // reuse beside personality and cleared
                                       // forward-grant state (fs_base_stage), so a
                                       // reused slot never hands its predecessor's
                                       // TLS to the next occupant; written to the MSR
                                       // at every ring-3 switch-in
                                       // (proc_build_resume_frame) and the instant a
                                       // granted ARCH_SET_FS lands (do_syscall's
                                       // resume arm). Invariant: FSBASE == current
                                       // task's fs_base, both directions.
    uint64_t   fs_base_stage;          // §5.3: an ARCH_SET_FS value captured at the
                                       // first trap and held for the sidecar's
                                       // verdict — the sidecar decides WHETHER a
                                       // task may set TLS, the resume arm performs
                                       // the write. Only meaningful while
                                       // fs_stage_valid is 1.
    uint8_t    fs_stage_valid;         // 1 between that forward's arming and its
                                       // reply (or refusal) — cleared here, at the
                                       // apply, and at every non-SET forward.
    /* E7 TG-1 I1: a Linux task's shared span — heap base/limit, brk,
     * mmap top, image range and getdents64 cursor — belongs to its
     * LinuxThreadGroup, not to this descriptor (kernel/linux_thread.h). The
     * create stamps the group and every read/write goes through
     * linux_group_*(), so a second thread of the group cannot fork a cursor
     * or an address space by being scheduled. The fields that remain here
     * are the thread's IDENTITY: tid/tgid (below, beside personality),
     * group_index, is_group_leader, and sysret_result. */
    // ── Q2: the gate stack's high-water measurement ──────────────────────
    // The gate profile poisons the unused span below the entry %rsp at
    // create and scans it at the stop and at teardown. These four fields
    // are the region's identity: its child-vaddr base, the contiguous
    // physical base (linux_stack_phys — one allocation, which is what makes
    // the scan possible), its page count, and how many bytes below the entry
    // %rsp carry the poison. Zeroed at slot reuse beside the heap/image
    // fields; a non-gate create leaves them 0 and no scan runs.
    uint64_t   linux_stack_base;
    uint64_t   linux_stack_phys;
    uint32_t   linux_stack_pages;
    uint32_t   linux_stack_poison;      // bytes below entry %rsp (0 = no measurement)
    uint64_t   mem_stage_num;          // §5.4: a brk captured at the first trap
                                       // (a break only means something against the
                                       // break the FIRST trap saw) — held for the
                                       // sidecar's verdict, consumed by the
                                       // resume arm. Cleared at the apply, at
                                       // every non-brk forward, and at slot reuse.
    uint64_t   mem_stage_a0;           // args[0] as captured — the requested break
                                       // (brk), or a mmap's address
    uint64_t   mem_stage_a1;           // args[1..3] as captured — a mmap's len,
    uint64_t   mem_stage_a2;           // prot and flags: the WHOLE ask (increment
    uint64_t   mem_stage_a3;           // 16), because the verdict re-checks the
                                       // grant against what the FIRST trap saw —
                                       // the brk rule over four words instead of
                                       // one. Zeroed for SLS and for non-mmap
                                       // forwards beside mem_stage_a0.
    uint8_t    mem_stage_valid;        // 1 between that forward's arming and its
                                       // reply (or refusal)
    /* File-backed mmap staging: the sidecar's 16-byte reply descriptor set at
     * the deliver and consumed by the mmap apply. Cleared at slot reuse, at
     * every first trap, and at the apply. */
    uint64_t   mmap_file_kaddr;
    uint32_t   mmap_file_len;
    uint8_t    mmap_file_valid;
    uint64_t   reply_stage_num;        // E7 increment 12 (§10.13's step 3): the
                                       // reply payload's DESTINATION captured at
                                       // the first trap — the copy-in aims where
                                       // the FIRST trap said, never where the
                                       // reply says (the staged-destination
                                       // contract, §10.13). The number is part of
                                       // the stage so a payload can be checked
                                       // against the request it was planned for.
    uint64_t   reply_stage_va;         // args[2] as captured — the child VA the
                                       // payload is copied back into
    uint32_t   reply_stage_len;        // the clamp: bytes the first trap allowed
                                       // (32 for rt_sigaction, 8 for rt_sigprocmask)
    uint8_t    reply_stage_valid;      // 1 between that forward's arming and its
                                       // deliver (or refusal) — cleared at the
                                       // top of every first-trap block, consumed
                                       // and cleared at the apply, and cleared at
                                       // slot reuse beside the other stages.
    uint8_t    reply_stage_kind;       // E7 step 4 (the file class): LINUX_STAGE_*
                                       // — what the deliver does with the payload
                                       // before the copy-in (RAW verbatim, STAT
                                       // serialized, DENTS packed). Consumed and
                                       // cleared with the rest of the stage.
    uint32_t   reply_stage_aux;        // the CHILD-side clamp the plan staged
                                       // (bytes the deliver may write at
                                       // reply_stage_va — 144 for stat, the
                                       // child's count for getdents64)
    uint64_t   reply_stage_va2;        // M1: the SECOND destination — accept's
                                       // addrlen, recvfrom's sockaddr_in
    uint32_t   reply_stage_len2;       // bytes for va2 (4 or 16; 0 = none)
    uint64_t   reply_stage_va3;        // M1: recvfrom's addrlen destination
    /* P1-E execve staging: the caller's old user pointers, captured at the
     * first trap and read at the reply before the old address space is freed.
     * Cleared at the top of every first trap, on a failed reply, and at slot
     * reuse beside the other stages. */
    uint64_t   exec_path_va;
    uint64_t   exec_argv_va;
    uint64_t   exec_envp_va;
    uint8_t    exec_stage_valid;
    uint64_t   user_rip;              // entry point in user space
    uint64_t   user_rsp;              // current user-space stack pointer
    uint64_t   user_stack_vaddr;      // vaddr base of the 8-page user stack
    uint64_t   user_stack_phys;       // physical base of the stack allocation
    uint64_t   kernel_rsp;            // saved kernel RSP — restored on exit
    uint64_t   kernel_cr3;            // saved kernel CR3 — restored on exit
    struct TaskContext ring3_ctx;     // full Ring-3 context saved by timer ISR
    uint64_t   syscall_stack_top;     // Seed Kernel Phase 1 (two-party): top of
                                       // this process's DEDICATED kernel syscall
                                       // stack (an allocated, identity-mapped
                                       // frame). The shared fixed syscall stack
                                       // sits directly above proc_table in
                                       // .bss, so nested spawns' child frames
                                       // would otherwise grow down into kernel
                                       // state; [gs:8] is pointed here at
                                       // kernel_enter_ring3 time.
    uint64_t   parent_user_rsp;       // Seed Kernel Phase 1 (two-party): the
                                       // parent's Ring-3 RSP at the moment it
                                       // spawned this process (captured from
                                       // gs:0 by the nested-spawn prep; the
                                       // child's syscall entries overwrite gs:0,
                                       // so process_exit() restores it).
    uint32_t   owner_uid;
    uint32_t   parent_pid;            // Seed Kernel Phase 1 (two-party cap
                                       // handoff): pid of the process that
                                       // spawned this one, resolved via
                                       // process_find_current() at spawn time
                                       // (0 = spawned from kernel context).
    uint32_t   partition_id;          // Phase 9 (LPAR): partition_get_for_uid(owner_uid)
                                       // at spawn time — see partition.h
    uint32_t   tid;                   // E7 TG-1 I1: gettid(), == pid. Stamped by
                                       // linux_group_create() and cleared with
                                       // the identity at teardown.
    uint32_t   tgid;                  // getpid(): the group's leader pid
    uint32_t   group_index;           // index into linux_group_table[], or
                                       // LINUX_GROUP_NONE (0xFFFFFFFF) for an
                                       // SLS task / a cleared slot
    uint8_t    is_group_leader;       // 1 for the descriptor that created the group
    uint16_t   thread_index;           // TG-2a: stable group-relative index; leader 0
    uint8_t    _group_pad[5];
    uint64_t   sysret_result;         // E7 TG-1 I3: the value a resume writes to
                                       // rax (futex wake 0 / timeout -ETIMEDOUT);
                                       // 0 for every other sysret. Declared here in
                                       // I1 so every spawn/clear site owns it from
                                       // the start.
    uint32_t   personality;           // E7 (Linux ABI Shim Design §3.3): what this
                                       // task's rax MEANS at the trap —
                                       // PROC_PERSONALITY_SLS (0, default) or
                                       // PROC_PERSONALITY_LINUX (1). Values live in
                                       // kernel/linux_abi.h; the trap branch reads it
                                       // before ANY number chain (do_syscall), which
                                       // is what keeps Linux 105 (setuid) from being
                                       // interpreted as SLS 105 (SYS_SLS_ALLOCATE).
                                       // Stamped at spawn (cap_create_sidecar_in),
                                       // reset by proc_clear_resume_state() so a
                                       // reused slot can never inherit it.
    /* E7 increment 21 (§10.14 B8): a Linux task the RESTORE's create spawned
     * but deliberately did not release. It is born PROC_HELD and stays
     * non-schedulable until the payload's pour has mapped its pages and
     * installed its captured ring3_ctx — the one seam that makes "adopt the
     * spawn before it runs" a fact rather than a race. A held child has no
     * context of its own yet (its entry is _start), so the pour is the only
     * writer of what it executes first; cap_linux_restore_release() is what
     * puts it back on the scheduler afterwards. Cleared at slot reuse beside
     * personality, so a stale hold can never pin a later occupant. */
    uint8_t    restore_held;
    ProcState  state;
    ProcPriority priority;             // Navigator-Parity Gap Roadmap Phase 4:
                                       // defaults to PROC_PRIO_NORMAL at spawn
                                       // (process_create()/program_spawn()) —
                                       // see pick_next_process_in_partition()
                                       // (process.c) for how this is consulted.

    // ── Seed Kernel Phase 1.5 (blocking cap_recv / live overlap) ─────────
    // A process parked mid-syscall by a blocking cap_recv saves the user
    // state its syscall entry frame held here. On wake, cap_recv_resume()
    // (process.c) rebuilds a FRESH syscall entry frame from these values and
    // re-runs the recv — the old kernel call chain on the syscall stack is
    // abandoned, never unwound (one dead frame per park; bounded, Phase-1
    // posture). Layout order is load-bearing: [r11, rcx, r15..rbp] match
    // syscall_entry_stub's push order exactly, and linux_args[6] mirrors
    // its [gs:0x50..0x80) capture (E7 increment 13 — the register round
    // trip both resume paths re-stamp before the sysret).
    struct CapParkCtx park_ctx;
    /* E7 increment 28: the signal state a delivery leaves behind. The mask
     * the handler runs under (the kernel's copy of what the frame carries —
     * the sidecar's SigState stays the authority and the two are written
     * from one decision, clause P9), whether a handler is currently entered
     * (so rt_sigreturn's row, when the census allows it, has something
     * coherent to restore), and the fault address a SIGSEGV delivery names
     * (0 until the page-fault path records it — the one gap this increment
     * leaves open by name). */
    uint64_t   linux_sig_mask;
    uint8_t    linux_sig_active;
    /* E7 increment 32: the rsp the CURRENT handler was entered with — which
     * is the frame's own address, so rt_sigreturn knows where to read.
     * The tkill path could get this back from park_ctx.user_rsp (its
     * delivery installs the entry there), but a FAULT-delivered handler
     * never passes through park_ctx: its frame address is only ever known
     * at the trap, so it is recorded once, by whichever delivery built the
     * frame, and read by the return. A return that guessed at park_ctx
     * would read whatever the task's last park left there. */
    uint64_t   linux_sig_frame_rsp;
    /* 1 iff the ACTIVE frame was entered from the trap path. The sidecar
     * never saw that delivery, so its own bookkeeping has no
     * handler_active for it and its rt_sigreturn answers EINVAL by an
     * honest rule that is wrong only here — the kernel, which holds the
     * frame and never moved the sidecar's mask, is the authority for this
     * one return. See linux_sig_fault_return_ok(). */
    uint8_t    linux_sig_fault_active;
    /* E7 increment 34: the mask a trap handler's unmask moved to, while the
     * REVEAL half of that call is out on the wire. The kernel answers the
     * arithmetic itself (increment 33) but the pending set and the
     * dispositions are the sidecar's, so an unmask that frees a blocked bit
     * forwards a tagged probe — and commits the mask only when the sidecar
     * consents, exactly like every other staged forward. Cleared at the head
     * of every forward beside the other stages, consumed (or dropped) at the
     * reply, so no stage can outlive the call that armed it. */
    uint8_t    linux_sig_mask_stage_valid;
    uint8_t    linux_sig_mask_stage_probe;  /* 1 = the tagged reveal probe */
    uint64_t   linux_sig_mask_stage_old;   /* the mask the oldset reports */
    uint64_t   linux_sig_mask_stage_new;   /* what the call moves to       */
    uint64_t   linux_sig_mask_stage_dst;   /* the child's oldset pointer   */
    uint64_t   linux_cr2;
    /* E7 increment 31: the KERNEL's own copy of the four fault signals'
     * actions, recorded from the bytes the guest installs at rt_sigaction's
     * first trap (syscall_dispatch). A ring-3 #PF has no syscall behind it,
     * so the sidecar cannot be asked which handler to run; this is the copy
     * the fault path decides from. Reset with the rest of the slot state, so
     * a reused descriptor never delivers through its predecessor's handler. */
    struct LinuxFaultAct linux_fault_act[LINUX_FAULT_SIG_COUNT];
    /* E7 TG-1 I5: the thread-exit glue's two words, both per THREAD (Linux's
     * clear_child_tid and robust_list are thread state, not group state).
     * `linux_clear_tid` is set by clone's CLONE_CHILD_CLEARTID or by
     * set_tid_address (218) and cleared by the exit glue; `linux_robust_list`
     * is set_robust_list's (273) head and takes the same path. Both are
     * re-stamped rather than inherited: proc_clear_resume_state() zeroes them
     * so a reused slot never writes its predecessor's word or walks its list. */
    uint32_t   vfork_parent_pid;      /* P1-E: nonzero when this child was
                                       * made by vfork and its parent is parked
                                       * until this child execs or exits. */
    uint64_t   linux_clear_tid;
    uint64_t   linux_robust_list;
    /* P1-A: this thread's OWN forward pair. The group owns one pair and the
     * sidecar answers every forward on it, which used to mean one thread at
     * a time. `clone` now mints a pair between the sidecar and the new tid,
     * stores this thread's two ends here, and posts the sidecar's two ends
     * on the GROUP pair so it can poll them (a channel nobody polls never
     * gets serviced).
     *
     * `linux_pair_owned` is the discriminant rather than a sentinel value:
     * every descriptor is zeroed at create and slot 0 IS a valid slot, so a
     * sentinel would make a leader look like it owns slot 0's channel. Only
     * the mint arms set this flag; everything else leaves it 0 and keeps
     * using the group's one pair, exactly as before. */
    uint8_t    linux_pair_owned;      /* 1 = linux_ch_* are this thread's */
    uint16_t   linux_ch_w;            /* CHAN_W slot in the group's table */
    uint16_t   linux_ch_r;            /* CHAN_R slot in the group's table */
    uint64_t   park_req;              // the request pointer the resume re-runs
                                       // (SLSCapRecvRequest for a recv park,
                                       // SLSChanWaitRequest for a chan-wait park).
                                       // E7 increment 3: for a Linux-forward park
                                       // (SYS_LINUX_TRAP_RESUME) this carries the
                                       // EXPECTED REPLY NUMBER, not a pointer — the
                                       // request struct died with the abandoned
                                       // first-trap frame, and a value survives the
                                       // abandoned-frame rule by not being an
                                       // address (kernel/chan.c k_linux_forward).
    uint32_t   park_syscall;          // the syscall the resume re-runs — set at park
                                       // time (SYS_SLS_CAP_RECV or SYS_SLS_CHAN_WAIT,
                                       // and SYS_LINUX_TRAP_RESUME for an E7 forward)
                                       // and consumed by cap_recv_resume()'s
                                       // do_syscall re-entry. Generalizes the resume
                                       // so ONE entry point serves both the
                                       // single-channel recv park and the Phase-5
                                       // multi-channel k_chan_wait park (and the
                                       // Linux reply deliver). For a Linux task the
                                       // ARMED value doubles as the forward's
                                       // in-flight marker: cap_maybe_handoff skips
                                       // the post's sysret handoff while it is set,
                                       // and the dispatcher refuses a sentinel trap
                                       // that finds it clear (stray, refused by name).
    uint16_t   waiting_chan;          // channel id this process is BLOCKED on (recv
                                       // park), or CAP_NONE (0xFFFF) when not parked
    uint16_t   waiting_chans[CHAN_WAIT_MAX_CHANS];  // Phase 5 wait park: the channels
                                       // a k_chan_wait / k_chan_send process is
                                       // blocked on — ANY of them waking it resumes
                                       // the syscall. waiting_nchans == 0 means the
                                       // single-channel waiting_chan form (recv park).
    uint8_t    waiting_nchans;        // number of channels in waiting_chans[] (0 =
                                       // not a multi-channel park)
    uint64_t   waiting_deadline;      // Phase 5: ABSOLUTE kernel tick count by which
                                       // the park must resolve, or 0 = block forever.
                                       // Set by cap_wait_chans; NOT cleared by
                                       // cap_wake_chan (the resume re-run consumes it
                                       // via cap_park_deadline_take, so re-parks never
                                       // extend a finite deadline) and cleared by the
                                       // deadline tick's wake only in the sense that
                                       // the re-run takes it. Cleared at slot reuse.
    uint8_t    has_ring3_ctx;         // ring3_ctx holds a valid iretq frame: set at
                                       // async spawn (synthetic) and whenever a timer
                                       // preemption saves real context. kernel_rsp
                                       // alone no longer implies schedulability —
                                       // async children never call kernel_enter_ring3.
    uint8_t    resume_kernel;         // the next schedule of this process must resume
                                       // via the kernel iretq path (cap_recv_resume),
                                       // not ring3_ctx — set by cap_wake_chan(),
                                       // consumed by schedule_ring3()/kernel_switch_next()
    uint8_t    resume_sysret;         // Seed Kernel Phase 1.5 (immediate wake): the
                                       // next schedule of this process must resume at
                                       // .syscall_return (cap_sysret_resume) — its
                                       // ORIGINAL syscall entry frame is still on its
                                       // syscall stack at [top-8..top-64], so the
                                       // process sysrets to ring-3 as if its syscall
                                       // (send, yield) had simply taken a while. Set
                                       // by cap_maybe_handoff()/sys_sls_yield(),
                                       // consumed by schedule_ring3()/kernel_switch_next().
    // ── E7 increment 21: the gate workload's deterministic stop ──────────────
    // The form the payload can resume (FORM_ENTRY) is a Linux task stopped AT
    // the sysret that follows its third 64 KiB read: the reply is applied, no
    // request is in flight, no trap has been entered since, and the sidecar's
    // fd offset is exactly the continuation (src_off=196608). The stop is
    // named by the workload's own shape — the gate profile copies its image
    // from fd 3 — and the counter is the bytes the replies actually returned,
    // so a 1 KiB-granular sidecar and a 64 KiB-granular libc reach the same
    // instant. Stopping here is B9's "checkpoint at the next sysret".
    uint8_t    gate_profile;          // created from a manifest carrying FLAG_GATE
    uint8_t    gate_read_pending;     // this forward is a read(fd 3) awaiting its reply
    uint8_t    gate_stopped;          // held at the copy continuation (FORM_ENTRY)
    uint8_t    tooth;                 // E7 inc. 22: the fault this task's forwards inject
                                      // (env_payload.h's ENV_PAYLOAD_TOOTH_*; 0 in every
                                      // shipped image — the arms are compiled out and no
                                      // route can select one)
    uint32_t   gate_bytes;            // bytes those reads have returned so far
    struct ProcessDescriptor* handoff_target;  // Phase 1.5: the process this one
                                       // just WOKE with cap_wake_chan() — the send
                                       // hands the CPU to it immediately
                                       // (cap_maybe_handoff) instead of letting the
                                       // receiver wait for the next tick.
    uint8_t    pending_teardown;   // Phase 2: a kill targeted this process while it
                                       // was RUNNING (self-kill via SYS_SLS_PROC_KILL
                                       // with one's own pid, or any hypothetical
                                       // cross-CPU kill). Its page tables are live,
                                       // so teardown was deferred: the next timer
                                       // tick saves its context, runs the full
                                       // Phase-2 teardown, and switches away (see
                                       // schedule_ring3). Reset at spawn/exit.
    // ── POSIX-Environments E1 (unified boot): the RING-0 control plane ───
    // A descriptor with is_control_plane set is not a Ring-3 process at all:
    // it is the kernel's own foreground loop (http_server_run /
    // sls_shell_loop) recorded as a schedulable context so the cooperative
    // yield (kernel_yield_to_ring3) can hand the CPU to Ring-3 work and the
    // timer ISR can hand it back. It lives in PARTITION_SYSTEM, owns no
    // frames, has no cap table and is skipped by process_find_current() — so
    // every "am I a process?" question answered from the kernel context
    // (cap_current_pid() == 0, park hooks returning 0) keeps the same answer
    // it had before E1.
    uint8_t    is_control_plane;      // E1: this descriptor is the control plane
    uint8_t    resume_control;        // E1: the next schedule must resume it into
                                       // kernel_resume_control_plane() on its own
                                       // saved kernel stack (kernel_rsp), not via
                                       // ring3_ctx/park_ctx. Set by the deadline
                                       // hook, consumed by schedule_ring3().
    uint64_t   yield_deadline;         // E1: absolute kernel tick by which the parked
                                       // control plane must be resumed (0 = not parked)
    uint8_t    sidecar_authority;     // POSIX-Environments E2: may this process
                                       // create sidecars (SYS_SLS_CREATE_SIDECAR)?
                                       // The boot parent (BOOT_PARENT_PID) has it;
                                       // cap_create_sidecar() propagates it to
                                       // every child, so the init->DM->driver tree
                                       // inherits it and nothing else does. An
                                       // HTTP/shell-spawned PROGRAM never gets it,
                                       // so it cannot mint sidecars (which would
                                       // otherwise let any ring-3 program map
                                       // arbitrary physical memory into a child).
                                       // Explicitly cleared at every non-sidecar
                                       // spawn — a reused slot must not inherit it.
    uint8_t    active;
    uint32_t   switches;              // E7 increment 21 (hardening): how many times the
                                      // scheduler has switched TO this task, incremented
                                      // in proc_build_resume_frame so every switch path
                                      // (timer schedule_ring3, kernel_switch_next, the
                                      // control plane's yield) counts exactly once. This
                                      // is the PROGRESS signal env_payload_wait_parked()
                                      // reads: a sidecar that is still being scheduled is
                                      // still working, and a wait that gave up on it after
                                      // a fixed wall clock would report a healthy, slow
                                      // boot as a posture the pour must refuse (the live
                                      // arm's run-12 failure: the wait's 30 s bound
                                      // expired while drv.ramdisk.1 was serving the
                                      // replay's own boot I/O). Monotone, wraps harmlessly
                                      // (readers compare inequality, never order), never
                                      // reset at slot reuse — a reused slot must not look
                                      // like a task that just ran.
    uint64_t   switch_tsc;            // TSC sampled at switch-in by proc_build_resume_frame.
                                      // schedule_ring3 uses it to tell a delayed timer tick
                                      // from a real slice: a tick that lands within 1 ms of
                                      // switch-in cannot charge this task a turn, so the task
                                      // keeps running instead of being rotated out before its
                                      // first user instruction.
};

// ─── Syscall numbers ──────────────────────────────────────────────────────────
#define SYS_SLS_PROC_CREATE 160
#define SYS_SLS_PROC_KILL   161
#define SYS_SLS_PROC_LIST   162
#define SYS_SLS_EXIT        164  // Ring-3 self-exit; returns control to kernel

// Navigator-Parity Gap Roadmap Phase 4: job priority + hold/release.
// 245-247 are the next free numbers after Phase 3's own additions topped out
// at 244 (SYS_SLS_AUTHLIST_LIST) -- confirmed via grep across every header
// defining SYS_SLS_* before picking these.
#define SYS_SLS_PROC_HOLD          245
#define SYS_SLS_PROC_RELEASE       246
#define SYS_SLS_PROC_PRIORITY_SET  247

/* P1-E async SIGCHLD: the sidecar asks the kernel to wake a parent blocked
 * in futex and enter it at the handler frame. 333 is the next free SLS
 * number after SYS_SLS_WALL_SECS (332). The request carries the target pid
 * and the same 96-byte LinuxSigDeliverReq the tkill reply uses. */
#define SYS_SLS_LINUX_SIG_FUTEX    333
struct SLSLinuxSigFutexRequest {
    uint32_t pid;
    uint32_t pad;
    uint8_t  frame[LINUX_SIGDELIVER_BYTES];
};

// Seed Kernel Phase 1 (two-party verification): the child resolves its
// spawner's pid so it can call cap_chan_create(far_pid=...) and have the
// far-end caps minted directly into the parent's capability table. 298 is
// the next free number after the capability layer's 289-297.
#define SYS_SLS_GETPPID            298

// Seed Kernel Phase 1.5 (live overlap): NON-BLOCKING spawn. The child is
// created with a synthetic ring-3 context and marked runnable; the spawn
// returns to the caller immediately and the scheduler iretq's into the
// child on the next tick (or when the caller blocks). 299 is the next free
// number after SYS_SLS_GETPPID — confirmed via grep across every kernel
// header defining SYS_SLS_* before picking, per this repo's convention.
#define SYS_SLS_PROGRAM_SPAWN_NB   299

// Seed Kernel Phase 1.5 (immediate wake): VOLUNTARY yield. The process's
// syscall entry frame stays on its syscall stack and the scheduler switches
// to the next runnable process; on its next schedule it resumes at
// .syscall_return (cap_sysret_resume) exactly as if the yield syscall had
// taken a while. Used by the overlap test to hand the CPU back to an async
// child so it can exit cleanly after the parent's last recv. 300 is the next
// free number after SYS_SLS_PROGRAM_SPAWN_NB.
#define SYS_SLS_YIELD              300

// Seed Kernel Phase 1.5 (gated async spawn): like SYS_SLS_PROGRAM_SPAWN_NB
// but the child starts PROC_HELD (non-schedulable) until the spawner
// releases it via SYS_SLS_PROC_RELEASE. 301 is the next free number after
// SYS_SLS_YIELD.
#define SYS_SLS_PROGRAM_SPAWN_NB_HELD  301

struct SLSProcPrioritySetRequest {
    uint32_t pid;
    uint32_t priority;   // ProcPriority value; validated in process_priority_set()
};

// Multitenant Isolation Gap Analysis §5 item 8 / §7 item 8: weighted
// per-partition CPU scheduling. 273/274 are the next free numbers after
// usage_metering.h's SYS_SLS_USAGE_REPORT = 272 -- confirmed via a fresh
// grep across every kernel/*.h and net/*.h SYS_SLS_* define before picking
// these, matching this codebase's own "reconfirm the next free number at
// implementation time" convention.
#define SYS_SLS_PARTITION_CPU_WEIGHT_SET  273
#define SYS_SLS_PARTITION_CPU_WEIGHT_LIST 274

struct SLSPartitionCpuWeightSetRequest {
    uint32_t partition_id;
    uint32_t weight;   // 0 = reset to the default (1); validated in partition_set_cpu_weight()
};

// ─── Syscall argument for process creation ────────────────────────────────────
struct ProcCreateRequest {
    char     object_name[PROC_NAME_LEN];  // name of the SERVICE_PROCESS SLS object
    uint32_t owner_uid;
};

// ─── Public API ───────────────────────────────────────────────────────────────
extern struct ProcessDescriptor proc_table[PROC_MAX];
extern uint32_t                 proc_count;

void     process_init(void);
uint32_t alloc_pid(void);  // returns a fresh PID (no collision with existing active procs)

// Per-process kernel syscall stack geometry: 16 KiB of contiguous frames.
// The signal-delivery path (952-byte frame plus FXSAVE staging) needs more
// than the old 8 KiB pair; the shared geometry lives in kernel_stack.h so
// every kernel stack keeps the same floor. See alloc_proc_syscall_stack's
// comment in process.c.
#define PROC_SYSCALL_STACK_PAGES KERNEL_STACK_PAGES
#define PROC_SYSCALL_STACK_BYTES ((uint64_t)KERNEL_STACK_BYTES)

// Allocates a process's dedicated kernel syscall stack (PROC_SYSCALL_STACK_PAGES
// contiguous frames — see alloc_proc_syscall_stack's comment in process.c).
// Returns the stack TOP, or 0 on failure. Shared by
// process_create()/program_spawn_common() and cap_create_sidecar() (whose async
// children run through the scheduler and must have their own syscall stack
// before their first syscall).
uint64_t alloc_proc_syscall_stack(uint32_t partition_id);

uint32_t process_create(struct ProcCreateRequest* req);  // returns PID or 0
uint32_t program_spawn_nb(const char* object_name, uint32_t owner_uid);

// Phase 1.5 (immediate wake, gated spawn): like program_spawn_nb, but the
// child starts in PROC_HELD — not schedulable — until the spawner calls
// process_release(pid) (SYS_SLS_PROC_RELEASE). The gated child lets the
// spawner provision resources (channel far-end caps) before the child can
// run, closing the spawn-then-provision timer race.
uint32_t program_spawn_nb_held(const char* object_name, uint32_t owner_uid);
void     process_kill(uint32_t pid);
void     sys_sls_proc_list(void);

// ─── Seed Kernel Phase 1.5: blocking cap_recv park/wake hooks ──────────────
// Strong overrides of cap.c's weak defaults (which let the capability layer
// stay host-testable without the scheduler). cap_wait_chan() parks the
// calling process on the channel and switches to the next runnable process;
// it returns only when it could NOT park (no runnable process — the caller
// then returns CAP_EAGAIN). cap_wait_chans() is the Phase-5 analogue for
// k_chan_wait (TIMEOUT_NONE): same park, but on a LIST of channels — a wake
// on ANY of them resumes the process to re-run the wait syscall.
// cap_wake_chan() marks the parked process runnable again (resume via the
// kernel path). cap_recv_resume() is the kernel-mode resume entry point
// (iretq'd to after wake); it re-runs whatever syscall park_syscall names.
int  cap_wait_chan(uint32_t chan_id, void* recv_req);
int  cap_wait_chans(const uint32_t* chan_ids, uint32_t n, void* req,
                    uint32_t park_syscall, uint64_t deadline_ticks);
void cap_wake_chan(uint32_t chan_id);
void cap_recv_resume(struct ProcessDescriptor* pd);   /* noreturn */

/* E7 increment 28 (P1-C's wire-up): the reply arm that runs a handler, and
 * the resume that enters it. `linux_sig_reply_apply` returns 0 only by
 * never returning — a successful delivery resumes the task INTO the handler
 * (cap_resume_linux_sig), which is precisely why a handler's syscall never
 * gives its caller a return value. A refusal (-EINVAL / -EFAULT) returns
 * normally and mutates nothing. Declared here, after the descriptor is
 * complete: a `struct ProcessDescriptor*` in a prototype seen before the
 * struct exists is a prototype-scoped type, which is a conflicting-types
 * error the moment the definition is read. */
int  linux_sig_reply_apply(struct ProcessDescriptor* pd, const uint8_t* pay,
                          uint32_t n);
void cap_resume_linux_sig(struct ProcessDescriptor* pd);   /* noreturn */
/* E7 increment 29: rt_sigreturn. Reads the frame at the handler's own rsp
 * through the validated copy, restores the interrupted context and the
 * pre-handler mask, and resumes there. Never returns on success. */
int  linux_sig_return_apply(struct ProcessDescriptor* pd);

// Seed Kernel Phase 1.5 (immediate wake): strong override of cap.c's weak
// hook, called by cap_send() right after cap_wake_chan(). If the wake
// parked-process is stashed in cur->handoff_target, the sender yields the
// CPU to it NOW (direct handoff, seL4-style) instead of letting it wait
// for the next timer tick — the receiver runs before the sender's send
// even returns to ring-3. cap_sysret_resume() is the kernel-mode resume
// entry point that sysrets the yielded process back into its own syscall.
void cap_maybe_handoff(void);
void cap_sysret_resume(struct ProcessDescriptor* pd);   /* noreturn */

// Phase 14 (LPAR): kills every active process in partition_id, reusing
// process_kill() per-pid. Returns the number of processes killed. Called
// from partition_destroy().
uint32_t process_kill_partition(uint32_t partition_id);

// ─── Navigator-Parity Gap Roadmap Phase 4: hold/release + priority ───────────
// process_hold(): transitions an active process from PROC_SUSPENDED to the
// new, distinct PROC_HELD state (see ProcState's comment above for why these
// must not be the same value). Deliberately scoped to require the target
// already be PROC_SUSPENDED -- NOT PROC_RUNNING. Holding the process that is
// *currently executing on the CPU* would require schedule_ring3() to
// recognize a state change that happened out from under it between timer
// ticks; schedule_ring3() identifies "the process it must save and preempt"
// by scanning for state == PROC_RUNNING, so flipping that same slot to
// PROC_HELD asynchronously (from a syscall handler, not from inside the
// timer ISR) would make it invisible to that scan and never get preempted at
// all. Rather than add an unproven asynchronous-preemption path this pass
// doesn't need, hold is scoped to "processes waiting for their next turn,"
// which is already exactly what job hold means for a job that isn't
// mid-quantum. Returns 0 on success, -1 if pid isn't found/active, -2 if pid
// is running (right now, not eligible), -3 if pid is already held, -4 if pid
// is a zombie.
int process_hold(uint32_t pid);

// process_release(): transitions a PROC_HELD process back to PROC_SUSPENDED
// (its normal "waiting for next round-robin turn" state) -- not directly to
// PROC_RUNNING; it simply re-enters the same pool pick_next_partition()/
// pick_next_process_in_partition() already scan, and gets its next turn on
// the same fair basis as every other suspended process. Returns 0 on
// success, -1 if pid isn't found/active, -2 if pid isn't currently held.
int process_release(uint32_t pid);

// process_priority_set(): validates priority is one of the three
// ProcPriority values and applies it to the matching active pid. Returns 0
// on success, -1 if pid isn't found/active, -2 if priority is out of range.
int process_priority_set(uint32_t pid, ProcPriority priority);

uint64_t sys_sls_proc_priority_set(struct SLSProcPrioritySetRequest* req);
uint64_t sys_sls_linux_sig_futex(struct SLSLinuxSigFutexRequest* req);

// ─── Multitenant Isolation Gap Analysis §5 item 8 / §7 item 8: weighted
// per-partition CPU scheduling ─────────────────────────────────────────────
// LPAR Phase 12 built round-robin partition fairness deliberately scoped to
// "starvation prevention," not proportional fairness -- every partition
// gets an equal number of turns regardless of weight. This closes that gap
// with a real, if simple, weighted-round-robin mechanism: pick_next_
// partition() (process.c) grants a partition `weight` CONSECUTIVE turns
// (as long as it still has runnable work) before rotating to the next
// candidate in the ring, instead of always rotating after exactly one turn.
// A partition's weight defaults to 1 (BSS-zero-init on partition_cpu_weight[]
// means "unset", interpreted as 1, the same "0 means the neutral/default
// case" idiom partition_set_frame_quota() uses for "0 = unlimited") -- so a
// deployment that never calls partition_set_cpu_weight() at all reduces,
// by construction, to the exact pre-existing round-robin behavior, not an
// approximation of it. This is a burst-style weighted round robin (a
// weight-3 partition gets 3 turns in a row, then yields), not a smooth
// proportional/CFS-style interleave -- named honestly as the simpler of the
// two, matching this whole roadmap's "groundwork, not a hypervisor"
// posture (see partition.h's own top-of-file comment) the same way LPAR
// Phase 12 itself was honest about not building full weighted fair
// queueing.
//
// Sets partition_id's CPU scheduling weight. Returns 0 on success, 1 if
// partition_id is out of range ([0, PARTITION_MAX)). Does not validate that
// partition_id was actually partition_create()'d -- mirrors partition_set_
// frame_quota()'s own "never fails, every id maps to something" posture,
// since a weight can usefully be pre-configured before a partition exists.
int partition_set_cpu_weight(uint32_t partition_id, uint32_t weight);

// Introspection. Returns 1 (the default weight) for an out-of-range
// partition_id or one that was never explicitly configured -- deliberately
// NOT a sentinel-style "invalid" value the way partition_get_frame_quota()
// uses 0xFFFF...F, since 1 IS the honest, correct answer for "what weight
// does this partition currently schedule at" in both cases.
uint32_t partition_get_cpu_weight(uint32_t partition_id);

uint64_t sys_sls_partition_cpu_weight_set(struct SLSPartitionCpuWeightSetRequest* req);
void     sys_sls_partition_cpu_weight_list(void);

// Spawn a Ring-3 process from an OBJ_TYPE_PROGRAM catalog object.
// Identical pipeline to process_create() but accepts PROGRAM type,
// making OBJ_TYPE_PROGRAM the SLS-native replacement for a filesystem exec.
// Returns the new PID on success, 0 on failure.
uint32_t program_spawn(const char* object_name, uint32_t owner_uid);

// Kernel-side exit handler: restores kernel context saved by kernel_enter_ring3.
void process_exit(uint32_t exit_code);

/* E7 TG-1 I2: Linux exit(60) — release ONE thread. Frees only this thread's
 * syscall stack and descriptor identity; the group's address space, cap table
 * and sidecar row stay while siblings live. The last thread destroys the
 * group once. Never returns: it switches to the next runnable descriptor (or
 * halts when the table has none). */
/* E7 TG-1 I5: the thread's own exit does what Linux's does before it
 * disappears — clear its clear_child_tid word (and wake a joiner), then walk
 * its robust list leaving FUTEX_OWNER_DIED|tid on every word it owns (and
 * wake each one's waiter). Both halves go through the validated user copies,
 * so a word the task unmapped is a line on the console, never a ring-0 fault.
 * Called once, at the top of linux_thread_exit, while the group's page table
 * is still alive. */
void linux_thread_exit_glue(struct ProcessDescriptor* pd);

__attribute__((noreturn)) void linux_thread_exit(struct ProcessDescriptor* pd,
                                                 uint32_t exit_code);

/* P1-E fork: create an eager-copy child process from the current Linux task,
 * returning 0 and the child's pid in *out_pid, or a negative Linux errno.
 * The child is schedulable before this returns; the caller's rax becomes the
 * child pid while the child's synthetic context returns 0 from the same RIP. */
int linux_fork_process(struct ProcessDescriptor* parent,
                       uint64_t parent_rip, uint32_t vfork_parent_pid,
                       uint32_t* out_pid);
/* P1-E vfork parent suspension: park the calling parent until the child
 * with child_pid execs (linux_exec_apply) or exits (descriptor release).
 * On success this never returns; the child runs and the parent wakes later
 * with rax = child_pid. Returns 0 only if no switch target exists. */
int linux_vfork_block(struct ProcessDescriptor* parent, uint32_t child_pid);

/* P1-E execve: apply a compact ELF64 image to the calling task. Builds a new
 * address space, maps the image, builds the argv/envp/auxv stack from the
 * caller's old user strings, frees the old address space, and resumes at the
 * new entry with the new rsp. Never returns on success; on failure returns a
 * negative Linux errno and leaves the task untouched. */
int linux_exec_apply(struct ProcessDescriptor* pd, const uint8_t* blob,
                     uint32_t len);

/* ─── E7 TG-1 I3: futex wait/wake ─────────────────────────────────────────
 * The table itself is kernel/linux_futex.h (pure, host-tested). These are the
 * descriptor-side halves: linux_futex_block parks the CALLING thread (never
 * returns once it parks; returns -EAGAIN/-ENOMEM only when it did not),
 * linux_futex_wake_threads resumes up to count waiters of one (group,
 * address) key and answers how many actually resumed, and the deadline tick
 * (timer ISR, BSP, before schedule_ring3) expires relative-timeout waiters
 * with -ETIMEDOUT. */
int  linux_futex_block(struct ProcessDescriptor* cur, uint32_t group_id,
                       uint64_t uaddr, uint64_t deadline, uint32_t bitset);
int  linux_futex_wake_threads(uint32_t group_id, uint64_t uaddr,
                              uint32_t count);
int  linux_futex_wake_threads_bitset(uint32_t group_id, uint64_t uaddr,
                                     uint32_t count, uint32_t bitset);
int  linux_futex_requeue_threads(uint32_t group_id, uint64_t uaddr,
                                 uint64_t uaddr2, uint32_t nr_wake,
                                 uint32_t nr_requeue);
int  linux_futex_wake_op_threads(uint32_t group_id, uint64_t uaddr,
                                 uint64_t uaddr2, uint32_t nr_wake,
                                 uint32_t nr_wake2, uint32_t oldval,
                                 uint32_t newval);
int  linux_futex_pi_lock(struct ProcessDescriptor* cur, uint32_t group_id,
                         uint64_t uaddr, uint64_t deadline, int try_only);
int  linux_futex_pi_unlock(struct ProcessDescriptor* cur, uint32_t group_id,
                           uint64_t uaddr);
void linux_futex_pi_owner_died(struct ProcessDescriptor* pd);
void linux_futex_deadline_tick(void);

/* E7 TG-1 I4 / P1-A: the group-wide forward lease, declared here, is retired.
 * It existed because the environment had ONE channel pair, so two forwards in
 * flight raced for one reply; a fence, a waiter mask and a syscall restart
 * were how that serialization was made fair. Each thread now owns a pair
 * (linux_ch_w/linux_ch_r, minted in linux_clone_thread()), so there is no
 * lease to acquire, wait on or hand over, and no waiter to restart. */

// Phase 7: find the Ring-3 process currently executing, for callers that
// need to know "who is asking" (e.g. simi_runtime.c's authority-checked
// RESOLVE). Mirrors schedule_ring3()'s own scan for the running process
// (active && state==PROC_RUNNING && kernel_rsp!=0 — kernel_rsp is only
// nonzero while the kernel has actually entered that process via
// kernel_enter_ring3). Returns NULL if no Ring-3 process is currently
// running (e.g. a call made from pure kernel context).
struct ProcessDescriptor* process_find_current(void);

/* Mark kernel-service polling as kernel context (process_find_current()
 * returns NULL) so kernel services sending on pid 0 never hand off from a
 * Ring-3 caller that happened to trigger the poll. */
void proc_kernel_service_enter(void);
void proc_kernel_service_leave(void);

/* E7 increment 21: stop the current Linux gate task AT the sysret that closes
 * a forwarded read(fd 3), once the replies have returned 196608 bytes. Called
 * from the resume-sentinel trap AFTER the reply is applied and every staged
 * apply half has run, so `ret` is the value the sysret would deliver. Returns
 * 0 when the task was not stopped (not the current process, or no other
 * runnable task) — the caller then returns `ret` as usual. Never returns when
 * it stops: ring3_ctx becomes the exact sysret frame the payload will install
 * (rip = the park's rcx, rax = `ret`), and the task is left PROC_HELD so no
 * further trap can run. */
int proc_gate_stop_at_sysret(uint64_t ret);

/* The continuation's byte offset in the designated first user's copy: the
 * third 64 KiB read leaves the fd there, and the fourth (never issued in the
 * capturing boot) starts there. One constant for the kernel's stop and the
 * design's acceptance line. */
#define PROC_GATE_SRC_OFF 196608u

/* E7 (increment 2): read this CPU's captured Linux argument registers
 * (arch/x86/syscall.asm's sibling block at [gs:0x50..0x80)) into out[6]
 * in capture order (rdi, rsi, rdx, r10, r8, r9). A named function rather
 * than inline asm at each site, for the same reason arch_read_cr3() is:
 * the %%gs read is privileged-adjacent and belongs in ONE place. Returns
 * 1 if a capture was read, 0 if called from a context with no per-CPU
 * syscall scratch (pure kernel context). */
int proc_read_linux_args(uint64_t out[6]);

/* E7 TG-1 I2: the caller's user return RIP, from the syscall entry's rcx
 * scratch ([gs:0x18]). clone's child starts at the instruction after the
 * parent's syscall, so this is its first ring-3 rip. Returns 1 mid-syscall,
 * 0 in pure kernel context. */
int proc_read_linux_return_rip(uint64_t* out);

/* E7 increment 35: the user RSP the current syscall was made with ([gs:0],
 * stored at syscall entry). The abandoned-frame check needs it — where the
 * task's stack is NOW is what says whether it is still inside the frame its
 * handler was entered for. 0 in pure kernel context. */
uint64_t proc_read_user_rsp(void);

uint32_t sys_sls_getppid(void);
uint32_t sys_sls_yield(void);   /* SYS_SLS_YIELD (300) — Phase 1.5 immediate-wake handback */

// ─── POSIX-Environments E1: the unified-boot control-plane yield ───────────
// The unified boot runs the Ring-0 control plane (http_server_run /
// sls_shell_loop) and Ring-3 sidecars in ONE boot. The timer's Ring-0 path
// deliberately never schedules, so the two share the CPU by COOPERATION
// instead of preemption: the control plane calls kernel_yield_to_ring3() at
// its idle points, which records its own kernel continuation as a
// schedulable pseudo-process and hands the CPU to the next runnable Ring-3
// process. When the budget expires the timer hook
// (proc_control_plane_tick) marks the pseudo-process runnable, and the
// next schedule_ring3 resumes it through a kernel-context iretq — the same
// shape cap_recv_resume() uses for a woken park.

// Plant the pseudo-process. Called once, at boot, and only when the unified
// boot mode is selected (`unified=1` on the kernel command line): with no
// control plane to record, kernel_yield_to_ring3() is a no-op, so a
// kernel-only or Phase-5 boot behaves exactly as it did before E1.
// Returns 1 if planted, 0 if there was no free descriptor slot.
int  proc_control_plane_init(void);

// True while this boot has a control-plane pseudo-process. The yield call
// sites use this to stay branch-free on non-unified boots.
int  proc_control_plane_enabled(void);

// Is the control plane currently parked (yielded, waiting for its budget)?
// Diagnostics/verification only.
int  proc_control_plane_parked(void);

// Default yield budget: how many timer ticks Ring-3 work may run before the
// control plane is resumed (~20 ms at the LAPIC's ~100 Hz — a worst-case HTTP
// latency of one budget while Ring-3 work is runnable). The Ring-3 world's
// SHARE of the CPU is not set here: the pseudo-process is an ordinary
// PARTITION_SYSTEM member, so the existing per-partition CPU weights
// (SYS_SLS_PARTITION_CPU_WEIGHT_SET) tune it, as the roadmap requires.
#define PROC_CONTROL_PLANE_BUDGET_TICKS 2u

// Give the CPU to the next runnable Ring-3 process for up to `budget_ticks`
// timer ticks, then return here. Returns immediately when the unified boot
// is not active or nothing Ring-3 is runnable. MUST be called from the
// kernel's foreground loops only (never from an IRQ, a cap lock, or a park
// path): the switch abandons this kernel stack until the budget expires.
void kernel_yield_to_ring3(uint32_t budget_ticks);

// Timer-tick hook (timer_irq_handler, BSP, before schedule_ring3 in the
// same ISR — exactly where cap_park_deadline_tick sits): once a parked
// control plane's yield budget has expired, mark it runnable so the very
// next schedule_ring3 picks it. Pure proc_table state flip, no locks.
void proc_control_plane_tick(void);

// Called from isr32_stub when a Ring-3 timer interrupt fires.
// Saves the current Ring-3 process context from the interrupt stack,
// selects the next Ring-3 process (or the same if only one), writes its
// context back to the interrupt stack, and returns the interrupt RSP
// (unchanged — the interrupt stack is the arena for all context frames).
uint64_t schedule_ring3(uint64_t ctx_rsp);

// Low-level: save kernel RSP/CR3, enter user space via sysretq.
// Returns after process_exit() restores the kernel continuation.
void kernel_enter_ring3(uint64_t* rsp_save, uint64_t* cr3_save,
                         uint64_t cr3, uint64_t rip, uint64_t rsp);

// kernel_enter_ring3() variant for the boot-time init sidecar: enters
// Ring-3 via sysretq with rdi = the child's Boot Info Block VIRTUAL
// address (the sidecar crt0 contract) instead of zeroing rdi like the
// legacy entry. See process_enter.asm. Never returns while the sidecar
// runs; process_exit() restores the saved kernel continuation.
void kernel_enter_sidecar(uint64_t* rsp_save, uint64_t* cr3_save,
                          uint64_t cr3, uint64_t rip, uint64_t rsp,
                          uint64_t bib_vaddr);

// Low-level: enter user space via sysretq (does not return in kernel context)
void enter_user_process(uint64_t cr3, uint64_t rip, uint64_t rsp);

#endif /* PROCESS_H */
