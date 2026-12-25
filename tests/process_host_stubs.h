/*
 * tests/process_host_stubs.h — the shared stub set for host tests that
 * compile kernel/process.c into their translation unit (`#include
 * "kernel/process.c"`), following the qemu_sls_test_window.h precedent of a
 * shared test-support header.
 *
 * These are process.c's heavier dependencies — the per-process syscall-stack
 * wiring (per_cpu_data, do_syscall, syscall_return_path) and the Seed Kernel
 * Phase 2 teardown paths (free_physical_ram_frame_for_partition,
 * frame_pool_frame_owner, cap_table_teardown, user_destroy_page_table) —
 * plus the arch/x86/boot.asm bootstrap-stack bounds (stack_bottom/stack_top)
 * that frame_pool_init() reserves by name. No test that drives process.c's
 * scheduling/priority/hold helpers directly ever REACHES any of these; they
 * exist purely so including process.c as source compiles and links.
 *
 * ─── Why one copy ────────────────────────────────────────────────────────
 * Each host test used to carry its own copy, and the copies drifted: when
 * the Seed Kernel Phase 1.5/2 milestones added these references to
 * process.c, scheduler_fairness_host_test.c gained the stubs while
 * workmgmt_phase4_host_test.c did not, and the suite went red at the linker
 * with "undefined reference" instead of failing at the stub boundary. One
 * copy, in one place, is the fix: the next time process.c grows a
 * dependency, this header is the single place it has to be added.
 *
 * ─── Why every stub is weak ──────────────────────────────────────────────
 * cap_lifecycle_host_test.c links cap.c and frame_pool.c for real, and
 * those files carry the STRONG definitions of cap_table_teardown(),
 * frame_pool_frame_owner() and free_physical_ram_frame_for_partition(). A
 * strong stub here would be a multiple-definition link error in that test.
 * Marking this header's stubs weak — the same idiom cap.c already uses for
 * its arch hooks (cap_arch_map_page etc.), which cap_lifecycle_host_test.c
 * relies on to override them — makes the header safe in ANY host-test TU:
 * where a real definition exists it wins, everywhere else the stub is used.
 *
 * ─── Self-contained by design ────────────────────────────────────────────
 * It includes arch/x86/user_paging.h itself (the home of struct PerCPUData,
 * which process.c pulls in transitively), so it can be included from ANY
 * host-test TU, including ones like cap_lifecycle_host_test.c that never
 * include process.c and only need the stack_bottom/stack_top pair. There
 * the process stubs are inert: either shadowed by the real definitions in
 * the link, or unused non-static definitions, which -Wall -Wextra does not
 * warn on.
 */
#ifndef PROCESS_HOST_STUBS_H
#define PROCESS_HOST_STUBS_H

#include <stddef.h>
#include <stdint.h>

#include "arch/x86/user_paging.h"
#include "kernel/process.h"   /* PROC_MAX, struct ProcessDescriptor */
#include "kernel/linux_thread.h"  /* E7 TG-1 I1: group substrate shims below */

/* ─── Seed Kernel Phase 1.5: syscall-stack wiring ───────────────────────── */
/* process.c writes per_cpu_data[0].kernel_rsp/user_rsp when it sets up a
 * process's syscall stack and when it parks/resumes a blocking cap_recv;
 * do_syscall() and syscall_return_path() are the C dispatch and the asm
 * return stub of the blocking-resume path. None are reached by tests that
 * drive the scheduling helpers directly. */
struct PerCPUData per_cpu_data[4] __attribute__((weak));
__attribute__((weak)) uint64_t do_syscall(uint64_t num, void* arg) { (void)num; (void)arg; return 0; }
__attribute__((weak)) void syscall_return_path(void) { for (;;) {} }

/* ─── Seed Kernel Phase 2: teardown paths ───────────────────────────────── */
/* process_exit()/process_kill() free the process's syscall-stack frames,
 * destroy its capability table, and tear down its page tables. Tests that
 * never spawn or kill a process stand in with permissive no-ops. The first
 * three are strong in cap.c/frame_pool.c, so tests that link those (e.g.
 * cap_lifecycle_host_test.c) get the real definitions; tests that only
 * include process.c get these. */
