#include "process.h"
#include "linux_abi.h"   /* increment 28: the signal bridge and linux_sig_deliver */
#include "linux_thread.h"
#include "linux_futex.h"
#include "object_catalog.h"
#include "kernel_io.h"
#include "loader.h"
#include "partition.h"
#include "frame_pool.h"
#include "timer.h"   /* Phase 5 deadlines: kernel_tick_counter in cap_park_deadline_tick */
#include "../arch/x86/gdt.h"
#include "../arch/x86/user_paging.h"
#include "../user/permissions.h"
#include "cap.h"   /* Seed Kernel Phase 1: strong cap_current_pid()/cap_proc_cr3() below */
#include "console_service.h"  /* deferred console drain (single-CPU park-wake cadence) */
#include "syscall_dispatch.h"   /* Seed Kernel Phase 1.5: do_syscall() from cap_recv_resume() */
#include "linux_abi.h"   /* E7 increment 2: PROC_PERSONALITY_* for proc_clear_resume_state() */
#include "entropy.h"     /* P1-E execve: AT_RANDOM for the second-stage stack */

/* In-file prototype: the definition lives far below, and P1-A's lease
 * retirement removed the declaration block it used to sit beside. */
struct ProcessDescriptor* process_find_current(void);
static void linux_park_return_frame(struct ProcessDescriptor* pd, uint64_t rax,
                                    uint64_t rip);
static int linux_vfork_wake_parent(uint32_t parent_pid, uint32_t child_pid,
                                   const char* why);

/* E7_SELFKILL: the gate's deferred-kill arm (`make x86-iso-e3 E7_SELFKILL=1`,
 * never a shipped build). The Makefile puts the define in AB_DEFS, so it is
 * part of the build-config stamp. */
#ifndef E7G_SELFKILL
#define E7G_SELFKILL 0
#endif

/* Seed Kernel Phase 1.5: the resume path iretq's into cap_recv_resume(),
 * which re-runs the parked recv and then jumps to the syscall stub's shared
 * return path (`.syscall_return` in arch/x86/syscall.asm, exported here). */
extern void syscall_return_path(void);

/* POSIX-Environments E1 (arch/x86/process_enter.asm):
 *  - kernel_yield_switch() saves the Ring-0 control plane's continuation into
 *    the pseudo-process descriptor, switches CR3 and iretqs into the next
 *    Ring-3 process's resume frame.
 *  - kernel_resume_control_plane() is the mirror (it is what the frame's rip
 *    points at when schedule_ring3/kernel_switch_next resume the control
 *    plane): it pops the six callee-saved registers kernel_yield_switch
 *    pushed and rets back into the yield call site. */
extern void kernel_yield_switch(uint64_t* rsp_save, uint64_t cr3,
                                const uint64_t* frame);
extern void kernel_resume_control_plane(void);

/* Defined beside the park capture lower in this file; clone needs the same
 * per-CPU entry scratch while the syscall is still in flight. */
static void proc_capture_entry_regs(struct CapParkCtx* ctx);

struct ProcessDescriptor proc_table[PROC_MAX];
uint32_t                 proc_count = 0;

static uint32_t next_pid = 100;   // PIDs start above the microkernel service PIDs

// Phase 12 (LPAR): per-partition scheduling cursor — see the definitions
// near pick_next_partition()/pick_next_process_in_partition() below for
// the full design note. Declared here (with proc_table/next_pid) rather
// than next to its user functions purely so process_init() below, which
// resets it, doesn't need a forward declaration.
static int g_last_index_in_partition[PARTITION_MAX];

// Multitenant Isolation Gap Analysis §5 item 8 / §7 item 8: per-partition
// CPU scheduling weight, 0 = unset/default (interpreted as weight 1) --
// see process.h's own header comment on partition_set_cpu_weight() for the
// full design note. BSS zero-init, same "0 is the safe do-nothing default"
// posture partition_frame_quota[] (frame_pool.c) already established.
static uint32_t partition_cpu_weight[PARTITION_MAX];

// How many MORE consecutive turns g_last_partition_scheduled is still
// entitled to before pick_next_partition() must rotate to the next
// candidate. 0 (its BSS-zero-init value) means "no remaining turns owed" --
// with every partition at the default weight of 1, this counter is set to
// (weight - 1) = 0 every time a partition is picked and therefore NEVER
// becomes nonzero, so the weighted branch below never fires and the
// original, unweighted round-robin sequence is reproduced exactly.
static uint32_t g_partition_turns_remaining;

// Effective weight for scheduling purposes: an explicit 0 (never configured,
// or explicitly reset) reads as the neutral default of 1, never 0 itself --
// a partition can never be starved to zero turns per sweep by weight alone.
static uint32_t effective_cpu_weight(uint32_t partition_id) {
    if (partition_id >= PARTITION_MAX) return 1;
    uint32_t w = partition_cpu_weight[partition_id];
    return w == 0 ? 1 : w;
}

// Virtual address at which user process code is mapped.
// Must be a canonical user-space address (bit 47 = 0, bits 63:48 = 0).
// x86-64 canonical user range: 0x0000000000000000 – 0x00007FFFFFFFFFFF.
// 0x0000400000000000 = 64 TiB, well within range and clear of SLS objects.
#define USER_PROC_CODE_BASE 0x0000400000000000ULL

// ─── String helpers ───────────────────────────────────────────────────────────
static size_t pr_strlen(const char* s) { size_t n=0; while(s[n]) n++; return n; }
static int    pr_streq(const char* a, const char* b) {
    while (*a && *b) { if (*a!=*b) return 0; a++; b++; }
    return *a == *b;
}
static void pr_strcpy(char* d, const char* s, size_t n) {
    size_t i; for (i=0; i<n-1&&s[i]; i++) d[i]=s[i]; d[i]='\0';
}

/* Seed Kernel Phase 1.5/Phase 2: clear every piece of per-process resume /
 * teardown bookkeeping a REUSED descriptor slot must not inherit. Called at
 * spawn init (a fresh process must never resume like its slot's previous
 * occupant — caught live: a partition destroy killed a SUSPENDED child that
 * was still marked resume_sysret after its send handoff; the next spawn
 * reused the slot, inherited the stale flag AND the old occupant's park_ctx,
 * and the "new" child iretq'd into cap_sysret_resume() and sysret'd to the
 * dead child's post-send continuation — exiting code 0 without ever running
 * its main), and at every teardown site (process_exit, process_kill, the
 * deferred schedule_ring3 path) so a killed process cannot leave stale state
 * behind for the next occupant. NOT cleared anywhere a live process needs
 * it: schedule_ring3()/kernel_switch_next() set and consume these flags
 * between a park and its resume. */
static void proc_clear_resume_state(struct ProcessDescriptor* pd) {
    uint64_t* pc = (uint64_t*)&pd->park_ctx;
    for (int i = 0; i < (int)(sizeof(pd->park_ctx) / sizeof(uint64_t)); i++)
        pc[i] = 0;
    pd->park_req       = 0;
    pd->park_syscall   = 0;
    pd->vfork_parent_pid = 0;
    pd->waiting_chan   = CAP_NONE;
    pd->waiting_nchans = 0;
    pd->waiting_deadline = 0;
    pd->has_ring3_ctx  = 0;
    pd->resume_kernel  = 0;
    pd->resume_sysret  = 0;
    pd->handoff_target = NULL;
    pd->pending_teardown = 0;
    pd->resume_control = 0;   /* E1: the control plane's own resume shape */
    pd->yield_deadline = 0;
    /* E7 (increment 2): a reused slot must not inherit a personality. The
     * consequence of getting this wrong is not a wrong return value — it is
     * the next occupant's SLS syscall being read through the LINUX branch
     * (or vice versa) because the slot remembered who lived there before.
     * Spawn paths that want LINUX stamp it after this, inside the same
     * create call (cap_create_sidecar_in_personality), so no window exists
     * where a schedulable task carries the wrong personality. */
    pd->personality = PROC_PERSONALITY_SLS;
    /* P1-A: the forward-pair identity is per-thread and never inherited. A
     * reused slot that kept `linux_pair_owned` would forward a new thread's
     * syscalls on its predecessor's channel — the predecessor's pid is gone,
     * so the pair would answer nothing and the thread would hang instead of
     * failing. */
    pd->linux_pair_owned = 0;
    pd->linux_ch_w = CAP_NONE;
    pd->linux_ch_r = CAP_NONE;
    /* E7 increment 21: the restore's hold is per-boot spawn state, like the
     * personality — a reused slot must never stay shielded from the
     * scheduler because its predecessor was held for a pour. The gate
     * stop's three fields are the same shape: a reused slot that inherited
     * 'gate_profile' would stop some other tenant's read, and one that
     * inherited 'gate_stopped' would be captured in a form it never was. */
    pd->restore_held = 0;
    pd->gate_profile      = 0;
    pd->gate_read_pending = 0;
    pd->gate_stopped      = 0;
    pd->gate_bytes        = 0;
    /* E7 increment 22: a reused slot must not inherit a gate tooth either —
     * a stale one would break the next occupant's next read. */
    pd->tooth             = 0;
    /* E7 §5.3: the same rule for TLS as for personality — a reused slot's
     * stale fs_base would point the next occupant's %fs at someone else's
     * address space the instant the switch-in wrote it to the MSR. The
     * staged-forward state clears here too: an unanswered stage must not
     * survive into a slot whose pid it never belonged to. */
    pd->fs_base = 0;
    pd->fs_base_stage = 0;
    pd->fs_stage_valid = 0;
    /* E7 TG-1 I5: the exit glue's words are per-thread state of the same
     * shape — a reused slot that kept them would clear a stranger's TID word
     * (and wake its joiner) or walk a robust list it never registered. */
    pd->linux_clear_tid  = 0;
    pd->linux_robust_list = 0;
    /* E7 increment 31: the fault path's own state is per-thread in the same
     * way — a reused slot that kept the act copy would run its predecessor's
     * SIGNAL HANDLER on its own fault, and a stale mask or cr2 would silently
     * block a delivery or name an address this occupant never touched. */
    pd->linux_sig_mask   = 0;
    pd->linux_sig_active = 0;
    pd->linux_sig_frame_rsp   = 0;
    pd->linux_sig_fault_active = 0;
    /* E7 increment 34: a reveal probe's stage is per-forward, not per-thread
     * state that may survive a slot's reuse — a stale one would commit a
     * stranger's mask at the next 14's reply. */
    pd->linux_sig_mask_stage_valid = 0;
    pd->linux_sig_mask_stage_probe = 0;
    pd->linux_sig_mask_stage_old   = 0;
    pd->linux_sig_mask_stage_new   = 0;
    pd->linux_sig_mask_stage_dst   = 0;
    pd->linux_cr2        = 0;
    for (unsigned fi = 0; fi < LINUX_FAULT_SIG_COUNT; fi++) {
        pd->linux_fault_act[fi].handler  = 0;
        pd->linux_fault_act[fi].flags    = 0;
        pd->linux_fault_act[fi].mask     = 0;
        pd->linux_fault_act[fi].restorer = 0;
    }
    /* E7 TG-1 I1: the shared span/cursors are the GROUP's (linux_thread.h);
     * this per-descriptor clear no longer touches them. linux_group_create()
     * stamps a fresh group, linux_group_destroy() zeroes its cursors, and the
     * identity fields are cleared by linux_group_clear_identity() at teardown
     * — after the group's one cap/page teardown, never here, because a live
     * group must stay resolvable until its resources are released. The one
     * per-thread value the resume path owns is the futex result. */
    pd->sysret_result = 0;
    /* Q2: the gate stack's measurement identity clears with the span for the
     * same reason — a reused slot must not scan (or report) its predecessor's
     * freed frames, and the poison count is what says whether a measurement
     * was ever armed for THIS occupant. */
    pd->linux_stack_base = 0;
    pd->linux_stack_phys = 0;
    pd->linux_stack_pages = 0;
    pd->linux_stack_poison = 0;
    pd->mem_stage_num = 0;
    pd->mem_stage_a0 = 0;
    pd->mem_stage_a1 = 0;
    pd->mem_stage_a2 = 0;
    pd->mem_stage_a3 = 0;
    pd->mem_stage_valid = 0;
    pd->mmap_file_kaddr = 0;
    pd->mmap_file_len = 0;
    pd->mmap_file_valid = 0;
    /* E7 increment 12 (§10.13's step 3): the reply payload's staged
     * destination clears here for the same reason as every other stage —
     * an unanswered copy-in destination must not survive into a slot whose
     * pid it never belonged to, or a later reply payload would be written
     * into the REUSED slot's successor's address space (the four-place
     * lifecycle the staged-destination contract names).
     */
    pd->reply_stage_num = 0;
    pd->reply_stage_va = 0;
    pd->reply_stage_len = 0;
    pd->reply_stage_valid = 0;
    /* E7 step 4 (the file class): the stage's KIND and child-side clamp
     * clear with the rest of the stage, and the getdents64 cursor dies
     * with the slot — a successor task starts no listing its predecessor
     * began (one cursor per slot, reset where every other piece of
     * per-task state resets). */
    pd->reply_stage_kind = 0;
    pd->reply_stage_aux = 0;
    /* M1: the network reply's secondary destinations die with the slot
     * for the same reason — a reused descriptor must never aim a
     * successor's accept/recvfrom payload at its predecessor's pages.
     * (The getdents64 cursor is the group's now — linux_group_reset.) */
    pd->reply_stage_va2 = 0;
    pd->reply_stage_len2 = 0;
    pd->reply_stage_va3 = 0;
    pd->exec_path_va = 0;
    pd->exec_argv_va = 0;
    pd->exec_envp_va = 0;
    pd->exec_stage_valid = 0;
}

/* E7 (increment 2): read this CPU's captured Linux argument registers.
 * The idiom is proc_park_capture's own (process.c's %%gs reads): the asm
 * stub wrote these to the per-CPU sibling block at [gs:0x50..0x80) before
 * any call — the entry frame on the syscall stack is NOT safe to read
 * late (the -O2 call chain reuses it; the live failure that produced
 * syscall_regs is recorded in arch/x86/user_paging.h). Kernel context
 * (no syscall in flight) still reads whatever the last trap left; the
 * caller gates on the CURRENT PROCESS's personality, which is only
 * LINUX inside a Linux task's own trap, so the values always describe
 * the syscall being described. */
int proc_read_linux_args(uint64_t out[6]) {
    if (!out) return 0;
    __asm__ volatile("movq %%gs:0x50, %0\n\t"
                     "movq %%gs:0x58, %1\n\t"
                     "movq %%gs:0x60, %2\n\t"
                     "movq %%gs:0x68, %3\n\t"
                     "movq %%gs:0x70, %4\n\t"
                     "movq %%gs:0x78, %5\n\t"
                     : "=r"(out[0]), "=r"(out[1]), "=r"(out[2]),
                       "=r"(out[3]), "=r"(out[4]), "=r"(out[5])
                     :
                     : "memory");
    return 1;
}

/* E7 TG-1 I2: the user RIP the current syscall must return to. syscall_entry
 * saved RCX at [gs:0x18] before any call (the stack copy is not safe late —
 * see proc_capture_entry_regs). The clone child starts there with rax=0, so
 * the Go wrapper's post-syscall instruction is its first instruction. */
int proc_read_linux_return_rip(uint64_t* out) {
    if (!out) return 0;
    __asm__ volatile("movq %%gs:0x18, %0" : "=r"(*out) : : "memory");
    return 1;
}

/* E7 increment 35: the user RSP the current syscall was made with. [gs:0] is
 * per_cpu_data.user_rsp, stored at syscall entry (proc_capture_entry_regs
 * reads the same word; it survives until the return, which is why a park can
 * capture it this late). The abandoned-frame check needs it: where the task's
 * stack is NOW is what says whether it is still inside the frame its handler
 * was entered for. */
uint64_t proc_read_user_rsp(void) {
    uint64_t rsp = 0;
    __asm__ volatile("movq %%gs:0, %0" : "=r"(rsp) : : "memory");
    return rsp;
}

// ─── process_init ─────────────────────────────────────────────────────────────
void process_init(void) {
    for (int i = 0; i < PROC_MAX; i++) proc_table[i].active = 0;
    /* E7 TG-1 I1: every descriptor starts group-less; the Linux create
     * stamps the identity and index onto the group it makes. */
    linux_groups_init();
    /* E7 TG-1 I3: no futex waiter survives a machine init. */
    linux_futex_init();
    // Phase 12: -1 = "never scheduled from this partition yet" for every
    // partition's round-robin cursor (BSS zero-init would give 0, a real
    // proc_table[] index, not a sentinel — must be set explicitly).
    for (int i = 0; i < PARTITION_MAX; i++) g_last_index_in_partition[i] = -1;
    kernel_serial_print("[PROC] Ring-3 process manager initialised.\n");
}

// ─── alloc_pid ───────────────────────────────────────────────────────────────
// Every PID and Linux TID comes from the same `next_pid` sequence. A sidecar
// respawn therefore cannot hand a live process a number that a later clone
// will reuse as a TID: cap_table_index() resolves a pid through
// proc_group_cap_owner(), so two live descriptors with one pid would make the
// sidecar's capability lookups run against the Linux thread's group table
// (the single-vCPU watchdog-respawn nettest failure).
//
// The active-descriptor check is defence in depth: `next_pid` is monotonic, but
// a slot can still hold a pid from a path that did not allocate through here,
// and returning it would recreate the collision.
static int pid_is_live(uint32_t pid) {
    for (int i = 0; i < PROC_MAX; i++) {
        if (proc_table[i].active && proc_table[i].pid == pid) return 1;
    }
    return 0;
}

uint32_t alloc_pid(void) {
    uint32_t pid;
    do {
        pid = next_pid++;
    } while (pid < 100 || pid_is_live(pid));
    return pid;
}

// ─── nested_ring3_prep ───────────────────────────────────────────────────────
// Seed Kernel Phase 1 (two-party): called immediately before
// kernel_enter_ring3() when the spawner is a live Ring-3 process — i.e. the
// spawn happens from INSIDE a syscall. A nested spawn breaks four invariants
// that a kernel-context spawn (HTTP/shell) never hits; this prep (and the
// symmetric tail of process_exit()) repair them:
//
//   1. GS state at entry. The parent's syscall entry did swapgs, so
//      GS_BASE == &per_cpu_data[0] here. The child must enter Ring-3 with
//      GS_BASE == 0 (the user view) so ITS first syscall entry swapgs lands
//      back on per_cpu_data — otherwise it swapgs's the WRONG direction,
//      `mov rsp,[gs:8]` reads physical address 0x8, and the child triple-
//      faults (verified live: PID 102 'cap_peer' died before its first
//      sls_puts). We swapgs once, before sysret.
//
//   2. Syscall-stack isolation. syscall_entry_stub always pushes onto
//      [gs:8] (per_cpu_data.kernel_rsp). If the CHILD's syscalls pushed onto
//      the shared fixed stack they would overwrite the PARENT's live syscall
//      frame — and the fixed stack sits directly above proc_table in .bss,
//      so frames growing past its bottom would smash kernel state (verified
//      live: proc_table[0].pid became 0x63000000). Each process therefore
//      gets a DEDICATED syscall stack (see syscall_stack_top); we point
//      [gs:8] at it before entering Ring-3.
//
//   3. The parent is BLOCKED while the child runs: it must not be
//      schedulable (schedule_ring3 would switch to its empty ring3_ctx on a
//      timer tick) nor resolve as the current process for cap_current_pid()/
//      process_find_current(). PROC_BLOCKED is excluded by the same
//      exact-value checks that exclude PROC_HELD.
//
//   4. [gs:0] (per_cpu_data.user_rsp) holds the PARENT's user RSP from its
//      syscall entry; the child's syscall entries will overwrite it. We
//      capture it into the child descriptor so process_exit() can restore it
//      before the parent's .syscall_return does `mov rsp,[gs:0]`.
//
// Runs with GS_BASE == &per_cpu_data[0] (inside the syscall).
static void nested_ring3_prep(struct ProcessDescriptor* spawner,
                              struct ProcessDescriptor* child) {
    spawner->state = PROC_BLOCKED;

    __asm__ volatile("movq %%gs:0, %0" : "=r"(child->parent_user_rsp)
                     : : "memory");

    __asm__ volatile("movq %0, %%gs:8" : : "r"(child->syscall_stack_top)
                     : "memory");

    __asm__ volatile("swapgs" : : : "memory");
}

// ─── process_create ───────────────────────────────────────────────────────────
// ─── alloc_proc_syscall_stack ─────────────────────────────────────────────────
// The per-process kernel syscall stack: PROC_SYSCALL_STACK_PAGES contiguous
// frames (16 KiB). Historical
// bug (fixed live, Phase 1.5 immediate wake): the per-process stack replaced
// the fixed 8 KiB boot stack but was allocated as a SINGLE frame while still
// addressed as 8192 bytes — syscall_stack_top = frame + 8192 - 8 — so the top
// 4 KiB of every process's syscall stack lived in an UNALLOCATED frame that
// the frame pool handed to other subsystems (page tables, binaries, later
// processes). The allocator's WITHHELD net caught only the pops that hit the
// live stack; the rest were silently reused — the overlap child's address
// space was destroyed mid-run when its syscall-stack upper half (or a frame
// near it) was handed out for the parent's mapping.
//
// The pair comes from the CONTIGUOUS allocator, not from two single-frame
// allocations. The old form assumed "alloc_raw_frame() is first-fit ASCENDING
// and the kernel is single-threaded, so two consecutive allocs are adjacent",
// which is not a property of the pool: it holds only while the LOWEST free
// run is at least two frames long. Wedge a single free frame between reserved
// memory below and allocated memory above and the assumption fails outright.
// Measured live on the unified boot (POSIX-Environments E5, the recycle boot
// check): the lowest free frame was 0x0e1ff000, with the 64 MiB capability
// arena and the tenant's 1344-frame region immediately above it, so the two
// calls returned 0x0e1ff000 and 0x12740000 — 17728 frames apart — and the
// one retry could not help because the geometry was identical. Every
// environment create in that boot died with "[SIDECAR] create: syscall stack
// allocation failed", the E4 boot check with it; it is not deterministic
// across tree revisions either, because anything that changes a sidecar
// binary's size moves the initrd GRUB loads, which moves the boundary of the
// reserved range, which moves the lowest free frame. A contiguous request has
// no such dependency: the allocator finds ANY adjacent pair, checks and
// charges the whole run in one step, and cannot half-allocate. Returns the
// stack TOP, or 0.
uint64_t alloc_proc_syscall_stack(uint32_t partition_id) {
    uint64_t base = allocate_contiguous_frames_for_partition(
        partition_id, PROC_SYSCALL_STACK_PAGES, 1);
    if (!base) return 0;
    return base + PROC_SYSCALL_STACK_BYTES - 8;
}

uint32_t process_create(struct ProcCreateRequest* req) {
    if (!req) return 0;

    // 1. Look up the SERVICE_PROCESS object in the SLS catalog
    struct SLSObjectEntry* obj = 0;
    uint32_t               obj_idx = 0;
    for (uint32_t i = 0; i < object_catalog_count; i++) {
        if (!object_catalog[i].active) continue;
        if (object_catalog[i].type != OBJ_TYPE_SERVICE_PROCESS) continue;
        if (pr_streq(object_catalog[i].name, req->object_name)) {
            obj     = &object_catalog[i];
            obj_idx = i;
            break;
        }
    }
    if (!obj) {
        kernel_serial_printf("[PROC] create: SERVICE_PROCESS '%s' not found.\n",
                             req->object_name);
        return 0;
    }

    // Phase 9 (LPAR): authority-checked spawn. Process spawning never went
    // through the Phase 6/7 authority model at all before this — a real,
    // pre-existing gap, not a regression. catalog_check_access() folds in
    // Phase 8's partition boundary automatically (it's the outermost check
    // inside that function), so this one call closes both gaps at once:
    // a uid outside this object's partition, or one without EXECUTE
    // permission on it, is now denied instead of always succeeding.
    if (!catalog_check_access(req->owner_uid, req->object_name, PERM_EXECUTE)) {
        kernel_serial_printf(
            "[PROC] create: uid %u denied execute access to '%s'.\n",
            req->owner_uid, req->object_name);
        return 0;
    }

    // Phase 13 (LPAR): resolved once, up front, so it can be used both for
    // the quota-checked frame allocations below and the descriptor's
    // partition_id field at step 6 — avoids a second partition_get_for_uid()
    // lookup and guarantees both uses agree.
    uint32_t spawn_partition_id = partition_get_for_uid(req->owner_uid);

    // 2. Find a free process slot
    struct ProcessDescriptor* pd = 0;
    for (int i = 0; i < PROC_MAX; i++) {
        if (!proc_table[i].active) { pd = &proc_table[i]; break; }
    }
    if (!pd) {
        kernel_serial_print("[PROC] create: process table full.\n");
        return 0;
    }

    // 3. Clone the kernel page table (upper half only) for this process
    uint64_t new_cr3 = user_clone_page_table();
    if (!new_cr3) {
        kernel_serial_print("[PROC] create: page table clone failed.\n");
        return 0;
    }

    uint64_t* pml4 = (uint64_t*)(uintptr_t)new_cr3;

    // 4. Load the binary (ELF64 or flat) into the process page table.
    //    If no binary is registered yet, map empty execute pages (allows
    //    a later 'upload' + 'load' to populate the frames).
    uint64_t entry_rip = loader_load_into_process(
                             req->object_name, obj->base_vaddr, pml4,
                             spawn_partition_id);

    if (!entry_rip) {
        // No binary: fall back to empty executable pages so the descriptor
        // is created; the process can be reloaded once a binary is uploaded.
        kernel_serial_printf(
            "[PROC] '%s': no binary loaded — process created with empty pages.\n",
            req->object_name);
        for (uint32_t p = 0; p < obj->size_pages; p++) {
            // Phase 13 (LPAR): quota-checked — an unbounded object size_pages
            // is exactly the kind of tenant-attributable, unboundedly-large
            // allocation this phase's quota exists to cap.
            void* frame = allocate_physical_ram_frame_for_partition(spawn_partition_id);
            if (!frame) break;
            user_map_page(pml4, obj->base_vaddr + (uint64_t)p * 4096,
                          (uint64_t)(uintptr_t)frame,
                          USER_PTE_PRESENT | USER_PTE_USER | USER_PTE_EXEC);
        }
        entry_rip = obj->base_vaddr;
    }

    // 5. Allocate and map a user-space stack
    uint64_t stack_vaddr = obj->base_vaddr + (uint64_t)obj->size_pages * 4096 + 4096;
    for (uint32_t p = 0; p < PROC_USER_STACK_PAGES; p++) {
        // Phase 13 (LPAR): quota-checked, same rationale as above.
        void* frame = allocate_physical_ram_frame_for_partition(spawn_partition_id);
        if (!frame) break;
        user_map_page(pml4, stack_vaddr + p * 4096,
                      (uint64_t)(uintptr_t)frame,
                      USER_PTE_PRESENT | USER_PTE_USER | USER_PTE_WRITE);
    }
    uint64_t user_rsp = stack_vaddr + PROC_USER_STACK_PAGES * 4096 - 16;

    // 6. Populate the descriptor
    struct ProcessDescriptor* spawner = process_find_current();
    pd->pid             = alloc_pid();
    pr_strcpy(pd->name, req->object_name, PROC_NAME_LEN);
    pd->object_id       = obj->object_id;
    pd->cr3             = new_cr3;
    pd->user_rip        = entry_rip;
    pd->user_rsp        = user_rsp;
    pd->user_stack_vaddr = stack_vaddr;
    pd->owner_uid       = req->owner_uid;
    pd->parent_pid      = spawner ? spawner->pid : 0;   // Phase 1 two-party
    pd->partition_id    = spawn_partition_id;   // Phase 9, resolved once at Phase 13
    pd->state           = PROC_RUNNING;
    pd->priority        = PROC_PRIO_NORMAL;     // Phase 4 (Navigator-Parity): default tier
    pd->active          = 1;
    pd->pending_teardown = 0;   // Phase 2: a reused slot must not inherit a stale flag
    pd->is_control_plane  = 0;  // E1: a real process is never the control plane
    pd->resume_control    = 0;  //      (a reused slot must not inherit either)
    pd->yield_deadline    = 0;
    pd->sidecar_authority = 0;  // E2: an HTTP/shell-spawned program is never a
                                // sidecar creator; a reused slot must not inherit it
    pd->waiting_chan    = CAP_NONE;  // Phase 1.5: not parked on any channel

    // Seed Kernel Phase 1 (two-party): a DEDICATED 16 KiB kernel syscall stack
    // (PROC_SYSCALL_STACK_PAGES contiguous frames — see alloc_proc_syscall_stack; a single frame
    // addressed as 8 KiB left the top half in an unallocated frame the pool
    // handed out, corrupting live syscall stacks). The shared fixed stack
    // sits directly above proc_table in .bss, so a nested spawn's child
    // frames must not grow into it. Physical frames are identity-mapped, so
    // the frame address IS the stack address.
    uint64_t sstop = alloc_proc_syscall_stack(spawn_partition_id);
    if (!sstop) {
        kernel_serial_print("[PROC] create: syscall stack allocation failed.\n");
        return 0;
    }
    pd->syscall_stack_top = sstop;

    proc_count++;

    kernel_serial_printf(
        "[PROC] Spawned PID %u: '%s'  RIP=0x%016lx  RSP=0x%016lx  CR3=0x%016lx\n",
        pd->pid, pd->name, pd->user_rip, pd->user_rsp, pd->cr3);
    (void)obj_idx;
    (void)pr_strlen;

    // 7. Enter Ring-3, saving the kernel continuation so process_exit() can
    //    return here cleanly. Nested spawn (parent is a Ring-3 process)
    //    needs the GS/stack/state prep first — see nested_ring3_prep().
    //    Phase 1.5: point [gs:8] at THIS process's dedicated syscall stack
    //    before the first sysret (the direct per_cpu_data write covers
    //    kernel-context spawns; nested_ring3_prep sets it via GS for the
    //    nested case — same value, redundant but harmless).
    per_cpu_data[0].kernel_rsp = pd->syscall_stack_top;
    if (spawner) nested_ring3_prep(spawner, pd);
    tss_set_rsp0(pd->syscall_stack_top);
    kernel_enter_ring3(&pd->kernel_rsp, &pd->kernel_cr3,
                       pd->cr3, pd->user_rip, pd->user_rsp);

    // Resumes here after SYS_SLS_EXIT
    kernel_serial_printf("[PROC] PID %u '%s' returned to kernel.\n",
                         pd->pid, pd->name);
    return pd->pid;
}

