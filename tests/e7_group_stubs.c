/*
 * e7_group_stubs.c — the E7 cross-module entries a unit host test never
 * exercises, as weak counted stubs.
 *
 * E7 wired the thread group into three places a unit test links for other
 * reasons:
 *
 *   kernel/cap.c        calls env_ckpt_linux_group_stamp() and
 *                       linux_restore_group_siblings() when a sidecar spawns
 *                       or restores a Linux group, and the two signal-frame
 *                       applies when a handler replies or returns.
 *   kernel/process.c    owns linux_sig_reply_apply(), linux_sig_return_apply(),
 *                       linux_futex_deadline_tick() and calls tss_set_rsp0().
 *   kernel/linux_thread.c  owns linux_group_release_restored().
 *
 * Linking those objects into, say, tests/cap_msg_host_test.c pulls in the
 * partition service, the loader, the object catalog, the IDT/page tables and
 * the scheduler — none of which that test asserts, and several of which it
 * already stubs itself. Before E7 the same files linked cleanly, so the
 * seam here is "the group and signal paths need a boot", and a stub is the
 * honest way to say so.
 *
 * Every symbol is `weak`: a test that links the real kernel object wins
 * silently over these, and a test that links both still resolves the real
 * one. The counters record that a path was reached, without asserting a
 * behaviour the unit test cannot observe.
 */

#include <stdint.h>

#include "arch/x86/gdt.h"
#include "env_ckpt.h"
#include "env_console.h"
#include "env_service.h"
#include "linux_futex.h"
#include "linux_thread.h"
#include "process.h"

struct E7GroupStubCalls {
    uint32_t tss_set_rsp0;
    uint32_t group_stamp;
    uint32_t group_restore_indexes;
    uint32_t restore_group_siblings;
    uint32_t sig_reply_apply;
    uint32_t sig_return_apply;
    uint32_t futex_waiter_info;
    uint32_t futex_deadline_tick;
    uint32_t group_release_restored;
    uint32_t user_copy_in;
};
struct E7GroupStubCalls e7_group_stub_calls;

__attribute__((weak)) void tss_set_rsp0(uint64_t top) {
    (void)top;
    e7_group_stub_calls.tss_set_rsp0++;
}

__attribute__((weak)) int env_ckpt_linux_group_stamp(uint32_t partition_id,
                                                    const char* parent_name,
                                                    const char* child_name,
                                                    uint32_t group_id,
                                                    uint16_t thread_index,
                                                    uint8_t is_leader) {
    (void)partition_id; (void)parent_name; (void)child_name;
    (void)group_id; (void)thread_index; (void)is_leader;
    e7_group_stub_calls.group_stamp++;
    return 0;   /* no matching Linux slot: the caller keeps its record as-is */
}

__attribute__((weak)) int env_ckpt_linux_group_restore_indexes(
    uint32_t partition_id, const char* leader_name, uint32_t group_id,
    uint16_t* out_indexes, uint32_t cap) {
    (void)partition_id; (void)leader_name; (void)group_id;
    (void)out_indexes; (void)cap;
    e7_group_stub_calls.group_restore_indexes++;
    return 0;   /* no record names this group: nothing to replay */
}

__attribute__((weak)) int linux_restore_group_siblings(
    struct ProcessDescriptor* leader, const uint16_t* thread_indexes,
    uint32_t n) {
    (void)leader; (void)thread_indexes; (void)n;
    e7_group_stub_calls.restore_group_siblings++;
    return 0;
}

/* P1-A: cap.c stamps the group pair's far end at create and reads it back
 * when a clone mints a thread's pair. A test that never builds a group has
 * no pair to name, so the read answers 0 (cap_linux_peer's "no pair"). */
__attribute__((weak)) void linux_group_stamp_forward_peer(
    struct ProcessDescriptor* pd, uint32_t peer) {
    (void)pd; (void)peer;
}

__attribute__((weak)) uint32_t linux_group_forward_peer(uint32_t pid) {
    (void)pid;
    return 0;
}

__attribute__((weak)) int linux_sig_reply_apply(struct ProcessDescriptor* pd,
                                                const uint8_t* pay,
                                                uint32_t n) {
    (void)pd; (void)pay; (void)n;
    e7_group_stub_calls.sig_reply_apply++;
    return -1;  /* refused: delivery needs the frame and the resume path */
}

__attribute__((weak)) int linux_sig_return_apply(struct ProcessDescriptor* pd) {
    (void)pd;
    e7_group_stub_calls.sig_return_apply++;
    return -1;  /* refused: no handler frame was ever installed here */
}

__attribute__((weak)) int linux_futex_waiter_info(uint32_t tid,
                                                  struct LinuxFutexWaitInfo* out) {
    (void)tid;
    if (out) {
        out->group_id = 0;
        out->tid = 0;
        out->uaddr = 0;
        out->deadline = 0;
    }
    e7_group_stub_calls.futex_waiter_info++;
    return 0;   /* this tid is parked in nothing */
}

__attribute__((weak)) void linux_futex_deadline_tick(void) {
    e7_group_stub_calls.futex_deadline_tick++;
}

/* P1-B added two validated user writes to linux_clone_thread() (the settid
 * words). A unit test has no page table, so the stub accepts every copy and
 * counts it: the WRITE'S placement (before the child is schedulable) is what
 * the source guard pins, and its effect is what a boot proves. */
__attribute__((weak)) int linux_user_copy_in(const uint8_t* src, uint64_t root,
                                             uint64_t va, uint32_t n) {
    (void)src; (void)root; (void)va; (void)n;
    e7_group_stub_calls.user_copy_in++;
    return 0;
}

__attribute__((weak)) uint32_t linux_group_release_restored(uint32_t group_id) {
    (void)group_id;
    e7_group_stub_calls.group_release_restored++;
    return 0;
}

/* P1-A: clone announces a thread's own forward pair on the group pair. The
 * host tests that link kernel/process.c have no channel transport, so the
 * announcement is a no-op here — the pair's mint is cap.c's real code, and
 * the tests that care about the announcement (thread_group_check F5) read the
 * source instead of a live send. */
__attribute__((weak)) int k_linux_thread_pair_announce(uint32_t leader_pid,
                                                       uint32_t tid,
                                                       uint16_t far_r,
                                                       uint16_t far_w) {
    (void)leader_pid; (void)tid; (void)far_r; (void)far_w;
    return 0;
}

/* P1-E exec, env-console destroy, and env-service seams that the cap and
 * console unit tests link but never drive. process.c's linux_exec_apply is
 * referenced by chan.c's k_linux_deliver; env_console.c asks whether an ENV
 * round trip is active and tears one down; env_service.c marks the console
 * destroying. A unit test has no boot, so the exec answers "no switch target",
 * no RPC is active, destroy answers failure, and the console mark is inert. */
__attribute__((weak)) int linux_exec_apply(struct ProcessDescriptor* pd,
                                           const uint8_t* blob, uint32_t len) {
    (void)pd; (void)blob; (void)len;
    return 0;
}

__attribute__((weak)) int env_service_rpc_active(void) { return 0; }

__attribute__((weak)) int env_service_destroy(uint32_t env_id, uint32_t partition,
                                              uint16_t* out_status,
                                              uint32_t* out_env_id,
                                              uint32_t* out_partition) {
    (void)env_id; (void)partition; (void)out_status;
    (void)out_env_id; (void)out_partition;
    return -1;
}

__attribute__((weak)) void env_console_mark_destroying(uint32_t partition,
                                                       uint32_t env_id) {
    (void)partition; (void)env_id;
}