__attribute__((weak)) int free_physical_ram_frame_for_partition(void* frame, uint32_t partition_id) { (void)frame; (void)partition_id; return 0; }
__attribute__((weak)) uint32_t frame_pool_frame_owner(uint64_t frame_index) { (void)frame_index; return 0; }
__attribute__((weak)) void cap_table_teardown(uint32_t pid) { (void)pid; }
__attribute__((weak)) void user_destroy_page_table(uint64_t pml4_phys) { (void)pml4_phys; }

/* ─── E7 TG-1 I1: the Linux group substrate ─────────────────────────────── */
/* process.c and cap.c reference the group API, but a test that drives their
 * non-Linux paths never creates a group. These shims keep those links whole
 * and preserve the historical per-descriptor behavior: no group is ever
 * found, so teardown takes the non-group branch. The kernel and the group
 * host test link linux_thread.c's strong definitions. Weak, like every stub
 * here, so a test may link the real substrate and override all of them. */
__attribute__((weak)) void linux_groups_init(void) { }
__attribute__((weak)) struct LinuxThreadGroup* linux_group_of(const struct ProcessDescriptor* pd) { (void)pd; return 0; }
__attribute__((weak)) struct LinuxThreadGroup* linux_group_find(uint32_t id) { (void)id; return 0; }
/* P1-A: cap.c's create stamps the group pair's far end and cap_linux_peer
 * reads it back. A test with no group has no pair, which is what 0 means. */
__attribute__((weak)) void linux_group_stamp_forward_peer(struct ProcessDescriptor* pd, uint32_t peer) { (void)pd; (void)peer; }
__attribute__((weak)) uint32_t linux_group_forward_peer(uint32_t pid) { (void)pid; return 0; }
/* P1-A's mint itself lives in cap.c, which a test that only includes
 * process.c does not link. No group pair means no thread pair: the clone
 * takes its named degradation path, which is the pre-P1-A behaviour. */
__attribute__((weak)) int cap_linux_peer(uint32_t leader_pid, uint32_t* out_peer) { (void)leader_pid; if (out_peer) *out_peer = 0; return -1; }
__attribute__((weak)) int cap_linux_thread_pair(uint32_t leader_pid, uint32_t tid, uint16_t* out_w, uint16_t* out_r, uint16_t* out_far_r, uint16_t* out_far_w) { (void)leader_pid; (void)tid; if (out_w) *out_w = 0xFFFFu; if (out_r) *out_r = 0xFFFFu; if (out_far_r) *out_far_r = 0xFFFFu; if (out_far_w) *out_far_w = 0xFFFFu; return -1; }
__attribute__((weak)) int linux_group_create(struct ProcessDescriptor* pd) { (void)pd; return 0; }
__attribute__((weak)) void linux_group_stamp_memory(struct ProcessDescriptor* pd, uint64_t heap_base, uint64_t heap_limit, uint64_t image_lo, uint64_t image_hi) { (void)pd; (void)heap_base; (void)heap_limit; (void)image_lo; (void)image_hi; }
__attribute__((weak)) int linux_group_add_thread(struct LinuxThreadGroup* g) { (void)g; return 0; }
__attribute__((weak)) void linux_group_destroy(struct LinuxThreadGroup* g) { (void)g; }
__attribute__((weak)) void linux_group_clear_identity(struct ProcessDescriptor* pd) { (void)pd; }
__attribute__((weak)) uint64_t linux_group_heap_base(const struct ProcessDescriptor* pd) { (void)pd; return 0; }
__attribute__((weak)) uint64_t linux_group_heap_limit(const struct ProcessDescriptor* pd) { (void)pd; return 0; }
__attribute__((weak)) uint64_t linux_group_brk(const struct ProcessDescriptor* pd) { (void)pd; return 0; }
__attribute__((weak)) void linux_group_set_brk(struct ProcessDescriptor* pd, uint64_t brk) { (void)pd; (void)brk; }
__attribute__((weak)) uint64_t linux_group_mmap_top(const struct ProcessDescriptor* pd) { (void)pd; return 0; }
__attribute__((weak)) void linux_group_set_mmap_top(struct ProcessDescriptor* pd, uint64_t top) { (void)pd; (void)top; }
__attribute__((weak)) uint64_t linux_group_image_lo(const struct ProcessDescriptor* pd) { (void)pd; return 0; }
__attribute__((weak)) uint64_t linux_group_image_hi(const struct ProcessDescriptor* pd) { (void)pd; return 0; }
__attribute__((weak)) uint64_t linux_group_dir_pos(const struct ProcessDescriptor* pd) { (void)pd; return 0; }
__attribute__((weak)) void linux_group_set_dir_pos(struct ProcessDescriptor* pd, uint64_t pos) { (void)pd; (void)pos; }
__attribute__((weak)) void linux_group_add_dir_pos(struct ProcessDescriptor* pd, uint64_t add) { (void)pd; (void)add; }