// ─── program_spawn_common ───────────────────────────────────────────────────
// Spawn a Ring-3 process from an OBJ_TYPE_PROGRAM catalog object.
//
// Design notes:
//   - OBJ_TYPE_PROGRAM is the SLS-native executable concept: the type tag in
//     the catalog IS the execute permission. No filesystem, no chmod +x.
//   - The binary image was uploaded via SYS_SLS_UPLOAD_BINARY and lives in the
//     ServiceBinary store keyed by object name, exactly as SERVICE_PROCESS.
//   - Page-table mapping reuses loader_load_into_process() which handles both
//     ELF64 and flat binaries. NX bits are set per ELF segment flags.
//   - User stack is placed immediately above the object's virtual range, with
//     a one-page guard gap, identical to the SERVICE_PROCESS layout.
//
// `async` selects the entry mode (Seed Kernel Phase 1.5):
//   - async=0 (program_spawn): synchronous — kernel_enter_ring3() blocks until
//     the child exits (one process runs at a time).
//   - async=1 (program_spawn_nb): the child gets a SYNTHETIC ring3_ctx and is
//     marked runnable; the spawn returns to the caller immediately and the
//     scheduler iretq's into the child. Two processes can then be LIVE at
//     once, genuinely overlapping on timer ticks / kernel park switches.
static uint32_t program_spawn_common(const char* object_name, uint32_t owner_uid,
                                     int async) {
    if (!object_name) return 0;

    // 1. Look up the OBJ_TYPE_PROGRAM object
    struct SLSObjectEntry* obj = 0;
    for (uint32_t i = 0; i < object_catalog_count; i++) {
        if (!object_catalog[i].active) continue;
        if (object_catalog[i].type != OBJ_TYPE_PROGRAM) continue;
        if (pr_streq(object_catalog[i].name, object_name)) {
            obj = &object_catalog[i];
            break;
        }
    }
    if (!obj) {
        kernel_serial_printf(
            "[PROC] program_spawn: OBJ_TYPE_PROGRAM '%s' not found in catalog.\n",
            object_name);
        return 0;
    }

    // Phase 9 (LPAR): authority-checked spawn — same gate and rationale as
    // process_create() above; folds in Phase 8's partition boundary too.
    if (!catalog_check_access(owner_uid, object_name, PERM_EXECUTE)) {
        kernel_serial_printf(
            "[PROC] program_spawn: uid %u denied execute access to '%s'.\n",
            owner_uid, object_name);
        return 0;
    }

    // Phase 13 (LPAR): resolved once, same rationale as process_create().
    uint32_t spawn_partition_id = partition_get_for_uid(owner_uid);

    // 2. Find a free process slot
    struct ProcessDescriptor* pd = 0;
    for (int i = 0; i < PROC_MAX; i++) {
        if (!proc_table[i].active) { pd = &proc_table[i]; break; }
    }
    if (!pd) {
        kernel_serial_print("[PROC] program_spawn: process table full.\n");
        return 0;
    }

    // 3. Clone the kernel page table (upper half only) — fresh address space
    uint64_t new_cr3 = user_clone_page_table();
    if (!new_cr3) {
        kernel_serial_print("[PROC] program_spawn: page table clone failed.\n");
        return 0;
    }
    uint64_t* pml4 = (uint64_t*)(uintptr_t)new_cr3;

    // 4. Map the program binary into the new address space.
    //    loader_load_into_process() handles ELF64 (per-segment NX/RW flags)
    //    and flat binaries (mapped executable at obj->base_vaddr).
    //    OBJ_TYPE_PROGRAM pages get NX cleared only for executable segments —
    //    data/BSS segments keep NX set, enforcing W^X at the page level.
    uint64_t entry_rip = loader_load_into_process(
                             object_name, USER_PROC_CODE_BASE, pml4,
                             spawn_partition_id);
    if (!entry_rip) {
        kernel_serial_printf(
            "[PROC] program_spawn: '%s' has no binary. "
            "Upload via SYS_SLS_UPLOAD_BINARY first.\n", object_name);
        return 0;   // refuse to spawn an empty PROGRAM object
    }

    // 5. Allocate and map a user-space stack (W, no-exec, user-accessible)
    //    Guard gap: leave one page between the text segment and the stack.
    uint64_t stack_base = USER_PROC_CODE_BASE
                        + (uint64_t)obj->size_pages * 4096
                        + 4096; /* guard page */
    for (uint32_t p = 0; p < PROC_USER_STACK_PAGES; p++) {
        // Phase 13 (LPAR): quota-checked, same rationale as process_create().
        void* frame = allocate_physical_ram_frame_for_partition(spawn_partition_id);
        if (!frame) break;
        user_map_page(pml4, stack_base + (uint64_t)p * 4096,
                      (uint64_t)(uintptr_t)frame,
                      USER_PTE_PRESENT | USER_PTE_USER
                      | USER_PTE_WRITE | USER_PTE_NOEXEC);
    }
    uint64_t user_rsp = stack_base + PROC_USER_STACK_PAGES * 4096 - 16;

    // 6. Populate the process descriptor
    struct ProcessDescriptor* spawner = process_find_current();
    pd->pid          = alloc_pid();
    pr_strcpy(pd->name, object_name, PROC_NAME_LEN);
    pd->object_id    = obj->object_id;
    pd->cr3          = new_cr3;
    pd->user_rip     = entry_rip;
    pd->user_rsp     = user_rsp;
    pd->user_stack_vaddr = stack_base;
    pd->owner_uid    = owner_uid;
    pd->parent_pid   = spawner ? spawner->pid : 0;   // Phase 1 two-party
    pd->partition_id = spawn_partition_id;   // Phase 9, resolved once at Phase 13
    pd->state        = PROC_RUNNING;
    pd->priority     = PROC_PRIO_NORMAL;     // Phase 4 (Navigator-Parity): default tier
    pd->active       = 1;
    pd->is_control_plane = 0;      // E1: nor is it the Ring-0 control plane
    pd->resume_control   = 0;
    pd->yield_deadline   = 0;
    pd->sidecar_authority = 0;     // E2: a spawned PROGRAM is never a sidecar
                                   // creator; a reused slot must not inherit it
    proc_clear_resume_state(pd);   // a reused slot must not inherit the
                                   // previous occupant's resume/teardown state
                                   // (has_ring3_ctx is re-set below for async)

    // Seed Kernel Phase 1 (two-party): a DEDICATED 16 KiB kernel syscall stack
    // (PROC_SYSCALL_STACK_PAGES contiguous frames — see alloc_proc_syscall_stack) — see
    // process_create() for why the shared fixed stack is unsafe for nesting.
    uint64_t sstop = alloc_proc_syscall_stack(spawn_partition_id);
    if (!sstop) {
        kernel_serial_print("[PROC] program_spawn: syscall stack allocation failed.\n");
        return 0;
    }
    pd->syscall_stack_top = sstop;

    proc_count++;

    kernel_serial_printf(
        "[PROC] program_spawn: PID %u '%s'  "
        "RIP=0x%016lx  RSP=0x%016lx  CR3=0x%016lx  SYSSTK=0x%016lx\n",
        pd->pid, pd->name, pd->user_rip, pd->user_rsp, pd->cr3,
        pd->syscall_stack_top);

    // 7. Enter Ring-3. Every process gets its OWN syscall stack wired into
    //    per_cpu_data[0].kernel_rsp BEFORE the first sysret, so [gs:8] is
    //    correct on its first syscall regardless of who spawned it
    //    (Phase 1.5: with several processes live, the fixed boot stack is
    //    never safe). nested_ring3_prep() also sets it, via GS, for the
    //    nested case — the direct write here covers kernel-context spawns.
    per_cpu_data[0].kernel_rsp = pd->syscall_stack_top;

    if (!async) {
        if (spawner) nested_ring3_prep(spawner, pd);
        tss_set_rsp0(pd->syscall_stack_top);
        kernel_enter_ring3(&pd->kernel_rsp, &pd->kernel_cr3,
                           pd->cr3, pd->user_rip, pd->user_rsp);

        // Resumes here after SYS_SLS_EXIT
        kernel_serial_printf("[PROC] PID %u '%s' returned to kernel.\n",
                             pd->pid, pd->name);
        return pd->pid;
    }

    // Async: craft a synthetic ring-3 context and hand the child to the
    // scheduler. The frame layout is exactly what isr32_stub pushes on a
    // timer preemption (15 GPRs, r15 first, then the iretq frame) — see
    // schedule_ring3()'s own comment. GPRs are zeroed (fresh entry, same
    // convention kernel_enter_ring3 uses); rip/cs/rflags/rsp/ss are the
    // user entry state. sysret-entered processes use CS=0x23, SS=0x1B.
    pd->state        = PROC_SUSPENDED;
    pd->has_ring3_ctx = 1;

    if (spawner) {
        /* Restore [gs:8] to the SPAWNER's own syscall stack. The write
         * above pointed it at the CHILD's stack; for a Ring-3 spawner this
         * is wrong — its NEXT syscall would run on the child's stack, and
         * cap_wait_chan()'s park capture (which reads the CURRENT process's
         * syscall_stack_top, the descriptor's field) would read the wrong
         * frame. Caught live: after the overlap parent's held spawn, its
         * chan_create/release/recv all ran on the child's stack, the recv
         * park captured garbage park_ctx (the stale spawn frame), and the
         * resume re-ran main() — while the child, resuming from its own
         * send, sysret'd to the PARENT's continuation and faulted. The
         * child gets [gs:8] repointed by every kernel_switch_next()/
         * schedule_ring3() that schedules it, so nothing is lost here. */
        per_cpu_data[0].kernel_rsp = spawner->syscall_stack_top;
    }
    {
        uint64_t* ctx = (uint64_t*)&pd->ring3_ctx;
        for (int i = 0; i < 15; i++) ctx[i] = 0;
        ctx[15] = entry_rip;
        ctx[16] = 0x23;      /* ring-3 code */
        ctx[17] = 0x202;     /* IF on */
        ctx[18] = user_rsp;
        ctx[19] = 0x1B;      /* ring-3 data */
    }
    kernel_serial_printf(
        "[PROC] PID %u '%s' queued (non-blocking spawn; runs on next schedule)\n",
        pd->pid, pd->name);
    return pd->pid;
}

// ─── program_spawn / program_spawn_nb ────────────────────────────────────────
// Synchronous (blocks until exit) and non-blocking (Phase 1.5) spawns.
uint32_t program_spawn(const char* object_name, uint32_t owner_uid) {
    return program_spawn_common(object_name, owner_uid, 0);
}

uint32_t program_spawn_nb(const char* object_name, uint32_t owner_uid) {
    return program_spawn_common(object_name, owner_uid, 1);
}

// Phase 1.5 (immediate wake, gated spawn): like program_spawn_nb, but the
// child is created in PROC_HELD — NOT schedulable — so the spawner can
// provision its resources (e.g. mint a channel's far-end caps into the
// child's table) before the child can run. The child starts only after the
// spawner calls process_release(pid) (SYS_SLS_PROC_RELEASE). This closes the
// spawn-then-provision race: without the gate, a timer tick between
// spawn_nb's return and the spawner's chan_create schedules the child
// first, its allocations shift the far-end cap slots, and the hardcoded
// send index hits an empty slot (caught live as a child EBADF cascade).
uint32_t program_spawn_nb_held(const char* object_name, uint32_t owner_uid) {
    uint32_t pid = program_spawn_common(object_name, owner_uid, 1);
    if (pid == 0) return 0;
    for (int i = 0; i < PROC_MAX; i++) {
        if (proc_table[i].active && proc_table[i].pid == pid) {
            proc_table[i].state = PROC_HELD;
            kernel_serial_printf(
                "[PROC] PID %u '%s' held — gate open on release\n",
                pid, proc_table[i].name);
            break;
        }
    }
    return pid;
}

// ─── proc_free_syscall_stack (Phase 2 teardown) ──────────────────────────────
// Returns the process's contiguous syscall-stack frames to the frame pool.
// Called AFTER the process has stopped using the stack: process_exit() invokes
// it inside the exit syscall, with execution about to switch to the kernel's /
// the parent's / the next process's stack — the freed frames are physically
// intact until that switch and nothing can reallocate them in between (single
// CPU, IF=0 inside the syscall), so this is safe even though the exit path
// itself is still running on them. The lower frame is recovered from
// syscall_stack_top (top = lower + PROC_SYSCALL_STACK_BYTES - 8, the
// alloc_proc_syscall_stack convention). Freeing uses frame_pool_frame_owner()
// so the partition that was charged at allocation is the one decremented. */
static void proc_free_syscall_stack(struct ProcessDescriptor* pd) {
    uint64_t top = pd->syscall_stack_top;
    if (top == 0) return;
    uint64_t lower = top - PROC_SYSCALL_STACK_BYTES + 8;
    for (uint64_t f = 0; f < PROC_SYSCALL_STACK_PAGES; f++) {
        uint64_t addr = lower + (uint64_t)f * 4096;
        /* No machine-owned guard here, deliberately: these frames came
         * from alloc_proc_syscall_stack(), i.e. from the pool allocator,
         * which never hands out a machine-owned kernel-image frame — and
         * the pool's frames now sit wherever the contiguous run was found,
         * on either side of the arena, so a watermark test would be both
         * wrong and pointless (caught live as leaked syscall stacks).
         * free_physical_ram_frame_for_partition() validates alignment,
         * range and the bitmap bit itself. */
        free_physical_ram_frame_for_partition((void*)(uintptr_t)addr,
                                              frame_pool_frame_owner(addr / 4096));
    }
    pd->syscall_stack_top = 0;
}

/* ─── E7 TG-1 I2: kernel-local clone (the Go thread shape) ─────────────────
 * Go's newosproc expects clone to create a schedulable peer in the SAME
 * address space, not a process: no page-table clone, no sidecar request, no
 * new LinuxTask row. The child is born SUSPENDED with a synthetic ring-3
 * context and a fresh 16 KiB syscall stack, joins the caller's group, and
 * returns the child's TID to the caller. Everything shared stays the
 * group's; only fs_base, the context, the stack and the trap state are the
 * child's own. Called with the caller's trap frame captured and interrupts
 * off (the syscall path); no other CPU can observe the half-built slot. */
/* ─── P1-E: execve, replace the calling image ────────────────────────────
 * The sidecar has read the path from its VFS and returned a compact ELF64
 * image. The caller's old address space is still live here, so argv/envp are
 * read from it first; then a fresh page table maps the image and a fresh
 * stack carries the argv/envp/auxv image. Only after every refusal is behind
 * us does the swap happen: the group's cr3 and spans move to the new table,
 * the CPU cr3 is loaded with it, and the old table is destroyed. The park
 * context is overwritten with the new entry/rsp and cap_resume_linux_sig
 * sysrets there with rax=0. Static buffers keep the syscall stack frame
 * small; the kernel handles one execve at a time on this single CPU. */
#define EXEC_MAX_VEC 16u
#define EXEC_STR_BYTES 1024u
static char g_exec_path[LINUX_PATH_CAP + 1];
static char g_exec_argbuf[EXEC_STR_BYTES];
static char g_exec_envbuf[EXEC_STR_BYTES];
static const char* g_exec_argv[EXEC_MAX_VEC + 1];
static const char* g_exec_envp[EXEC_MAX_VEC + 1];

static int exec_read_string(uint64_t cr3, uint64_t va, char* dst,
                            uint32_t cap, uint32_t* out_len) {
    uint32_t len = 0;
    int r = linux_path_measure(cr3, va, cap, &len);
    if (r != 0) return r;
    if (len == 0 || len > cap) return -LINUX_EFAULT;
    if (linux_user_copy_out((uint8_t*)dst, cr3, va, len) != 0)
        return -LINUX_EFAULT;
    dst[len - 1] = 0;
    if (out_len) *out_len = len;
    return 0;
}

static int exec_read_vec(uint64_t cr3, uint64_t vec_va, char* buf,
                         uint32_t buf_cap, const char** out) {
    uint32_t used = 0, n = 0;
    if (vec_va == 0) return -LINUX_EFAULT;
    while (n < EXEC_MAX_VEC) {
        uint64_t p = 0;
        uint32_t len = 0;
        int r;
        if (linux_user_copy_out((uint8_t*)&p, cr3, vec_va + (uint64_t)n * 8u,
                                8) != 0)
            return -LINUX_EFAULT;
        if (p == 0) break;
        if (buf_cap <= used + 1u) return -LINUX_E2BIG;
        r = exec_read_string(cr3, p, buf + used, buf_cap - used, &len);
        if (r != 0)
            return r == -LINUX_ENAMETOOLONG ? -LINUX_E2BIG : r;
        out[n] = buf + used;
        used += len;
        n++;
    }
    if (n == EXEC_MAX_VEC) {
        uint64_t p = 0;
        if (linux_user_copy_out((uint8_t*)&p, cr3,
                                vec_va + (uint64_t)n * 8u, 8) != 0)
            return -LINUX_EFAULT;
        if (p != 0) return -LINUX_E2BIG;
    }
    out[n] = 0;
    return 0;
}

int linux_exec_apply(struct ProcessDescriptor* pd, const uint8_t* blob,
                     uint32_t len) {
    struct LinuxThreadGroup* g;
    struct Elf64ExecImage img;
    struct LinuxInitStackParams sp;
    struct LinuxSigRegs entry;
    uint64_t old_cr3, new_cr3 = 0, stack_phys = 0, rsp = 0;
    int old_cr3_shared = 0;
    uint64_t old_heap_base, old_heap_limit, heap_size, stack_top;
    uint8_t rnd[LINUX_AT_RANDOM_BYTES];
    uint32_t i, plen = 0;
    int r;

    if (!pd || !blob || len < 64u || len > LINUX_EXEC_IMAGE_CAP)
        return -LINUX_EINVAL;
    if (pd->personality != PROC_PERSONALITY_LINUX || !pd->is_group_leader)
        return -LINUX_EINVAL;
    if (!pd->exec_stage_valid) return -LINUX_EINVAL;
    g = linux_group_of(pd);
    if (!g || g->exiting) return -LINUX_EINVAL;
    old_cr3 = pd->cr3;
    if (!old_cr3) return -LINUX_EINVAL;
    /* P1-E vfork: the child may be running on the parent's page table. The
     * parent keeps that root after the child execs, so only a root no other
     * live group uses is destroyed here. */
    old_cr3_shared = linux_group_cr3_shared_by_other(g, old_cr3);

    r = exec_read_string(old_cr3, pd->exec_path_va, g_exec_path,
                         LINUX_PATH_CAP + 1, &plen);
    if (r != 0) {
        kernel_serial_printf("[E7] execve read path err=%d va=0x%lx\n",
                             r, (unsigned long)pd->exec_path_va);
        return r;
    }
    r = exec_read_vec(old_cr3, pd->exec_argv_va, g_exec_argbuf,
                      EXEC_STR_BYTES, g_exec_argv);
    if (r != 0) {
        kernel_serial_printf("[E7] execve read argv err=%d va=0x%lx\n",
                             r, (unsigned long)pd->exec_argv_va);
        return r;
    }
    r = exec_read_vec(old_cr3, pd->exec_envp_va, g_exec_envbuf,
                      EXEC_STR_BYTES, g_exec_envp);
    if (r != 0) {
        kernel_serial_printf("[E7] execve read envp err=%d va=0x%lx\n",
                             r, (unsigned long)pd->exec_envp_va);
        return r;
    }

    new_cr3 = user_new_address_space(pd->partition_id);
    if (!new_cr3) return -LINUX_ENOMEM;
    for (i = 0; i < (uint32_t)sizeof(img); i++) ((uint8_t*)&img)[i] = 0;
    if (!elf64_map_image(blob, len, (uint64_t*)(uintptr_t)new_cr3,
                         pd->partition_id, &img)) {
        kernel_serial_printf("[E7] execve map refused len=%u\n",
                             (unsigned)len);
        user_destroy_page_table(new_cr3);
        return -LINUX_ENOEXEC;
    }

    stack_phys = allocate_contiguous_frames_for_partition(
        pd->partition_id, LINUX_EXEC_STACK_PAGES, 1);
    if (!stack_phys) {
        user_destroy_page_table(new_cr3);
        return -LINUX_ENOMEM;
    }
    for (i = 0; i < LINUX_EXEC_STACK_PAGES; i++) {
        user_map_page((uint64_t*)(uintptr_t)new_cr3,
                      LINUX_EXEC_STACK_BASE + (uint64_t)i * 4096u,
                      stack_phys + (uint64_t)i * 4096u,
                      USER_PTE_PRESENT | USER_PTE_USER | USER_PTE_WRITE |
                      USER_PTE_NOEXEC);
    }
    if (entropy_get(rnd, sizeof rnd) != ENTROPY_OK) {
        free_contiguous_frames_for_partition(stack_phys,
                                             LINUX_EXEC_STACK_PAGES,
                                             pd->partition_id);
        user_destroy_page_table(new_cr3);
        return -LINUX_ENOMEM;
    }
    for (i = 0; i < (uint32_t)sizeof(sp); i++) ((uint8_t*)&sp)[i] = 0;
    sp.entry_vaddr = img.main_entry;
    sp.phdr_vaddr  = img.main_phdr;
    sp.base_vaddr  = img.interp_base;
    sp.phent       = img.phent;
    sp.phnum       = img.phnum;
    sp.argv        = g_exec_argv;
    sp.envp        = g_exec_envp;
    sp.at_random   = rnd;
    sp.execfn      = g_exec_path;
    sp.region_vaddr = LINUX_EXEC_STACK_BASE;
    rsp = linux_initial_stack_build((uint8_t*)(uintptr_t)stack_phys,
                                    (size_t)LINUX_EXEC_STACK_PAGES * 4096u,
                                    &sp);
    if (rsp == 0) {
        free_contiguous_frames_for_partition(stack_phys,
                                             LINUX_EXEC_STACK_PAGES,
                                             pd->partition_id);
        user_destroy_page_table(new_cr3);
        return -LINUX_E2BIG;
    }

    old_heap_base  = linux_group_heap_base(pd);
    old_heap_limit = linux_group_heap_limit(pd);
    heap_size = old_heap_limit > old_heap_base
              ? old_heap_limit - old_heap_base : 0;
    stack_top = LINUX_EXEC_STACK_BASE +
                (uint64_t)LINUX_EXEC_STACK_PAGES * 4096u;
    linux_group_replace_address_space(pd, new_cr3, stack_top,
                                      stack_top + heap_size,
                                      img.load_lo, img.load_hi);
    pd->cr3 = new_cr3;
    pd->user_rip = img.entry;
    pd->user_rsp = rsp;
    pd->fs_base = 0;
    pd->fs_base_stage = 0;
    pd->fs_stage_valid = 0;
    pd->linux_clear_tid = 0;
    pd->linux_robust_list = 0;
    /* Linux keeps the signal mask and pending signals across exec; only
     * active handler state and caught fault dispositions clear. */
    pd->linux_sig_active = 0;
    pd->linux_sig_fault_active = 0;
    pd->linux_sig_frame_rsp = 0;
    linux_exec_clear_fault_acts(pd->linux_fault_act,
                                LINUX_FAULT_SIG_COUNT);
    pd->linux_cr2 = 0;
    pd->linux_stack_base = LINUX_EXEC_STACK_BASE;
    pd->linux_stack_phys = stack_phys;
    pd->linux_stack_pages = LINUX_EXEC_STACK_PAGES;
    pd->linux_stack_poison = 0;
    pd->exec_path_va = 0;
    pd->exec_argv_va = 0;
    pd->exec_envp_va = 0;
    pd->exec_stage_valid = 0;

    /* Load the new root BEFORE freeing the old one: the CPU must never run on
     * a freed page table. mov cr3 also flushes the non-global TLB entries. */
    {
        uint64_t new_root = new_cr3;
        __asm__ volatile("mov %0, %%cr3" : : "r"(new_root) : "memory");
    }
    if (!old_cr3_shared)
        user_destroy_page_table(old_cr3);

    /* Only now, after the kernel has accepted the image, tell the sidecar to
     * close CLOEXEC descriptors and reset signal state. A refusal earlier in
     * this function returns to the old task with its sidecar state intact. */
    if (k_linux_exec_commit(pd->pid, stack_top,
                            stack_top + heap_size) != 0)
        kernel_serial_printf("[E7] execve commit announce failed pid=%u\n",
                             pd->pid);

    for (i = 0; i < (uint32_t)sizeof(entry); i++) ((uint8_t*)&entry)[i] = 0;
    entry.eflags = 0x202;
    entry.r[LINUX_SIGREG_RIP] = img.entry;
    entry.r[LINUX_SIGREG_RSP] = rsp;
    entry.r[LINUX_SIGREG_RAX] = 0;
    if (linux_sig_park_install((uint64_t*)(void*)&pd->park_ctx,
                               LINUX_PARK_WORDS, &entry) != 0)
        return -LINUX_EPROTO;
    kernel_serial_printf(
        "[E7] execve: pid=%u entry=0x%lx rsp=0x%lx image=%u bytes\n",
        pd->pid, (unsigned long)img.entry, (unsigned long)rsp, len);
    /* P1-E vfork: a successful exec ends the parent's suspension. Log the
     * exec line first so the serial order is child exec, then parent wake. */
    if (pd->vfork_parent_pid != 0) {
        uint32_t vfp = pd->vfork_parent_pid;
        pd->vfork_parent_pid = 0;
        (void)linux_vfork_wake_parent(vfp, pd->pid, "exec");
    }
    cap_resume_linux_sig(pd);   /* noreturn: sysret at the new entry */
}

/* ─── P1-E: fork, the COW child ──────────────────────────────────────────
 * Linux's fork creates a new process with a copy of the caller's address
 * space, and the child returns from the same syscall with rax = 0. The
 * address space is cloned copy-on-write: only the child's page tables are
 * new, every present user leaf is shared, and each writable leaf is
 * write-protected in both address spaces with USER_PTE_COW until a store
 * faults and copies that one frame. The child gets its
 * own thread group (one process, one address space), its own cap table with
 * one forward pair to the same sidecar, and a distinct name registered with
 * that sidecar through k_linux_fork_announce so its fd table, signal state
 * and wait status have a per-process home. The parent's registers are
 * copied; only rax is zero, which is Linux's exact child return. */
static void fork_child_name(char* out, size_t outsz, const char* parent,
                            uint32_t pid) {
    char digits[12];
    int nd = 0;
    size_t i = 0;
    uint32_t p = pid;
    if (outsz < 2) { if (outsz) out[0] = 0; return; }
    while (p && nd < 10) { digits[nd++] = (char)('0' + (p % 10)); p /= 10; }
    if (nd == 0) digits[nd++] = '0';
    if (parent) {
        while (parent[i] && i + 1 + (size_t)nd < outsz && i < 40) {
            out[i] = parent[i];
            i++;
        }
    }
    if (i + 1 + (size_t)nd >= outsz) {
        size_t keep = outsz > (size_t)nd + 2 ? outsz - (size_t)nd - 2 : 0;
        i = keep;
    }
    out[i++] = '.';
    while (nd > 0) out[i++] = digits[--nd];
    out[i] = 0;
}

