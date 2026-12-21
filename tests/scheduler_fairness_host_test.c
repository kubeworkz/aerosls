/*
 * scheduler_fairness_host_test.c — Phase 12 verification: a standalone
 * host-buildable test for kernel/process.c's new partition-fair
 * scheduling helpers, pick_next_partition() and
 * pick_next_process_in_partition(), executed as the REAL, unmodified
 * functions — not a reimplementation.
 *
 * schedule_ring3() itself can't be host-tested: its tail unconditionally
 * executes a privileged `mov cr3` instruction that would fault in Linux
 * user space. But the fairness ALGORITHM was deliberately factored out
 * into two pure, static helper functions that never touch CR3 or the
 * interrupt-stack frame — this test reaches them by compiling
 * kernel/process.c directly into this translation unit (`#include
 * "kernel/process.c"`, a legitimate C technique for exercising a file's
 * `static` internals without changing their linkage), after providing
 * stub definitions for process.c's heavier dependencies (loader,
 * user_paging, object_catalog, kernel_io) — none of which this test's
 * flow ever actually calls, since it drives the two helpers directly
 * rather than going through process_create()/program_spawn()/
 * schedule_ring3() itself.
 *
 * Build and run:
 *   gcc -Wall -Wextra -std=c11 -I . -I kernel -I arch/x86 -I user \
 *       -o /tmp/scheduler_fairness_host_test \
 *       tests/scheduler_fairness_host_test.c kernel/partition.c \
 *           kernel/linux_thread.c kernel/linux_abi.c kernel/linux_futex.c \
 *           tests/e7_group_stubs.c
 *   /tmp/scheduler_fairness_host_test
 */
#include "kernel/process.h"
#include "kernel/partition.h"
#include "kernel/object_catalog.h"
#include "kernel/loader.h"
#include "tests/process_host_stubs.h"   /* Seed Kernel Phase 1.5/2 stubs + stack pair -- shared, see its header */
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>

/* ─── Stubs for process.c's dependencies this test never actually calls ──
 * All of these back process_create()/program_spawn(), which this test
 * doesn't invoke — they exist purely so #include-ing process.c as source
 * compiles and links. Signatures must match the real headers exactly
 * (process.c includes those same headers, so a mismatch would be a
 * compile error, not a silent bug).
 * The Seed Kernel Phase 1.5/2 additions (per_cpu_data, do_syscall,
 * syscall_return_path, the teardown trio, stack_bottom/stack_top) are no
 * longer inline here — they live in tests/process_host_stubs.h, included
 * above, shared with workmgmt_phase4_host_test.c (and stack pair-only with
 * cap_lifecycle_host_test.c) so the copies cannot drift again. */
void kernel_serial_print(const char* s) { (void)s; }
int stream_relocate_partition(uint32_t partition_id, uint32_t dest_node_id) { (void)partition_id; (void)dest_node_id; return 0; }  /* Multi-Node Phase 6 addendum -- not exercised by this test, permissive "nothing to relocate" stub */
/* Paired with the relocate/send stubs above: a test that stands in "nothing
 * to relocate" must also stand in "nothing to count", or partition_migrate()
 * sees 0 sent against a non-zero expectation and aborts every migration.
 * FAITHFUL -- these tests register no streams, so the real function would
 * also return 0. */
/* Phase 5 channel deadlines: process.c (included below) reads
 * kernel_tick_counter (timer.h), whose real definition lives in the
 * kernel's timer/tick source (not linked here) — provide the host stub. */
volatile uint64_t kernel_tick_counter = 0;

int stream_count_for_partition(uint32_t partition_id) { (void)partition_id; return 0; }

int stream_migrate_send_partition(uint32_t partition_id, uint32_t dest_node_id) { (void)partition_id; (void)dest_node_id; return 0; }  /* Multi-Node Phase 7 addendum (real cross-node data movement) -- not exercised by this test, permissive "nothing to send" stub, sibling of the stream_relocate_partition() stub above (kernel/partition.c now calls whichever of the two applies depending on cluster_local_node_id()) */
void dspp_partition_announce(uint32_t partition_id, const char* name, uint32_t owner_node_id) { (void)partition_id; (void)name; (void)owner_node_id; }
void dspp_partition_withdraw(uint32_t partition_id) { (void)partition_id; }
void dspp_partition_ownedset_send(uint32_t generation, const uint32_t* partition_ids, uint32_t count) { (void)generation; (void)partition_ids; (void)count; }
void kernel_serial_printf(const char* fmt, ...) { (void)fmt; }
/* bcb5642's proc_strand_diag_print() serializes its line under the kernel's
 * TX serializer (kernel/kernel_io.c, not linked here: no port I/O in a host
 * process). Nothing else runs concurrently in this test, so the stub is
 * "always acquired" and the unlock is a no-op -- the kernel's behaviour when
 * the lock is uncontended. */
int  kernel_serial_tx_lock(void)  { return 1; }
int  kernel_serial_tx_try_lock(void) { return 1; }
void kernel_serial_tx_unlock(void) { }
void kernel_serial_vprintf_locked(const char* fmt, va_list ap) { (void)fmt; (void)ap; }
void* allocate_physical_ram_frame(void) { return (void*)0x1000; }
uint64_t loader_load_into_process(const char* object_name, uint64_t base_vaddr, uint64_t* pml4, uint32_t partition_id) {
    (void)object_name; (void)base_vaddr; (void)pml4; (void)partition_id; return 0;
}
void* allocate_physical_ram_frame_for_partition(uint32_t partition_id) { (void)partition_id; return (void*)0x1000; }
/* process.c's alloc_proc_syscall_stack() takes its 8 KiB pair from the
 * CONTIGUOUS allocator rather than two single-frame calls (POSIX-Environments
 * E5): two consecutive single-frame allocations are not neighbours in general
 * — a lone free frame between reserved memory and an allocated block separates
 * them by tens of thousands of frames. The real function is in frame_pool.c,
 * which this test does not link (see the stub block's header above); the
 * pairing itself is covered against the real pool by
 * tests/syscall_stack_pair_host_test.c. Inert here — this test never spawns. */