/* ─── POSIX-Environments E1: the unified-boot yield's asm half ──────────── */
/* process.c references arch/x86/process_enter.asm's kernel_yield_switch() (the
 * Ring-0 -> Ring-3 cooperative switch) and kernel_resume_control_plane() (the
 * mirror the resume frame's rip points at). No host test that drives the
 * scheduling helpers ever yields, so no-ops that return stand in. Weak, like
 * every other stub here, so a test may override them if it ever wants to. */
__attribute__((weak)) void kernel_yield_switch(uint64_t* rsp_save, uint64_t cr3,
                                               const uint64_t* frame) {
    (void)rsp_save; (void)cr3; (void)frame;
}
__attribute__((weak)) void kernel_resume_control_plane(void) { for (;;) {} }

/* ─── E7 §5.3 (the plan's increment 4): the FS-base MSR write ────────────── */
/* process.c's proc_build_resume_frame calls user_write_fs_base() on every
 * ring-3 switch-in — a ring-0 wrmsr of MSR_IA32_FS_BASE that host tests
 * never execute (they build and inspect resume frames, they do not run the
 * switch, and wrmsr would #UD in user space anyway). No-op stands in; weak,
 * like every other stub here, so a test that wants to OBSERVE the invariant
 * ("every switch-in writes the incoming task's fs_base") can override it
 * and count calls. */
__attribute__((weak)) void user_write_fs_base(uint64_t base) { (void)base; }

/* ─── arch/x86/boot.asm's bootstrap-stack bounds ────────────────────────── */
/* frame_pool_init() reserves [stack_bottom, stack_top) by name instead of
 * trusting _kernel_image_end to cover it, so every host test that links
 * frame_pool.c must supply the pair. */
char stack_bottom[16] __attribute__((weak));
char stack_top[16] __attribute__((weak));

/* ─── POSIX-Environments E4: partition-state queries ────────────────────────
 * cap_create_sidecar_in's E4 target-partition gate asks whether a target
 * partition exists and whether it is paused. The strong definitions live in
 * partition.c, which no cap.c host test links (its cluster/dspp/persist
 * dependency chain is irrelevant here), so these weak inert stubs — true only
 * for PARTITION_SYSTEM (0) — close the link. A test that inherits the caller's
 * partition (target 0) never reaches the gate, so they stay inert. (The frame-
 * quota getters and the node's free-frame count are stubbed in their own
 * section below: since P3 increment 1, cap.c's placement gate calls them at
 * link time.) */

/* ...and one test may opt a SECOND partition into existence (and pause it)
 * without touching this default: with host_stub_partition_extra_id left at
 * 0xFFFFFFFF nothing matches and every other test behaves exactly as before,
 * while a test that sets it can exercise the POSITIVE path of a targeted
 * operation and its paused refusal. cap_create_sidecar_host_test.c's E4
 * alloc-region section is the first caller (the targeted charging and its
 * three refusals cannot all be reached through partition 0 alone). */