int linux_fork_process(struct ProcessDescriptor* parent,
                       uint64_t parent_rip, uint32_t vfork_parent_pid,
                       uint32_t* out_pid) {
    struct LinuxThreadGroup* pg;
    struct ProcessDescriptor* child = 0;
    uint64_t new_cr3 = 0;
    int share_cr3;
    uint64_t sstop = 0;
    uint64_t child_rsp;
    uint32_t peer = 0;
    uint16_t far_r = CAP_NONE, far_w = CAP_NONE;
    uint16_t near_r = CAP_NONE, near_w = CAP_NONE;
    struct CapParkCtx p;
    int r;

    if (!parent || !out_pid) return -LINUX_EINVAL;
    *out_pid = 0;
    if (parent->personality != PROC_PERSONALITY_LINUX) return -LINUX_EINVAL;
    pg = linux_group_of(parent);
    if (!pg || pg->exiting) return -LINUX_EINVAL;
    if (parent->cr3 != pg->cr3) return -LINUX_EINVAL;
    if (parent_rip == 0 || !linux_fs_addr_is_user_canonical(parent_rip))
        return -LINUX_EINVAL;
    if (cap_linux_peer(parent->tgid, &peer) != 0 || peer == 0)
        return -LINUX_EAGAIN;

    for (int i = 0; i < PROC_MAX; i++) {
        if (!proc_table[i].active) { child = &proc_table[i]; break; }
    }
    if (!child) return -LINUX_EAGAIN;

    sstop = alloc_proc_syscall_stack(parent->partition_id);
    if (!sstop) return -LINUX_EAGAIN;
    share_cr3 = (vfork_parent_pid != 0);
    if (share_cr3) {
        /* P1-E vfork: Linux shares the parent's mm until the child execs
         * or exits. The parent is parked, so the child runs on the same
         * page-table root and sees and changes the parent's memory. */
        new_cr3 = parent->cr3;
    } else if (user_fork_copy_address_space(parent->cr3, parent->partition_id,
                                            &new_cr3) != 0) {
        if (new_cr3) user_destroy_page_table(new_cr3);
        { struct ProcessDescriptor tmp; for (int i = 0; i < (int)sizeof(tmp); i++) ((uint8_t*)&tmp)[i] = 0; tmp.syscall_stack_top = sstop; proc_free_syscall_stack(&tmp); }
        return -LINUX_ENOMEM;
    }

    for (int i = 0; i < (int)sizeof(*child); i++) ((uint8_t*)child)[i] = 0;
    child->pid = alloc_pid();
    fork_child_name(child->name, sizeof(child->name), parent->name, child->pid);
    child->object_id = parent->object_id;
    child->cr3 = new_cr3;
    child->fs_base = parent->fs_base;
    child->user_rip = parent_rip;
    child->user_rsp = proc_read_user_rsp();
    child->owner_uid = parent->owner_uid;
    child->parent_pid = parent->tgid;
    child->vfork_parent_pid = vfork_parent_pid;
    child->partition_id = parent->partition_id;
    child->priority = parent->priority;
    child->personality = PROC_PERSONALITY_LINUX;
    child->syscall_stack_top = sstop;
    child->waiting_chan = CAP_NONE;
    child->group_index = LINUX_GROUP_NONE;

    proc_capture_entry_regs(&p);
    child_rsp = proc_read_user_rsp();
    child->ring3_ctx.r15 = p.r15;
    child->ring3_ctx.r14 = p.r14;
    child->ring3_ctx.r13 = p.r13;
    child->ring3_ctx.r12 = p.r12;
    child->ring3_ctx.r11 = p.r11;
    child->ring3_ctx.r10 = p.linux_args[3];
    child->ring3_ctx.r9  = p.linux_args[5];
    child->ring3_ctx.r8  = p.linux_args[4];
    child->ring3_ctx.rbp = p.rbp;
    child->ring3_ctx.rdi = p.linux_args[0];
    child->ring3_ctx.rsi = p.linux_args[1];
    child->ring3_ctx.rdx = p.linux_args[2];
    child->ring3_ctx.rcx = parent_rip;
    child->ring3_ctx.rbx = p.rbx;
    child->ring3_ctx.rax = 0;
    child->ring3_ctx.rip = parent_rip;
    child->ring3_ctx.cs = 0x23;
    child->ring3_ctx.rflags = 0x202;
    child->ring3_ctx.rsp = child_rsp;
    child->ring3_ctx.ss = 0x1B;
    /* Not runnable until the group and channel pair exist and the sidecar
     * has been told: proc_runnable() treats SUSPENDED+has_ring3_ctx as
     * runnable, so publishing that bit here lets an SMP vCPU schedule the
     * child out of linux_fork_process before cap_chan_create() has minted
     * its pair (measured live: syscall forward answered CAP_ERR_REVOKED). */
    child->has_ring3_ctx = 0;
    child->state = PROC_SUSPENDED;
    child->active = 1;
    proc_count++;

    if (linux_group_create(child) != 0) {
        child->active = 0;
        if (proc_count) proc_count--;
        proc_free_syscall_stack(child);
        if (!share_cr3) user_destroy_page_table(new_cr3);
        for (int i = 0; i < (int)sizeof(*child); i++) ((uint8_t*)child)[i] = 0;
        return -LINUX_EAGAIN;
    }
    linux_group_stamp_memory(child, linux_group_heap_base(parent),
                             linux_group_heap_limit(parent),
                             linux_group_image_lo(parent),
                             linux_group_image_hi(parent));
    linux_group_stamp_forward_peer(child, peer);

    r = cap_chan_create(peer, child->pid, &far_r, &far_w, &near_r, &near_w);
    if (r != 0) {
        /* linux_group_destroy() is the one teardown that frees the group's
         * cap table and address space; free the syscall stack separately. */
        struct LinuxThreadGroup* cg = linux_group_of(child);
        if (cg) linux_group_destroy(cg);
        linux_group_clear_identity(child);
        child->active = 0;
        if (proc_count) proc_count--;
        proc_free_syscall_stack(child);
        for (int i = 0; i < (int)sizeof(*child); i++) ((uint8_t*)child)[i] = 0;
        return -LINUX_EAGAIN;
    }
    child->linux_pair_owned = 0;
    child->linux_ch_w = CAP_NONE;
    child->linux_ch_r = CAP_NONE;

    if (k_linux_fork_announce(parent->tgid, child->pid, child->name,
                              far_r, far_w) != 0) {
        kernel_serial_printf(
            "[E7] fork: child %u created but the sidecar was not told "
            "(far_r=%u far_w=%u)\n", child->pid, (unsigned)far_r,
            (unsigned)far_w);
    } else {
        kernel_serial_printf(
            "[E7] fork: parent %u -> child %u '%s' rip=0x%lx rsp=0x%lx\n",
            parent->tgid, child->pid, child->name,
            (unsigned long)parent_rip, (unsigned long)child_rsp);
    }
    /* Setup is complete: the child may now be scheduled. */
    child->has_ring3_ctx = 1;
    *out_pid = child->pid;
    return child->pid ? 0 : -LINUX_EAGAIN;
}

int linux_clone_thread(struct ProcessDescriptor* parent,
                       const struct LinuxClonePlan* plan,
                       uint64_t parent_rip, uint32_t* out_tid) {
    if (!parent || !plan || !out_tid) return -LINUX_EINVAL;
    if (parent->personality != PROC_PERSONALITY_LINUX) return -LINUX_EINVAL;
    struct LinuxThreadGroup* g = linux_group_of(parent);
    if (!g || g->exiting) return -LINUX_EINVAL;
    if (parent->cr3 != g->cr3) return -LINUX_EINVAL;
    if (parent_rip == 0 || !linux_fs_addr_is_user_canonical(parent_rip))
        return -LINUX_EINVAL;
    if (g->live_threads >= LINUX_THREADS_MAX) return -LINUX_EAGAIN;

    /* Re-run the pure validator against the parent's LIVE base, not against
     * whatever a caller put in the plan: the TLS inherittance and the stack
     * bounds are security-relevant, so the create re-checks its own copy. */
    struct LinuxClonePlan check;
    if (linux_clone_plan(plan->flags, plan->child_stack, plan->tls,
                         plan->ctid, plan->parent_tid, parent->fs_base,
                         &check) != 0)
        return -LINUX_EINVAL;
    if (check.flags != plan->flags || check.fs_base != plan->fs_base ||
        check.ctid != plan->ctid || check.parent_tid != plan->parent_tid ||
        check.child_tid != plan->child_tid)
        return -LINUX_EINVAL;

    struct ProcessDescriptor* child = 0;
    for (int i = 0; i < PROC_MAX; i++) {
        if (!proc_table[i].active) { child = &proc_table[i]; break; }
    }
    if (!child) return -LINUX_EAGAIN;

    uint64_t sstop = alloc_proc_syscall_stack(parent->partition_id);
    if (!sstop) return -LINUX_EAGAIN;

    /* A reused slot must not inherit anything: this is a new thread, and
     * every field below is re-stamped explicitly rather than trusted. */
    for (int i = 0; i < (int)sizeof(*child); i++) ((uint8_t*)child)[i] = 0;
    /* Same allocator as every sidecar and SLS process: a Linux thread can
     * never reuse a live PID, because no allocator path advances a separate
     * sequence. */
    child->pid          = alloc_pid();
    pr_strcpy(child->name, parent->name, PROC_NAME_LEN);
    child->object_id    = parent->object_id;
    child->cr3          = g->cr3;          /* the group's one root */
    child->fs_base      = plan->fs_base;   /* per-thread TLS */
    child->linux_clear_tid = plan->ctid;   /* I5: cleared at this thread's
                                            * own exit, then futex-woken  */
    child->user_rip     = parent_rip;
    child->user_rsp     = plan->child_stack;
    child->owner_uid    = parent->owner_uid;
    child->parent_pid   = parent->pid;
    child->partition_id = parent->partition_id;
    child->priority     = PROC_PRIO_NORMAL;
    child->personality  = PROC_PERSONALITY_LINUX;
    child->syscall_stack_top = sstop;
    child->waiting_chan = CAP_NONE;
    child->group_index  = LINUX_GROUP_NONE;
    linux_clone_build_context(&child->ring3_ctx, parent_rip, plan->child_stack);
    /* Linux clone returns the PARENT's register state to the child, not a
     * zeroed frame: Go's runtime.clone keeps mstart in R12, the m pointer in
     * R13 and the g pointer in R9 across the syscall, then enters mstart via
     * CALL R12. With the zeroed context the child called address 0 (observed
     * live: clone TID joins, then [FAULT] rip=0). Read the still-live entry
     * scratch, as the park path does, and overwrite everything the child
     * must inherit; rax stays 0 and rsp/rsi become the child stack. */
    {
        struct CapParkCtx p;
        proc_capture_entry_regs(&p);
        child->ring3_ctx.r15 = p.r15;
        child->ring3_ctx.r14 = p.r14;
        child->ring3_ctx.r13 = p.r13;
        child->ring3_ctx.r12 = p.r12;
        child->ring3_ctx.r11 = p.r11;
        child->ring3_ctx.r10 = p.linux_args[3];
        child->ring3_ctx.r9  = p.linux_args[5];
        child->ring3_ctx.r8  = p.linux_args[4];
        child->ring3_ctx.rbp = p.rbp;
        child->ring3_ctx.rdi = p.linux_args[0];
        child->ring3_ctx.rsi = plan->child_stack;
        child->ring3_ctx.rdx = p.linux_args[2];
        child->ring3_ctx.rcx = parent_rip;
        child->ring3_ctx.rbx = p.rbx;
        child->ring3_ctx.rflags = p.r11;
    }

    if (linux_group_join_thread(g, child) != 0) {
        proc_free_syscall_stack(child);
        for (int i = 0; i < (int)sizeof(*child); i++)
            ((uint8_t*)child)[i] = 0;
        return -LINUX_EAGAIN;
    }

    /* P1-A: make the membership resolvable BEFORE the pair is minted. The
     * mint looks its near end up by pid (cap_chan_create(peer, tid, ...)),
     * and cap_table_index() only redirects a member to the group's table
     * through proc_group_cap_owner(), which skips inactive descriptors. An
     * unpublished tid therefore BINDS A PRIVATE TABLE of its own (16 exist
     * for the whole system, CAP_TABLE_MAX) instead of landing in the group's
     * shared one, and after a handful of clones every mint fails with
     * CAP_ETABLEFULL — the measured gate-tenant degradation. The slot is
     * SUSPENDED, so publishing it here schedules nothing: it is findable by
     * pid and by the group, exactly as the restore's siblings already are. */
    /* Hold has_ring3_ctx=0 while the group join and pair mint run: it is
     * what makes SUSPENDED runnable, and an SMP vCPU must not run the new
     * thread before its pair exists. Set to 1 at the end of this function. */
    child->has_ring3_ctx = 0;
    child->state         = PROC_SUSPENDED;
    child->active        = 1;
    proc_count++;

    /* P1-B: the two settid words. Linux stores the parent's before clone
     * returns and the child's before the child runs; the child here is born
     * SUSPENDED and made schedulable only below, so both writes precede any
     * user instruction by construction — one order, not two races. Both go
     * through the validated copy (never a ring-0 store), and a failed copy is
     * REPORTED rather than fatal: Linux's put_user ignores it too, and a
     * clone that refused here would leave the parent believing no thread was
     * created when one exists. */
    if (plan->parent_tid || plan->child_tid) {
        uint8_t tidb[4] = {
            (uint8_t)(child->tid & 0xFFu),
            (uint8_t)((child->tid >> 8) & 0xFFu),
            (uint8_t)((child->tid >> 16) & 0xFFu),
            (uint8_t)((child->tid >> 24) & 0xFFu),
        };
        if (plan->parent_tid &&
            linux_user_copy_in(tidb, child->cr3, plan->parent_tid, 4) != 0)
            kernel_serial_printf(
                "[E7] clone: PARENT_SETTID word 0x%lx is not writable; "
                "clone still succeeds, the word is unchanged\n",
                (unsigned long)plan->parent_tid);
        if (plan->child_tid &&
            linux_user_copy_in(tidb, child->cr3, plan->child_tid, 4) != 0)
            kernel_serial_printf(
                "[E7] clone: CHILD_SETTID word 0x%lx is not writable; "
                "clone still succeeds, the word is unchanged\n",
                (unsigned long)plan->child_tid);
    }

    /* ─── P1-A: this thread's own forward pair ────────────────────────────
     * Minted HERE, after the group join (so cap_table_index resolves the new
     * tid to the group's table and both ends land where the forward path
     * looks) and before the slot is schedulable (so the thread can never run
     * a forwarding syscall that has no pair). A mint refusal is fatal to the
     * clone: a thread that joins the group without a pair would forward on
     * the group's pair and be serialized exactly as before, which is a
     * half-created thread rather than a slower one — so it is rolled back and
     * reported, never silently degraded. The announcement is best-effort for
     * the same reason a settid write is: the pair exists and works whether or
     * not the sidecar hears about it, and the thread's first forward would
     * otherwise be lost to a log line. */
    {
        uint16_t self_w = CAP_NONE, self_r = CAP_NONE;
        uint16_t far_r = CAP_NONE, far_w = CAP_NONE;
        uint32_t new_tid = child->tid;
        uint32_t pair_peer = 0;
        int pair_rc = cap_linux_thread_pair(g->leader_pid, child->tid,
                                            &self_w, &self_r, &far_r, &far_w);
        if (pair_rc != 0) {
            (void)cap_linux_peer(g->leader_pid, &pair_peer);
            /* DEGRADE, loudly, rather than refuse. The pair is the P1-A
             * improvement, not a precondition of being a thread: refusing
             * here turns every clone in an environment whose group pair's
             * far end does not resolve (status CAP_ETABLEFULL, observed live
             * on the gate tenant) into -EAGAIN, which is a worse tree than
             * the one P1-A started from. So the thread joins with no pair of
             * its own and forwards on the group's, exactly as it did before
             * P1-A — serialized again, and named in the log so the cost is
             * never a silent one. */
            child->linux_pair_owned = 0;
            child->linux_ch_w = CAP_NONE;
            child->linux_ch_r = CAP_NONE;
            kernel_serial_printf(
                "[E7] clone: thread %u DEGRADED to the group pair (leader %u "
                "peer %u status %d) — its forwards serialize again\n",
                new_tid, g->leader_pid, pair_peer, pair_rc);
        }
        else {
            child->linux_ch_w = self_w;
            child->linux_ch_r = self_r;
            child->linux_pair_owned = 1;
        }
        if (child->linux_pair_owned &&
            k_linux_thread_pair_announce(g->leader_pid, child->tid,
                                         far_r, far_w) != 0)
            kernel_serial_printf(
                "[E7] clone: thread %u pair minted but the sidecar was not "
                "told (ch_w %u/ch_r %u)\n",
                child->tid, (unsigned)self_w, (unsigned)self_r);
    }

    /* Active and SUSPENDED since just after the join (above); the resume
     * shape it returns with is complete and the pair exists, so it is
     * runnable from here. */
    child->has_ring3_ctx = 1;
    *out_tid = child->tid;
    kernel_serial_printf(
        "[E7] clone: TID %u joins group %u (leader %u) "
        "rip=0x%lx stack=0x%lx tls=0x%lx\n",
        child->tid, g->group_id, g->leader_pid,
        (unsigned long)parent_rip, (unsigned long)plan->child_stack,
        (unsigned long)plan->fs_base);
    return 0;
}

/* TG-2d: one sibling the replay's create could not finish. The descriptor is
 * still private to this function (never scheduled, never in a run queue), so
 * its stack and group admission are the only resources to return. */
static void proc_discard_restored_sibling(struct ProcessDescriptor* pd) {
    if (!pd || !pd->active) return;
    struct LinuxThreadGroup* g = linux_group_of(pd);
    proc_free_syscall_stack(pd);
    if (g) (void)linux_group_leave_thread(g);
    linux_group_clear_identity(pd);
    pd->active = 0;
    if (proc_count) proc_count--;
}

int linux_restore_group_siblings(struct ProcessDescriptor* leader,
                                 const uint16_t* thread_indexes,
                                 uint32_t n) {
    if (!leader || !thread_indexes || n == 0) return -1;
    if (leader->personality != PROC_PERSONALITY_LINUX) return -1;
    if (!leader->active || !leader->restore_held) return -1;
    struct LinuxThreadGroup* g = linux_group_of(leader);
    if (!g || g->exiting || leader->cr3 != g->cr3) return -1;
    if (n > (uint32_t)LINUX_THREADS_MAX - 1u) return -1;
    if ((uint32_t)g->live_threads + n > (uint32_t)LINUX_THREADS_MAX)
        return -1;

    uint32_t free_slots = 0;
    for (int i = 0; i < PROC_MAX; i++)
        if (!proc_table[i].active) free_slots++;
    if (free_slots < n) return -1;

    /* The recorded indexes are identity, not hints: a duplicate or index 0
     * would make two payload tasks resolve to one descriptor. */
    for (uint32_t i = 0; i < n; i++) {
        if (thread_indexes[i] == 0 ||
            thread_indexes[i] >= LINUX_THREADS_MAX) return -1;
        for (uint32_t j = 0; j < i; j++)
            if (thread_indexes[i] == thread_indexes[j]) return -1;
        for (int j = 0; j < PROC_MAX; j++) {
            if (!proc_table[j].active) continue;
            if (linux_group_of(&proc_table[j]) != g) continue;
            if (proc_table[j].thread_index == thread_indexes[i]) return -1;
        }
    }

    /* Allocate the whole set first. A stack refusal then leaves the process
     * table untouched, which is the same refusal-over-partial rule the pour
     * uses. */
    uint64_t stacks[LINUX_THREADS_MAX];
    uint32_t allocated = 0;
    for (; allocated < n; allocated++) {
        stacks[allocated] = alloc_proc_syscall_stack(leader->partition_id);
        if (!stacks[allocated]) break;
    }
    if (allocated != n) {
        for (uint32_t i = 0; i < allocated; i++) {
            struct ProcessDescriptor tmp;
            for (uint32_t b = 0; b < (uint32_t)sizeof(tmp); b++)
                ((uint8_t*)&tmp)[b] = 0;
            tmp.syscall_stack_top = stacks[i];
            proc_free_syscall_stack(&tmp);
        }
        return -1;
    }

    struct ProcessDescriptor* made[LINUX_THREADS_MAX];
    uint32_t n_made = 0;
    for (uint32_t i = 0; i < n; i++) {
        struct ProcessDescriptor* child = 0;
        for (int s = 0; s < PROC_MAX; s++) {
            if (!proc_table[s].active) { child = &proc_table[s]; break; }
        }
        if (!child) goto rollback;
        for (uint32_t b = 0; b < (uint32_t)sizeof(*child); b++)
            ((uint8_t*)child)[b] = 0;
        child->pid          = alloc_pid();
        pr_strcpy(child->name, leader->name, PROC_NAME_LEN);
        child->object_id    = leader->object_id;
        child->cr3          = g->cr3;
        child->owner_uid    = leader->owner_uid;
        child->parent_pid   = leader->pid;
        child->partition_id = leader->partition_id;
        child->priority     = PROC_PRIO_NORMAL;
        child->personality  = PROC_PERSONALITY_LINUX;
        child->syscall_stack_top = stacks[i];
        stacks[i] = 0;   /* the descriptor owns it from here */
        child->waiting_chan = CAP_NONE;
        child->group_index  = LINUX_GROUP_NONE;
        child->state        = PROC_HELD;
        child->restore_held = 1;
        child->has_ring3_ctx = 0;
        child->active       = 1;
        if (linux_group_join_restored_thread(g, child,
                                             thread_indexes[i]) != 0) {
            proc_free_syscall_stack(child);
            for (uint32_t b = 0; b < (uint32_t)sizeof(*child); b++)
                ((uint8_t*)child)[b] = 0;
            goto rollback;
        }
        /* P1-A: one pair per restored sibling too, or a restored group is
         * one working thread and N mute ones — the degradation this payload
         * extension exists to prevent. Refuse-partial: a sibling without a
         * pair rolls the whole restore back (nothing is schedulable yet). */
        {
            uint16_t self_w = CAP_NONE, self_r = CAP_NONE;
            uint16_t far_r = CAP_NONE, far_w = CAP_NONE;
            if (cap_linux_thread_pair(leader->pid, child->tid,
                                      &self_w, &self_r, &far_r, &far_w) != 0) {
                proc_free_syscall_stack(child);
                linux_group_clear_identity(child);
                for (uint32_t b = 0; b < (uint32_t)sizeof(*child); b++)
                    ((uint8_t*)child)[b] = 0;
                goto rollback;
            }
            child->linux_ch_w = self_w;
            child->linux_ch_r = self_r;
            child->linux_pair_owned = 1;
            (void)k_linux_thread_pair_announce(leader->pid, child->tid,
                                               far_r, far_w);
        }
        made[n_made++] = child;
        proc_count++;
        /* tid is the identity the pair is keyed on and need not equal the
         * descriptor PID; print both so a reader can match the pair
         * registration without that assumption. */
        kernel_serial_printf(
            "[SIDECAR] PID %u '%s' HELD sibling for restore group=%u "
            "thread=%u tid=%u (leader %u)\n",
            child->pid, child->name, g->group_id,
            (unsigned)child->thread_index, child->tid, g->leader_pid);
    }
    kernel_serial_printf(
        "[SIDECAR] restore group %u: created %u held sibling(s) on one root\n",
        g->group_id, n);
    return 0;

rollback:
    while (n_made > 0)
        proc_discard_restored_sibling(made[--n_made]);
    for (uint32_t i = 0; i < n; i++) {
        struct ProcessDescriptor tmp;
        for (uint32_t b = 0; b < (uint32_t)sizeof(tmp); b++)
            ((uint8_t*)&tmp)[b] = 0;
        if (stacks[i]) {
            tmp.syscall_stack_top = stacks[i];
            proc_free_syscall_stack(&tmp);
        }
    }
    return -1;
}

// ─── process_exit ────────────────────────────────────────────────────────────
// Called from SYS_SLS_EXIT dispatch.  Finds the running Ring-3 process,
// marks it ZOMBIE, restores the kernel's RSP and CR3 saved by
// kernel_enter_ring3(), then rets back into program_spawn() / process_create().
// Phase 1.5: forward declarations for the async-exit switch helpers defined
// with the other cap hooks below (static, so they need an in-file prototype).
static struct ProcessDescriptor* pick_next_runnable(void);
__attribute__((noreturn)) static void kernel_switch_next(struct ProcessDescriptor* next);

/* Q2: the stack report is defined with the gate's stop, below; both teardown
 * paths (this one and process_kill) call it through this name. */
static void linux_stack_hwm_report(struct ProcessDescriptor *pd, const char *where);

/* One rule for every teardown: a Linux task's stack is scanned when it
 * leaves, keyed on the poison identity rather than gate_profile — the pour
 * spends that one-shot flag at the stop, and it is exactly the resumed task's
 * exit that has to be measured. Both paths must call this BEFORE
 * proc_clear_resume_state(), which drops the identity. */
static void linux_stack_maybe_report(struct ProcessDescriptor *pd, const char *where) {
    if (pd && pd->personality == PROC_PERSONALITY_LINUX && pd->linux_stack_poison)
        linux_stack_hwm_report(pd, where);
}

/* ─── E7 TG-1 I2: thread/group lifecycle ─────────────────────────────────
 * The group owns the address space, cap table and sidecar row; a departing
 * thread owns only its syscall stack, register/trap state and descriptor
 * identity. So one thread's exit NEVER frees cr3 or the cap table. The last
 * live thread is what triggers the group's one destroy.
 *
 * The leader is v1's named exception (the TG-1 plan's decision 3): if it
 * exits while siblings live, its descriptor stays ACTIVE-but-ZOMBIE so the
 * sidecar's name -> pid lookup (`sidecar_pid(PROBE_NAME)`) keeps resolving
 * until group teardown; it is never scheduled again. That costs one slot,
 * deliberately, and linux_group_release_all() reclaims it at teardown.
 *
 * Returns 1 when this was the group's last live thread (destroy owed), 0
 * otherwise, including a group-less descriptor. */
static int linux_descriptor_release(struct ProcessDescriptor* pd) {
    struct LinuxThreadGroup* g = linux_group_of(pd);
    int last;

    /* E7 TG-1 I5b: EVERY dying Linux thread clears its TID word and walks its
     * robust list, exactly as Linux's do_exit does — not only the ones that
     * called exit(60). This is the funnel every descriptor-level death passes
     * through (exit(60) and the deferred-kill sweep), and it runs before
     * proc_clear_resume_state() zeroes the very words being honoured. The
     * group's root is still alive: a non-last thread leaves it to the group,
     * and a last thread destroys it after linux_group_release_all(). */
    linux_thread_exit_glue(pd);
    linux_stack_maybe_report(pd, "exit");
    /* P1-E vfork: a child that exits without exec ends the parent's wait. */
    if (pd->vfork_parent_pid != 0) {
        uint32_t vfp = pd->vfork_parent_pid;
        pd->vfork_parent_pid = 0;
        (void)linux_vfork_wake_parent(vfp, pd->pid, "exit");
    }
    proc_clear_resume_state(pd);
    /* E7 TG-1 I3: a departing thread cannot still be a futex waiter. A block
     * is only reachable while the descriptor is BLOCKED, so this is the
     * teardown net (a kill that lands on a waiter), not the normal path. */
    linux_futex_wait_cancel(pd->tid);
    /* E7 TG-1 I4: a departing thread is neither a lease waiter (its bit would
     * otherwise be granted to a descriptor that can never restart) nor an
     * owner that may keep the group's only forward slot forever. The owner's
     * release runs the normal grant path, so a sibling parked behind it is
     * restarted here rather than at some later release that never comes. */
    if (g) {
    }
    proc_free_syscall_stack(pd);
    pd->state  = PROC_ZOMBIE;

    if (!g) {
        pd->active = 0;
        if (pd->pid != 0 && proc_count) proc_count--;
        linux_group_clear_identity(pd);
        return 0;
    }

    last = linux_group_leave_thread(g);
    if (pd->is_group_leader && !last) {
        /* The reserved leader: identity (tid/tgid/group index) stays valid
         * for the sidecar row, but the descriptor can never run again. */
        pd->active = 1;
        return 0;
    }
    if (last) {
        /* Stay ACTIVE until linux_group_release_all() has destroyed the
         * group: cap_table_teardown() unmaps through cap_proc_cr3(), which
         * requires the cap owner's descriptor to be active. */
        return 1;
    }
    linux_group_clear_identity(pd);
    pd->active = 0;
    if (pd->pid != 0 && proc_count) proc_count--;
    return 0;
}

/* ─── E7 TG-1 I5: the thread-exit glue ────────────────────────────────────
 * Linux's do_exit does two things this shim must do too, because both are
 * WHY a joiner ever wakes: it writes 0 into the dying thread's
 * clear_child_tid word and wakes that futex (pthread_join's whole mechanism),
 * and it walks the thread's robust list, marking every mutex it still owns as
 * FUTEX_OWNER_DIED|tid and waking that mutex's waiter (pthread_mutex_lock's
 * EOWNERDEAD path).
 *
 * Both halves are privileged here for the same reason futex is kernel-local:
 * the words live in the GROUP's page table, which the sidecar does not have,
 * and the waiter is a descriptor this scheduler parks. Every user access is a
 * validated copy (the P4 rule extended to writes), so a word the task
 * unmapped is a console line and never a ring-0 fault; every walk is bounded
 * by LINUX_ROBUST_LIST_LIMIT and stops at the head or on the first unreadable
 * entry, so a forged list cannot spin the kernel.
 *
 * What it does NOT do, by name: `list_op_pending` (a mutex being locked at the
 * instant of death is not marked — Linux's own hard case), and any clear on
 * the exit_group path (a whole-group exit leaves no joiner; every member's
 * descriptor goes through the group teardown instead). Both are §10.23. */
static uint64_t linux_get_u64(const uint8_t* p) {
    uint64_t v = 0;
    for (int i = 0; i < 8; i++) v |= (uint64_t)p[i] << (8 * i);
    return v;
}

static void linux_put_u32(uint8_t* p, uint32_t v) {
    for (int i = 0; i < 4; i++) p[i] = (uint8_t)(v >> (8 * i));
}