/* ─── P1-E exec/fork: process.c's linux_exec_apply() and linux_fork_process()
 * call these kernel helpers the tests link without. Neither path is reached
 * here (these tests never spawn, exec or fork), so inert stubs close the link:
 * no new address space, no mapped image, no entropy, no frame run, no channel
 * pair, and no sidecar announcements. ─────────────────────────────────────── */
uint64_t user_new_address_space(uint32_t partition_id) {
    (void)partition_id; return 0;
}
int user_fork_copy_address_space(uint64_t src, uint32_t partition_id,
                                 uint64_t* out_dst) {
    (void)src; (void)partition_id; (void)out_dst; return -1;
}
int elf64_map_image(const uint8_t* blob, uint64_t size, uint64_t* pml4,
                    uint32_t partition_id, struct Elf64ExecImage* out) {
    (void)blob; (void)size; (void)pml4; (void)partition_id; (void)out; return 0;
}
int entropy_get(void* out, size_t len) { (void)out; (void)len; return -1; }
int free_contiguous_frames_for_partition(uint64_t base_addr, uint64_t nframes,
                                         uint32_t partition_id) {
    (void)base_addr; (void)nframes; (void)partition_id; return 0;
}
int k_linux_exec_commit(uint32_t pid, uint64_t heap_base, uint64_t heap_limit) {
    (void)pid; (void)heap_base; (void)heap_limit; return 0;
}
int cap_chan_create(uint32_t pid, uint32_t far_pid, uint16_t* rd, uint16_t* wr,
                    uint16_t* far_rd, uint16_t* far_wr) {
    (void)pid; (void)far_pid; (void)rd; (void)wr; (void)far_rd; (void)far_wr;
    return -1;
}
int k_linux_fork_announce(uint32_t parent_pid, uint32_t child_pid,
                          const char* child_name, uint16_t far_r, uint16_t far_w) {
    (void)parent_pid; (void)child_pid; (void)child_name;
    (void)far_r; (void)far_w; return 0;
}

uint64_t allocate_contiguous_frames_for_partition(uint32_t partition_id,
                                                  uint64_t nframes,
                                                  uint64_t align_frames) {
    (void)partition_id; (void)nframes; (void)align_frames; return 0;
}
int catalog_check_access(uint32_t uid, const char* obj_name, uint32_t needed_perm) {
    (void)uid; (void)obj_name; (void)needed_perm; return 1;
}
uint64_t user_clone_page_table(void) { return 0; }
void user_map_page(uint64_t* pml4, uint64_t vaddr, uint64_t paddr, uint64_t flags) {
    (void)pml4; (void)vaddr; (void)paddr; (void)flags;
}
void kernel_enter_ring3(uint64_t* rsp_save, uint64_t* cr3_save,
                         uint64_t cr3, uint64_t rip, uint64_t rsp) {
    (void)rsp_save; (void)cr3_save; (void)cr3; (void)rip; (void)rsp;
}
struct SLSObjectEntry object_catalog[CATALOG_MAX_OBJECTS];
uint32_t               object_catalog_count = 0;
void persist_partitions(void) { /* Phase 10's persistence hook — irrelevant here */ }

/* Phase 14 (LPAR): partition_destroy() (kernel/partition.c, linked for real
 * below) calls into object_catalog.c and frame_pool.c, both of which have
 * dependency graphs far too heavy to link here (object_catalog.c alone
 * pulls in journal/lock_mgr/index_mgr/constraint/mqt — a dozen-plus extern
 * functions, the same category of "too heavy to host-test cheaply" this
 * project has accepted since Phase 9). These two stubs stand in for them,
 * but — unlike the pure "never called" stubs above — they record whether
 * and with what argument they were invoked, so this test can still verify
 * partition_destroy()'s REAL orchestration logic (does it call the right
 * things, with the right partition_id, in a flow that still ends in a
 * correctly-torn-down partition_table[]/partition_assign_table[]) even
 * though the two cross-subsystem calls themselves are faked. */
static int      g_vfree_partition_calls = 0;
static uint32_t g_vfree_partition_last_arg = 0xFFFFFFFFu;
uint32_t catalog_vfree_partition(uint32_t partition_id) {
    g_vfree_partition_calls++;
    g_vfree_partition_last_arg = partition_id;
    return 3;   /* pretend value, only used to confirm it's plumbed through if needed */
}
/* Multi-Node Partition Scaling Roadmap Phase 3: partition_destroy() now
 * calls partition_reclaim_all_frames() instead of partition_reset_frame_
 * usage() at this step -- same call-tracking-stub technique, just tracking
 * the new function's calls instead of the old one's. */
static int      g_reclaim_calls = 0;
static uint32_t g_reclaim_last_arg = 0xFFFFFFFFu;
uint32_t partition_reclaim_all_frames(uint32_t partition_id) {
    g_reclaim_calls++;
    g_reclaim_last_arg = partition_id;
    return 7;   /* pretend value, only used to confirm it's plumbed through into the log line if needed */
}
uint32_t cluster_local_node_id(void) { return 0; }   /* Multi-Node Partition Scaling Roadmap Phase 2 */
uint32_t cluster_leader_id(void) { return 0; }  /* resurrected-owner conflict resolution (partition_sync_upsert): no consensus layer here, so no leader known */
int partition_lease_step_down(uint32_t partition_id) { (void)partition_id; return 1; }   /* Multi-Node Partition Scaling Roadmap Phase 6 -- not exercised by this test, safe "nothing to relinquish" stub */