__attribute__((weak)) uint32_t host_stub_partition_extra_id     = 0xFFFFFFFFu;
__attribute__((weak)) int      host_stub_partition_extra_paused = 0;
__attribute__((weak)) int partition_exists(uint32_t partition_id) {
    return partition_id == 0 || partition_id == host_stub_partition_extra_id;
}
__attribute__((weak)) int partition_is_paused(uint32_t partition_id) {
    return partition_id == host_stub_partition_extra_id &&
           host_stub_partition_extra_paused != 0;
}

/* ─── POSIX-Environments P3 increment 1: the placement gate's counters ─────
 * sys_sls_placement_can_hold (327) answers "can partition P hold N more
 * frames on this node?" from the partition's frame quota/usage (frame_pool.h)
 * and the node's free-frame count — the strong definitions live in
 * frame_pool.c, which no cap.c host test links (this test suite fakes the
 * allocator exactly as above), so these weak SETTABLE stand-ins close the
 * link. Defaults keep every existing test's world unchanged: quota 0 is
 * "unlimited" (the kernel's own BSS-zero default), usage 0, and a free count
 * so large no existing create can see the gate refuse for capacity — the
 * refusals existing tests exercise are the partition-state ones, which stay
 * theirs. cap_create_sidecar_host_test.c's P3 section drives the knobs.
 *
 * The two QUOTA getters may be opted out (HOST_STUBS_FRAME_QUOTA_LOCAL): a
 * weak definition and a later strong one in the SAME translation unit is a
 * redefinition error, and three tests — migration_data_movement,
 * stream_partition, usage_metering — carry richer PER-PARTITION fakes of
 * exactly these two (arrays with the kernel's out-of-range sentinel), whose
 * semantics a single global knob cannot stand in for. Those files define the
 * macro before including this header; frame_pool_free_count() has no such
 * owner and is always stubbed here. */
#ifndef HOST_STUBS_FRAME_QUOTA_LOCAL
__attribute__((weak)) uint64_t host_stub_frame_quota = 0;            /* 0 = unlimited */
__attribute__((weak)) uint64_t host_stub_frame_usage = 0;
__attribute__((weak)) uint64_t partition_get_frame_quota(uint32_t partition_id) {
    (void)partition_id;
    return host_stub_frame_quota;
}
__attribute__((weak)) uint64_t partition_get_frame_usage(uint32_t partition_id) {
    (void)partition_id;
    return host_stub_frame_usage;
}
#endif /* !HOST_STUBS_FRAME_QUOTA_LOCAL */
__attribute__((weak)) uint64_t host_stub_frame_free  = 0xFFFFFFFFull;
__attribute__((weak)) uint64_t frame_pool_free_count(void) {
    return host_stub_frame_free;
}

/* ─── POSIX-Environments E4 (part 3b): env-manager control channel ───────────
 * cap.c's "kernel.*" wiring calls env_service_register() when it wires the
 * kernel.env.control channel, and console_service_tick() asks
 * env_service_reply_slot() to skip the env channel's reply slot. The strong
 * definitions live in env_service.c, which no cap.c/console_service.c host test
 * links, so these weak inert stubs close the link: register is a no-op (no env
 * service in host context) and reply_slot returns 0 (no slot is the env reply
 * slot, so the console tick drains every slot exactly as before E4). */
__attribute__((weak)) void env_service_register(uint16_t kernel_chan_r, uint16_t kernel_chan_w, uint32_t manager_pid) { (void)kernel_chan_r; (void)kernel_chan_w; (void)manager_pid; }
__attribute__((weak)) int env_service_reply_slot(uint16_t slot) { (void)slot; return 0; }