void linux_thread_exit_glue(struct ProcessDescriptor* pd) {
    struct LinuxThreadGroup* g;
    uint64_t ctid = 0, head = 0;
    uint32_t tid, gid;

    if (!pd) return;
    g    = linux_group_of(pd);
    tid  = pd->tid;
    gid  = g ? g->group_id : 0;
    /* I5b: the words are TAKEN, not read — a Linux thread can die through two
     * funnels (its own exit and the group teardown that follows the last
     * one), and both run this. Taking them here is what makes the second call
     * a no-op instead of a second clear under a joiner. */
    /* Increment 58: release every contended PI futex this thread owns
     * (owner-death handoff with OWNER_DIED) whether or not it set clear-TID
     * or robust-list words, before those words are cleared and walked. A
     * second glue call for the same dead thread finds a word already handed
     * on, so it is a no-op. */
    linux_futex_pi_owner_died(pd);
    if (!linux_thread_take_exit_words(pd, &ctid, &head)) return;

    if (ctid != 0 && linux_ctid_ok(ctid)) {
        static const uint8_t zero[4] = { 0, 0, 0, 0 };
        if (linux_user_copy_in(zero, pd->cr3, ctid, 4) == 0) {
            uint32_t woken = 0;
            /* The wake's count is logged, not assumed: on a group's own
             * teardown it is 1 only because linux_group_release_all() runs
             * this before forget_group (see there), and a line that claimed a
             * joiner without saying how many were woken would hide exactly
             * that ordering bug. */
            if (g) woken = (uint32_t)linux_futex_wake_threads(gid, ctid, 1);
            kernel_serial_printf(
                "[E7] clear-TID: TID %u word 0x%lx cleared, joiner woken "
                "(n=%u)\n", tid, (unsigned long)ctid, woken);
        } else {
            kernel_serial_printf(
                "[E7] clear-TID: TID %u word 0x%lx is not a writable user "
                "page; nothing cleared, no joiner wake\n",
                tid, (unsigned long)ctid);
        }
    }

    if (head != 0 && g &&
        linux_robust_list_ok(head, LINUX_ROBUST_LIST_HEAD_BYTES)) {
        uint8_t hb[LINUX_ROBUST_LIST_HEAD_BYTES];
        uint64_t entry, pending;
        int64_t  off;
        uint32_t walked = 0, released = 0, pending_released = 0;

        if (linux_user_copy_out(hb, pd->cr3, head,
                                LINUX_ROBUST_LIST_HEAD_BYTES) != 0) {
            kernel_serial_printf(
                "[E7] robust list: TID %u head 0x%lx unreadable; no walk\n",
                tid, (unsigned long)head);
            return;
        }
        entry = linux_get_u64(hb);          /* head->list.next            */
        off   = (int64_t)linux_get_u64(hb + 8);  /* head->futex_offset    */

        /* P1-B: `list_op_pending`. A thread can die while INSIDE
         * pthread_mutex_lock — the fast-path CAS has taken the word but the
         * entry is not on the list yet — and Linux marks exactly that entry in
         * do_exit or a waiter blocked on it waits forever. It is handled
         * FIRST, as Linux does, because it is the entry whose word is
         * mid-transition. Same validated arithmetic and the same "only my own
         * word" rule as any list entry; zero (and a pointer back at the head)
         * is Linux's "nothing pending". */
        pending = linux_get_u64(hb + 16);   /* head->list_op_pending      */
        if (pending != 0 && pending != head) {
            uint64_t waddr;
            uint8_t wb[4];
            if (linux_robust_word_addr(pending, off, &waddr) == 0 &&
                linux_user_copy_out(wb, pd->cr3, waddr, 4) == 0) {
                uint32_t word = (uint32_t)wb[0] | ((uint32_t)wb[1] << 8) |
                                ((uint32_t)wb[2] << 16) |
                                ((uint32_t)wb[3] << 24);
                uint32_t died = linux_robust_died_word(word, tid);
                if (died != 0) {
                    uint8_t out[4];
                    linux_put_u32(out, died);
                    if (linux_user_copy_in(out, pd->cr3, waddr, 4) == 0) {
                        pending_released = 1;
                        (void)linux_futex_wake_threads(gid, waddr, 1);
                    }
                }
            }
        }

        while (entry != 0 && entry != head && walked < LINUX_ROBUST_LIST_LIMIT) {
            uint8_t nb[8], wb[4];
            uint64_t next, waddr;
            uint32_t word, died;

            /* The next pointer is read BEFORE the word is touched: the entry
             * is the task's own memory and the walk must not depend on what
             * this kernel just wrote into one of its futexes. */
            if (linux_user_copy_out(nb, pd->cr3, entry, 8) != 0) break;
            next = linux_get_u64(nb);
            walked++;
            if (linux_robust_word_addr(entry, off, &waddr) != 0) break;
            if (linux_user_copy_out(wb, pd->cr3, waddr, 4) != 0) {
                entry = next;
                continue;
            }
            word = (uint32_t)wb[0] | ((uint32_t)wb[1] << 8) |
                   ((uint32_t)wb[2] << 16) | ((uint32_t)wb[3] << 24);
            died = linux_robust_died_word(word, tid);
            if (died != 0) {
                uint8_t out[4];
                linux_put_u32(out, died);
                if (linux_user_copy_in(out, pd->cr3, waddr, 4) == 0) {
                    released++;
                    (void)linux_futex_wake_threads(gid, waddr, 1);
                }
            }
            entry = next;
        }
        kernel_serial_printf(
            "[E7] robust list: TID %u walked %u entries, released %u "
            "(FUTEX_OWNER_DIED|%u), pending %u released %u\n",
            tid, walked, released, tid, (unsigned)pending_released);
    }
}

/* Group-fatal teardown: every member descriptor first, then the group's ONE
 * cap-table/page-table destroy. Used by the fault path, a kill that lands on
 * any member, and the last thread's departure. */
static void linux_group_release_all(struct LinuxThreadGroup* g) {
    uint32_t gi;
    if (!g || !g->used || g->exiting) return;
    gi = (uint32_t)(g - linux_group_table);
    /* Membership is resolved ONCE, through linux_group_of(), into a slot
     * snapshot, and the three passes below consume that snapshot. The raw
     * `group_index == gi` test is a different question: a zeroed descriptor
     * (the control plane, the boot parent) carries group_index 0, which
     * aliases group-table slot 0 — the first tenant's group. Measured
     * 2026-12-05 on the gate tenant's exit: the second pass deactivated the
     * control plane (slot 15, PID 1) and the boot parent (slot 0, PID 99)
     * along with the tenant's own thread, after which control_plane_desc()
     * returned NULL and the unified boot's HTTP loop was never resumed. The
     * snapshot also outlives linux_group_destroy() below, which clears
     * g->used and would make a later linux_group_of() pass match nothing. */
    int members[PROC_MAX];
    int n_members = 0;
    for (int i = 0; i < PROC_MAX; i++) {
        struct ProcessDescriptor* pd = &proc_table[i];
        if (!pd->active) continue;
        if (pd->group_index != gi) continue;
        if (linux_group_of(pd) != g) continue;
        members[n_members++] = i;
    }
    /* E7 TG-1 I5b: every member's clear and robust walk runs FIRST, while the
     * group's root is alive and its futex waiters are still registered — so a
     * sibling parked on a dying thread's TID word is really woken, the order
     * Linux's do_exit gives (clear, wake, then the rest of the group). This is
     * what makes the fault and exit_group paths wake a joiner at all: run
     * after forget_group they would clear the word and find nobody. Nothing
     * is scheduled between this loop and the release pass below — the whole
     * teardown runs inside the fault/kill/exit dispatch with IF=0 — so a
     * woken member cannot execute before it is released. */
    for (int k = 0; k < n_members; k++) {
        struct ProcessDescriptor* pd = &proc_table[members[k]];
        if (!pd->active) continue;
        linux_thread_exit_glue(pd);
    }
    /* E7 TG-1 I3: no waiter of this group survives its teardown. AFTER the
     * glue loop, so its wakes find the group's waiters and report them, and
     * before the release pass, so no descriptor is ZOMBIE with a live waiter
     * and a deadline tick between here and the destroy cannot resume one
     * whose syscall stack is about to be freed. */
    linux_futex_forget_group(g->group_id);
    /* First pass: stop every member, free only its per-thread stack. Keep
     * the descriptors ACTIVE and their identity intact — the group's cap
     * teardown resolves cap_proc_cr3(cap_owner_pid), so the owner must be
     * active until after the destroy. */
    for (int k = 0; k < n_members; k++) {
        struct ProcessDescriptor* pd = &proc_table[members[k]];
        if (!pd->active) continue;
        /* The words were spent in the glue loop above; a member released
         * through linux_descriptor_release() spent them even earlier, which
         * is the no-op the consumption rule buys. */
        linux_stack_maybe_report(pd, "exit");
        if (pd->vfork_parent_pid != 0) {
            uint32_t vfp = pd->vfork_parent_pid;
            pd->vfork_parent_pid = 0;
            (void)linux_vfork_wake_parent(vfp, pd->pid, "exit");
        }
        proc_clear_resume_state(pd);
        proc_free_syscall_stack(pd);
        pd->state = PROC_ZOMBIE;
    }
    kernel_serial_printf(
        "[E7] group exit: group %u (leader %u) torn down once\n",
        g->group_id, g->leader_pid);
    linux_group_destroy(g);
    /* Second pass: the shared resources are gone; release every descriptor
     * that belonged to the group (including the reserved leader). */
    for (int k = 0; k < n_members; k++) {
        struct ProcessDescriptor* pd = &proc_table[members[k]];
        if (!pd->active) continue;
        linux_group_clear_identity(pd);
        pd->active = 0;
        if (pd->pid != 0 && proc_count) proc_count--;
    }
}

/* Linux exit(60), from the dispatcher. The caller is RUNNING on the syscall
 * stack being freed, so this never returns: it picks the next runnable
 * descriptor and hands it the CPU, exactly like the async-exit path. The
 * freed frames stay physically intact until that switch (single CPU, IF=0),
 * the same argument process_exit() relies on. */
__attribute__((noreturn))
void linux_thread_exit(struct ProcessDescriptor* pd, uint32_t exit_code) {
    struct LinuxThreadGroup* g = linux_group_of(pd);
    uint32_t tid = pd ? pd->tid : 0;
    uint32_t gid = g ? g->group_id : 0;

    /* E7 TG-1 I5b: the glue moved into linux_descriptor_release(), which every
     * descriptor-level death goes through, so this path and the deferred-kill
     * sweep share one call site instead of one each. */
    int last = pd ? linux_descriptor_release(pd) : 0;
    struct ProcessDescriptor* next;

    kernel_serial_printf(
        "[E7] thread exit: TID %u group %u code=%u%s\n",
        tid, gid, exit_code,
        last ? " (last thread: group teardown)" : "");
    if (last) linux_group_release_all(g);

    next = pick_next_runnable();
    if (!next) {
        kernel_serial_print(
            "[E7] thread exit: no runnable process left; halting.\n");
        for (;;) __asm__ volatile("hlt");
    }
    kernel_serial_printf("[E7] thread exit: switching to PID %u '%s'\n",
                         next->pid, next->name);
    kernel_switch_next(next);
}

/* A Linux task spawned through 328 is serviced by the sidecar that created
 * it; its parent_pid is that sidecar's pid. When the sidecar dies (the
 * watchdog respawn after irqtest's driver-death phase, or an environment
 * teardown), those tasks have nobody left to forward their syscalls and can
 * only hang, holding PROC_MAX slots the respawned sidecar's boot probes
 * need. Reap each such group once here — process_kill is group-fatal for a
 * Linux member and the scan skips already-dead slots. */
static void proc_kill_linux_children(uint32_t parent_pid) {
    if (parent_pid == 0) return;
    for (int i = 0; i < PROC_MAX; i++) {
        struct ProcessDescriptor* c = &proc_table[i];
        if (!c->active || c->personality != PROC_PERSONALITY_LINUX) continue;
        if (c->parent_pid != parent_pid) continue;
        process_kill(c->pid);
    }
}

void process_exit(uint32_t exit_code) {
    for (int i = 0; i < PROC_MAX; i++) {
        struct ProcessDescriptor* pd = &proc_table[i];
        if (!pd->active || pd->state != PROC_RUNNING) continue;
        if (!pd->kernel_rsp && !pd->has_ring3_ctx) continue;

        uint64_t saved_rsp = pd->kernel_rsp;
        uint64_t saved_cr3 = pd->kernel_cr3;

        pd->kernel_rsp = 0;
        pd->kernel_cr3 = 0;
        pd->state      = PROC_ZOMBIE;

        kernel_serial_printf(
            "[PROC] PID %u '%s' exited (code=%u).\n",
            pd->pid, pd->name, exit_code);

        /* Q2: the exit scan, on the same rule as process_kill's. A task that
         * faults leaves through here (stubs.c's #PF handler calls
         * process_exit), so this is the path that measures a tenant killed by
         * a bad page — the no-heap tooth's shape. The frames are still mapped
         * and the poison identity is still set; proc_clear_resume_state()
         * below is what drops it. */
        linux_stack_maybe_report(pd, "exit");

        /* E7 TG-1 I5b: the FAULT path's own clear runs here, before
         * proc_clear_resume_state() zeroes the very words it honours — the
         * measured bug this line exists for: a thread that died of a #PF had
         * its ctid and robust head dropped in that call, so the group
         * teardown below found nothing to clear and its joiner stayed parked.
         * The pages are still mapped (the phase-2 destroy is further down) and
         * the glue consumes the words, so the group teardown that follows is
         * the no-op. */
        linux_thread_exit_glue(pd);

        /* Phase 2: resume/teardown flags on a process that exits normally
         * are moot — the full teardown below reclaims everything anyway.
         * Cleared (including any stale resume_sysret/resume_kernel/park_ctx
         * from a handoff that never resumed) so a reused slot starts clean. */
        proc_clear_resume_state(pd);

        /* ── Phase 2 teardown: reclaim everything this process owned. ──
         * Runs here, at the top of the exit path, for all three resume
         * shapes (kernel-context spawn, nested sync, async): from this
         * point on execution lives entirely in the kernel half of the
         * page tables (shared by pointer, never freed by the walker), and
         * the freed frames stay physically intact until the CR3 switch
         * at the bottom of this function abandons the address space — no
         * allocation can re-hand them in between (single CPU, IF=0 inside
         * the syscall). Order is load-bearing:
         *   1. cap_table_teardown() — drop caps (freeing arena frames /
         *      deactivating channels at object refcount 0), drain queues
         *      nobody can read, unmap cap-derived PTEs, unbind the table.
         *   2. user_destroy_page_table() — free the user-half page tables
         *      and the process's own leaf frames (binary/stack/SIMI
         *      scratch); the cap PTEs are already cleared, and arena /
         *      SIMI-cache frames are refused by the walker regardless.
         *   3. proc_free_syscall_stack() — the two contiguous syscall-
         *      stack frames.
         * pd->active stays 1 until after step 1 because
         * cap_proc_cr3(pid) (used by the teardown's unmap walk) requires
         * an active descriptor. */
        /* E7 TG-1 I2: a Linux group member's fault/exit is GROUP-fatal —
         * the cap table and page table are shared, so there is no safe
         * per-thread teardown. Every member goes, then the group's one
         * destroy. A non-Linux descriptor keeps the historical path, and a
         * LINUX descriptor with no group has already had its one group
         * teardown (a sibling exit landed here) so it frees nothing again. */
        {
            struct LinuxThreadGroup* lg = linux_group_of(pd);
            if (lg) {
                linux_group_release_all(lg);
            } else {
                if (pd->personality != PROC_PERSONALITY_LINUX) {
                    cap_table_teardown(pd->pid);
                    user_destroy_page_table(pd->cr3);
                }
                proc_free_syscall_stack(pd);
                linux_group_clear_identity(pd);
                pd->active = 0;
                proc_count--;
                if (pd->personality != PROC_PERSONALITY_LINUX)
                    proc_kill_linux_children(pd->pid);
            }
        }

        /* Seed Kernel Phase 1.5: three resume shapes now exist.
         *
         *  A) parent_pid == 0 — kernel-context spawn (shell/HTTP): the
         *     spawner is blocked in kernel_enter_ring3; ret into it.
         *  B) parent_pid != 0 && saved_rsp != 0 — synchronous nested spawn
         *     (the Phase-1 two-party flow): the PARENT is blocked inside its
         *     own SYS_SLS_PROGRAM_SPAWN; restore its kernel continuation.
         *  C) parent_pid != 0 && saved_rsp == 0 — ASYNC child (Phase 1.5):
         *     there is NO kernel_enter_ring3 continuation to return to. Hand
         *     the CPU to the next runnable process (usually the parent,
         *     woken from its blocking recv by this child's send) via the
         *     kernel switch path; if nobody is runnable, halt (a parked
         *     process was never woken — a liveness bug, not a crash). */

        // Restore kernel page table and stack, then return to kernel_enter_ring3
        // caller.  The 'ret' pops the return address from [saved_rsp].
        //
        // GS-state bookkeeping — two cases (see nested_ring3_prep()):
        //
        //  NON-nested (kernel-context spawn, parent_pid == 0): the child's
        //  exit syscall entry swapgs'd, so GS_BASE == &per_cpu_data[0] here.
        //  The spawner (HTTP/shell) runs with GS_BASE == 0, so we swapgs once
        //  to restore the pre-syscall GS state — the same swapgs
        //  .syscall_return would have done. (Historical bug fixed before
        //  Phase 4 SIMI verification: without it, the NEXT process's syscall
        //  entry swapgs'd the wrong direction and read [gs:8] from physical
        //  address 0x8 — a garbage RSP and a triple fault.)
        //
        //  NESTED (parent is a Ring-3 process, parent_pid != 0): the parent
        //  is blocked INSIDE its own syscall and expects GS_BASE ==
        //  &per_cpu_data[0] when its continuation resumes — so we must NOT
        //  swapgs. We also restore the parent's saved user RSP (the child's
        //  syscall entries overwrote gs:0 with the child's own RSP) and mark
        //  the parent RUNNING again so it can syscall and be scheduled.
        int nested = (pd->parent_pid != 0 && saved_rsp != 0);
        if (pd->parent_pid != 0 && saved_rsp == 0) {
            /* Case C: async child. Switch to the next runnable process.
             * GS_BASE is &per_cpu_data[0] (we are inside the exit syscall);
             * kernel_switch_next() swapgs's before the iretq so the resume
             * path (ring-3 frame, or cap_recv_resume's own swapgs) sees the
             * same GS state as a timer-driven switch. */
            struct ProcessDescriptor* next = pick_next_runnable();
            if (!next) {
                kernel_serial_print(
                    "[PROC] async exit: no runnable process left; halting.\n");
                for (;;) __asm__ volatile("hlt");
            }
            kernel_serial_printf(
                "[PROC] async exit: handing CPU to PID %u '%s'\n",
                next->pid, next->name);
            kernel_switch_next(next);   /* noreturn */
            __builtin_unreachable();
        } else if (nested) {
            for (int j = 0; j < PROC_MAX; j++) {
                if (proc_table[j].active &&
                    proc_table[j].pid == pd->parent_pid) {
                    proc_table[j].state = PROC_RUNNING;
                    /* The child's spawn clobbered [gs:8] with ITS stack top
                     * (program_spawn_common); point it back at the parent's
                     * own syscall stack so the parent's NEXT syscall (after
                     * its spawn returns) lands on ITS stack, not the dead
                     * child's. Latent in Phase 1 (two-party) — the dead
                     * child's frame was never reused, so the stale [gs:8]
                     * happened to stay valid; with live async children the
                     * stale stack can be the one another process is about to
                     * use. */
                    per_cpu_data[0].kernel_rsp =
                        proc_table[j].syscall_stack_top;
                    tss_set_rsp0(proc_table[j].syscall_stack_top);
                    break;
                }
            }
            /* GS_BASE is &per_cpu_data[0]: write the parent's user RSP so
             * the parent's .syscall_return does `mov rsp,[gs:0]` correctly. */
            __asm__ volatile("movq %0, %%gs:0" : : "r"(pd->parent_user_rsp)
                             : "memory");
            __asm__ volatile(
                "mov %0, %%cr3\n\t"   /* restore kernel (parent's) page tables */
                "mov %1, %%rsp\n\t"   /* restore parent's syscall stack       */
                "pop %%r15\n\t"         /* restore kernel_enter_ring3's saved    */
                "pop %%r14\n\t"         /* callee-saved regs (see its prologue)  */
                "pop %%r13\n\t"
                "pop %%r12\n\t"
                "pop %%rbp\n\t"
                "pop %%rbx\n\t"
                "ret\n\t"              /* return to kernel_enter_ring3 call site */
                :
                : "r"(saved_cr3), "r"(saved_rsp)
                : "memory"
            );
        } else {
            __asm__ volatile(
                "swapgs\n\t"           /* undo syscall_entry_stub's entry swapgs */
                "mov %0, %%cr3\n\t"   /* restore kernel page tables */
                "mov %1, %%rsp\n\t"   /* restore kernel stack         */
                "pop %%r15\n\t"         /* restore kernel_enter_ring3's saved    */
                "pop %%r14\n\t"         /* callee-saved regs (see its prologue)  */
                "pop %%r13\n\t"
                "pop %%r12\n\t"
                "pop %%rbp\n\t"
                "pop %%rbx\n\t"
                "ret\n\t"              /* return to kernel_enter_ring3 call site */
                :
                : "r"(saved_cr3), "r"(saved_rsp)
                : "memory"
            );
        }
        __builtin_unreachable();
    }
    kernel_serial_print("[PROC] exit: no active Ring-3 process found.\n");
}

// ─── Phase 12 (LPAR): partition-fair scheduling helpers ─────────────────────
// Both are pure functions of proc_table[]'s current state — no interrupt-
// frame or CR3 manipulation — deliberately factored out of schedule_ring3()
// so the fairness algorithm itself can be exercised by a host-side unit
// test. schedule_ring3() as a whole can't be: its tail unconditionally
// executes a privileged `mov cr3` instruction that would fault outside
// ring 0, so nothing that reaches that line is safely host-callable. See
// AeroSLS-LPAR-Roadmap-v0.1.md §6.
//
// The problem this closes: the pre-Phase-12 flat round robin visited every
// active proc_table[] slot once per cycle regardless of partition, which
// gives each PROCESS an equal share but not each PARTITION one — a
// partition with 10 processes collectively gets 10x the CPU turns of a
// sibling partition with 1, even though "one partition shouldn't be able
// to buy more CPU share just by spawning more processes" is exactly the
// property partition isolation is supposed to provide. The fix: round-
// robin across PARTITIONS first (skipping ones with nothing runnable),
// then round-robin within the chosen partition's processes — so a
// partition with 1 runnable process gets the same fraction of scheduling
// turns as a sibling with 10, and each of those 10 individually gets a
// smaller share of their partition's turn instead of the same share as
// the lone process next door.
//
// g_last_partition_scheduled persists across calls (module-level, same
// lifetime as proc_table[] itself) so consecutive picks rotate forward
// through partitions instead of re-deriving from scratch each tick.
static uint32_t g_last_partition_scheduled = PARTITION_SYSTEM;

// Seed Kernel Phase 1.5: is this process schedulable? A SUSPENDED process
// with a valid resume target: kernel_rsp (entered via kernel_enter_ring3),
// has_ring3_ctx (async spawn's synthetic frame, or a real context after a
// timer save), resume_kernel (woken from a blocking cap_recv park — its
// next schedule must go through the kernel iretq path, not ring3_ctx), or
// resume_sysret (yielded mid-syscall — its original entry frame is still on
// its syscall stack; resume at .syscall_return). PROC_BLOCKED / PROC_HELD /
// PROC_ZOMBIE are excluded by the state check.
static int proc_runnable(const struct ProcessDescriptor* pd) {
    return pd->active &&
           pd->state == PROC_SUSPENDED &&
           (pd->kernel_rsp != 0 || pd->has_ring3_ctx || pd->resume_kernel ||
            pd->resume_sysret || pd->resume_control);
}

// Finds the next partition (after `last_partition`, wrapping, inclusive of
// revisiting `last_partition` itself once nothing else remains) that has
// at least one active, PROC_SUSPENDED, kernel_rsp!=0 process — i.e. a
// process schedule_ring3() could actually switch to. Returns 1 and sets
// *out_partition on success, 0 if no partition has anything runnable
// (mirrors the pre-Phase-12 "!next" fallback one level up).
static int pick_next_partition(uint32_t last_partition, uint32_t* out_partition) {
    // Multitenant Isolation Gap Analysis §5 item 8 / §7 item 8: weighted CPU
    // scheduling. Before rotating to the NEXT candidate in the ring, first
    // check whether last_partition itself is still owed consecutive turns
    // under its configured weight (g_partition_turns_remaining > 0) -- if
    // so, and it's not paused, and it still has a runnable process, give it
    // another turn right now instead of moving on. At the default weight
    // (1, effective_cpu_weight()'s neutral case) g_partition_turns_remaining
    // is always 0 here, so this branch never fires and the function falls
    // straight through to the original, unweighted rotation below --
    // reproducing the pre-existing behavior exactly, not approximately.
    if (g_partition_turns_remaining > 0 && !partition_is_paused(last_partition)) {
        for (int i = 0; i < PROC_MAX; i++) {
            if (proc_runnable(&proc_table[i]) &&
                proc_table[i].partition_id == last_partition) {
                *out_partition = last_partition;
                g_partition_turns_remaining--;
                return 1;
            }
        }
        // last_partition has nothing left to run -- it forfeits any
        // remaining owed turns (they don't carry over to whatever gets
        // picked next) and the normal rotation below takes over.
        g_partition_turns_remaining = 0;
    }

    // The rotation scan used to be a nested O(PARTITION_MAX x PROC_MAX)
    // walk: for every candidate partition in ring order it re-scanned all
    // 16 proc_table[] slots hunting for one runnable process. With
    // PARTITION_MAX = 256 and typically one or two live processes that is
    // ~4,096 proc_runnable() probes per pick -- and schedule_ring3() runs a
    // pick on EVERY timer tick even when it ends up resuming the same
    // process (the "only one runnable" fallback still asks first). At slow
    // TCG speeds that ~40k-instruction walk approached the entire 10 ms
    // tick period and starved the guest of user time (the phase-5 e1000
    // driver frozen mid-poll with the vCPU sampled inside this function for
    // minutes). The replacement is a SINGLE pass over proc_table[]
    // (PROC_MAX = 16 slots), deduplicated by partition_id, choosing the
    // ring-minimal non-paused partition that has a runnable process —
    // exactly what the nested walk returned, for the same reason: the walk
    // won at the smallest p whose candidate (last_partition + p) had a
    // runnable process, with last_partition itself reachable only at full
    // wrap (p == PARTITION_MAX). Cost is now O(PROC_MAX + distinct runnable
    // partitions) per pick regardless of how many empty partitions sit
    // between the live ones, with zero cached-count bookkeeping to drift
    // from the real state transitions. scheduler_fairness_host_test.c
    // threads consecutive picks and asserts exact turn sequences — the
    // byte-for-byte safety net for this rewrite.
    uint32_t best      = PARTITION_MAX;   /* "none yet" — ids are < PARTITION_MAX */
    /* Distances are 1..PARTITION_MAX (PARTITION_MAX = full wrap back to
     * last_partition), so PARTITION_MAX + 1 is a sentinel no real distance
     * can equal — a lone last_partition must be able to win its own wrap
     * (scenario 6 of scheduler_fairness_host_test.c exercises exactly that). */
    uint32_t best_dist = PARTITION_MAX + 1;
    uint32_t seen_partitions[PROC_MAX];
    int      n_seen    = 0;
    for (int i = 0; i < PROC_MAX; i++) {
        if (!proc_runnable(&proc_table[i])) continue;
        uint32_t q = proc_table[i].partition_id;
        if (q >= PARTITION_MAX) continue;   /* defensive, fail-closed */
        // Phase 14 (LPAR): a paused partition is skipped entirely -- pause
        // is a scheduling exclusion, not a "nothing runnable" state, so
        // this check applies before any candidate ordering is decided,
        // exactly as it did when it gated the nested walk's inner scan.
        if (partition_is_paused(q)) continue;
        int dup = 0;
        for (int j = 0; j < n_seen; j++) {
            if (seen_partitions[j] == q) { dup = 1; break; }
        }
        if (dup) continue;   /* one runnable process already claimed q */
        seen_partitions[n_seen++] = q;
        // Ring distance from last_partition, 1..PARTITION_MAX, where
        // PARTITION_MAX means "last_partition itself, reached only at full
        // wrap" — the exact ordering the nested walk's p = 1..PARTITION_MAX
        // loop imposed (p = PARTITION_MAX revisited last_partition).
        uint32_t dist = (q + PARTITION_MAX - last_partition) % PARTITION_MAX;
        if (dist == 0) dist = PARTITION_MAX;
        if (dist < best_dist) {
            best_dist = dist;
            best      = q;
        }
    }
    if (best == PARTITION_MAX) return 0;
    *out_partition = best;
    // This turn is turn #1 of best's weight-many turns -- it owes
    // (weight - 1) MORE before the next rotation.
    g_partition_turns_remaining = effective_cpu_weight(best) - 1;
    return 1;
}

// Per-partition round-robin cursor (declared up top with proc_table[],
// initialized to -1 for every entry in process_init()): the proc_table[]
// index last scheduled FROM each partition, tracked independently per
// partition_id (-1 = never scheduled from yet).
//
// This replaces an earlier version of pick_next_process_in_partition()
// that searched from the shared `current_idx` instead — real execution
// (a host-side unit test threading consecutive schedule_ring3()-style
// ticks together, see scheduler_fairness_host_test.c) caught a genuine
// starvation bug in that version: with proc_table laid out as [SYSTEM,
// SYSTEM, SYSTEM, SYSTEM, SYSTEM, other-partition], alternating between
// PARTITION_SYSTEM and the other partition made current_idx bounce
// between exactly two values (0 and 5) forever, and PARTITION_SYSTEM's
// wraparound scan from current_idx=5 always landed on slot 0 first no
// matter how many ticks ran — slots 1-4 were never reached, in an
// infinite loop. A per-partition cursor doesn't have this failure mode:
// each partition remembers its OWN last-scheduled index independent of
// which OTHER partition ran in between, so PARTITION_SYSTEM's rotation
// (0, 1, 2, 3, 4, 0, ...) keeps advancing regardless of how many times
// some other partition's turn interleaves with it. Same category of bug
// as Phase 5's reg_disp() off-by-one and Phase 6's RV64 jalr bug — caught
// by execution, not visible from reading the code.

// Within `partition_id` only, finds the next runnable process after that
// partition's own cursor (wrapping), never returning `exclude_idx` (the
// process schedule_ring3() just preempted — same "don't immediately
// reschedule the process we just suspended" property the pre-Phase-12
// flat scan had, preserved here as an explicit parameter instead of an
// implicit search-base). Returns the proc_table[] index and advances that
// partition's cursor to it, or -1 if partition_id has no other eligible
// process (the sole survivor in a single-process partition, after
// excluding itself — schedule_ring3()'s existing "!next -> resume
// current immediately" fallback handles that case, unchanged).
// Navigator-Parity Gap Roadmap Phase 4: priority is layered on top of the
// existing per-partition round-robin cursor rather than replacing it. Three
// passes over the SAME cursor -- HIGH first, then NORMAL, then LOW -- so any
// runnable HIGH-priority process in the partition is always offered a turn
// before a NORMAL one gets considered, and any NORMAL before any LOW (strict
// priority scheduling), while still round-robining fairly *within* whichever
// tier actually has runnable work (the cursor only ever advances to the slot
// that was chosen, so the next call resumes from there regardless of which
// tier it came from). When every process in a partition is the default
// PROC_PRIO_NORMAL (true for any deployment that never touches priority),
// the HIGH pass always finds nothing and falls straight through to the
// NORMAL pass, which is byte-for-byte the pre-Phase-4 scan -- confirmed by
// the new host test asserting identical ordering when no priority is set.
static int pick_next_process_in_partition(uint32_t partition_id, int exclude_idx) {
    for (int tier = PROC_PRIO_HIGH; tier <= PROC_PRIO_LOW; tier++) {
        int start = g_last_index_in_partition[partition_id];
        for (int step = 1; step <= PROC_MAX; step++) {
            int idx = (start + step) % PROC_MAX;
            if (idx == exclude_idx) continue;
            if (proc_runnable(&proc_table[idx]) &&
                proc_table[idx].partition_id == partition_id &&
                proc_table[idx].priority == (ProcPriority)tier) {
                g_last_index_in_partition[partition_id] = idx;
                return idx;
            }
        }
    }
    return -1;
}