/* Pull in process.c itself — this is what makes pick_next_partition()/
 * pick_next_process_in_partition() (both `static`) reachable from this
 * test's main(), and gives us the REAL proc_table[]/proc_count globals
 * process.c defines, rather than redefining our own. */
#include "kernel/process.c"
#include "kernel/simi_ctx_migrate.h"   // PEC Phase 3 -- stubbed below


/* ─── Orchestration Plan Phase 4 stub: partition_destroy()'s registry
 * cleanup. FAITHFUL, not a no-op: the real
 * service_unregister_partition() drops every registration belonging to
 * the partition and returns how many it dropped; this test registers no
 * services, so the real function would find none and return 0 -- exactly
 * what this returns. Full coverage of the real one, including that
 * partition_destroy() genuinely invokes it, is in
 * tests/service_registry_host_test.c. */
uint32_t service_unregister_partition(uint32_t partition_id) {
    (void)partition_id; return 0;
}


/* ─── PEC Phase 3 stub: kernel/partition.c's context-migration step ────
 * FAITHFUL, not a no-op. The real simi_ctx_migrate_send_partition()
 * walks the live-context registry and sends whatever belongs to the
 * partition; this test registers no contexts, so the real function would
 * walk an empty registry and return 0 -- exactly what this returns. */
uint32_t simi_ctx_migrate_send_partition(uint32_t partition_id, uint32_t dest_node) {
    (void)partition_id; (void)dest_node; return 0;
}


static int g_fail = 0;
#define CHECK(cond, msg) do { \
    if (!(cond)) { printf("FAIL: %s\n", msg); g_fail++; } \
    else          { printf("ok:   %s\n", msg); } \
} while (0)

static void reset_proc_table(void) {
    memset(proc_table, 0, sizeof(proc_table));
    proc_count = 0;
    g_last_partition_scheduled = PARTITION_SYSTEM;
    for (int i = 0; i < PARTITION_MAX; i++) g_last_index_in_partition[i] = -1;
}

static void add_runnable(int idx, uint32_t pid, uint32_t partition_id) {
    proc_table[idx].active       = 1;
    proc_table[idx].pid          = pid;
    proc_table[idx].partition_id = partition_id;
    proc_table[idx].state        = PROC_SUSPENDED;
    proc_table[idx].kernel_rsp   = 1;   /* nonzero sentinel — "actually entered" */
}

/* POSIX-Environments P3 increment 3: kernel/partition.c Step 3c calls
 * env_migrate_partition() to move this partition's environments inside the
 * same critical section as the streams -- a NEW external dependency of
 * partition.c, so this test needs a stand-in for it exactly as it already
 * needs stream_migrate_send_partition()/simi_ctx_migrate_send_partition().
 * FAITHFUL for this file: it registers no environments, so the real function
 * would count 0 records for the partition, transfer 0 and answer 0 -- exactly
 * what this returns. The ordering against the ownership handoff is proven in
 * tests/partition_migrate_phase6_host_test.c and the transfer itself in
 * tests/env_migrate_host_test.c. */
int env_migrate_partition(uint32_t partition_id, uint32_t dest_node_id,
                          int operator_paused,
                          uint32_t* out_expected, uint32_t* out_moved) {
    (void)partition_id; (void)dest_node_id;
    if (out_expected) *out_expected = 0;
    if (out_moved)    *out_moved    = 0;
    return 0;
}