/* ─── POSIX-Environments E7: the checkpoint record's Linux slot ─────────────
 * cap.c stamps a newly created Linux child into its environment's checkpoint
 * record (env_ckpt_linux_task_stamp, kernel/env_ckpt.c). No cap.c host test
 * links the record layer, and 0 is the answer that layer gives when no record
 * names the child — the same answer the kernel's own boot-time children get,
 * because their environment is outside the checkpoint registry. A test that
 * wants to observe the call opts out (HOST_STUBS_ENV_CKPT_STAMP_LOCAL) and
 * defines its own. */
#ifndef HOST_STUBS_ENV_CKPT_STAMP_LOCAL
__attribute__((weak)) int env_ckpt_linux_task_stamp(uint32_t partition_id,
                                                    const char* parent_name,
                                                    const char* child_name,
                                                    uint64_t entry,
                                                    uint64_t stack_bottom,
                                                    uint64_t stack_top,
                                                    uint32_t cap_count) {
    (void)partition_id; (void)parent_name; (void)child_name; (void)entry;
    (void)stack_bottom; (void)stack_top; (void)cap_count;
    return 0;
}
#endif /* !HOST_STUBS_ENV_CKPT_STAMP_LOCAL */

/* ─── E7: the stack high-water scan's primitive ──────────────────────────────
 * process.c's teardown reports the Linux stack's headroom
 * (linux_stack_hwm_headroom, kernel/linux_abi.c, which the gate build's
 * poisoning feeds). Host tests include process.c as source without linking
 * the personality layer. A never-poisoned region is all "untouched", so the
 * inert answer is the full span with nothing below it; the report is silent
 * unless the poison identity was armed, which no host test does. */
__attribute__((weak)) size_t linux_stack_hwm_headroom(const uint8_t* region,
                                                      size_t bytes,
                                                      uint8_t poison) {
    (void)poison;
    return region ? bytes : 0;
}

/* ─── POSIX-Environments E6: per-environment consoles ───────────────────────
 * cap.c's "kernel.*" wiring calls env_console_register() when it wires a
 * tenant's kernel.env.console peer, and console_service_tick() asks
 * env_console_kernel_slot() to skip that slot (an environment's output must
 * not reach the kernel's serial transcript). The strong definitions live in
 * env_console.c, which no cap.c/console_service.c host test links, so these
 * weak inert stubs close the link: nothing registers (no console exists in
 * host context) and no slot is claimed, so the console tick drains every slot
 * exactly as it did before E6. tests/env_console_host_test.c links the real
 * file, where the strong definitions win. */
__attribute__((weak)) int env_console_register(uint16_t k_rd, uint16_t k_wr, uint32_t partition, uint32_t pid, const char* name) { (void)k_rd; (void)k_wr; (void)partition; (void)pid; (void)name; return 0; }
__attribute__((weak)) int env_console_kernel_slot(uint16_t slot) { (void)slot; return 0; }

/* ─── POSIX-Environments P2 first increment: the socket service ────────────
 * cap.c's "kernel.*" wiring calls net_socket_service_register() when it
 * wires a tenant's kernel.net.socket peer, and console_service_tick() asks
 * net_socket_service_kernel_slot() to skip that slot (NET_* frames are not
 * console text). The strong definitions live in net_socket_service.c, which
 * no cap.c/console_service.c host test links, so these weak inert stubs close
 * the link: nothing registers (no socket service in host context) and no slot
 * is claimed, so both ticks drain every slot exactly as before P2 — which is
 * what every existing assertion in those tests measures. The host test for
 * the service itself links the real file, where the strong definitions win. */
__attribute__((weak)) int net_socket_service_register(uint16_t k_rd, uint16_t k_wr, uint32_t partition, uint32_t pid, const char* name) { (void)k_rd; (void)k_wr; (void)partition; (void)pid; (void)name; return 0; }
__attribute__((weak)) int net_socket_service_kernel_slot(uint16_t slot) { (void)slot; return 0; }