// ─── The one resume-frame builder (Seed Kernel Phase 1.5, E1's fourth shape) ─
// Every "switch the CPU to `next`" path builds the SAME 20-qword frame, and
// all three consumers — schedule_ring3()'s timer preemption, the park/handoff
// switch (kernel_switch_next), and E1's kernel_yield_to_ring3() — must agree on
// it byte for byte. Factored out here when E1 added a fourth resume shape, so
// the new case cannot drift from the three that were already working:
//
//   [0..14]  GPRs in TaskContext order — r15, r14, r13, r12, r11, r10, r9,
//            r8, rbp, rdi, rsi, rdx, rcx, rbx, rax. Deliberately the order
//            isr32_stub pushes them in, so the matching pop sequence in the
//            switch restores the right registers and [9] is rdi (the resume
//            entry points take their ProcessDescriptor* in rdi).
//   [15..19] the iretq frame: rip, cs, rflags, rsp, ss.
//
// Four shapes:
//  - resume_sysret=1: iretq to kernel code — cap_sysret_resume(pd) on the
//    process's own fresh syscall stack, which jumps straight into
//    .syscall_return: the ORIGINAL entry frame (from the process's send or
//    yield syscall) is still on its stack, so it sysrets to ring-3 as if
//    the syscall had taken a while. (Phase 1.5 immediate wake: the sender
//    of a message that woke a parked receiver hands the CPU to it here.)
//  - resume_kernel=1: iretq to kernel code — cap_recv_resume(pd) on the
//    process's own fresh syscall stack (CS=0x08/SS=0x10), which re-runs the
//    parked recv and then jumps to .syscall_return to sysret to ring-3.
//  - resume_control=1 (E1): iretq to kernel code —
//    kernel_resume_control_plane() on the CONTROL PLANE'S OWN saved kernel
//    stack (pd->kernel_rsp, i.e. the Ring-0 frame kernel_yield_switch pushed
//    when it yielded). That trampoline pops the six callee-saved registers
//    and rets back into the yield call site, so the Ring-0 foreground loop
//    continues exactly where it left off.
//  - otherwise:        iretq to the process's saved ring-3 context.
static inline uint64_t proc_rdtsc(void) {
    uint32_t lo, hi;
    __asm__ volatile("rdtsc" : "=a"(lo), "=d"(hi));
    return ((uint64_t)hi << 32) | lo;
}

static void proc_build_resume_frame(struct ProcessDescriptor* next, uint64_t* f) {
    /* The CPL-3 entry point (timer IRQ, fault, syscall gate) must not land on
     * the static low .bss interruption_stack: a low-linked ET_EXEC's text can
     * cover that address, so the CPU would write an interrupt frame over the
     * task's code. Point RSP0 at the task's own kernel syscall stack, which
     * is supervisor-mapped in every user page table. */
    if (next->syscall_stack_top != 0)
        tss_set_rsp0(next->syscall_stack_top);
    /* E7 §5.3 (the plan's increment 4): FSBASE follows the task being
     * switched IN to — one wrmsr at the single frame-builder every switch
     * path honours (timer schedule_ring3, kernel_switch_next, the control-
     * plane yield), so two Linux tasks in a row can never carry each
     * other's TLS and every other task returns to base 0 rather than a
     * leftover. No personality branch: the invariant is the mechanism. */
    user_write_fs_base(next->fs_base);
    /* E7 increment 21 (hardening): the switch-TO ledger, at the one builder
     * every switch path honours — the wait for the replayed sidecars' parked
     * posture reads it as "this environment is still being scheduled", so
     * boot I/O that keeps a driver runnable no longer looks like a posture
     * that will never arrive (process.h's field comment). */
    next->switches++;
    next->switch_tsc = proc_rdtsc();
    for (int i = 0; i < 15; i++) f[i] = 0;
    if (next->resume_sysret) {
        next->resume_sysret = 0;
        f[9]  = (uint64_t)next;              /* rdi — cap_sysret_resume arg */
        f[15] = (uint64_t)cap_sysret_resume; /* rip — kernel code */
        f[16] = 0x08;                        /* cs — kernel code */
        f[17] = 0x202;                       /* rflags — IF on */
        f[18] = next->syscall_stack_top;     /* rsp — fresh syscall stack */
        f[19] = 0x10;                        /* ss — kernel data */
    } else if (next->resume_kernel) {
        next->resume_kernel = 0;
        f[9]  = (uint64_t)next;              /* rdi — cap_recv_resume arg */
        f[15] = (uint64_t)cap_recv_resume;   /* rip — kernel code */
        f[16] = 0x08;
        f[17] = 0x202;
        f[18] = next->syscall_stack_top;
        f[19] = 0x10;
    } else if (next->resume_control) {
        next->resume_control = 0;
        f[9]  = (uint64_t)next;              /* rdi — unused by the trampoline
                                              * (it pops the saved frame), kept
                                              * for debuggers and invariance */
        f[15] = (uint64_t)kernel_resume_control_plane;
        f[16] = 0x08;                        /* cs — kernel code */
        f[17] = 0x202;                       /* rflags — IF on */
        f[18] = next->kernel_rsp;            /* rsp — the saved Ring-0 frame */
        f[19] = 0x10;                        /* ss — kernel data */
    } else {
        uint64_t* src = (uint64_t*)&next->ring3_ctx;
        for (int i = 0; i < 20; i++) f[i] = src[i];
    }
}

// ─── POSIX-Environments E1: the unified-boot control plane ──────────────────
// See process.h for the design. The pieces here are the descriptor lookup,
// the yield (called from the Ring-0 foreground loops), the deadline hook
// (called from the timer ISR), and the resume-frame shape that the timer's
// schedule_ring3() and kernel_switch_next() both honour.

// The one descriptor with is_control_plane set, or NULL on a boot that never
// planted one (every boot except the unified entry — the check is a scan of
// the same 16 slots every other scheduler query already walks).
static struct ProcessDescriptor* control_plane_desc(void) {
    for (int i = 0; i < PROC_MAX; i++)
        if (proc_table[i].active && proc_table[i].is_control_plane)
            return &proc_table[i];
    return NULL;
}

int proc_control_plane_enabled(void) {
    return control_plane_desc() != NULL;
}

int proc_control_plane_parked(void) {
    struct ProcessDescriptor* cp = control_plane_desc();
    return cp && cp->state == PROC_BLOCKED && cp->yield_deadline != 0;
}

// Plant the pseudo-process. pid 1 is below alloc_pid()'s 100 floor and
// next_pid's 100 start, so it can never collide with a real sidecar or an
// HTTP-spawned program; state PROC_BLOCKED keeps it out of every scheduler
// pick until its first yield; waiting_chan is CAP_NONE so the park/wake
// matching can never treat it as a channel waiter. It owns no frames, no
// syscall stack and no cap table — its kernel_rsp/kernel_cr3 are the
// saved Ring-0 continuation, written by kernel_yield_switch alone.
int proc_control_plane_init(void) {
    if (control_plane_desc()) return 1;   /* idempotent */
    /* Slot 0 is EXCLUDED, and searched from the TOP down, for one reason:
     * boot_plant_parent() (kernel/boot_image.c) memsets proc_table[0]
     * unconditionally and plants the kernel-context spawn parent there. This
     * function runs BEFORE it (kernel_main's step 7d-ante, ahead of
     * launch_init_sidecar), so a control plane that took "the first free
     * slot" would be silently erased by the boot parent a few hundred lines
     * later — the descriptor gone, kernel_yield_to_ring3 a no-op, and the
     * Ring-3 world never scheduled (observed: `[SIDECAR] boot parent planted:
     * slot0 ...` landing on top of `[E1] control plane planted as PID 1`).
     * Taking the highest free slot instead makes that collision impossible
     * whatever order the two plant. */
    struct ProcessDescriptor* cp = NULL;
    for (int i = PROC_MAX - 1; i > 0; i--) {
        if (!proc_table[i].active) { cp = &proc_table[i]; break; }
    }
    if (!cp) {
        kernel_serial_print(
            "[E1] control plane: no free process slot — unified boot will not "
            "share the CPU with Ring-3 work\n");
        return 0;
    }
    memset(cp, 0, sizeof(*cp));
    cp->group_index    = LINUX_GROUP_NONE;  /* never a thread-group member */
    cp->pid            = 1;
    cp->name[0] = 'k'; cp->name[1] = 'p'; cp->name[2] = 'l';
    cp->name[3] = 'a'; cp->name[4] = 'n'; cp->name[5] = 'e'; cp->name[6] = '\0';
    cp->owner_uid      = 0;
    cp->partition_id   = PARTITION_SYSTEM;
    cp->priority       = PROC_PRIO_NORMAL;
    cp->state          = PROC_BLOCKED;   /* not a candidate until it yields */
    cp->waiting_chan   = CAP_NONE;
    cp->is_control_plane = 1;
    cp->active         = 1;
    /* proc_count is deliberately NOT incremented: it counts Ring-3 processes
     * created through process_create/program_spawn/cap_create_sidecar (the
     * boot parent planted by boot_image.c does the same). */
    kernel_serial_printf(
        "[E1] control plane planted as PID 1 'kplane' in PARTITION_SYSTEM "
        "(proc slot %u; slot 0 belongs to the boot parent)\n",
        (unsigned)(cp - proc_table));
    return 1;
}

// The budget default lives in process.h (PROC_CONTROL_PLANE_BUDGET_TICKS) so
// the call sites name the same number this file falls back to.

void kernel_yield_to_ring3(uint32_t budget_ticks) {
    struct ProcessDescriptor* cp = control_plane_desc();
    if (!cp) return;                       /* not a unified boot */

    /* Pick BEFORE parking: proc_runnable() requires SUSPENDED, and we are
     * RUNNING, so we can never pick ourselves. */
    struct ProcessDescriptor* next = pick_next_runnable();
    if (!next) return;                     /* nothing Ring-3 to run: keep going */

    cp->state          = PROC_BLOCKED;
    cp->resume_control = 0;
    cp->yield_deadline = kernel_tick_counter +
                         (budget_ticks ? budget_ticks
                                       : PROC_CONTROL_PLANE_BUDGET_TICKS);

    /* The address space the control plane runs in is the one it must be
     * resumed into — captured here rather than at plant time so it is true by
     * construction (the boot's kernel PML4 today, and whatever the foreground
     * loop is actually running under if that ever changes). Every Ring-3
     * clone shares the kernel half of the page tables, so a different CR3
     * could not have been observed; recording the real one costs nothing and
     * removes the assumption. */
    uint64_t cp_cr3;
    __asm__ volatile("mov %%cr3, %0" : "=r"(cp_cr3));
    cp->cr3        = cp_cr3;
    cp->kernel_cr3 = cp_cr3;

    /* Same bookkeeping kernel_switch_next()/schedule_ring3() do before a
     * switch: the target's syscalls must land on ITS OWN syscall stack, and
     * it must read as the running process. */
    if (next->syscall_stack_top != 0)
        per_cpu_data[0].kernel_rsp = next->syscall_stack_top;
    next->state = PROC_RUNNING;

    uint64_t f[20];
    proc_build_resume_frame(next, f);

    kernel_serial_printf("[E1] yield: control plane -> PID %u '%s' (budget %u ticks)\n",
                         next->pid, next->name, budget_ticks);

    /* Saves this kernel continuation into cp->kernel_rsp, switches CR3 to
     * the target and iretqs into its frame (process_enter.asm). Returns here
     * — via kernel_resume_control_plane — after the budget expires, which is
     * why nothing after this call may be conditional on it not returning. */
    kernel_yield_switch(&cp->kernel_rsp, next->cr3, f);
}

// (defined below, after its caller — a static forward declaration so
// proc_control_plane_tick's call above resolves in the same translation
// unit).
static void proc_strand_diag_tick(void);

void proc_control_plane_tick(void) {
    /* L5 scheduler-wedge diagnostic — runs FIRST, every tick, before the
     * control-plane early returns below, so it also observes while a
     * Ring-3 process (or the hlt park loop) is the one being interrupted. */
    proc_strand_diag_tick();
    struct ProcessDescriptor* cp = control_plane_desc();
    if (!cp || cp->state != PROC_BLOCKED || cp->yield_deadline == 0) return;
    if (kernel_tick_counter < cp->yield_deadline) return;
    cp->yield_deadline = 0;
    cp->state          = PROC_SUSPENDED;
    cp->resume_control = 1;   /* resume via the kernel-context iretq path */
}

// ─── L5 scheduler-wedge diagnostic (one-shot per PID, timer cadence) ────────
// The live L5 arm found a woken process that the scheduler never picked
// again: `[CAP] woken PID 104 (channel 10)` printed, the message stayed in
// its channel queue (every later env_console_write refused with queued=0
// while qdepth>0), init's heartbeat kept ticking and every OTHER partition
// kept getting turns. Static reading of the whole picker chain
// (pick_next_runnable -> pick_next_partition ->
// pick_next_process_in_partition) shows the within-partition scan covers
// every slot and proc_runnable() only asks for SUSPENDED plus a resume
// context — exactly what the wake leaves behind — so the live descriptor
// must have departed from what any of these code paths write, and no
// amount of reading says which. This watchdog prints the full descriptor
// (one line, once per PID per posture episode) for every process sitting
// in a state no pick can consume:
//
//  (a) SUSPENDED with resume_kernel/resume_sysret/resume_control set —
//      "woken, waiting for a pick" — for PROC_STRAND_DIAG_TICKS ticks. A
//      healthy woken process is picked within one partition rotation
//      (single-digit ticks); 500 ticks (5 s) is ~100x headroom and well
//      inside the L5 failure's 20 s window.
//  (b) BLOCKED with NO wait registered (waiting_nchans == 0,
//      waiting_chan == CAP_NONE, waiting_deadline == 0) — "parked on
//      nothing", i.e. no cap_wake_chan()/deadline tick can ever find it.
//  (c) SUSPENDED but NOT proc_runnable() (no kernel_rsp, no ring3_ctx, no
//      resume flag) — "suspended with nothing to resume from": no pick
//      will ever take it and no wake applies, the same wedge reached by a
//      different corruption shape than (a).
//  (d) more than one active Ring-3 descriptor in PROC_RUNNING — on a
//      single CPU at most one process can actually be executing, so a
//      second RUNNING descriptor is one that believes it runs while no
//      switch ever resumes it (schedule_ring3's find-current scan takes
//      the first match and saves/rotates from there).
//
// Paused partitions are excluded from (a)/(b): a frozen partition
// legitimately holds woken-but-unscheduled tasks for the whole pause (the
// P1a quiesce posture — cap_park_deadline_tick defers its wakes for
// exactly this reason), and printing them would bury the real finding.
// The scan is O(PROC_MAX) per tick and prints at most once per PID per
// episode, so a healthy boot emits nothing.
#define PROC_STRAND_DIAG_TICKS 500
static uint64_t g_strand_since[PROC_MAX];    /* tick the posture was first seen, 0 = none */
static uint8_t  g_strand_printed[PROC_MAX];  /* already reported this episode */
static uint8_t  g_strand_running_printed;    /* detector (c) one-shot for the boot */

/* Formatting entry point for proc_strand_diag_print(): the caller holds the
 * TX lock, so this must not acquire it again (kernel_io.h: the lock is
 * bounded, not reentrant). */
static void proc_strand_diag_body(const char* fmt, ...) {
    va_list ap;
    va_start(ap, fmt);
    kernel_serial_vprintf_locked(fmt, ap);
    va_end(ap);
}

static int proc_strand_diag_print(const struct ProcessDescriptor* pd,
                                  const char* why) {
    /* A DIAGNOSTIC MAY BE LATE; IT MAY NOT TEAR EVIDENCE. kernel_serial_printf
     * holds the TX lock for its whole line, but that hold is BOUNDED
     * (SERIAL_TX_SPIN_LIMIT, ~2 ms) while a line this long takes far longer
     * than that to shift out of the 115200-baud UART — so a second writer
     * gives up and prints anyway, byte-interleaved. Measured on the 2-vCPU TCG
     * gate: this line landed INSIDE the pour's "[ENV_PAYLOAD] linux task ...
     * adopted at ... form=3 held=1 stop=spent" line and split it, reddening
     * the gate's B2 for a line that was never wrong.
     *
     * The acquire is the NON-WAITING one: this runs in the timer tick, and a
     * bounded spin here is not cheap -- under -accel kvm each `pause` of that
     * budget is a VM exit, so a busy port would stall the tick (and with it
     * the guest whose line it is trying not to tear) for far longer than the
     * line it protects; measured 2026-12-01, the teeth arm's control replay
     * stopped mid-adoption on the spin form of exactly this call. A busy port
     * now costs one atomic: skip this tick and retry on the next, because the
     * caller only marks the episode printed when this returns 1. The body is
     * printed through the un-locking entry point since we already hold it. */
    if (!kernel_serial_tx_try_lock()) return 0;
    proc_strand_diag_body(
        "[PROC][STRAND] %s PID %u '%s' act=%u state=%u prio=%u part=%u "
        "park=%u req=0x%lx wch=0x%x wn=%u wd=%lu krsp=0x%lx hr3=%u "
        "rk=%u rs=%u rc=%u ctl=%u ticks=%lu\n",
        why, pd->pid, pd->name, pd->active, (unsigned)pd->state,
        (unsigned)pd->priority, pd->partition_id, pd->park_syscall,
        (unsigned long)pd->park_req, (unsigned)pd->waiting_chan,
        pd->waiting_nchans, (unsigned long)pd->waiting_deadline,
        (unsigned long)pd->kernel_rsp, pd->has_ring3_ctx, pd->resume_kernel,
        pd->resume_sysret, pd->resume_control, pd->is_control_plane,
        (unsigned long)kernel_tick_counter);
    kernel_serial_tx_unlock();
    return 1;
}

static void proc_strand_diag_tick(void) {
    uint64_t now  = kernel_tick_counter;
    int      nrun = 0;   /* detector (c): active Ring-3 descriptors RUNNING */
    for (int i = 0; i < PROC_MAX; i++) {
        struct ProcessDescriptor* pd = &proc_table[i];
        if (!pd->active) {
            g_strand_since[i]   = 0;
            g_strand_printed[i] = 0;
            continue;
        }
        int paused = partition_is_paused(pd->partition_id);
        int strand_a = !paused && pd->state == PROC_SUSPENDED &&
                       (pd->resume_kernel || pd->resume_sysret ||
                        pd->resume_control);
        int strand_b = !paused && !pd->is_control_plane &&
                       pd->state == PROC_BLOCKED &&
                       pd->park_syscall != SYS_LINUX_VFORK_RESUME &&
                       pd->waiting_nchans == 0 &&
                       pd->waiting_chan == CAP_NONE &&
                       pd->waiting_deadline == 0;
        int strand_c = !paused && pd->state == PROC_SUSPENDED &&
                       pd->kernel_rsp == 0 && !pd->has_ring3_ctx &&
                       !pd->resume_kernel && !pd->resume_sysret &&
                       !pd->resume_control;
        if ((pd->state == PROC_RUNNING) && !pd->is_control_plane) nrun++;

        const char* why = NULL;
        if      (strand_a) why = "woken-never-picked";
        else if (strand_b) why = "blocked-no-wait";
        else if (strand_c) why = "suspended-unrunnable";
        if (!why) {
            g_strand_since[i] = 0;
            g_strand_printed[i] = 0;
            continue;
        }
        if (g_strand_since[i] == 0) g_strand_since[i] = now ? now : 1;
        if (g_strand_printed[i]) continue;
        if (now - g_strand_since[i] < PROC_STRAND_DIAG_TICKS) continue;
        if (proc_strand_diag_print(pd, why)) g_strand_printed[i] = 1;
    }
    if (nrun > 1 && !g_strand_running_printed) {
        g_strand_running_printed = 1;
        for (int i = 0; i < PROC_MAX; i++) {
            struct ProcessDescriptor* pd = &proc_table[i];
            if (!pd->active || pd->state != PROC_RUNNING ||
                pd->is_control_plane) continue;
            proc_strand_diag_print(pd, "multi-running");
        }
    }
}

// ─── schedule_ring3 ──────────────────────────────────────────────────────────
// Called from isr32_stub (Ring-3 timer preemption path).
// ctx_rsp points to a 20-qword area on the interrupt stack:
//   [0..14] = GPRs in struct TaskContext order (r15 first, rax last)
//   [15..19] = CPU iretq frame (rip, cs, rflags, user_rsp, user_ss)
//
// Partition-fair round-robin (Phase 12) between RUNNING/SUSPENDED Ring-3
// processes — see pick_next_partition()/pick_next_process_in_partition()
// above for the algorithm. Writes the chosen process's context to the
// The one teardown a deferred kill gets, wherever the scheduler catches the
// task. The stack report runs BEFORE proc_clear_resume_state() drops the
// poison identity, and the three teardown steps mirror process_kill()'s for a
// target that is not executing.
static void proc_deferred_teardown(struct ProcessDescriptor* pd) {
    kernel_serial_printf(
        "[PROC] PID %u '%s' deferred teardown (killed while running)\n",
        pd->pid, pd->name);
    /* E7 TG-1 I2: a deferred kill on any group member is group-fatal. Each
     * member is released as the sweep reaches it; the last one destroys the
     * shared resources exactly once. */
    {
        struct LinuxThreadGroup* lg = linux_group_of(pd);
        if (lg) {
            if (linux_descriptor_release(pd))
                linux_group_release_all(lg);
            return;
        }
    }
    linux_stack_maybe_report(pd, "exit");
    proc_clear_resume_state(pd);
    if (pd->personality != PROC_PERSONALITY_LINUX) {
        cap_table_teardown(pd->pid);
        user_destroy_page_table(pd->cr3);
    }
    proc_free_syscall_stack(pd);
    linux_group_clear_identity(pd);
    pd->active = 0;
    proc_count--;
    if (pd->personality != PROC_PERSONALITY_LINUX)
        proc_kill_linux_children(pd->pid);
}

// interrupt stack and returns ctx_rsp (same pointer; caller pops GPRs +
// iretq from the updated stack).
uint64_t schedule_ring3(uint64_t ctx_rsp) {
    uint64_t* frame = (uint64_t*)ctx_rsp;

    // Find current running Ring-3 process (Phase 1.5: async children never
    // call kernel_enter_ring3, so kernel_rsp may be 0 while has_ring3_ctx=1)
    struct ProcessDescriptor* current = NULL;
    int current_idx = -1;
    for (int i = 0; i < PROC_MAX; i++) {
        if (proc_table[i].active &&
            proc_table[i].state == PROC_RUNNING &&
            (proc_table[i].kernel_rsp != 0 || proc_table[i].has_ring3_ctx)) {
            current     = &proc_table[i];
            current_idx = i;
            break;
        }
    }
    if (!current) return ctx_rsp;  /* nothing to schedule */

    // Save current Ring-3 context from interrupt stack
    uint64_t* dst = (uint64_t*)&current->ring3_ctx;
    for (int i = 0; i < 20; i++) dst[i] = frame[i];
    current->has_ring3_ctx = 1;   /* ring3_ctx now holds a real frame */

    /* A timer tick can be pending from a long IF=0 kernel path (for example
     * the yield/refusal diagnostic prints). When it fires immediately after
     * a switch-in it preempts the new task before its first user instruction;
     * rotating here would livelock that task behind the process that printed.
     * If this task was switched in less than 1 ms ago, charge the tick to the
     * previous slice and resume it as-is. */
    if (!current->pending_teardown && current->switch_tsc != 0) {
        uint64_t now = proc_rdtsc();
        uint64_t hz  = kernel_timer_tsc_hz();
        uint64_t guard = hz ? hz / 1000 : 1000000ull;
        if (now >= current->switch_tsc &&
            now - current->switch_tsc < guard)
            return ctx_rsp;   /* state stays PROC_RUNNING */
    }

    current->state = PROC_SUSPENDED;

    /* Phase 2: a deferred kill (self-kill / cross-CPU) targeted this
     * process while it was running. Its context is saved above, so it is
     * no longer executing; run the FULL teardown right here. This is safe
     * for the same reason process_exit()'s teardown is: from here on the
     * kernel's execution lives in the shared kernel half of the page
     * tables (never freed), and the freed frames' contents stay physically
     * intact until the CR3 switch below — no allocation can re-hand them
     * in between (single CPU, IF=0 inside the timer ISR). Making the
     * process inactive now also excludes it from the pick below. */
    if (current->pending_teardown) {
        proc_deferred_teardown(current);
    }

    /* A deferred kill is a property of the kill, not of which task the timer
     * happened to interrupt. The target can park in a syscall, be held, or be
     * switched away before the tick that would have found it RUNNING, so sweep
     * the rest of the table here — the one place that runs with a saved
     * context and a stable page table, before the next pick. The current task
     * was handled above; a RUNNING entry here would be it (single CPU), so the
     * state check is also the double-teardown guard. */
    for (int i = 0; i < PROC_MAX; i++) {
        struct ProcessDescriptor* pd = &proc_table[i];
        if (!pd->active || !pd->pending_teardown || pd->state == PROC_RUNNING) continue;
        proc_deferred_teardown(pd);
    }

    // Phase 12: pick a partition first (round-robin, skipping ones with
    // nothing runnable), then pick a process within it.
    struct ProcessDescriptor* next = NULL;
    uint32_t chosen_partition;
    if (pick_next_partition(g_last_partition_scheduled, &chosen_partition)) {
        int next_idx = pick_next_process_in_partition(chosen_partition, current_idx);
        if (next_idx >= 0) {
            next = &proc_table[next_idx];
            g_last_partition_scheduled = chosen_partition;
        }
    }

    if (!next) {
        if (!current->active) {
            /* The only runnable process was just torn down by a deferred
             * kill — nothing is left to resume. Mirrors process_exit()'s
             * async-exit halt path (same shape: no runnable process, the
             * BSP parks rather than iretq'ing into a dead address space). */
            kernel_serial_print(
                "[PROC] deferred kill left no runnable process; halting.\n");
            for (;;) __asm__ volatile("hlt");
        }
        // Only one Ring-3 process — resume it immediately
        current->state = PROC_RUNNING;
        return ctx_rsp;   /* frame already has correct context */
    }

    // Yielded mid-syscall (immediate-wake handoff, an explicit yield), a
    // woken blocking park, E1's parked control plane, or a plain Ring-3
    // context — one builder for all four shapes, see its comment above.
    // (GS here is 0 — we interrupted Ring-3 — which is exactly the state
    // cap_recv_resume/kernel_resume_control_plane both expect.)
    proc_build_resume_frame(next, frame);
    next->state = PROC_RUNNING;

    // Phase 1.5: the next process's syscalls must land on ITS OWN syscall
    // stack — [gs:8] is read by syscall_entry_stub on its next entry. The
    // control plane has none (it is Ring-0 and only runs with GS_BASE == 0);
    // leaving [gs:8] alone keeps the last Ring-3 process's value until that
    // process is scheduled again, which is what its own syscall would need.
    if (next->syscall_stack_top != 0)
        per_cpu_data[0].kernel_rsp = next->syscall_stack_top;

    // Switch to the next process's page table
    __asm__ volatile("mov %0, %%cr3" : : "r"(next->cr3) : "memory");

    return ctx_rsp;
}

// ─── process_find_current ────────────────────────────────────────────────────
// Phase 7: identical scan to the one schedule_ring3() does internally to
// find "the process currently executing" — active, PROC_RUNNING, and
// actually entered via kernel_enter_ring3 (kernel_rsp != 0). Used by
// simi_runtime.c's authority-checked RESOLVE to find the calling
// process's owner_uid. Returns NULL when called from pure kernel context
// (no Ring-3 process running), which callers should treat as uid 0 /
// ROLE_SYSTEM_KERNEL — always-passes, per catalog_check_access().
/* Weak default (the cap.c convention: host-testable in isolation, the real
 * kernel overrides): "this is the BSP" — every host test and any boot
 * without smp.c linked keeps pre-existing behaviour unchanged. The strong
 * override in kernel/smp.c reads the LAPIC id. */
__attribute__((weak)) int smp_on_bsp(void) { return 1; }

/* While smp_uniprocessor_tick() runs from syscall context (single-vCPU
 * boots have no AP to run microkernel_service_poll), the kernel services it
 * drives must see kernel context, exactly as they do on an AP or from the
 * BSP's idle loops. Otherwise cap_send_msg(0, ...) would find the calling
 * Ring-3 process and cap_maybe_handoff would suspend it mid-syscall. */
static int g_kernel_service_poll_depth;

void proc_kernel_service_enter(void) {
    g_kernel_service_poll_depth++;
}

void proc_kernel_service_leave(void) {
    if (g_kernel_service_poll_depth > 0)
        g_kernel_service_poll_depth--;
}