int main(void) {
    /* ── Scenario 1: uneven partition sizes — 5 processes in PARTITION_
     * SYSTEM (slots 0-4), 1 process in partition 7 (slot 5). Simulate 20
     * consecutive scheduling ticks the same way schedule_ring3() chains
     * them (chosen partition/process becomes the next tick's "current"),
     * and confirm partition-level turns split roughly evenly — NOT
     * proportional to how many processes each partition has, which is
     * exactly the bug Phase 12 exists to fix. ─────────────────────────── */
    reset_proc_table();
    add_runnable(0, 100, PARTITION_SYSTEM);
    add_runnable(1, 101, PARTITION_SYSTEM);
    add_runnable(2, 102, PARTITION_SYSTEM);
    add_runnable(3, 103, PARTITION_SYSTEM);
    add_runnable(4, 104, PARTITION_SYSTEM);
    add_runnable(5, 200, 7);

    int partition_turns[2] = {0, 0};   /* [0]=PARTITION_SYSTEM, [1]=partition 7 */
    int distinct_system_slots_seen = 0;
    uint8_t seen_slot[PROC_MAX]; memset(seen_slot, 0, sizeof(seen_slot));
    int current_idx = 0;   /* tick 0 starts with slot 0 "current" */
    uint32_t last_partition = PARTITION_SYSTEM;

    for (int tick = 0; tick < 20; tick++) {
        uint32_t chosen_partition;
        int found = pick_next_partition(last_partition, &chosen_partition);
        CHECK(found, "scenario 1: some partition always has a runnable process (never starves entirely)");
        if (!found) break;

        int next_idx = pick_next_process_in_partition(chosen_partition, current_idx);
        CHECK(next_idx >= 0, "scenario 1: chosen partition always has a pickable process");
        if (next_idx < 0) break;

        if (chosen_partition == PARTITION_SYSTEM) {
            partition_turns[0]++;
            if (!seen_slot[next_idx]) { seen_slot[next_idx] = 1; distinct_system_slots_seen++; }
        } else {
            partition_turns[1]++;
        }

        current_idx    = next_idx;
        last_partition = chosen_partition;
    }

    printf("   (scenario 1 tallies: PARTITION_SYSTEM turns=%d, partition-7 turns=%d)\n",
           partition_turns[0], partition_turns[1]);
    int diff = partition_turns[0] - partition_turns[1];
    if (diff < 0) diff = -diff;
    CHECK(diff <= 1, "scenario 1: 5-process partition and 1-process partition get near-equal turns (fair), not 5:1 (proportional to process count)");
    CHECK(distinct_system_slots_seen >= 2, "scenario 1: PARTITION_SYSTEM's turns rotate across more than one of its 5 processes (intra-partition fairness too)");

    /* ── Scenario 2: single-partition system — confirm this reduces to
     * exactly the pre-Phase-12 flat round robin (backward compatible by
     * construction, not just by argument). ───────────────────────────── */
    reset_proc_table();
    for (int i = 0; i < 6; i++) add_runnable(i, 300 + i, PARTITION_SYSTEM);
    current_idx = 0;
    last_partition = PARTITION_SYSTEM;
    uint8_t single_seen[6] = {0};
    for (int tick = 0; tick < 6; tick++) {
        uint32_t chosen_partition;
        pick_next_partition(last_partition, &chosen_partition);
        int next_idx = pick_next_process_in_partition(chosen_partition, current_idx);
        CHECK(chosen_partition == PARTITION_SYSTEM, "scenario 2: only partition present is always the one chosen");
        single_seen[next_idx] = 1;
        current_idx = next_idx;
        last_partition = chosen_partition;
    }
    int all_seen = 1;
    for (int i = 0; i < 6; i++) if (!single_seen[i]) all_seen = 0;
    CHECK(all_seen, "scenario 2: over 6 ticks in a 6-process single partition, every process gets a turn (matches old flat round robin)");

    /* ── Scenario 3: the single-process-in-its-own-partition edge case —
     * pick_next_partition() finds the partition (it doesn't know about
     * "current"), but pick_next_process_in_partition() correctly excludes
     * current_idx's own slot and returns -1, so schedule_ring3()'s
     * existing "!next -> resume current immediately" fallback still
     * fires exactly as it did pre-Phase-12. ────────────────────────────── */
    reset_proc_table();
    add_runnable(0, 400, 3);   /* the only process, in partition 3, "current" */
    uint32_t chosen_partition;
    int found3 = pick_next_partition(PARTITION_SYSTEM, &chosen_partition);
    CHECK(found3 && chosen_partition == 3, "scenario 3: pick_next_partition finds the lone process's partition");
    int next_idx3 = pick_next_process_in_partition(chosen_partition, /*exclude_idx=*/0);
    CHECK(next_idx3 == -1, "scenario 3: pick_next_process_in_partition correctly excludes current_idx itself, returns -1 -> fallback path fires");

    /* ── Scenario 4: nothing runnable at all ──────────────────────────── */
    reset_proc_table();
    proc_table[0].active = 1; proc_table[0].state = PROC_RUNNING; proc_table[0].kernel_rsp = 1; /* RUNNING, not SUSPENDED */
    uint32_t dummy;
    CHECK(pick_next_partition(PARTITION_SYSTEM, &dummy) == 0, "scenario 4: no SUSPENDED process anywhere -> pick_next_partition reports nothing runnable");

    /* ── Scenario 5 (Phase 14): process_kill_partition() kills every active
     * process in one partition and leaves every other partition's processes
     * (and proc_count's own bookkeeping) completely untouched. ──────────── */
    reset_proc_table();
    add_runnable(0, 600, PARTITION_SYSTEM);
    add_runnable(1, 601, PARTITION_SYSTEM);
    add_runnable(2, 602, 9);
    proc_count = 3;   /* add_runnable() doesn't touch proc_count -- set it up honestly, matching what process_create() would have left behind */
    uint32_t killed5 = process_kill_partition(PARTITION_SYSTEM);
    CHECK(killed5 == 2, "scenario 5: process_kill_partition kills exactly the 2 matching PARTITION_SYSTEM processes");
    CHECK(!proc_table[0].active && proc_table[0].state == PROC_ZOMBIE, "scenario 5: slot 0 (PARTITION_SYSTEM) is now inactive/ZOMBIE");
    CHECK(!proc_table[1].active && proc_table[1].state == PROC_ZOMBIE, "scenario 5: slot 1 (PARTITION_SYSTEM) is now inactive/ZOMBIE");
    CHECK(proc_table[2].active && proc_table[2].partition_id == 9, "scenario 5: slot 2 (partition 9) is completely untouched by killing partition 0");
    CHECK(proc_count == 1, "scenario 5: proc_count decremented by exactly 2 (3 -> 1), matching process_kill()'s own bookkeeping exactly");
    uint32_t killed5b = process_kill_partition(PARTITION_SYSTEM);
    CHECK(killed5b == 0, "scenario 5: calling again on an already-empty partition kills 0 -- not an error, not a crash");

    /* ── Scenario 6 (Phase 14): a paused partition is skipped by
     * pick_next_partition() entirely, even with runnable processes;
     * resuming makes it selectable again. Real partition_pause()/
     * partition_resume()/partition_is_paused() from the linked, unmodified
     * kernel/partition.c -- not stubs. ────────────────────────────────────── */
    reset_proc_table();
    add_runnable(0, 700, PARTITION_SYSTEM);
    add_runnable(1, 701, 7);
    CHECK(partition_pause(PARTITION_SYSTEM) == 0, "scenario 6: pausing PARTITION_SYSTEM succeeds (it's always a valid id, no partition_create() needed)");
    CHECK(partition_is_paused(PARTITION_SYSTEM) == 1, "scenario 6: partition_is_paused reflects the pause");
    uint32_t chosen6;
    /* last_partition=7 -> search order hits candidate 0 (SYSTEM) well before
     * wrapping back to candidate 7 -- so this proves SYSTEM was genuinely
     * skipped, not just "never reached". */
    int found6 = pick_next_partition(7, &chosen6);
    CHECK(found6 && chosen6 == 7, "scenario 6: paused PARTITION_SYSTEM is skipped even though it has a runnable process -- partition 7 is chosen instead");
    CHECK(partition_resume(PARTITION_SYSTEM) == 0, "scenario 6: resuming PARTITION_SYSTEM succeeds");
    CHECK(partition_is_paused(PARTITION_SYSTEM) == 0, "scenario 6: partition_is_paused reflects the resume");
    uint32_t chosen6b;
    int found6b = pick_next_partition(7, &chosen6b);
    CHECK(found6b && chosen6b == 0, "scenario 6: after resuming, PARTITION_SYSTEM is selectable again and wins its normal search-order priority");

    /* ── Scenario 7 (Phase 14): partition_destroy()'s real orchestration --
     * real partition_init()/partition_create()/partition_assign_uid()/
     * partition_get_for_uid() (kernel/partition.c) and real
     * process_kill_partition() (kernel/process.c, both linked as actual
     * source, not stubs) driven through an actual destroy call. Only the
     * two cross-subsystem calls (catalog vfree, frame usage reset) are
     * faked, per the stub comment above. ─────────────────────────────────── */
    partition_init();
    uint32_t tid = partition_create("tenant-a");
    CHECK(tid != 0xFFFFFFFFu, "scenario 7: partition_create succeeds, hands out a fresh id");
    CHECK(partition_assign_uid(50, tid) == 0, "scenario 7: uid 50 assigned into the new partition");
    CHECK(partition_get_for_uid(50) == tid, "scenario 7: uid 50 now resolves to the new partition");

    reset_proc_table();
    add_runnable(0, 800, tid);
    add_runnable(1, 801, tid);
    add_runnable(2, 802, PARTITION_SYSTEM);   /* must survive untouched */
    proc_count = 3;

    g_vfree_partition_calls = 0;
    g_reclaim_calls = 0;
    int rc = partition_destroy(tid);
    CHECK(rc == 0, "scenario 7: partition_destroy succeeds for a real, active, non-system partition");
    CHECK(!proc_table[0].active && !proc_table[1].active, "scenario 7: both of the destroyed partition's processes are now inactive (real process_kill_partition(), not a stub)");
    CHECK(proc_table[2].active && proc_table[2].partition_id == PARTITION_SYSTEM, "scenario 7: the unrelated PARTITION_SYSTEM process survives destroy untouched");
    CHECK(proc_count == 1, "scenario 7: proc_count reflects exactly the 2 real kills");
    CHECK(g_vfree_partition_calls == 1 && g_vfree_partition_last_arg == tid, "scenario 7: catalog_vfree_partition was called exactly once, with the destroyed partition's id");
    CHECK(g_reclaim_calls == 1 && g_reclaim_last_arg == tid, "scenario 7: partition_reclaim_all_frames was called exactly once, with the destroyed partition's id (Multi-Node Partition Scaling Roadmap Phase 3 -- replaces the old partition_reset_frame_usage() call site)");
    CHECK(partition_get_for_uid(50) == PARTITION_DEFAULT, "scenario 7: uid 50's assignment was cleared -- resolves back to PARTITION_DEFAULT, exactly as if never assigned");
    CHECK(partition_is_paused(tid) == 0, "scenario 7: destroy also clears any stale pause flag on the freed slot");

    uint32_t tid2 = partition_create("tenant-b");
    CHECK(tid2 == tid, "scenario 7: the destroyed partition's slot is reused by the next partition_create() call");

    CHECK(partition_destroy(PARTITION_SYSTEM) == 1, "scenario 7: PARTITION_SYSTEM can never be destroyed");
    CHECK(partition_destroy(12345) == 1, "scenario 7: destroying an undefined/never-created partition id fails cleanly");
    /* tid2 == tid: the freed slot was reused by "tenant-b", so destroying
     * tid now legitimately destroys tenant-b (a real, active partition) --
     * it should succeed, not fail. */
    CHECK(partition_destroy(tid) == 0, "scenario 7: destroying the reused slot (now 'tenant-b') succeeds -- it's a real, active partition again");
    CHECK(partition_destroy(tid) == 1, "scenario 7: destroying it a SECOND time (now truly empty, nothing occupies the slot) fails cleanly -- not a double-free crash");

    /* ── Scenario 8 (Multitenant Isolation Gap Analysis §5/§7 item 8): weighted
     * CPU scheduling. Real partition_set_cpu_weight()/partition_get_cpu_weight()
     * and the modified pick_next_partition() (all linked as real source, not
     * stubs). Partition 2 gets weight=3, partition 5 stays at the implicit
     * default weight=1 -- confirm partition 2 receives exactly 3x partition
     * 5's consecutive turns, deterministically, over whole rounds. ────────── */
    for (int i = 0; i < PARTITION_MAX; i++) partition_cpu_weight[i] = 0;   /* clean slate -- don't inherit state from any earlier scenario */
    g_partition_turns_remaining = 0;

    CHECK(partition_get_cpu_weight(2) == 1, "scenario 8: an unconfigured partition reports the default weight of 1");
    CHECK(partition_set_cpu_weight(2, 3) == 0, "scenario 8: setting partition 2's weight to 3 succeeds");
    CHECK(partition_get_cpu_weight(2) == 3, "scenario 8: partition 2 now reports weight 3");
    CHECK(partition_set_cpu_weight(PARTITION_MAX, 5) == 1, "scenario 8: setting a weight on an out-of-range partition id fails cleanly");
    CHECK(partition_get_cpu_weight(PARTITION_MAX) == 1, "scenario 8: an out-of-range partition id reads back as the safe default (1), never a garbage/OOB value");

    reset_proc_table();
    add_runnable(0, 900, 2);   /* partition 2: weight 3 */
    add_runnable(1, 901, 5);   /* partition 5: weight 1 (default) */

    int turns_a = 0, turns_b = 0;
    int cur8 = 0;
    uint32_t lastp8 = 5;   /* start "as if" partition 5 just ran, so the first rotation search is unbiased toward partition 2 */
    for (int tick = 0; tick < 16; tick++) {
        uint32_t chosen8;
        int found8 = pick_next_partition(lastp8, &chosen8);
        CHECK(found8, "scenario 8: a runnable partition is always found across all 16 ticks");
        if (!found8) break;
        int idx8 = pick_next_process_in_partition(chosen8, cur8);
        if (idx8 < 0) idx8 = cur8;   /* single process per partition -- pick_next_process_in_partition legitimately returns -1 here; reuse the known slot */
        if (chosen8 == 2) turns_a++; else if (chosen8 == 5) turns_b++;
        cur8 = idx8;
        lastp8 = chosen8;
    }
    printf("   (scenario 8 tallies over 16 ticks: partition 2 (weight 3) turns=%d, partition 5 (weight 1) turns=%d)\n", turns_a, turns_b);
    CHECK(turns_a + turns_b == 16, "scenario 8: every tick landed on one of the two configured partitions");
    CHECK(turns_a == 3 * turns_b, "scenario 8: partition 2 (weight 3) gets exactly 3x partition 5's (weight 1) consecutive turns, deterministically");

    /* Reset back to weight=0 (default) confirms the "0 == reset to default" convention. */
    CHECK(partition_set_cpu_weight(2, 0) == 0, "scenario 8: setting weight to 0 succeeds (0 == reset to default)");
    CHECK(partition_get_cpu_weight(2) == 1, "scenario 8: after resetting to 0, partition 2 reads back as the default weight 1");
    for (int i = 0; i < PARTITION_MAX; i++) partition_cpu_weight[i] = 0;   /* leave clean for any future scenario */
    g_partition_turns_remaining = 0;

    /* ── Scenario 9: re-run Scenario 1's exact flow now that the weighted-
     * scheduling code path exists, proving the default-weight-everywhere case
     * is byte-for-byte unchanged (g_partition_turns_remaining never becomes
     * nonzero when every partition is at the implicit default weight 1). ─── */
    reset_proc_table();
    add_runnable(0, 100, PARTITION_SYSTEM);
    add_runnable(1, 101, PARTITION_SYSTEM);
    add_runnable(2, 102, PARTITION_SYSTEM);
    add_runnable(3, 103, PARTITION_SYSTEM);
    add_runnable(4, 104, PARTITION_SYSTEM);
    add_runnable(5, 200, 7);
    int partition_turns9[2] = {0, 0};
    int current_idx9 = 0;
    uint32_t last_partition9 = PARTITION_SYSTEM;
    for (int tick = 0; tick < 20; tick++) {
        uint32_t chosen9;
        int found9 = pick_next_partition(last_partition9, &chosen9);
        if (!found9) break;
        int next_idx9 = pick_next_process_in_partition(chosen9, current_idx9);
        if (next_idx9 < 0) break;
        if (chosen9 == PARTITION_SYSTEM) partition_turns9[0]++; else partition_turns9[1]++;
        current_idx9 = next_idx9;
        last_partition9 = chosen9;
    }
    int diff9 = partition_turns9[0] - partition_turns9[1];
    if (diff9 < 0) diff9 = -diff9;
    CHECK(diff9 <= 1, "scenario 9: with no weights configured anywhere, behavior reproduces scenario 1's fair (not proportional) split exactly");
    CHECK(g_partition_turns_remaining == 0, "scenario 9: g_partition_turns_remaining never becomes nonzero when every partition sits at the default weight 1 (backward-compatibility guarantee, verified directly)");

    /* ── Scenario 10 (L5 scheduler-wedge hunt): park → wake → pick, through
     * the REAL pickers and the EXACT descriptor writes the park and wake
     * perform. The live L5 arm wedged with `[CAP] woken PID 104 (channel
     * 10)` on the serial and the scheduler never picking 104 again — its
     * console input queue stayed undrained and every later env_console_write
     * refused with queued=0 — while the rest of the system kept running.
     * Static reading of the whole chain (pick_next_runnable →
     * pick_next_partition → pick_next_process_in_partition) says a
     * descriptor left in the wake's posture MUST be picked within one
     * rotation; this scenario pins that claim as an executable invariant,
     * so a future regression in the pickers (or in proc_runnable's shape)
     * is caught here instead of only in a 30-minute live arm. Layout mirrors
     * the live failure: PARTITION_SYSTEM {100 init, 102 drv.ramdisk.0,
     * the E1 control plane}, partition 1 {103 drv.ramdisk.1, 104
     * aerosls.posix.1}, partition 2 {105, 106}. ──────────────────────────── */
    reset_proc_table();
    add_runnable(0, 100, PARTITION_SYSTEM);   /* init */
    add_runnable(1, 102, PARTITION_SYSTEM);   /* drv.ramdisk.0 */
    add_runnable(2, 1, PARTITION_SYSTEM);     /* kplane: post-yield posture */
    proc_table[2].is_control_plane = 1;       /* (proc_control_plane_tick's
                                                 flip): SUSPENDED +
                                                 resume_control=1 */
    proc_table[2].resume_control   = 1;
    add_runnable(3, 103, 1);                  /* drv.ramdisk.1 */
    add_runnable(4, 104, 1);                  /* aerosls.posix.1 */
    add_runnable(5, 105, 2);                  /* drv.ramdisk.2 */
    add_runnable(6, 106, 2);                  /* B's sidecar */
    proc_count = 6;

    /* 104 parks exactly the way cap_wait_chans leaves it: BLOCKED, wait
     * LIST registered (console chan 10 + ramdisk chan 11), park recorded
     * as SYS_SLS_CHAN_WAIT. kernel_rsp zeroed so that after the wake
     * proc_runnable() depends on resume_kernel ALONE — the sharpest form
     * of "the wake itself makes it schedulable" (an async-child shape:
     * no kernel_enter_ring3 frame, no timer-saved ring3_ctx yet). */
    proc_table[4].state            = PROC_BLOCKED;
    proc_table[4].kernel_rsp       = 0;
    proc_table[4].waiting_nchans   = 2;
    proc_table[4].waiting_chans[0] = 10;
    proc_table[4].waiting_chans[1] = 11;
    proc_table[4].park_syscall     = 45;   /* SYS_SLS_CHAN_WAIT */
    proc_table[4].resume_kernel    = 0;

    /* Tick threading: the live cadence, using the pickers exactly as their
     * two callers do — pick_next_partition from the last-scheduled
     * partition, then pick_next_process_in_partition with exclude = the
     * process that just ran (schedule_ring3's shape; the CP's
     * pick_next_runnable passes -1, a strict superset of the same pick).
     * A picked process "runs one slice" and goes back to SUSPENDED with
     * has_ring3_ctx=1 — what schedule_ring3's context save does — and the
     * control plane's slice ends flipped back runnable with resume_control
     * — what proc_control_plane_tick does. */
    int cur10 = -1;
    uint32_t lastp10 = PARTITION_SYSTEM;
    int turns103 = 0, turns104 = 0, turns_cp = 0;
    for (int tick = 0; tick < 30; tick++) {
        uint32_t chosen10;
        if (!pick_next_partition(lastp10, &chosen10)) break;
        int idx10 = pick_next_process_in_partition(chosen10, cur10);
        if (idx10 < 0) break;
        if (idx10 == 3) turns103++;
        if (idx10 == 4) turns104++;
        if (idx10 == 2) turns_cp++;
        proc_table[idx10].state        = PROC_SUSPENDED;
        proc_table[idx10].has_ring3_ctx = 1;
        cur10     = idx10;
        lastp10   = chosen10;
    }
    CHECK(turns104 == 0, "scenario 10: while 104 is parked (BLOCKED, wait list registered) the pickers never choose it — the park posture is respected");
    CHECK(turns103 >= 5, "scenario 10: its partition-mate 103 keeps getting partition 1's turns while 104 is parked (the partition stays live)");

    /* The wake — byte for byte what cap_wake_chan(chan 10) writes when the
     * parked wait LIST contains that channel. */
    proc_table[4].state         = PROC_SUSPENDED;
    proc_table[4].resume_kernel = 1;
    proc_table[4].waiting_chan  = CAP_NONE;
    proc_table[4].waiting_nchans = 0;

    turns103 = 0; turns104 = 0; turns_cp = 0;
    for (int tick = 0; tick < 30; tick++) {
        uint32_t chosen10;
        if (!pick_next_partition(lastp10, &chosen10)) break;
        int idx10 = pick_next_process_in_partition(chosen10, cur10);
        if (idx10 < 0) break;
        if (idx10 == 3) turns103++;
        if (idx10 == 4) turns104++;
        if (idx10 == 2) turns_cp++;
        proc_table[idx10].state        = PROC_SUSPENDED;
        proc_table[idx10].has_ring3_ctx = 1;
        cur10   = idx10;
        lastp10 = chosen10;
    }
    printf("   (scenario 10 post-wake tallies over 30 ticks: 103=%d, 104=%d, kplane=%d)\n",
           turns103, turns104, turns_cp);
    CHECK(turns104 >= 3, "scenario 10: after the wake's exact field writes, the pickers choose 104 within a bounded number of ticks — the live wedge (woken, never picked) is NOT reproducible from the wake's posture alone");
    CHECK(turns103 >= 3, "scenario 10: 104's wake does not starve its partition-mate 103 — both rotate within partition 1");
    CHECK(turns_cp >= 2, "scenario 10: the control plane still gets its SYSTEM-partition turns across the rotation");

    /* The picked-104 frame must be the cap_recv_resume shape, and building
     * it must consume resume_kernel (proc_build_resume_frame's contract —
     * the same builder schedule_ring3/kernel_switch_next/kernel_yield_to_ring3
     * all use). Done after the tally loops so the consumption cannot mask
     * the pick assertions above. */
    uint64_t f10[20];
    proc_build_resume_frame(&proc_table[4], f10);
    CHECK(f10[15] == (uint64_t)cap_recv_resume, "scenario 10: 104's resume frame targets cap_recv_resume (the resume_kernel shape — the parked k_chan_wait re-runs on schedule)");
    CHECK(f10[16] == 0x08 && f10[19] == 0x10, "scenario 10: the resume frame is a kernel-context iretq (CS=0x08/SS=0x10), not a ring-3 frame");
    CHECK(f10[9] == (uint64_t)&proc_table[4], "scenario 10: the frame's rdi carries 104's own descriptor (cap_recv_resume's argument)");
    CHECK(proc_table[4].resume_kernel == 0, "scenario 10: building the resume frame consumed resume_kernel — a second build falls back to ring3_ctx, so the flag cannot double-fire");

    /* ── Scenario 11 (the stale pause bit): pause is PER-SLOT runtime state,
     * so every path that installs or removes a row has to own it, or a
     * reused id is born paused. Measured on a live cluster: the migration
     * destination is left paused BY DESIGN (env_migrate.c), that partition
     * was then destroyed and the id reused by a brand-new one, and the node
     * refused every `env create` for the new partition with the kernel's own
     * `[ALLOC_REGION] CAP_EPERM: target partition 1 is paused — cannot charge
     * it` — while the shell boundary reported the same refusal as `frame pool
     * exhausted`, because ENV_ERR_NOMEM is what env_manager maps any charge
     * failure to. partition_destroy() already cleared the bit on the node
     * running it; the four paths below did not.
     *
     * LAST, deliberately: it drives a real partition_destroy(), which kills
     * every process in that partition — run before scenario 10's frame
     * checks it would take 103/104 out from under them.
     *
     * Real partition_sync_upsert/_withdraw/_ownedset and
     * partition_create() from the linked kernel/partition.c, driven with the
     * arguments dspp.c's RX path actually uses (source == owner, since this
     * test stubs cluster_local_node_id()/cluster_leader_id() to 0). ─────── */
    partition_init();

    partition_sync_upsert(11, 2, "learned-a", 2);
    CHECK(partition_exists(11), "scenario 11: the announce apply creates the row (owner node 2, source node 2)");
    CHECK(partition_pause(11) == 0, "scenario 11: pausing the live partition succeeds");
    CHECK(partition_is_paused(11) == 1, "scenario 11: it reads paused while it is paused");

    partition_sync_withdraw(11, 2);
    CHECK(!partition_exists(11), "scenario 11: the owner's withdraw removes the row");
    CHECK(partition_is_paused(11) == 0, "scenario 11: WITHDRAW clears the pause bit — a slot with no partition in it cannot still be paused");

    partition_sync_upsert(11, 2, "learned-b", 2);
    CHECK(partition_exists(11), "scenario 11: a later announce re-creates the id");
    CHECK(partition_is_paused(11) == 0, "scenario 11: the partition that reuses id 11 is born RUNNING — it inherits nothing from the partition that used to occupy the slot (the live cluster failure)");

    /* The bit must survive a re-announce of a row this node ALREADY has:
     * the periodic re-announce fires every ~10s, so clearing on every
     * upsert would silently resume whatever an operator paused. */
    CHECK(partition_pause(11) == 0, "scenario 11: pausing it again succeeds");
    partition_sync_upsert(11, 2, "learned-b", 2);
    CHECK(partition_is_paused(11) == 1, "scenario 11: a re-announce of an EXISTING row leaves the operator's pause alone — otherwise every periodic re-announce would resume it");

    partition_sync_ownedset(2, 1, NULL, 0);   /* node 2's complete owned set is empty -> id 11 is stale */
    CHECK(!partition_exists(11), "scenario 11: the owned-set GC collects a row the source no longer owns");
    CHECK(partition_is_paused(11) == 0, "scenario 11: the GC'd slot's pause bit leaves with the row too");

    /* The exact shape a follower was left in BEFORE this fix, reached
     * directly: a row deactivated without the destroy bookkeeping running
     * (the pre-fix withdraw), then partition_create() taking that slot. */
    uint32_t stale_slot = partition_create("pre-fix-leftover");
    CHECK(stale_slot == 1, "scenario 11: the lowest free slot after the sweep is 1, so the stale-bit reuse is exercised there");
    CHECK(partition_pause(stale_slot) == 0, "scenario 11: pausing it succeeds");
    partition_table[stale_slot].active = 0;   /* pre-fix withdraw: row gone, bit left set */
    CHECK(partition_is_paused(stale_slot) == 1, "scenario 11: the pre-condition is real — the slot is free but its pause bit is still set");
    uint32_t fresh11 = partition_create("local-reuse");
    CHECK(fresh11 == stale_slot, "scenario 11: partition_create takes the free slot that still carries the stale bit");
    CHECK(partition_is_paused(fresh11) == 0, "scenario 11: taking that slot clears the inherited pause — a locally created partition is never born paused");
    CHECK(partition_destroy(fresh11) == 0, "scenario 11: the reused partition destroys cleanly");
    CHECK(partition_is_paused(fresh11) == 0, "scenario 11: destroy leaves the slot's bit clear for whoever lands there next");

    printf("\n%s\n", g_fail == 0 ? "ALL CHECKS PASSED" : "SOME CHECKS FAILED");
    return g_fail == 0 ? 0 : 1;
}

/* POSIX-Environments P3 idle-observer arm stand-ins — the announce
 * crosses the real DSPP wire, so a host build cannot run it; a no-op
 * here keeps this test's link honest. Real coverage:
 * tests/env_migrate_host_test.c (the local gate, the wire frame, the
 * peer latch) and tests/checkpoint_recovery_host_test.c (the
 * failover declaration gate). */
void env_migrate_intent_begin(void) {}
void env_migrate_intent_end(void) {}