/* ─── §9.1 interop first increment: the catalog broker service ────────────
 * cap.c's "kernel.*" wiring calls env_catalog_service_register() when it
 * wires a tenant's kernel.env.catalog peer, and console_service_tick() asks
 * env_catalog_service_kernel_slot() to skip that slot (CAT_* frames are not
 * console text and must never reach the shared serial transcript). The strong
 * definitions live in env_catalog.c, which none of the cap.c/console_service.c
 * host tests link, so these weak inert stubs close the link: nothing registers
 * (no catalog service in host context) and no slot is claimed, so both ticks
 * drain every slot exactly as they did before §9.1 — what every existing
 * assertion in those tests measures. tests/env_catalog_host_test.c links the
 * real file, where the strong definitions win. */
__attribute__((weak)) int env_catalog_service_register(uint16_t k_rd, uint16_t k_wr, uint32_t partition, uint32_t pid, const char* name) { (void)k_rd; (void)k_wr; (void)partition; (void)pid; (void)name; return 0; }
__attribute__((weak)) int env_catalog_service_kernel_slot(uint16_t slot) { (void)slot; return 0; }

/* E6's BIB v3 has cap.c ask the same identity question the console registry
 * asks — "is this sidecar's name an environment's name, and which index?" — so
 * cap_create_sidecar_in() calls env_console_name_index() to fill the header's
 * own_index. A test that links cap.c but not env_console.c gets this inert
 * answer (not an environment), which is exactly what a name like "drv.child.0"
 * parses to anyway. tests/cap_create_sidecar_host_test.c DOES link
 * env_console.c, so its BIB assertions read the real parse. */
__attribute__((weak)) int env_console_name_index(const char* name, uint32_t* out_index) { (void)name; (void)out_index; return 0; }

/* ─── the deferred drains cap_wait_chans' hlt wake now runs ──────────────── */
/* kernel/process.c's cap_wait_chans drains the deferred console tick and
 * the latched device-IRQ notifications at its post-hlt wake (the only
 * process-context cadence on a single-CPU boot). Host tests that include
 * kernel/process.c but not console_service.c/cap.c get counting stubs so
 * "the drain ran" stays observable and the link stays closed. */
__attribute__((weak)) void console_service_deferred_tick(void) { }
__attribute__((weak)) void cap_irq_drain_pending(void)         { }

/* ─── Q2's stack high-water scan ─────────────────────────────────────────── */
/* kernel/process.c's teardown report (linux_stack_hwm_report) asks
 * kernel/linux_abi.c how much of a gate stack's poisoned span the workload
 * never touched. The three tests that compile process.c in (scheduler_fairness,
 * syscall_stack_pair, workmgmt_phase4) link neither linux_abi.c nor a stand-in,
 * so the teardown report failed to link the moment the report was added. No
 * host test arms linux_stack_poison (it is a GATE-profile field), so the call
 * is never reached; the scan below is the real one's five lines rather than a
 * 0, so a test that ever does arm it measures the same bytes the kernel would.
 * Weak: a test that links kernel/linux_abi.c keeps the strong definition. */
__attribute__((weak)) size_t linux_stack_hwm_headroom(const uint8_t *region,
                                                      size_t bytes,
                                                      uint8_t poison) {
    size_t i = 0;
    if (!region) return 0;
    while (i < bytes && region[i] == poison) i++;
    return i;
}

/* NB: the frame-pool allocators (allocate_physical_ram_frame_for_partition,
 * allocate_contiguous_frames_for_partition, free_contiguous_frames_for_
 * partition, ...) are deliberately NOT stubbed here either, for the same
 * reason as the quota getters below: several tests define their own — some
 * inert, one a RECORDING stub cap_create_sidecar_host_test.c asserts on — and
 * a definition in this header would be a plain redefinition inside those
 * translation units rather than a weak/strong choice at link time. Each test
 * that includes process.c and does not link frame_pool.c carries its own next
 * to its own allocate_physical_ram_frame_for_partition(), which is the pattern
 * that was already in place; tests/syscall_stack_pair_host_test.c links the
 * real frame_pool.c and needs none. */

#endif /* PROCESS_HOST_STUBS_H */