struct ProcessDescriptor* process_find_current(void) {
    if (g_kernel_service_poll_depth > 0) return 0;
    /* Off the BSP there is NO Ring-3 process, and saying otherwise is
     * fatal. Ring-3 runs only under BSP machinery — the timer's
     * schedule_ring3, the control plane's kernel_yield_to_ring3, and the
     * syscall entry itself (LSTAR / EFER.SCE / STAR / the per-core GS
     * MSRs are armed by syscall_gate_init() on the BSP alone; an AP's
     * trampoline sets only EFER.LME for long mode). But proc_table is
     * SHARED, so a plain scan from an AP returns THE BSP'S RUNNING
     * PROCESS — and every consumer that acts on "the current process"
     * then acts on it from the wrong core. That is exactly how the L5
     * live arms died: the net service's reply is sent from the AP's
     * microkernel_service_poll, its cap_send_msg -> cap_wake_chan found
     * the BSP's running process via this scan, cap_maybe_handoff handed
     * the CPU to the woken peer ON THE AP, and the resume's sysretq
     * #UDed there — EFER.SCE is clear on every AP (QEMU's crash dump:
     * #UD at syscall_return_path+3, EFER=0x500, then #GP pushing onto
     * the garbage stack RSP=f000ff53f000ff53, then the triple fault —
     * caught with -d int after three live arms died one line after a
     * `[CAP] send handoff:` print). Answering NULL on an AP is the
     * correct semantics, not a workaround: no Ring-3 process is running
     * here, the wake still marks its target runnable, and the BSP's own
     * scheduler picks it up on its next tick — one tick of handoff
     * latency in exchange for the machine staying alive. */
    if (!smp_on_bsp()) return 0;
    /* E7 TG-1 I4: a GROUP can have more than one RUNNING thread (the leader
     * spins in ring 3 while a sibling is inside a syscall), so "first
     * RUNNING" is not "the caller" — it returned the leader for a sibling's
     * trap, which made that sibling's cap_maybe_handoff read the LEADER's
     * park_syscall (0), hand the CPU away mid-forward, and leave the reply
     * queued with nobody parked to wake. The per-CPU syscall-stack top is
     * written by both switches (schedule_ring3 and kernel_switch_next) to
     * the descriptor they are entering and stays fixed for the whole
     * syscall, so it names the executing THREAD exactly. Stacks are
     * per-descriptor, so the match is unique. The scan below stays as the
     * fallback for kernel-context callers and stacks that predate the
     * field. */
    for (int i = 0; i < PROC_MAX; i++) {
        if (proc_table[i].is_control_plane) continue;
        if (!proc_table[i].active || proc_table[i].state != PROC_RUNNING)
            continue;
        if (proc_table[i].syscall_stack_top != 0 &&
            proc_table[i].syscall_stack_top == per_cpu_data[0].kernel_rsp)
            return &proc_table[i];
    }
    for (int i = 0; i < PROC_MAX; i++) {
        /* E1: the control plane is NOT a Ring-3 process. It is excluded here
         * deliberately, so every "who is asking?" caller keeps its pre-E1
         * answer while the Ring-0 foreground loop runs: cap_current_pid()
         * still returns 0 (the kernel capability table), cap_wait_chan()
         * still reports "kernel context, cannot park, retry", and
         * simi_runtime's RESOLVE still sees uid 0. Without this the parked
         * control plane's saved kernel_rsp would make it look like a running
         * Ring-3 process the moment its descriptor was in PROC_RUNNING. */
        if (proc_table[i].is_control_plane) continue;
        if (proc_table[i].active &&
            proc_table[i].state == PROC_RUNNING &&
            (proc_table[i].kernel_rsp != 0 || proc_table[i].has_ring3_ctx)) {
            return &proc_table[i];
        }
    }
    return NULL;
}

// ─── Capability-layer hooks (Seed Kernel Phase 1) ────────────────────────────
// Strong definitions that override cap.c's weak defaults in the real kernel
// (cap.c defines the weak versions so it can be host-tested in isolation;
// tests/cap_lifecycle_host_test.c overrides both with fake pids/pml4s).
uint32_t cap_current_pid(void) {
    struct ProcessDescriptor* p = process_find_current();
    return p ? p->pid : 0;   /* 0 = kernel context: uses the kernel cap table */
}

uint64_t cap_proc_cr3(uint32_t pid) {
    for (int i = 0; i < PROC_MAX; i++) {
        if (proc_table[i].active && proc_table[i].pid == pid)
            return proc_table[i].cr3;
    }
    return 0;
}

int cap_release_pid(uint32_t pid) { return process_release(pid); }

// ─── Seed Kernel Phase 1.5: blocking cap_recv park / wake ───────────────────
// The kernel side of a blocking recv. cap.c calls cap_wait_chan() when its
// recv found the queue empty with block=1; this parks the CURRENT process
// mid-syscall and switches to the next runnable one. cap_send() calls
// cap_wake_chan() after a successful enqueue, which makes the parked process
// runnable again via the KERNEL resume path (cap_recv_resume).

// Next runnable process, using the same partition-fair pickers the timer
// preemption path uses (round-robin across partitions, then within).
static struct ProcessDescriptor* pick_next_runnable(void) {
    uint32_t chosen_partition;
    if (!pick_next_partition(g_last_partition_scheduled, &chosen_partition))
        return NULL;
    int idx = pick_next_process_in_partition(chosen_partition, -1);
    if (idx < 0) return NULL;
    g_last_partition_scheduled = chosen_partition;
    return &proc_table[idx];
}

/* Switch the CPU to `next` from KERNEL context (a syscall). Never returns.
 *
 * Frame shapes:
 *  - resume_sysret=1: iretq to kernel code — cap_sysret_resume(pd) on the
 *    process's own fresh syscall stack, which jumps straight into
 *    .syscall_return: the ORIGINAL entry frame (from the process's send or
 *    yield syscall) is still on its stack, so it sysrets to ring-3 as if
 *    the syscall had taken a while. (Phase 1.5 immediate wake: the sender
 *    of a message that woke a parked receiver hands the CPU to it here.)
 *  - resume_kernel=1: iretq to kernel code — cap_recv_resume(pd) on the
 *    process's own fresh syscall stack (CS=0x08/SS=0x10), which re-runs the
 *    parked recv and then jumps to .syscall_return to sysret to ring-3.
 *  - otherwise:        iretq to the process's saved ring-3 context.
 *
 * GS: the caller is inside a syscall (GS_BASE == &per_cpu_data[0]), so we
 * swapgs ONCE before the iretq. For a ring-3 frame that lands the user view
 * (GS_BASE=0, the sysret convention); for the kernel-resume frame
 * cap_recv_resume()/cap_sysret_resume() swapgs's back before touching
 * [gs:0]/[gs:8].
 */
__attribute__((noreturn))
static void kernel_switch_next(struct ProcessDescriptor* next) {
    per_cpu_data[0].kernel_rsp = next->syscall_stack_top;
    next->state = PROC_RUNNING;   /* schedule_ring3 does this too — the park
                                     switch must, or the child's syscalls
                                     can't resolve it as the current process */
    uint64_t cr3 = next->cr3;
    uint64_t f[20];
    proc_build_resume_frame(next, f);
    __asm__ volatile("mov %0, %%cr3" : : "r"(cr3) : "memory");
    /* f lives on the abandoned (parked/exiting) kernel stack — its physical
     * frame stays identity-mapped in both page tables, so the pointer
     * remains valid after the CR3 switch. Single asm block: rsp is moved to
     * f and immediately consumed, nothing between that could clobber it. */
    __asm__ volatile(
        "mov %0, %%rsp\n\t"
        "pop %%r15\n\tpop %%r14\n\tpop %%r13\n\tpop %%r12\n\tpop %%r11\n\t"
        "pop %%r10\n\tpop %%r9\n\tpop %%r8\n\tpop %%rbp\n\tpop %%rdi\n\t"
        "pop %%rsi\n\tpop %%rdx\n\tpop %%rcx\n\tpop %%rbx\n\tpop %%rax\n\t"
        "swapgs\n\t"
        "iretq\n\t"
        :
        : "r"(f)
        : "memory");
    __builtin_unreachable();
}

/* Capture the current syscall's entry registers into a CapParkCtx. Reads
 * the per-CPU scratch that syscall_entry_stub saved immediately after its
 * pushes ([gs:0x10..0x50] — r11, rcx, r15..rbp, in push order) and the
 * user RSP from [gs:0]. This is the ONLY safe source for the resume
 * state: the copy of these registers that the stub pushed onto the
 * syscall stack at [top-64..top-8] may be clobbered by the -O2 call
 * chain (do_syscall -> k_chan_* -> ...) BEFORE a late capture (e.g. the
 * handoff capture inside cap_send_msg) runs — the old reads of the stack
 * copy intermittently captured garbage, and resumed processes sysret'd
 * with corrupted callee-saved regs / user RSP and faulted at rip=0 or
 * wrote through a garbage pointer (0xf000ff53f000ff73). The scratch is
 * overwritten by every syscall entry and only read mid-syscall by the
 * current process, so it always describes the CURRENT syscall. The
 * resume rebuild (cap_recv_resume / cap_sysret_resume) pushes these in
 * exactly the order syscall_entry_stub pushed the originals, so
 * .syscall_return's pops still land rcx=user RIP, r11=user RFLAGS.
 * It ALSO snapshots the six Linux argument registers (linux_args,
 * [gs:0x50..0x80)) — E7 increment 13's addition: the round trip must
 * preserve them (Linux changes only rax/rcx/r11 across a syscall; musl
 * holds `act` in r8 across its unmask syscall — the 0x8054bdf fault),
 * and both resume paths re-stamp the per-CPU block from this field
 * because they reach syscall_return_path WITHOUT running the entry
 * stub, whose stores are the only other writer of that block. */
static void proc_capture_entry_regs(struct CapParkCtx* ctx) {
    __asm__ volatile(
        "movq %%gs:0x10, %0\n\t"
        "movq %%gs:0x18, %1\n\t"
        "movq %%gs:0x20, %2\n\t"
        "movq %%gs:0x28, %3\n\t"
        "movq %%gs:0x30, %4\n\t"
        "movq %%gs:0x38, %5\n\t"
        "movq %%gs:0x40, %6\n\t"
        "movq %%gs:0x48, %7\n\t"
        "movq %%gs:0, %8\n\t"
        /* The argument half: read through ONE scratch register (rax) and
         * stored through ONE explicit pointer (%9) — 15 register outputs
         * here would be impossible constraints at -O0 (a fixed rbp leaves 14
         * for 15), which is exactly how the three host tests that #include
         * process.c caught the first attempt. The stores go through the
         * pointer rather than `=m` operands because at -O0 gcc formed the
         * memory addresses from ctx in %rdx and %rcx, then reused those two
         * registers for the captured values — the last two stores landed at
         * (captured gs value + 0x60/0x68) and faulted. The outputs are
         * early-clobber (`=&r`) so the pointer's register cannot be one of
         * them: without it gcc took the input is read before any output is
         * written, put the pointer in %rdx, and then loaded %gs:0x0 into that
         * same %rdx — the stores went to (captured user RSP + offset) and
         * faulted at address 0. */
        "movq %%gs:0x50, %%rax\n\t"
        "movq %%rax, 0(%9)\n\t"
        "movq %%gs:0x58, %%rax\n\t"
        "movq %%rax, 8(%9)\n\t"
        "movq %%gs:0x60, %%rax\n\t"
        "movq %%rax, 16(%9)\n\t"
        "movq %%gs:0x68, %%rax\n\t"
        "movq %%rax, 24(%9)\n\t"
        "movq %%gs:0x70, %%rax\n\t"
        "movq %%rax, 32(%9)\n\t"
        "movq %%gs:0x78, %%rax\n\t"
        "movq %%rax, 40(%9)\n\t"
        : "=&r"(ctx->r11), "=&r"(ctx->rcx), "=&r"(ctx->r15), "=&r"(ctx->r14),
          "=&r"(ctx->r13), "=&r"(ctx->r12), "=&r"(ctx->rbx), "=&r"(ctx->rbp),
          "=&r"(ctx->user_rsp)
        : "r"(ctx->linux_args)
        : "rax", "memory");
}

/* Shared park capture: snapshot the current process's syscall-entry
 * registers into park_ctx (via the per-CPU scratch — see
 * proc_capture_entry_regs) and stash the resume args — the request pointer
 * the resume re-runs and the syscall number to re-run (SYS_SLS_CAP_RECV,
 * SYS_SLS_CHAN_WAIT, or SYS_SLS_CHAN_SEND). park_ctx is consumed by
 * cap_recv_resume()/cap_sysret_resume(), which REBUILD the resume frame
 * from it. */
static void proc_park_capture(struct ProcessDescriptor* cur, void* req,
                              uint32_t syscall_num) {
    proc_capture_entry_regs(&cur->park_ctx);
    cur->park_req      = (uint64_t)req;
    cur->park_syscall  = syscall_num;
}

/* Strong override of cap.c's weak hook. Returns 0 if the process could NOT
 * park (kernel context, or no other runnable process — the caller returns
 * CAP_EAGAIN and the SDK retries); never returns when it parks (the
 * iretq above hands the CPU to another process). */
int cap_wait_chan(uint32_t chan_id, void* recv_req) {
    struct ProcessDescriptor* cur = process_find_current();
    if (!cur) return 0;   /* kernel context: no process to park */
    proc_park_capture(cur, recv_req, SYS_SLS_CAP_RECV);
    cur->waiting_chan  = (uint16_t)chan_id;
    cur->state         = PROC_BLOCKED;
    kernel_serial_printf(
        "[CAP] recv block: parked PID %u on channel %u\n", cur->pid, chan_id);

    struct ProcessDescriptor* next = pick_next_runnable();
    if (!next) {
        /* Nobody to run — don't park; the caller returns CAP_EAGAIN and the
         * SDK retries. This also guarantees at least one runnable process
         * exists whenever a process parks or an async child exits, which is
         * what keeps the async-exit halt path unreachable in practice. */
        cur->state         = PROC_RUNNING;
        cur->waiting_chan  = CAP_NONE;
        kernel_serial_printf(
            "[CAP] recv block: no runnable process; returning EAGAIN\n");
        return 0;
    }
    kernel_serial_printf("[CAP] recv block: switching to PID %u '%s'\n",
                         next->pid, next->name);
    kernel_switch_next(next);   /* noreturn */
    return 1;   /* unreachable */
}

/* ─── E7 TG-1 I3: futex wait/wake, the privileged halves ─────────────────
 * The table arithmetic is kernel/linux_futex.c (host-tested); these three
 * functions are the parts that need a descriptor, the scheduler and the
 * caller's page-table root.
 *
 * A futex waiter does not re-run its trap on wake. It already read the word,
 * compared it and enqueued; the answer is just the syscall's return value. So
 * the resume reuses proc_gate_stop_at_sysret's mapping — park_ctx holds the
 * ENTRY registers captured at the park, and rebuilding the 20-word ring-3
 * frame from it returns to the instruction after `syscall` with rax set. That
 * is deliberately NOT resume_kernel: nothing is executed on the way back, so
 * there is no second wait and no sidecar forward. */
/* Build a "return to ring 3 from a park" frame: the entry registers the park
 * captured, `rax` as the syscall's result, `rip` as where ring 3 resumes.
 * I3's futex wake uses rip = the instruction after `syscall`; I4's lease grant
 * uses rip = the `syscall` instruction itself (a Linux syscall restart), so
 * the same frame shape serves both and neither re-runs kernel code. */
static void linux_park_return_frame(struct ProcessDescriptor* pd, uint64_t rax,
                                    uint64_t rip) {
    const struct CapParkCtx* p = &pd->park_ctx;
    uint64_t* c = (uint64_t*)&pd->ring3_ctx;

    c[0]  = p->r15;  c[1]  = p->r14;  c[2]  = p->r13;  c[3]  = p->r12;
    c[4]  = p->r11;                        /* r11 (the syscall's rflags) */
    c[5]  = p->linux_args[3];              /* r10 */
    c[6]  = p->linux_args[5];              /* r9  */
    c[7]  = p->linux_args[4];              /* r8  */
    c[8]  = p->rbp;
    c[9]  = p->linux_args[0];              /* rdi */
    c[10] = p->linux_args[1];              /* rsi */
    c[11] = p->linux_args[2];              /* rdx */
    c[12] = p->rcx;                        /* rcx: the sysret target */
    c[13] = p->rbx;
    c[14] = rax;
    c[15] = rip;
    c[16] = 0x23;                          /* ring-3 code */
    c[17] = p->r11;                        /* rflags */
    c[18] = p->user_rsp;
    c[19] = 0x1B;                          /* ring-3 data */

    pd->has_ring3_ctx = 1;
    pd->user_rip      = rip;
    pd->user_rsp      = p->user_rsp;
}

/* P1-E vfork: resume a parent parked in linux_vfork_block(). The parent
 * gets the child pid in rax and returns to the instruction after vfork's
 * `syscall`, exactly like the futex deadline/wake resume. Called after the
 * kernel accepts the child's exec image, or when the child leaves without
 * exec. Returns 1 if a parked parent was resumed. */
static int linux_vfork_wake_parent(uint32_t parent_pid, uint32_t child_pid,
                                   const char* why) {
    if (parent_pid == 0 || child_pid == 0) return 0;
    for (int i = 0; i < PROC_MAX; i++) {
        struct ProcessDescriptor* pd = &proc_table[i];
        if (!pd->active || pd->pid != parent_pid) continue;
        if (pd->state != PROC_BLOCKED ||
            pd->park_syscall != SYS_LINUX_VFORK_RESUME)
            return 0;
        linux_park_return_frame(pd, (uint64_t)child_pid,
                                pd->park_ctx.rcx);
        pd->park_syscall = 0;
        pd->park_req = 0;
        pd->state = PROC_SUSPENDED;
        kernel_serial_printf(
            "[E7] vfork resume: parent=%u child=%u after %s\n",
            parent_pid, child_pid, why ? why : "event");
        return 1;
    }
    return 0;
}

static int linux_futex_resume_thread(uint32_t tid, int32_t result) {
    for (int i = 0; i < PROC_MAX; i++) {
        struct ProcessDescriptor* pd = &proc_table[i];

        if (!pd->active || pd->tid != tid) continue;
        if (pd->state != PROC_BLOCKED) return 0;
        if (pd->park_syscall != SYS_LINUX_FUTEX_RESUME) return 0;

        linux_park_return_frame(pd, (uint64_t)(int64_t)result,
                                pd->park_ctx.rcx);
        pd->park_syscall  = 0;
        pd->park_req      = 0;
        pd->state         = PROC_SUSPENDED;
        return 1;
    }
    return 0;
}

int linux_futex_wake_threads_bitset(uint32_t group_id, uint64_t uaddr,
                                    uint32_t count, uint32_t bitset) {
    uint32_t tids[LINUX_FUTEX_WAITERS];
    int found, woken = 0;

    if (count > LINUX_FUTEX_WAITERS) count = LINUX_FUTEX_WAITERS;
    found = linux_futex_wake_collect_bitset(group_id, uaddr, count, bitset,
                                            tids, LINUX_FUTEX_WAITERS);
    for (int i = 0; i < found; i++) {
        if (linux_futex_resume_thread(tids[i], 0))
            woken++;
        else
            kernel_serial_printf(
                "[E7] futex wake: group %u uaddr=0x%lx waiter TID %u has no "
                "parked descriptor\n",
                group_id, (unsigned long)uaddr, tids[i]);
    }
    if (woken > 0) {
        kernel_serial_printf(
            "[E7] futex wake: group %u uaddr=0x%lx woken=%d\n",
            group_id, (unsigned long)uaddr, woken);
        if (bitset != LINUX_FUTEX_BITSET_MATCH_ANY)
            kernel_serial_printf(
                "[E7] futex bitset wake: group %u uaddr=0x%lx bitset=0x%x "
                "woken=%d\n",
                group_id, (unsigned long)uaddr, bitset, woken);
    }
    return woken;
}

int linux_futex_requeue_threads(uint32_t group_id, uint64_t uaddr,
                                uint64_t uaddr2, uint32_t nr_wake,
                                uint32_t nr_requeue) {
    uint32_t tids[LINUX_FUTEX_WAITERS];
    uint32_t requeued = 0;
    int found, woken = 0;

    if (nr_wake > LINUX_FUTEX_WAITERS) nr_wake = LINUX_FUTEX_WAITERS;
    found = linux_futex_requeue_collect(group_id, uaddr, uaddr2, nr_wake,
                                        nr_requeue, tids,
                                        LINUX_FUTEX_WAITERS, &requeued);
    if (found < 0) return found;
    for (int i = 0; i < found; i++) {
        if (linux_futex_resume_thread(tids[i], 0))
            woken++;
        else
            kernel_serial_printf(
                "[E7] futex requeue: group %u uaddr=0x%lx waiter TID %u has "
                "no parked descriptor\n",
                group_id, (unsigned long)uaddr, tids[i]);
    }
    kernel_serial_printf(
        "[E7] futex requeue: group %u uaddr=0x%lx to=0x%lx nr_wake=%u "
        "nr_requeue=%u woken=%d requeued=%u\n",
        group_id, (unsigned long)uaddr, (unsigned long)uaddr2, nr_wake,
        nr_requeue, woken, requeued);
    return woken + (int)requeued;
}

static int linux_futex_pi_read_word(const struct ProcessDescriptor* cur,
                                    uint64_t uaddr, uint32_t* out) {
    uint8_t wb[4];
    if (!cur || !out || !linux_fs_addr_is_user_canonical(uaddr) ||
        linux_user_copy_out(wb, cur->cr3, uaddr, 4) != 0)
        return -LINUX_EFAULT;
    *out = (uint32_t)wb[0] | ((uint32_t)wb[1] << 8) |
           ((uint32_t)wb[2] << 16) | ((uint32_t)wb[3] << 24);
    return 0;
}

static int linux_futex_pi_write_word(const struct ProcessDescriptor* cur,
                                     uint64_t uaddr, uint32_t word) {
    uint8_t wb[4];
    if (!cur || !linux_fs_addr_is_user_canonical(uaddr)) return -LINUX_EFAULT;
    wb[0] = (uint8_t)(word & 0xFFu);
    wb[1] = (uint8_t)((word >> 8) & 0xFFu);
    wb[2] = (uint8_t)((word >> 16) & 0xFFu);
    wb[3] = (uint8_t)((word >> 24) & 0xFFu);
    if (linux_user_copy_in(wb, cur->cr3, uaddr, 4) != 0)
        return -LINUX_EFAULT;
    return 0;
}

int linux_futex_pi_lock(struct ProcessDescriptor* cur, uint32_t group_id,
                        uint64_t uaddr, uint64_t deadline, int try_only) {
    uint32_t word = 0, owner;
    struct ProcessDescriptor* next;
    int rc, enq;

    if (!cur || group_id == 0) return -LINUX_EINVAL;
    rc = linux_futex_pi_read_word(cur, uaddr, &word);
    if (rc != 0) {
        kernel_serial_printf(
            "[E7] futex pi lock at 0x%lx refused: bad user word (EFAULT)\n",
            (unsigned long)uaddr);
        return rc;
    }
    owner = word & LINUX_FUTEX_TID_MASK;
    if (owner == cur->tid) {
        kernel_serial_printf(
            "[E7] futex pi lock: TID %u group %u uaddr=0x%lx refused: "
            "already owned by self (EDEADLK)\n",
            cur->tid, group_id, (unsigned long)uaddr);
        return -LINUX_EDEADLK;
    }
    if (owner == 0 || (word & LINUX_FUTEX_OWNER_DIED_BIT)) {
        rc = linux_futex_pi_write_word(cur, uaddr, cur->tid);
        if (rc != 0) return rc;
        kernel_serial_printf(
            "[E7] futex pi lock: TID %u group %u uaddr=0x%lx acquired\n",
            cur->tid, group_id, (unsigned long)uaddr);
        return 0;
    }
    if (owner != 0) {
        int live_owner = 0;
        for (int i = 0; i < PROC_MAX; i++) {
            if (proc_table[i].active && proc_table[i].tid == owner) {
                live_owner = 1;
                break;
            }
        }
        if (!live_owner) {
            rc = linux_futex_pi_write_word(
                cur, uaddr, cur->tid | LINUX_FUTEX_OWNER_DIED_BIT);
            if (rc != 0) return rc;
            kernel_serial_printf(
                "[E7] futex pi lock: TID %u group %u uaddr=0x%lx acquired "
                "from dead owner=%u (OWNER_DIED)\n",
                cur->tid, group_id, (unsigned long)uaddr, owner);
            return 0;
        }
    }
    if (try_only) {
        kernel_serial_printf(
            "[E7] futex pi trylock: TID %u group %u uaddr=0x%lx refused: "
            "owner=%u (EBUSY)\n",
            cur->tid, group_id, (unsigned long)uaddr, owner);
        return -LINUX_EBUSY;
    }
    if (!(word & LINUX_FUTEX_WAITERS_BIT)) {
        rc = linux_futex_pi_write_word(cur, uaddr,
                                       word | LINUX_FUTEX_WAITERS_BIT);
        if (rc != 0) return rc;
    }
    enq = linux_futex_pi_enqueue(group_id, uaddr, cur->tid, deadline);
    if (enq != 0)
        return enq == -LINUX_EINVAL ? -LINUX_EINVAL : -LINUX_ENOMEM;

    proc_capture_entry_regs(&cur->park_ctx);
    cur->park_req     = 0;
    cur->park_syscall = SYS_LINUX_FUTEX_RESUME;
    cur->state        = PROC_BLOCKED;

    next = pick_next_runnable();
    if (!next) {
        linux_futex_wait_cancel(cur->tid);
        cur->park_syscall = 0;
        cur->state        = PROC_RUNNING;
        kernel_serial_printf(
            "[E7] futex pi lock: TID %u group %u is the only runnable task — "
            "EAGAIN\n", cur->tid, group_id);
        return -LINUX_EAGAIN;
    }
    kernel_serial_printf(
        "[E7] futex pi lock: TID %u group %u uaddr=0x%lx owner=%u parked\n",
        cur->tid, group_id, (unsigned long)uaddr, owner);
    kernel_switch_next(next);
    return 0;
}

int linux_futex_pi_unlock(struct ProcessDescriptor* cur, uint32_t group_id,
                          uint64_t uaddr) {
    uint32_t word = 0, owner, next_tid = 0;
    int rc, taken;

    if (!cur || group_id == 0) return -LINUX_EINVAL;
    rc = linux_futex_pi_read_word(cur, uaddr, &word);
    if (rc != 0) {
        kernel_serial_printf(
            "[E7] futex pi unlock at 0x%lx refused: bad user word (EFAULT)\n",
            (unsigned long)uaddr);
        return rc;
    }
    owner = word & LINUX_FUTEX_TID_MASK;
    if (owner != cur->tid) {
        kernel_serial_printf(
            "[E7] futex pi unlock: TID %u group %u uaddr=0x%lx refused: "
            "owner=%u (EPERM)\n",
            cur->tid, group_id, (unsigned long)uaddr, owner);
        return -LINUX_EPERM;
    }
    taken = linux_futex_pi_collect(group_id, uaddr, &next_tid);
    if (taken < 0) return taken;
    if (taken == 1) {
        rc = linux_futex_pi_write_word(cur, uaddr, next_tid);
        if (rc != 0) return rc;
        if (!linux_futex_resume_thread(next_tid, 0))
            kernel_serial_printf(
                "[E7] futex pi unlock: group %u uaddr=0x%lx waiter TID %u has "
                "no parked descriptor\n",
                group_id, (unsigned long)uaddr, next_tid);
        kernel_serial_printf(
            "[E7] futex pi unlock: group %u uaddr=0x%lx owner=%u handoff=1 "
            "next=%u\n",
            group_id, (unsigned long)uaddr, owner, next_tid);
        return 0;
    }
    rc = linux_futex_pi_write_word(cur, uaddr, 0);
    if (rc != 0) return rc;
    kernel_serial_printf(
        "[E7] futex pi unlock: group %u uaddr=0x%lx owner=%u handoff=0 next=0\n",
        group_id, (unsigned long)uaddr, owner);
    return 0;
}

void linux_futex_pi_owner_died(struct ProcessDescriptor* pd) {
    struct LinuxThreadGroup* g;
    uint32_t gid, tid;

    if (!pd) return;
    g = linux_group_of(pd);
    if (!g || !pd->cr3) return;
    gid = g->group_id;
    tid = pd->tid;
    if (tid == 0) return;

    for (;;) {
        uint64_t target = 0;
        uint32_t next_tid = 0, word = 0;
        int rc;

        for (uint32_t i = 0; i < LINUX_FUTEX_WAITERS; i++) {
            if (!linux_futex_table[i].used) continue;
            if (!linux_futex_table[i].pi) continue;
            if (linux_futex_table[i].group_id != gid) continue;
            if (linux_futex_pi_read_word(pd, linux_futex_table[i].uaddr,
                                         &word) != 0)
                continue;
            if ((word & LINUX_FUTEX_TID_MASK) != tid) continue;
            target = linux_futex_table[i].uaddr;
            break;
        }
        if (target == 0) break;
        if (linux_futex_pi_collect(gid, target, &next_tid) != 1) break;
        rc = linux_futex_pi_write_word(
            pd, target, next_tid | LINUX_FUTEX_OWNER_DIED_BIT);
        if (rc != 0) break;
        if (!linux_futex_resume_thread(next_tid, 0))
            kernel_serial_printf(
                "[E7] futex pi owner died: group %u uaddr=0x%lx waiter "
                "TID %u has no parked descriptor\n",
                gid, (unsigned long)target, next_tid);
        kernel_serial_printf(
            "[E7] futex pi owner died: group %u uaddr=0x%lx owner=%u "
            "next=%u\n",
            gid, (unsigned long)target, tid, next_tid);
    }
}

int linux_futex_wake_op_threads(uint32_t group_id, uint64_t uaddr,
                                uint64_t uaddr2, uint32_t nr_wake,
                                uint32_t nr_wake2, uint32_t oldval,
                                uint32_t newval) {
    uint32_t tids[LINUX_FUTEX_WAITERS];
    int found, woken = 0;

    if (nr_wake > LINUX_FUTEX_WAITERS) nr_wake = LINUX_FUTEX_WAITERS;
    if (nr_wake2 > LINUX_FUTEX_WAITERS) nr_wake2 = LINUX_FUTEX_WAITERS;
    found = linux_futex_wake_collect(group_id, uaddr, nr_wake, tids,
                                     LINUX_FUTEX_WAITERS);
    for (int i = 0; i < found; i++) {
        if (linux_futex_resume_thread(tids[i], 0)) woken++;
    }
    found = linux_futex_wake_collect(group_id, uaddr2, nr_wake2, tids,
                                     LINUX_FUTEX_WAITERS);
    for (int i = 0; i < found; i++) {
        if (linux_futex_resume_thread(tids[i], 0)) woken++;
    }
    kernel_serial_printf(
        "[E7] futex wake_op: group %u uaddr=0x%lx to=0x%lx oldval=0x%x "
        "newval=0x%x nr_wake=%u nr_wake2=%u woken=%d\n",
        group_id, (unsigned long)uaddr, (unsigned long)uaddr2, oldval,
        newval, nr_wake, nr_wake2, woken);
    return woken;
}

int linux_futex_wake_threads(uint32_t group_id, uint64_t uaddr,
                            uint32_t count) {
    return linux_futex_wake_threads_bitset(group_id, uaddr, count,
                                           LINUX_FUTEX_BITSET_MATCH_ANY);
}

/* Block the CALLING thread on a futex. Returns a negative errno only when it
 * did not park: the table is full (-ENOMEM) or no other descriptor is
 * runnable (-EAGAIN). On success it never returns — the waker or the deadline
 * tick delivers the result into rax through linux_futex_resume_thread.
 *
 * The enqueue happens INSIDE this syscall, with interrupts off, before the
 * switch: a wake from another thread cannot run between the caller's word
 * check and this record, so the wake either misses (the waiter then sees the
 * changed word and answers EAGAIN itself) or finds this record and resumes a
 * thread that is already committed to parking. */
int linux_futex_block(struct ProcessDescriptor* cur, uint32_t group_id,
                      uint64_t uaddr, uint64_t deadline, uint32_t bitset) {
    struct ProcessDescriptor* next;
    int enq;

    if (!cur) return -LINUX_EINVAL;
    enq = linux_futex_wait_enqueue_bitset(group_id, uaddr, cur->tid, deadline,
                                          bitset);
    if (enq != 0)
        return enq == -LINUX_EINVAL ? -LINUX_EINVAL : -LINUX_ENOMEM;

    proc_capture_entry_regs(&cur->park_ctx);
    cur->park_req     = 0;
    cur->park_syscall = SYS_LINUX_FUTEX_RESUME;
    cur->state        = PROC_BLOCKED;

    next = pick_next_runnable();
    if (!next) {
        /* The same posture cap_wait_chan takes: a lone runnable thread has
         * nobody to switch to, so it cannot block. The waiter is withdrawn
         * and told EAGAIN rather than left in the table forever. */
        linux_futex_wait_cancel(cur->tid);
        cur->park_syscall = 0;
        cur->state        = PROC_RUNNING;
        kernel_serial_printf(
            "[E7] futex wait: TID %u group %u is the only runnable task — "
            "EAGAIN\n",
            cur->tid, group_id);
        return -LINUX_EAGAIN;
    }

    /* TG-2d: the gate's deterministic capture point for a thread group. The
     * marker is printed only when EVERY live member is blocked on this same
     * barrier word — the checkpoint request that follows then captures a
     * coherent futex stop, not a race with one thread still running. */
    struct LinuxThreadGroup* fg = linux_group_find(group_id);
    if (fg && !fg->barrier_reported) {
        uint32_t live = linux_group_futex_barrier_complete(fg, uaddr);
        if (live >= 2) {
            struct ProcessDescriptor* leader = 0;
            for (int i = 0; i < PROC_MAX; i++) {
                if (proc_table[i].active &&
                    proc_table[i].pid == fg->leader_pid) {
                    leader = &proc_table[i];
                    break;
                }
            }
            if (leader && leader->gate_profile) {
                fg->barrier_reported = 1;
                kernel_serial_printf(
                    "[E7-GATE] group barrier: group=%u threads=%u "
                    "uaddr=0x%lx all futex waiters\n",
                    fg->group_id, live, (unsigned long)uaddr);
            }
        }
    }

    if (bitset != LINUX_FUTEX_BITSET_MATCH_ANY)
        kernel_serial_printf(
            "[E7] futex bitset wait: TID %u group %u uaddr=0x%lx bitset=0x%x "
            "parked\n",
            cur->tid, group_id, (unsigned long)uaddr, bitset);
    kernel_serial_printf(
        "[E7] futex wait: TID %u group %u uaddr=0x%lx deadline=%lu parked\n",
        cur->tid, group_id, (unsigned long)uaddr,
        (unsigned long)deadline);
    kernel_switch_next(next);   /* noreturn */
    return -LINUX_EAGAIN;       /* unreachable */
}

/* P1-E vfork: park the calling parent until the child execs or exits. The
 * child was just created and is runnable, so it runs next. Capture the
 * syscall-entry registers now: the wake rebuilds a ring-3 return frame with
 * rax = child pid and the instruction after `syscall` as RIP. */
int linux_vfork_block(struct ProcessDescriptor* parent, uint32_t child_pid) {
    struct ProcessDescriptor* next;

    if (!parent || child_pid == 0) return 0;
    proc_capture_entry_regs(&parent->park_ctx);
    parent->park_req = 0;
    parent->park_syscall = SYS_LINUX_VFORK_RESUME;
    parent->state = PROC_BLOCKED;

    next = pick_next_runnable();
    if (!next || next == parent) {
        /* The child is runnable by construction, so this is defensive only:
         * leave the parent running rather than strand it with no switch. */
        parent->park_syscall = 0;
        parent->state = PROC_RUNNING;
        kernel_serial_printf(
            "[E7] vfork: parent %u could not park for child %u\n",
            parent->pid, child_pid);
        return 0;
    }
    kernel_serial_printf(
        "[E7] vfork: parent %u parked until child %u execs or exits\n",
        parent->pid, child_pid);
    kernel_switch_next(next);   /* noreturn */
    return 0;                   /* unreachable */
}

/* E7 P1-A: the group-wide forward lease is GONE. It existed because the
 * environment had one channel pair, so two forwards in flight raced
 * for one reply; a fence, a waiter mask and a syscall restart were
 * how that serialization was made fair. Each thread now owns a pair
 * (process.h's linux_ch_w/linux_ch_r), minted at clone, so the
 * hazard is gone rather than arbitrated: nothing parks here and no
 * waiter is restarted. */

/* The timer ISR's deadline hook (called beside cap_park_deadline_tick, on the
 * same BSP, before schedule_ring3). Expired waiters are resumed ETIMEDOUT;
 * this is a pure state flip plus the frame rebuild above, no lock. */
void linux_futex_deadline_tick(void) {
    uint32_t tids[LINUX_FUTEX_WAITERS];
    int n = linux_futex_expire(kernel_tick_counter, tids, LINUX_FUTEX_WAITERS);

    for (int i = 0; i < n; i++) {
        if (linux_futex_resume_thread(tids[i], -LINUX_ETIMEDOUT))
            kernel_serial_printf(
                "[E7] futex timeout: TID %u resumed with -ETIMEDOUT\n",
                tids[i]);
        else
            kernel_serial_printf(
                "[E7] futex timeout: TID %u has no parked descriptor\n",
                tids[i]);
    }
}

/* Strong override of cap.c's weak hook: the Phase-5 wait-aware park — a
 * k_chan_wait (TIMEOUT_NONE) or a queue-full k_chan_send (timeout_ns == 0)
 * blocking on a LIST of channels. Same as cap_wait_chan but the process
 * blocks on a LIST — a wake on ANY of them (cap_wake_chan) resumes it and
 * the re-run of `park_syscall` (SYS_SLS_CHAN_WAIT or SYS_SLS_CHAN_SEND)
 * re-polls / re-attempts with the same user-space request struct. `req`
 * is that request pointer; `park_syscall` is what the resume re-runs.
 * Returns 0 when it could NOT park (kernel context, bad list, or no
 * runnable process — the caller returns CAP_ERR_TIMEOUT and the SDK
 * retries); never returns when it parks. Single-CPU: the poll-then-park
 * in k_chan_wait (and the fail-then-park in k_chan_send) is atomic w.r.t.
 * other processes (the syscall doesn't yield until kernel_switch_next),
 * so a message enqueued or a slot freed between the check and here can
 * only happen after waiting_chans[] is registered — no missed-wake race
 * (same argument as the Phase-1.5 recv park). */
int cap_wait_chans(const uint32_t* chan_ids, uint32_t n, void* req,
                   uint32_t park_syscall, uint64_t deadline_ticks) {
    struct ProcessDescriptor* cur = process_find_current();
    if (!cur) return 0;   /* kernel context: no process to park */
    if (!chan_ids || n == 0 || n > CHAN_WAIT_MAX_CHANS) return 0;
    proc_park_capture(cur, req, park_syscall);
    for (uint32_t i = 0; i < n; i++)
        cur->waiting_chans[i] = (uint16_t)chan_ids[i];
    cur->waiting_nchans  = (uint8_t)n;
    cur->waiting_deadline = deadline_ticks;   /* 0 = block forever */
    cur->state           = PROC_BLOCKED;

    struct ProcessDescriptor* next = pick_next_runnable();
    if (!next) {
        /* Nobody to run yet. Stay BLOCKED (don't clear park state!) so
         * cap_wake_chan can find us if a message arrives during the hlt.
         * The timer ISR fires cap_park_deadline_tick which wakes us via
         * the normal resume path. If cap_wake_chan fires during the hlt
         * (from another process's send), it sets us SUSPENDED +
         * resume_kernel and cap_maybe_handoff switches to us directly. */
        uint64_t one_tick = kernel_tick_counter + 1;
        cur->waiting_deadline = one_tick;
        __asm__ volatile("sti; hlt" ::: "memory");
        /* The hlt was interrupted by an IRQ — typically the timer ISR's
         * cap_park_deadline_tick (which flipped us to PROC_SUSPENDED +
         * resume_kernel), or a wake with no handoff. We are STILL the
         * running process: the ring-0 timer path in interrupt.asm runs
         * timer_irq_handler and iretq's straight back to this hlt — it
         * never calls schedule_ring3, so nobody "picks us up". Leaving
         * the stale SUSPENDED/resume_kernel state on the descriptor is
         * fatal: once this syscall returns to ring-3, every later ring-3
         * timer IRQ enters schedule_ring3, whose "find current" scan
         * requires PROC_RUNNING, finds nothing, and returns without
         * scheduling — the whole machine stalls (woken processes like a
         * deadline-polling driver never resume). A REAL wake with a
         * handoff switches to us via cap_recv_resume and never returns
         * here, so arriving at this point means no switch happened:
         * restore our true state and let the caller re-check the queues
         * (and re-park if nothing arrived). */
        cur->state            = PROC_RUNNING;
        cur->resume_kernel    = 0;
        cur->resume_sysret    = 0;
        cur->waiting_chan     = CAP_NONE;
        cur->waiting_nchans   = 0;
        cur->waiting_deadline = 0;
        /* Deliver anything the device ISRs latched before the caller
         * re-checks its queues, and drain the deferred console tick.
         * On a single-CPU boot this hlt wake is the ONLY process-context
         * cadence that runs while every process is parked — the AP loop
         * doesn't exist and smp_uniprocessor_tick only runs from
         * read_line's poll, which doesn't exist until the shell. Without
         * these drains the parked process spins park→wake→park forever:
         * IRQ notifications are never delivered (drivers wait forever) and
         * sidecar console output is never flushed (the console channel
         * fills, the sidecar's blocking send parks, the boot wedges at the
         * first [INIT] print — the phase5 single-CPU smoke's stall).
         * Process context: taking the cap locks here is legal. */
        console_service_deferred_tick();
        cap_irq_drain_pending();
        return 1;
    }
    /* Single-CPU: the app-hello loop keeps another process runnable, so the
     * no-runnable hlt wake below is not reached, and neither deferred drain
     * runs. Drain both here (process context) before switching: the console
     * drain keeps payload-pool slots free, and the IRQ drain delivers latched
     * timer/device notifications. */
    console_service_deferred_tick();
    cap_irq_drain_pending();
    kernel_switch_next(next);   /* noreturn */
    return 1;   /* unreachable */
}

/* ─── Q2: the gate stack's high-water report ─────────────────────────────
 * The create poisoned the span below the entry %rsp, so the headroom is the
 * leading untouched run from the region's base. Measured twice: at the stop
 * (boot 1's work half) and at teardown (boot 2's continuation — the captured
 * pages carried the same poison through the checkpoint, so the scan sees the
 * deepest point of BOTH boots). Teardown has three sites: process_kill for a
 * non-running target, schedule_ring3's deferred branch for one killed while
 * running, and process_exit for a fault; all report, so a tenant killed by a
 * bad page is still measured. `alloc` is the whole region; `poison-span` is
 * what the create armed below the entry %rsp; `deepest` is how much of that
 * the workload wrote; `lowest` is the lowest address it touched. */
static void linux_stack_hwm_report(struct ProcessDescriptor *pd,
                                   const char *where) {
    size_t headroom;
    uint64_t alloc;
    if (!pd || !pd->linux_stack_poison || !pd->linux_stack_phys) return;
    headroom = linux_stack_hwm_headroom(
        (const uint8_t *)(uintptr_t)pd->linux_stack_phys,
        (size_t)pd->linux_stack_poison, LINUX_STACK_POISON);
    alloc = (uint64_t)pd->linux_stack_pages * 4096;
    kernel_serial_printf(
        "[E7-GATE] stack hwm (%s): alloc=%lu poison-span=%lu headroom=%lu "
        "deepest=%lu lowest=0x%llx\n",
        where,
        (unsigned long)alloc,
        (unsigned long)pd->linux_stack_poison,
        (unsigned long)headroom,
        (unsigned long)((size_t)pd->linux_stack_poison - headroom),
        (unsigned long long)(pd->linux_stack_base + (uint64_t)headroom));
}

/* ─── E7 increment 21: the gate workload's stop ──────────────────────────
 * B9's instant, made deterministic: the sysret that follows the read whose
 * replies have returned PROC_GATE_SRC_OFF bytes. The trap path calls this
 * from the resume-sentinel branch AFTER the reply was applied, so `ret` is
 * the value the sysret would deliver and `park_ctx` still holds the entry
 * registers of the read's own trap — the frame the resume arm rebuilds.
 *
 * Saving it here is not a guess about the libc: the kernel is the party that
 * issued the sysret, the reply is already in the user buffer, the sidecar's
 * fd offset is the bytes its replies declared, and the next trap is the one
 * the payload re-runs. Nothing is queued: the forward closed at delivery
 * (park_syscall cleared) and the syscall's own frame was the last entry. */
int proc_gate_stop_at_sysret(uint64_t ret) {
    struct ProcessDescriptor* cur = process_find_current();
    if (!cur || !cur->gate_profile) return 0;

#if E7G_SELFKILL
    /* Gate-only, never a shipped build. The stop is the one instant a poisoned
     * Linux task is provably RUNNING inside its own trap, so this is where the
     * kernel can ask for its death the way a self-kill would: process_kill()
     * sees PROC_RUNNING and defers, and the next scheduler pass tears the task
     * down and scans its stack. Return to the caller so the sysret proceeds —
     * the task keeps running until that pass, which is the point. gate_stopped
     * makes the arm one-shot even if the copy reaches the offset again. */
    if (!cur->gate_stopped) {
        cur->gate_stopped = 1;
        linux_stack_hwm_report(cur, "stop");
        kernel_serial_printf(
            "[E7-GATE] self-kill: process_kill(pid=%u) requested while RUNNING\n",
            cur->pid);
        process_kill(cur->pid);
    }
    /* This build never holds the tenant at the stop: the kill is the case, and
     * every later reach of the offset returns straight to the sysret. */
    return 0;
#endif

    const struct CapParkCtx* p = &cur->park_ctx;
    uint64_t* c = (uint64_t*)&cur->ring3_ctx;
    c[0]  = p->r15;  c[1]  = p->r14;  c[2]  = p->r13;  c[3]  = p->r12;
    c[4]  = p->r11;                        /* r11 (the syscall's rflags slot) */
    c[5]  = p->linux_args[3];              /* r10 */
    c[6]  = p->linux_args[5];              /* r9  */
    c[7]  = p->linux_args[4];              /* r8  */
    c[8]  = p->rbp;
    c[9]  = p->linux_args[0];              /* rdi */
    c[10] = p->linux_args[1];              /* rsi */
    c[11] = p->linux_args[2];              /* rdx */
    c[12] = p->rcx;                        /* rcx: the sysret target */
    c[13] = p->rbx;
    c[14] = ret;                           /* rax: the reply the read received */
    c[15] = p->rcx;                        /* rip: where sysret would return */
    c[16] = 0x23;                          /* ring-3 code */
    c[17] = p->r11;                        /* rflags */
    c[18] = p->user_rsp;
    c[19] = 0x1B;                          /* ring-3 data */

    cur->has_ring3_ctx = 1;
    cur->user_rip      = p->rcx;
    cur->user_rsp      = p->user_rsp;
    cur->gate_stopped  = 1;
    cur->park_syscall  = 0;
    cur->waiting_chan  = CAP_NONE;
    cur->waiting_nchans = 0;
    cur->waiting_deadline = 0;
    cur->state         = PROC_HELD;

    kernel_serial_printf(
        "[E7-GATE] held at the copy continuation: pid=%u '%s' src_off=%lu "
        "rip=0x%llx rsp=0x%llx ret=%lu -- the next read is the one the "
        "payload resumes INTO\n",
        cur->pid, cur->name, (unsigned long)cur->gate_bytes,
        (unsigned long long)cur->user_rip,
        (unsigned long long)cur->user_rsp, (unsigned long)ret);

    linux_stack_hwm_report(cur, "stop");

    struct ProcessDescriptor* next = pick_next_runnable();
    if (!next) {
        /* Nothing else is runnable. Do not strand the only task: undo the
         * stop and let the caller sysret as if this hook were not here. */
        cur->state        = PROC_RUNNING;
        cur->gate_stopped = 0;
        kernel_serial_printf(
            "[E7-GATE] stop undone: no other runnable task\n");
        return 0;
    }
    kernel_switch_next(next);   /* noreturn */
    return 1;                   /* unreachable */
}

/* Strong override of cap.c's weak hook: return the current process's
 * stored park deadline (absolute ticks, 0 = none/forever) and CLEAR it.
 * Called at the ENTRY of a resumed k_chan_wait/k_chan_send — the re-run
 * takes the ORIGINAL deadline (from when the process first parked) so a
 * re-park after a spurious wake never extends it. A fresh call (nothing
 * stored) returns 0 and the syscall computes now + timeout. Clearing here
 * also means a deadline can never leak into a later, unrelated syscall. */
uint64_t cap_park_deadline_take(void) {
    struct ProcessDescriptor* cur = process_find_current();
    if (!cur) return 0;   /* kernel context: never parked */
    uint64_t d = cur->waiting_deadline;
    cur->waiting_deadline = 0;
    return d;
}

/* Strong override of cap.c's weak hook (called from timer_irq_handler,
 * BSP-only, ~10 ms per tick, BEFORE schedule_ring3 in the same ISR): wake
 * every parked process whose deadline has passed, so a finite-deadline
 * k_chan_wait/k_chan_send returns CAP_ERR_TIMEOUT at its deadline instead
 * of blocking forever. Pure proc_table state flip (BLOCKED → SUSPENDED +
 * resume_kernel) — no cap locks, same CPU as the schedule_ring3 that
 * scans this table, so no lock or cross-CPU hazard. waiting_deadline is
 * deliberately NOT cleared: the woken process's re-run consumes it via
 * cap_park_deadline_take() and decides TIMEOUT (deadline passed, still
 * not ready) vs. re-park (woken early by a spurious event wake). */
void cap_park_deadline_tick(void) {
    uint64_t now = kernel_tick_counter;
    for (int i = 0; i < PROC_MAX; i++) {
        struct ProcessDescriptor* pd = &proc_table[i];
        if (!pd->active || pd->state != PROC_BLOCKED) continue;
        if (pd->waiting_deadline == 0) continue;   /* block forever */
        if (now < pd->waiting_deadline) continue;
        /* A frozen partition keeps the posture it was frozen with. Waking
         * this process would clear waiting_chan/waiting_nchans and mark it
         * runnable in a partition pick_next_partition() will not schedule,
         * so it would sit SUSPENDED-with-no-park for the whole freeze --
         * exactly the posture P1a's payload capture reads as mid-compute
         * (ENV_PAYLOAD_FORM_RUNNING) and the restore refuses by name
         * (EP_REFUSE_RUNNING). Deferring the wake to the first tick after
         * partition_resume() delivers the same timeout, one pause later, to
         * a process whose world was frozen alongside it -- the pause already
         * defers everything else this partition does. */
        if (partition_is_paused(pd->partition_id)) continue;
        pd->state         = PROC_SUSPENDED;
        pd->resume_kernel = 1;
        pd->waiting_chan  = CAP_NONE;
        pd->waiting_nchans = 0;
    }
}

/* Is this parked process waiting on chan_id? A Phase-5 wait/send park
 * (waiting_nchans > 0) matches if ANY listed channel is chan_id; the
 * Phase-1.5 recv park (waiting_nchans == 0) matches the single
 * waiting_chan. */
static int proc_waiting_on(const struct ProcessDescriptor* pd, uint32_t chan_id) {
    if (pd->waiting_nchans > 0) {
        for (int i = 0; i < pd->waiting_nchans; i++)
            if (pd->waiting_chans[i] == (uint16_t)chan_id) return 1;
        return 0;
    }
    return pd->waiting_chan == (uint16_t)chan_id;
}

/* Strong override of cap.c's weak hook: mark EVERY process parked on
 * chan_id runnable again (a recv-parked process, a k_chan_wait park on a
 * list containing chan_id, or a k_chan_send park blocked on a full queue).
 * Wake-all is deliberate: a channel is point-to-point, so at most one
 * process can be parked on each DIRECTIONAL queue (a waiter parks only on
 * an empty queue, a blocked sender only on a full one — mutually
 * exclusive), but BOTH queues can hold a parked process at once (end0's
 * waiter on q0 empty while end0's sender waits on q1 full). Waking only
 * the first match could wake the wrong end and leave the other parked
 * forever; waking everyone costs each spurious process one re-poll (it
 * re-runs its syscall, finds its condition still unmet, and re-parks).
 * The next schedule of each woken process (timer tick, or the current
 * process parking/exiting) iretq's it into cap_recv_resume(). */
void cap_wake_chan(uint32_t chan_id) {
    for (int i = 0; i < PROC_MAX; i++) {
        struct ProcessDescriptor* pd = &proc_table[i];
        if (!pd->active || pd->state != PROC_BLOCKED) continue;
        if (!proc_waiting_on(pd, chan_id)) continue;
        pd->state         = PROC_SUSPENDED;
        pd->resume_kernel = 1;
        pd->waiting_chan  = CAP_NONE;
        pd->waiting_nchans = 0;
        /* Phase 1.5 (immediate wake): remember WHO we woke so the caller's
         * cap_maybe_handoff() can hand the CPU to them right now instead of
         * letting them wait for the next tick. NULL in kernel context.
         * With multiple woken processes the LAST one wins the handoff; the
         * others run at their next schedule. */
        struct ProcessDescriptor* cur = process_find_current();
        if (cur) cur->handoff_target = pd;
        /* Wake diagnostics — the aerocap_boot_check guard's overlap phase
         * greps this exact line to prove the send-side wake ran. */
        kernel_serial_printf("[CAP] woken PID %u (channel %u)\n",
                             pd->pid, chan_id);
        /* no return: keep waking every process parked on this channel */
    }
}

/* Strong override of cap.c's weak hook (called by cap_send right after
 * cap_wake_chan). If this send just woke a parked process, hand the CPU to
 * it IMMEDIATELY — the receiver runs before the sender's send syscall even
 * returns to ring-3 (seL4-style direct handoff). The sender's entry frame
 * stays untouched on its syscall stack; it is marked resume_sysret so its
 * next schedule sysrets it right after the send. Never called in kernel
 * context (the shell's cap_send wakes nobody parked, and if it did, there
 * is no process to hand off FROM — process_find_current returns NULL). */
void cap_maybe_handoff(void) {
    struct ProcessDescriptor* cur = process_find_current();
    if (!cur) return;   /* kernel context: nothing to hand off from */

    /* E7 increment 3: a forwarded Linux syscall's POST wakes the sidecar,
     * and cap_wake_chan above has just stashed it in handoff_target — but
     * handing off HERE would run cap_sysret_resume when this task is next
     * picked: the syscall-skipping resume, which hardcodes RAX = 0 and
     * sysrets. A Linux forward is MID-syscall (the reply is not awaited
     * yet), so the handoff would answer the caller with 0 forever and strand
     * its reply in the queue. Skip the immediate handoff — the wake itself
     * already made the sidecar runnable, and THIS task parks a few
     * instructions later (k_linux_forward), which is where pick_next runs
     * it: same ordering, one park deeper, correctness instead of a shortcut
     * that returns a lie to ring-3. Consume the stashed target so no later
     * wake-of-another can hand it off either; only a Linux-forwarding task
     * can arm park_syscall to this sentinel (cleared on every forward exit,
     * zeroed at slot reuse in proc_clear_resume_state), so SLS tasks and
     * the sidecar's own sends are byte-for-byte unaffected. */
    if (cur->park_syscall == SYS_LINUX_TRAP_RESUME) {
        cur->handoff_target = NULL;
        return;
    }

    struct ProcessDescriptor* target = cur->handoff_target;
    cur->handoff_target = NULL;
    if (!target || target == cur) return;
    if (target->state != PROC_SUSPENDED || !target->resume_kernel) return;

    /* Capture the FULL syscall-entry register set into park_ctx from the
     * per-CPU scratch (see proc_capture_entry_regs — the stack copy is not
     * safe to read this late; the send chain may have reused it). The user
     * RSP is in the same scratch ([gs:0], set at syscall entry). */
    proc_capture_entry_regs(&cur->park_ctx);
    cur->state         = PROC_SUSPENDED;
    cur->resume_sysret = 1;
    kernel_serial_printf("[CAP] send handoff: PID %u -> %u\n",
                         cur->pid, target->pid);
    kernel_switch_next(target);   /* noreturn — target resumes via cap_recv_resume */
    __builtin_unreachable();
}

/* Kernel-mode resume entry point for a process yielded mid-syscall (a send
 * that handed off to its woken receiver, or an explicit SYS_SLS_YIELD).
 * Runs on the process's own syscall stack with GS_BASE == 0. We swapgs to
 * the kernel view, repoint [gs:0] at the process's saved user RSP, REBUILD
 * the syscall-entry frame from park_ctx, set RAX = 0 (the send/yield
 * success value — .syscall_return never touches RAX), and jump into the
 * shared return path with rsp = top-64: it pops the rebuilt
 * r11/rcx/callee-saved regs and sysrets to ring-3 exactly as if the
 * syscall had simply taken a while.
 *
 * The frame is REBUILT from park_ctx — NOT popped from the original entry
 * frame — because the original is not guaranteed to survive: the resumed
 * process's own syscall chain (do_syscall -> cap_send -> ... ->
 * kernel_switch_next, all inlined with -O2) runs ON THIS STACK between the
 * entry pushes and the switch-away, and GCC freely reuses the dead
 * [top-64..top-8] region for its locals — including kernel_switch_next's
 * 160-byte `f[20]` iretq-frame array, which was caught live overwriting
 * the suspended process's r11/rcx slots (the resumed process sysret'd to
 * 0 and took a Ring-3 #PF). park_ctx is captured by cap_maybe_handoff() /
 * sys_sls_yield() BEFORE that chain runs, so it always holds the true
 * user registers. (Rebuilding does not re-execute the syscall — the send
 * already completed and its result, 0, is written into RAX explicitly.) */
__attribute__((noreturn))
void cap_sysret_resume(struct ProcessDescriptor* pd) {
    uint64_t* p   = (uint64_t*)&pd->park_ctx;
    uint64_t  top = pd->syscall_stack_top;

    __asm__ volatile("swapgs" : : : "memory");   /* GS_BASE: 0 -> &per_cpu_data */
    per_cpu_data[0].user_rsp = pd->park_ctx.user_rsp;

    /* Push park_ctx in EXACTLY the order syscall_entry_stub pushed the
     * original: rbp [top-8], rbx, r12, r13, r14, r15, rcx, r11 [top-64]
     * (.syscall_return pops r11 first … rbp last — see cap_recv_resume's
     * identical asm for the mirror-bug history). ONE asm block, with the
     * jump inside, so GCC cannot re-adjust rsp between the pushes and the
     * pop (inline-asm rsp changes are invisible to it — the delta-20
     * clobber). */
    __asm__ volatile(
        "mov %0, %%rsp\n\t"
        "pushq 56(%1)\n\t"   /* rbp */
        "pushq 48(%1)\n\t"   /* rbx */
        "pushq 40(%1)\n\t"   /* r12 */
        "pushq 32(%1)\n\t"   /* r13 */
        "pushq 24(%1)\n\t"   /* r14 */
        "pushq 16(%1)\n\t"   /* r15 */
        "pushq 8(%1)\n\t"    /* rcx — user RIP (sysret target) */
        "pushq 0(%1)\n\t"    /* r11 — user RFLAGS */
        /* E7 increment 13: re-stamp the six Linux argument registers
         * ([gs:0x50..0x80)) from park_ctx — syscall_return_path
         * restores them for the sysret, and this path (like
         * cap_recv_resume) never runs the entry stub, so the block
         * still holds whatever the last syscall entry wrote. */
        "movq 72(%1), %%rax\n\t"
        "movq %%rax, %%gs:0x50\n\t"   /* rdi */
        "movq 80(%1), %%rax\n\t"
        "movq %%rax, %%gs:0x58\n\t"   /* rsi */
        "movq 88(%1), %%rax\n\t"
        "movq %%rax, %%gs:0x60\n\t"   /* rdx */
        "movq 96(%1), %%rax\n\t"
        "movq %%rax, %%gs:0x68\n\t"   /* r10 */
        "movq 104(%1), %%rax\n\t"
        "movq %%rax, %%gs:0x70\n\t"   /* r8 */
        "movq 112(%1), %%rax\n\t"
        "movq %%rax, %%gs:0x78\n\t"   /* r9 */
        "xor %%eax, %%eax\n\t"   /* syscall result: 0 = success */
        "jmp syscall_return_path\n\t"
        :
        : "r"(top), "r"(p)
        : "rax", "memory");
    __builtin_unreachable();
}

/* ─── E7 increment 28 (P1-C's wire-up): the delivery's return half ────────
 * A handler's entry is not a return value: the task must appear back in
 * ring 3 AT THE HANDLER, with rsp pointing at the frame the builder wrote
 * and rdi holding the signo. The return path rebuilds its frame from
 * park_ctx (cap_recv_resume's own asm and cap_sysret_resume's), so
 * installing the entry context there IS the jump — and this function is
 * cap_sysret_resume's push-and-sysret with two differences that matter:
 *
 *   no swapgs — we are already in the kernel view (this runs inside
 *   do_syscall, called from the resume's asm), so repeating the entry
 *   path's swap would put GS_BASE back at 0 with a kernel view live;
 *
 *   no do_syscall — the syscall has been ANSWERED (the reply's delivery),
 *   and re-running it would forward tkill a second time.
 *
 * The push order and the [gs:0x50..0x80) re-stamp are copied verbatim from
 * cap_sysret_resume, which is the code the boots have already validated;
 * a different order here is the mirror-bug that once sysret'd to the
 * user's stack (process.c's own history, above). */
__attribute__((noreturn))
void cap_resume_linux_sig(struct ProcessDescriptor* pd) {
    uint64_t* p   = (uint64_t*)&pd->park_ctx;
    uint64_t  top = pd->syscall_stack_top;

    /* .syscall_return does `mov rsp,[gs:0]` — the user RSP is the FRAME's,
     * as installed below, not the syscall's. */
    per_cpu_data[0].user_rsp = p[8];

    __asm__ volatile(
        "mov %0, %%rsp\n\t"
        "pushq 56(%1)\n\t"   /* rbp */
        "pushq 48(%1)\n\t"   /* rbx */
        "pushq 40(%1)\n\t"   /* r12 */
        "pushq 32(%1)\n\t"   /* r13 */
        "pushq 24(%1)\n\t"   /* r14 */
        "pushq 16(%1)\n\t"   /* r15 */
        "pushq 8(%1)\n\t"    /* rcx — the HANDLER's address (sysret target) */
        "pushq 0(%1)\n\t"    /* r11 — user RFLAGS */
        "movq 72(%1), %%rax\n\t"
        "movq %%rax, %%gs:0x50\n\t"   /* rdi = signo */
        "movq 80(%1), %%rax\n\t"
        "movq %%rax, %%gs:0x58\n\t"   /* rsi = &siginfo (SA_SIGINFO) */
        "movq 88(%1), %%rax\n\t"
        "movq %%rax, %%gs:0x60\n\t"   /* rdx = &ucontext (SA_SIGINFO) */
        "movq 96(%1), %%rax\n\t"
        "movq %%rax, %%gs:0x68\n\t"   /* r10 */
        "movq 104(%1), %%rax\n\t"
        "movq %%rax, %%gs:0x70\n\t"   /* r8 */
        "movq 112(%1), %%rax\n\t"
        "movq %%rax, %%gs:0x78\n\t"   /* r9 */
        /* E7 increment 29: RAX comes from the context too — 0 for a fresh
         * delivery (nothing was returned), the interrupted value for an
         * rt_sigreturn (the returning syscall owes its caller that value). */
        "movq 120(%1), %%rax\n\t"
        "jmp syscall_return_path\n\t"
        :
        : "r"(top), "r"(p)
        : "rax", "memory");
    __builtin_unreachable();
}

/* The reply arm: the sidecar said "run this handler" and chan.c's
 * LINUX_STAGE_SIGFRAME branch handed the 80 bytes here. Everything is a
 * refusal until the frame is on the user's stack: a request that does not
 * parse, a park context that cannot be read, a builder refusal (-EINVAL),
 * a stack ring 3 could not write (-EFAULT) — each returns normally with
 * the task's memory untouched and the park still intact, so the caller
 * answers the syscall with an errno rather than jumping into a handler
 * that was never installed. On success this function does not return. */
static int linux_sig_reply_prepare(struct ProcessDescriptor* pd,
                                   const uint8_t* pay, uint32_t n) {
    struct LinuxSigDeliverReq req;
    struct LinuxSigRegs ctx, entry;
    uint64_t mask = 0;
    uint64_t* w;
    int r;

    if (!pd || !pay) return -LINUX_EINVAL;
    r = linux_sig_deliver_req_parse(pay, n, &req);
    if (r != 0) return r;

    w = (uint64_t*)(void*)&pd->park_ctx;
    r = linux_sig_park_read(w, LINUX_PARK_WORDS, &ctx);
    if (r != 0) return r;

    /* cr2: the fault address a SIGSEGV names. 0 until the page-fault path
     * records it (named gap, §10.18) — a software-sent signal carries its
     * addr in the request and never reads this. */
    r = linux_sig_deliver(pd->cr3, &req, &ctx, pd->linux_cr2, &entry, &mask);
    if (r != 0) return r;

    r = linux_sig_park_install(w, LINUX_PARK_WORDS, &entry);
    if (r != 0) return r;
    pd->linux_sig_mask   = mask;
    pd->linux_sig_active = 1;
    /* E7 increment 32: the frame's address, recorded rather than inferred.
     * linux_sig_park_install() above put the same value in park_ctx[8] (the
     * asm's own rsp), so the tkill return reads the identical address — but
     * only this field exists for a frame the park never saw. */
    pd->linux_sig_frame_rsp = entry.r[LINUX_SIGREG_RSP];
    pd->linux_sig_fault_active = 0;   /* the sidecar entered this one */

    kernel_serial_printf(
        "[E7] sig %u (code %u) -> handler %lx, frame %lx, mask %lx\n",
        (unsigned)req.signo, (unsigned)req.code,
        (unsigned long)entry.r[LINUX_SIGREG_RIP],
        (unsigned long)entry.r[LINUX_SIGREG_RSP],
        (unsigned long)mask);
    return 0;
}

int linux_sig_reply_apply(struct ProcessDescriptor* pd, const uint8_t* pay,
                          uint32_t n) {
    int r = linux_sig_reply_prepare(pd, pay, n);
    if (r != 0) return r;
    cap_resume_linux_sig(pd);
}

/* P1-E async SIGCHLD for a parent blocked in a kernel-local futex: the
 * sidecar owns the pending bit and mask and sends the 80-byte delivery
 * request, but the kernel owns the futex waiter and its saved entry
 * context. Build the handler frame into that saved context, cancel the
 * futex wait, and make the task runnable at the handler entry. The
 * scheduler resumes it from ring3_ctx (unlike tkill, which resumes the
 * calling task directly with cap_resume_linux_sig). */
static int linux_sig_futex_deliver(struct ProcessDescriptor* pd,
                                   const uint8_t* pay, uint32_t n) {
    int r;

    if (!pd) return -LINUX_EINVAL;
    if (pd->personality != PROC_PERSONALITY_LINUX) return -LINUX_EINVAL;
    if (pd->state != PROC_BLOCKED ||
        pd->park_syscall != SYS_LINUX_FUTEX_RESUME)
        return -LINUX_ESRCH;

    r = linux_sig_reply_prepare(pd, pay, n);
    if (r != 0) return r;

    linux_futex_wait_cancel(pd->tid);
    linux_park_return_frame(pd, 0, pd->park_ctx.rcx);
    pd->park_syscall = 0;
    pd->park_req = 0;
    pd->state = PROC_SUSPENDED;
    kernel_serial_printf(
        "[E7] futex sigchld: pid=%u handler=0x%lx\n",
        pd->pid, (unsigned long)pd->park_ctx.rcx);
    return 0;
}

uint64_t sys_sls_linux_sig_futex(struct SLSLinuxSigFutexRequest* req) {
    if (!req || req->pid == 0) return 1;
    for (int i = 0; i < PROC_MAX; i++) {
        struct ProcessDescriptor* pd = &proc_table[i];
        if (!pd->active || pd->pid != req->pid) continue;
        return linux_sig_futex_deliver(pd, req->frame,
                                       LINUX_SIGDELIVER_BYTES) == 0 ? 0 : 1;
    }
    return 1;
}

/* ─── E7 increment 29: the return trip (rt_sigreturn) ────────────────────
 * The handler's last instruction is its restorer's `mov $15, %eax; syscall`.
 * The number is classified (tools/linux_rt_sigreturn_census.txt measured a
 * handler returning) and forwarded like the rest of the sig class — the
 * sidecar owns the mask and restores its own copy — but the FRAME is not
 * the sidecar's to read: only this kernel can walk the task's page tables,
 * and the frame address is whatever rsp the handler was entered with
 * (park_ctx.user_rsp, set by the delivery). So this arm runs after the
 * reply: read 440 bytes through the validated copy, restore the registers
 * and the PRE-handler mask out of uc_sigmask, install them, and resume into
 * the interrupted context — which is, from ring 3's side, exactly the
 * handler having returned. */
int linux_sig_return_apply(struct ProcessDescriptor* pd) {
    uint8_t frame[LINUX_SIGFRAME_SIZE];
    struct LinuxSigRegs regs;
    uint64_t mask = 0;
    uint64_t* w;
    int r;

    if (!pd) return -LINUX_EINVAL;
    if (!pd->linux_sig_active) return -LINUX_EINVAL;   /* no frame was built:
                                                        * Linux's own answer
                                                        * here is a fault, but
                                                        * an errno is the
                                                        * honest one for a
                                                        * shim that never
                                                        * pushes a frame it
                                                        * cannot account for */

    /* The frame sits at the rsp the handler was entered with. The copy is
     * the read direction of the same two-phase walker the write used: a
     * frame the task unmapped or made read-only refuses -EFAULT, never a
     * ring-0 fault. */
    r = linux_user_copy_out(frame, pd->cr3, pd->linux_sig_frame_rsp,
                            LINUX_SIGFRAME_SIZE);
    if (r != 0) return r;

    r = linux_sig_frame_restore(frame, LINUX_SIGFRAME_SIZE, &regs, &mask);
    if (r != 0) return r;      /* cs != 0x33 or a short frame: a forged or
                                * clobbered frame is refused by name */

    w = (uint64_t*)(void*)&pd->park_ctx;
    r = linux_sig_park_install(w, LINUX_PARK_WORDS, &regs);
    if (r != 0) return r;

    pd->linux_sig_mask   = mask;   /* the pre-handler mask, from uc_sigmask */
    pd->linux_sig_active = 0;
    /* E7 increment 32: the return obligation is discharged, whichever
     * delivery created it — a stale frame_rsp or fault flag on a task that
     * is no longer in a handler would let the NEXT 15 restore a frame that
     * is already behind it. */
    pd->linux_sig_frame_rsp    = 0;
    pd->linux_sig_fault_active = 0;

    kernel_serial_printf(
        "[E7] rt_sigreturn: restored rip %lx rsp %lx rax %lx mask %lx\n",
        (unsigned long)regs.r[LINUX_SIGREG_RIP],
        (unsigned long)regs.r[LINUX_SIGREG_RSP],
        (unsigned long)regs.r[LINUX_SIGREG_RAX],
        (unsigned long)mask);
    cap_resume_linux_sig(pd);
}

/* SYS_SLS_YIELD (300): voluntarily give up the CPU. The entry frame stays
 * on this process's syscall stack; we mark it resume_sysret and switch to
 * the next runnable process. On its next schedule it resumes at
 * .syscall_return — the yield appears to ring-3 as a syscall that simply
 * took a while. Returns 0 if there was nobody to yield to (the caller
 * continues immediately). Kernel context: returns 0 (nothing to do). */
uint32_t sys_sls_yield(void) {
    struct ProcessDescriptor* cur = process_find_current();
    if (!cur) return 0;
    /* Pick BEFORE marking ourselves SUSPENDED so we are naturally excluded
     * (proc_runnable requires SUSPENDED; a RUNNING process is not a
     * candidate). Order matters: picking after would let us pick ourselves
     * and spin forever. */
    struct ProcessDescriptor* next = pick_next_runnable();
    if (!next) return 0;   /* nobody else: continue immediately */
    /* Capture the FULL syscall-entry register set into park_ctx from the
     * per-CPU scratch (see proc_capture_entry_regs), exactly like
     * cap_wait_chan()/cap_maybe_handoff(). cap_sysret_resume() REBUILDS
     * the resume frame from these. */
    proc_capture_entry_regs(&cur->park_ctx);
    cur->state         = PROC_SUSPENDED;
    cur->resume_sysret = 1;
    kernel_serial_printf("[PROC] PID %u yielded to PID %u\n",
                         cur->pid, next->pid);
    kernel_switch_next(next);   /* noreturn */
    __builtin_unreachable();
}

/* Kernel-mode resume entry point for a woken blocked process — a parked
 * cap_recv (SYS_SLS_CAP_RECV) or a parked k_chan_wait (SYS_SLS_CHAN_WAIT).
 * Runs on the process's own syscall stack with GS_BASE == 0 (see
 * kernel_switch_next and schedule_ring3 — the timer path never swapgs's).
 * We swapgs to the kernel view, rebuild the syscall-entry frame the stub
 * would have pushed, re-run the parked syscall (pd->park_syscall, set at
 * park time by cap_wait_chan/cap_wait_chans), and jump into the stub's
 * shared return path (.syscall_return) so the process sysrets to ring-3
 * exactly as if the syscall had simply taken longer. The re-run re-polls
 * the same user-space request, so a woken wait finds the message/event
 * that woke it. */
__attribute__((noreturn))
void cap_recv_resume(struct ProcessDescriptor* pd) {
    uint64_t* p   = (uint64_t*)&pd->park_ctx;
    uint64_t  req = pd->park_req;
    uint64_t  top = pd->syscall_stack_top;

    __asm__ volatile("swapgs" : : : "memory");   /* GS_BASE: 0 -> &per_cpu_data */

    /* .syscall_return does `mov rsp,[gs:0]` — the user RSP must be the
     * parked process's, not whoever last made a syscall. */
    per_cpu_data[0].user_rsp = p[8];

    /* Rebuild the entry frame in EXACTLY the order syscall_entry_stub
     * pushed it: rbp [top-8], rbx, r12, r13, r14, r15, rcx, r11 [top-64].
     * .syscall_return's pops run the opposite way — pop r11 first (reads
     * [top-64]) … pop rbp last ([top-8]) — so each value must land in the
     * slot its pop reads. (The mirror of this — pushing r11 first — put
     * park_ctx.rbx in the rcx slot and sysret jumped to the user's stack;
     * caught live as a #PF at the request-struct address.)
     *
     * ONE asm block, deliberately: the do_syscall call and the jump into
     * .syscall_return happen inside it, with rsp parked at top-64 when the
     * jump runs. If the call were separate, GCC would re-adjust the stack
     * after the pushes (inline asm rsp changes are invisible to it) and
     * the call's own return address + frame would overwrite the pushed
     * frame — verified live: the resumed process sysret'd to 0x3eb023, a
     * stale return-address value, after such a clobber. Inside one block,
     * the C chain (do_syscall and below) grows strictly BELOW top-72 and
     * never touches [top-8..top-64]. */
    __asm__ volatile(
        "mov %0, %%rsp\n\t"
        "pushq 56(%1)\n\t"   /* rbp */
        "pushq 48(%1)\n\t"   /* rbx */
        "pushq 40(%1)\n\t"   /* r12 */
        "pushq 32(%1)\n\t"   /* r13 */
        "pushq 24(%1)\n\t"   /* r14 */
        "pushq 16(%1)\n\t"   /* r15 */
        "pushq 8(%1)\n\t"    /* rcx — user RIP (sysret target) */
        "pushq 0(%1)\n\t"    /* r11 — user RFLAGS */
        /* Re-write the per-CPU entry-register scratch ([gs:0x10..0x48])
         * from park_ctx BEFORE the re-run: the re-run may PARK AGAIN
         * (a spurious wake — the queue was empty when the wake fired, or
         * the woken event was consumed by an earlier resume), and the
         * re-park's proc_park_capture reads that scratch. The resume path
         * does NOT go through syscall_entry_stub, so the scratch still
         * holds whatever the LAST syscall entry (possibly another
         * process's) wrote — captured live: a woken init re-parked with
         * the DM's register values and its second resume sysret'd to
         * 0x2dd2, mid-instruction, then #PF'd. The pushed frame above is
         * the true state; mirror it into the scratch. */
        "movq 0(%1), %%rax\n\t"
        "movq %%rax, %%gs:0x10\n\t"   /* r11 */
        "movq 8(%1), %%rax\n\t"
        "movq %%rax, %%gs:0x18\n\t"   /* rcx */
        "movq 16(%1), %%rax\n\t"
        "movq %%rax, %%gs:0x20\n\t"   /* r15 */
        "movq 24(%1), %%rax\n\t"
        "movq %%rax, %%gs:0x28\n\t"   /* r14 */
        "movq 32(%1), %%rax\n\t"
        "movq %%rax, %%gs:0x30\n\t"   /* r13 */
        "movq 40(%1), %%rax\n\t"
        "movq %%rax, %%gs:0x38\n\t"   /* r12 */
        "movq 48(%1), %%rax\n\t"
        "movq %%rax, %%gs:0x40\n\t"   /* rbx */
        "movq 56(%1), %%rax\n\t"
        "movq %%rax, %%gs:0x48\n\t"   /* rbp */
        /* E7 increment 13: re-stamp the six Linux argument registers
         * ([gs:0x50..0x80)) from park_ctx too — the re-run's
         * proc_read_linux_args AND syscall_return_path's restore both
         * read that block, and the resume path does NOT go through the
         * entry stub, so it still holds whatever the LAST syscall entry
         * (possibly another process's) wrote. Without this the resumed
         * task sysrets someone else's argument registers — the
         * 0x8054bdf wall (musl's act pointer in r8 returned as kernel
         * scratch) on one side and a stale-args re-forward on the
         * other. */
        "movq 72(%1), %%rax\n\t"
        "movq %%rax, %%gs:0x50\n\t"   /* rdi */
        "movq 80(%1), %%rax\n\t"
        "movq %%rax, %%gs:0x58\n\t"   /* rsi */
        "movq 88(%1), %%rax\n\t"
        "movq %%rax, %%gs:0x60\n\t"   /* rdx */
        "movq 96(%1), %%rax\n\t"
        "movq %%rax, %%gs:0x68\n\t"   /* r10 */
        "movq 104(%1), %%rax\n\t"
        "movq %%rax, %%gs:0x70\n\t"   /* r8 */
        "movq 112(%1), %%rax\n\t"
        "movq %%rax, %%gs:0x78\n\t"   /* r9 */
        "mov %2, %%rsi\n\t"  /* arg = parked request (recv or chan wait) */
        "mov %3, %%edi\n\t"  /* num = pd->park_syscall (recv or chan wait) */
        "call do_syscall\n\t"
        "jmp syscall_return_path\n\t"
        :
        : "r"(top), "r"(p), "r"(req), "r"(pd->park_syscall)
        : "rax", "rcx", "rdx", "rsi", "rdi", "r8", "r9", "r10", "r11",
          "memory");
    __builtin_unreachable();
}

// ─── sys_sls_getppid ──────────────────────────────────────────────────────────
// Seed Kernel Phase 1 (two-party verification): SYS_SLS_GETPPID (298).
// Returns the pid of the process that spawned the caller — the primitive the
// child uses to mint a channel's far-end caps directly into the parent's
// capability table (cap_chan_create(far_pid=parent)). The parent pid is
// recorded at spawn time by process_create()/program_spawn() via
// process_find_current(). Kernel context (the shell) returns 0.
uint32_t sys_sls_getppid(void) {
    struct ProcessDescriptor* cur = process_find_current();
    return cur ? cur->parent_pid : 0;
}

// ─── process_kill ─────────────────────────────────────────────────────────────
void process_kill(uint32_t pid) {
    for (int i = 0; i < PROC_MAX; i++) {
        if (!proc_table[i].active || proc_table[i].pid != pid) continue;
        kernel_serial_printf("[PROC] PID %u terminated.\n", pid);
        /* E7 TG-1 I2: a Linux member's kill is a GROUP kill. If a member is
         * running, defer every member so the scheduler sweep releases them
         * with a saved context and the last one destroys the group once. */
        {
            struct LinuxThreadGroup* lg = linux_group_of(&proc_table[i]);
            if (lg) {
                if (proc_table[i].state == PROC_RUNNING) {
                    for (int j = 0; j < PROC_MAX; j++) {
                        if (proc_table[j].active &&
                            linux_group_of(&proc_table[j]) == lg)
                            proc_table[j].pending_teardown = 1;
                    }
                    kernel_serial_printf(
                        "[PROC] group %u kill deferred (member %u running) — "
                        "teardown at next schedule\n", lg->group_id, pid);
                    return;
                }
                kernel_serial_printf(
                    "[PROC] group %u terminated (member %u)\n",
                    lg->group_id, pid);
                linux_group_release_all(lg);
                return;
            }
        }
        if (proc_table[i].state == PROC_RUNNING) {
            /* Self-kill (SYS_SLS_PROC_KILL with one's own pid) or any
             * hypothetical cross-CPU kill: the target is executing RIGHT
             * NOW with its CR3 live, so the Phase-2 teardown here would
             * free the page tables the running CPU is using. Defer: mark
             * pending_teardown and leave state RUNNING so the next timer
             * tick still finds it as "current", saves its context, runs
             * the full teardown, and switches away (schedule_ring3). */
            proc_table[i].pending_teardown = 1;
            kernel_serial_printf(
                "[PROC] PID %u kill deferred (running) — teardown at next "
                "schedule\n", pid);
            /* No report here: the stack is still live and may grow before the
             * deferred teardown runs. schedule_ring3 scans it at that point. */
            return;
        }
        /* Q2: the report keys on the poison identity, NOT gate_profile — the
         * pour spends the stop by clearing gate_profile (one-shot), and the
         * resumed task's teardown is exactly the scan that covers boot 2.
         * This target is not running, so the teardown is here and so is the
         * scan; a RUNNING one defers and is scanned in schedule_ring3's
         * deferred branch, and process_exit reports on the same rule. A task
         * leaves through one of the three sites, never more than one. */
        linux_stack_maybe_report(&proc_table[i], "exit");
        proc_table[i].state  = PROC_ZOMBIE;
        /* Phase 2 teardown, same three steps and same ordering as
         * process_exit(): the target is not executing (its CR3 is not
         * active — in this kernel a process is only RUNNING on the BSP and
         * the killer is either that same process, another ring-3 process
         * making the syscall, or kernel context, none of which can observe
         * a second running process), so everything it owns can be reclaimed
         * now. active stays 1 until the cap teardown's unmap walk
         * (cap_proc_cr3 requires it). Clear the resume state FIRST so a
         * reused slot never inherits the killed process's stale
         * resume_sysret/park_ctx (caught live — see proc_clear_resume_state). */
        proc_clear_resume_state(&proc_table[i]);
        {
            struct LinuxThreadGroup* lg = linux_group_of(&proc_table[i]);
            if (lg) {
                linux_group_destroy(lg);
            } else if (proc_table[i].personality != PROC_PERSONALITY_LINUX) {
                cap_table_teardown(proc_table[i].pid);
                user_destroy_page_table(proc_table[i].cr3);
            }
        }
        proc_free_syscall_stack(&proc_table[i]);
        linux_group_clear_identity(&proc_table[i]);
        proc_table[i].active = 0;
        proc_count--;
        if (proc_table[i].personality != PROC_PERSONALITY_LINUX)
            proc_kill_linux_children(proc_table[i].pid);
        return;
    }
    kernel_serial_printf("[PROC] kill: PID %u not found.\n", pid);
}

// ─── process_kill_partition ────────────────────────────────────────────────────
// Phase 14 (LPAR): kills every active process whose partition_id matches,
// reusing process_kill() per-pid (rather than duplicating its ZOMBIE/active
// bookkeeping here) as the roadmap's scope explicitly called for. Pids are
// collected into a snapshot first, then killed, so the "who matches" scan
// and the mutation itself stay clearly separate. Returns the number killed.
uint32_t process_kill_partition(uint32_t partition_id) {
    uint32_t pids[PROC_MAX];
    int n = 0;
    for (int i = 0; i < PROC_MAX; i++) {
        /* E1: the Ring-0 control plane is kernel-owned, not a tenant process,
         * and it is the context that runs the destroy path itself — killing
         * it would abandon the boot's foreground loop with nobody to return
         * to (there is no kernel_enter_ring3 continuation behind it, only
         * kernel_main). While the unified boot runs it is in
         * PARTITION_SYSTEM, which no deployed path destroys. */
        if (proc_table[i].is_control_plane) continue;
        if (proc_table[i].active && proc_table[i].partition_id == partition_id) {
            pids[n++] = proc_table[i].pid;
        }
    }
    for (int i = 0; i < n; i++) process_kill(pids[i]);
    return (uint32_t)n;
}

// ─── sys_sls_proc_list ────────────────────────────────────────────────────────
void sys_sls_proc_list(void) {
    kernel_serial_printf(
        "\n[PROC] Process Table\n"
        " %-5s  %-24s  %-10s  %-8s  %-4s  %s\n"
        " -----  ------------------------  ----------  --------  ----  ------------------\n",
        "PID", "Name", "State", "Priority", "UID", "User RIP");

    uint32_t shown = 0;
    for (int i = 0; i < PROC_MAX; i++) {
        struct ProcessDescriptor* pd = &proc_table[i];
        if (!pd->active) continue;
        kernel_serial_printf(
            " %-5u  %-24s  %-10s  %-8s  %-4u  0x%016lx\n",
            pd->pid, pd->name,
            proc_state_name(pd->state),
            proc_priority_name(pd->priority),
            pd->owner_uid, pd->user_rip);
        shown++;
    }
    if (!shown) kernel_serial_print(" (no processes)\n");
    kernel_serial_printf(" %u process(es).\n\n", shown);
}

// ─── process_hold / process_release / process_priority_set ───────────────────
// Navigator-Parity Gap Roadmap Phase 4. See process.h's comments on
// PROC_HELD and these three declarations for the full rationale (why hold is
// scoped to PROC_SUSPENDED targets only, and why release lands back on
// PROC_SUSPENDED rather than PROC_RUNNING).
int process_hold(uint32_t pid) {
    for (int i = 0; i < PROC_MAX; i++) {
        if (!proc_table[i].active || proc_table[i].pid != pid) continue;
        switch (proc_table[i].state) {
            case PROC_SUSPENDED:
                proc_table[i].state = PROC_HELD;
                kernel_serial_printf("[PROC] PID %u held.\n", pid);
                return 0;
            case PROC_RUNNING:
                kernel_serial_printf(
                    "[PROC] hold: PID %u is currently running; retry once it "
                    "yields its turn (hold cannot preempt the running job "
                    "directly in this pass).\n", pid);
                return -2;
            case PROC_HELD:
                kernel_serial_printf("[PROC] hold: PID %u is already held.\n", pid);
                return -3;
            case PROC_ZOMBIE:
            default:
                kernel_serial_printf("[PROC] hold: PID %u is not eligible.\n", pid);
                return -4;
        }
    }
    kernel_serial_printf("[PROC] hold: PID %u not found.\n", pid);
    return -1;
}

int process_release(uint32_t pid) {
    for (int i = 0; i < PROC_MAX; i++) {
        if (!proc_table[i].active || proc_table[i].pid != pid) continue;
        if (proc_table[i].state != PROC_HELD) {
            kernel_serial_printf("[PROC] release: PID %u is not held.\n", pid);
            return -2;
        }
        proc_table[i].state = PROC_SUSPENDED;
        kernel_serial_printf("[PROC] PID %u released.\n", pid);
        return 0;
    }
    kernel_serial_printf("[PROC] release: PID %u not found.\n", pid);
    return -1;
}

int process_priority_set(uint32_t pid, ProcPriority priority) {
    if (priority != PROC_PRIO_HIGH && priority != PROC_PRIO_NORMAL && priority != PROC_PRIO_LOW)
        return -2;
    for (int i = 0; i < PROC_MAX; i++) {
        if (!proc_table[i].active || proc_table[i].pid != pid) continue;
        proc_table[i].priority = priority;
        kernel_serial_printf("[PROC] PID %u priority set to %s.\n",
                             pid, proc_priority_name(priority));
        return 0;
    }
    kernel_serial_printf("[PROC] priority: PID %u not found.\n", pid);
    return -1;
}

uint64_t sys_sls_proc_priority_set(struct SLSProcPrioritySetRequest* req) {
    if (!req) return 1;
    return process_priority_set(req->pid, (ProcPriority)req->priority) == 0 ? 0 : 1;
}

// ─── Multitenant Isolation Gap Analysis §5 item 8 / §7 item 8: weighted
// per-partition CPU scheduling ─────────────────────────────────────────────
// See process.h's header comment on these two functions for the full
// design note (burst-style weighted round robin, weight 0 = default 1).
int partition_set_cpu_weight(uint32_t partition_id, uint32_t weight) {
    if (partition_id >= PARTITION_MAX) return 1;
    partition_cpu_weight[partition_id] = weight;
    kernel_serial_printf("[SCHED] partition %u: CPU weight set to %u%s\n",
                         partition_id, weight,
                         weight == 0 ? " (0 == default weight 1)" : "");
    return 0;
}

uint32_t partition_get_cpu_weight(uint32_t partition_id) {
    return effective_cpu_weight(partition_id);
}

uint64_t sys_sls_partition_cpu_weight_set(struct SLSPartitionCpuWeightSetRequest* req) {
    if (!req) return 1;
    return (uint64_t)partition_set_cpu_weight(req->partition_id, req->weight);
}

void sys_sls_partition_cpu_weight_list(void) {
    kernel_serial_print("\n[SCHED] Per-partition CPU scheduling weight:\n");
    int shown = 0;
    for (uint32_t i = 0; i < PARTITION_MAX; i++) {
        if (partition_cpu_weight[i] == 0) continue;   // still at the unconfigured default -- nothing interesting to report
        kernel_serial_printf(" partition %u: weight=%u\n", i, partition_cpu_weight[i]);
        shown++;
    }
    kernel_serial_printf(" %d partition(s) with an explicitly configured weight (all others schedule at the default weight of 1).\n\n", shown);
}
