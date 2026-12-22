#ifndef LINUX_THREAD_H
#define LINUX_THREAD_H

/*
 * linux_thread.h — E7 TG-1 increment I1: the Linux thread group.
 *
 * A Linux task's address space, capability table and memory cursors belong to
 * its GROUP, not to the descriptor that happened to create them. I1 makes that
 * ownership structural before any second thread exists (clone is I2):
 *
 *   - one `LinuxThreadGroup` per POSIX environment, created when the create
 *     stamps a LINUX child and destroyed exactly once at teardown;
 *   - the descriptor carries only the thread's identity (tid/tgid) and an
 *     index into the group table, so no thread keeps a writable private copy
 *     of a shared cursor;
 *   - `cap_table_index()` resolves a group member to the group's cap owner,
 *     which is what makes one channel pair and one capability table visible to
 *     every thread of the group (I2's clone relies on it);
 *   - the page table root belongs to the group: `linux_group_destroy()` is the
 *     ONE site that calls `cap_table_teardown()` and
 *     `user_destroy_page_table()` for a group, and the per-descriptor teardown
 *     paths route through it rather than tearing a member's shared resources
 *     down under its siblings.
 *
 * The shared span fields are the ones the create stamps from the manifest's
 * BUDGET/IMAGE records. They move here from `struct ProcessDescriptor`
 * (E7 increments 6/16/20); callers reach them through the accessors below so a
 * future clone inherits them by joining the group rather than by copying
 * anything.
 *
 * Host test: tests/linux_thread_group_host_test.c (the group table is a plain
 * fixed array; cap/page teardown are extern calls the test stubs and counts).
 */

#include <stdint.h>

struct ProcessDescriptor;
struct TaskContext;

/* Go's measured startup cloned six threads for a two-thread fixture; a smaller
 * cap would fail the real runtime. The process table also holds two sidecars
 * and the control plane, so PROC_MAX (16) has room for a full group. */
#define LINUX_THREADS_MAX 8

/* ─── E7 TG-1 I2: the Go clone thread shape ──────────────────────────────
 * x86-64 Linux clone flag values, named here because the validation is the
 * kernel-local path's whole security contract: it accepts the exact shape
 * Go's newosproc builds and refuses everything else by name. The six shared
 * flags are mandatory in v1 — each one names state this kernel's group
 * already shares unconditionally (VM/FS/FILES/SIGHAND/SYSVSEM/THREAD), so
 * accepting a subset would promise private copies the group does not have.
 * CLONE_SETTLS is optional: when absent the child inherits the caller's
 * fs_base, exactly as Linux's clone does. */
#define LINUX_CLONE_VM       0x00000100ull
#define LINUX_CLONE_FS       0x00000200ull
#define LINUX_CLONE_FILES    0x00000400ull
#define LINUX_CLONE_SIGHAND  0x00000800ull
#define LINUX_CLONE_THREAD   0x00010000ull
#define LINUX_CLONE_SYSVSEM  0x00040000ull
#define LINUX_CLONE_SETTLS   0x00080000ull

/* Increment 48: namespaces remain out of scope by name. These bits are named
 * so the host test, the source guard and the live probe pin the refusal on
 * both clone spellings; none is in LINUX_CLONE_ALLOWED. */
#define LINUX_CLONE_NEWNS      0x00020000ull
#define LINUX_CLONE_NEWCGROUP  0x02000000ull
#define LINUX_CLONE_NEWUTS     0x04000000ull
#define LINUX_CLONE_NEWIPC     0x08000000ull
#define LINUX_CLONE_NEWUSER    0x10000000ull
#define LINUX_CLONE_NEWPID     0x20000000ull
#define LINUX_CLONE_NEWNET     0x40000000ull
#define LINUX_CLONE_NEW_FLAGS  (LINUX_CLONE_NEWNS | LINUX_CLONE_NEWCGROUP | \
                                LINUX_CLONE_NEWUTS | LINUX_CLONE_NEWIPC | \
                                LINUX_CLONE_NEWUSER | LINUX_CLONE_NEWPID | \
                                LINUX_CLONE_NEWNET)

#define LINUX_CLONE_CHILD_CLEARTID 0x00200000ull
#define LINUX_CLONE_PARENT_SETTID  0x00100000ull
#define LINUX_CLONE_CHILD_SETTID   0x01000000ull

#define LINUX_CLONE_GO_FLAGS (LINUX_CLONE_VM | LINUX_CLONE_FS | \
                              LINUX_CLONE_FILES | LINUX_CLONE_SIGHAND | \
                              LINUX_CLONE_SYSVSEM | LINUX_CLONE_THREAD)
/* E7 TG-1 I5: CLONE_CHILD_CLEARTID joins the allowlist. It is the flag the
 * general pthread shape carries and the Go shape does not; it promises one
 * thing and the kernel already owns every half of it — the word is in the
 * group's page table and the waiter is a descriptor this scheduler parks, so
 * no sidecar state is involved and nothing about the group's sharing changes.
 * P1-B closed the two "a parent's write" flags: PARENT_SETTID and
 * CHILD_SETTID are admitted because the write they promise is one this kernel
 * can make where Linux makes it — the parent's word is stored before the
 * parent returns, the child's before the child runs (the child is born
 * SUSPENDED, so the two are the same instant here), and both go through the
 * validated user copy, never a ring-0 fault. */
#define LINUX_CLONE_ALLOWED  (LINUX_CLONE_GO_FLAGS | LINUX_CLONE_SETTLS | \
                              LINUX_CLONE_CHILD_CLEARTID | \
                              LINUX_CLONE_PARENT_SETTID | \
                              LINUX_CLONE_CHILD_SETTID)

/* `group_index` value for a descriptor that belongs to no Linux group. */
#define LINUX_GROUP_NONE  0xFFFFFFFFu

/* P1-A: the registration tag `clone` posts on the GROUP pair so the sidecar
 * learns a thread's own pair. It is deliberately NOT a syscall number — it
 * never reaches the syscall table, and the sidecar answers nothing for it,
 * so no reply can land in a parked forward's expected-num match. */
#define LINUX_THREAD_PAIR_TAG 0x4C545031ull   /* "LTP1" */

struct LinuxThreadGroup {
    uint8_t  used;             /* this slot holds a live group */
    uint8_t  exiting;          /* destroy is in progress (one shot) */
    uint8_t  live_threads;     /* leader + clones; the last-thread rule (I2) */
    uint8_t  barrier_reported; /* TG-2d: the gate group-barrier line was printed */
    uint32_t group_id;         /* == leader_pid; getpid()'s value */
    uint32_t leader_pid;       /* the descriptor whose identity stays valid */
    uint32_t cap_owner_pid;    /* descriptor whose cap table the group uses */
    uint32_t next_thread_index; /* TG-2a: next stable group-relative index; 1 after create */
    uint32_t fwd_peer;         /* P1-A: the pid the GROUP pair's far end belongs
                                * to — the sidecar that minted it. Stamped by
                                * the create that made the pair, so a
                                * per-thread pair is minted towards the sidecar
                                * that actually answers, instead of re-deriving
                                * the peer from a channel endpoint (which scans
                                * pick the wrong channel as soon as the table
                                * holds a console pair too). 0 = no pair. */
    uint8_t  _pad[3];
    uint64_t cr3;              /* the one user page-table root (owner) */
    uint64_t heap_base;        /* the BUDGET span, stamped by the create */
    uint64_t heap_limit;
    uint64_t brk_cur;          /* brk growth, shared by every thread */
    uint64_t mmap_top;         /* anonymous-map cursor, shared */
    uint64_t image_lo;         /* a linked ET_EXEC's PT_LOAD extent */
    uint64_t image_hi;
    uint64_t dir_pos;          /* getdents64 cursor: one listing at a time */
};

/* Definition is sized PROC_MAX in linux_thread.c; the declaration stays
 * incomplete so the header does not have to duplicate that constant. */
extern struct LinuxThreadGroup linux_group_table[];

/* Zero the group table and mark every descriptor as group-less. Called from
 * process_init(); a host test calls it directly against its own proc_table. */
void linux_groups_init(void);

/* The group a descriptor belongs to, or NULL for SLS tasks, the control plane,
 * a reused slot, and a descriptor whose group has already been destroyed. */
struct LinuxThreadGroup* linux_group_of(const struct ProcessDescriptor* pd);

/* Lookup by the group's own id (the leader's pid). */
struct LinuxThreadGroup* linux_group_find(uint32_t group_id);

/* The group's cap-table owner for a pid: the leader's pid for a member, the
 * pid itself for everyone else. This is the hook cap_table_index() calls at
 * its top, so every thread of a group resolves the same capability table and
 * the same one sidecar channel pair. */
uint32_t proc_group_cap_owner(uint32_t pid);

/* Create the group of one that a freshly created LINUX descriptor becomes:
 * group id/leader/cap owner = pd->pid, cr3 = pd->cr3, live_threads = 1, and
 * pd->tid = pd->tgid = pd->pid, is_group_leader = 1. Returns 0, or -1 when
 * the group table has no free slot (the caller refuses the create rather than
 * release a task with no group). */
int linux_group_create(struct ProcessDescriptor* pd);

/* Stamp the create's shared span and cursors onto the group. brk starts at the
 * base, mmap_top at the limit, and the getdents cursor at zero — the same
 * values E7 increments 6/16 stamped on the descriptor before I1. No-op when
 * the descriptor has no group. */
void linux_group_stamp_memory(struct ProcessDescriptor* pd,
                              uint64_t heap_base, uint64_t heap_limit,
                              uint64_t image_lo, uint64_t image_hi);

/* P1-A: stamp the group pair's far end. Called by the ONE create that mints
 * that pair (cap.c step 8), for the same pid the messenger channel was minted
 * towards, so the value cannot drift from the pair it describes. */
void linux_group_stamp_forward_peer(struct ProcessDescriptor* pd, uint32_t peer);
/* P1-E execve: swap the group's page-table root and restamp its memory spans
 * (brk starts at the new heap base, mmap descends from the new limit). */
void linux_group_replace_address_space(struct ProcessDescriptor* pd,
                                       uint64_t new_cr3, uint64_t heap_base,
                                       uint64_t heap_limit, uint64_t image_lo,
                                       uint64_t image_hi);

/* The stamped far end of `pid`'s group pair (0 when the pid has no group, the
 * group has no pair, or the pair's peer was never stamped). */
uint32_t linux_group_forward_peer(uint32_t pid);

/* Admission for I2's clone: 0 when the group has room, -1 at the cap. */
int linux_group_add_thread(struct LinuxThreadGroup* g);

/* TG-2d: attach a descriptor the replay built for a captured sibling at its
 * recorded stable index. Unlike linux_group_join_thread this does not choose
 * the lowest free index: the payload lookup is `(group_id, thread_index)`, so
 * a replay that renumbered the siblings would adopt every context into the
 * wrong descriptor. Refuses index 0, a live duplicate, an exhausted group, and
 * a descriptor that already belongs to a group; every refusal is before any
 * table mutation. */
int linux_group_join_restored_thread(struct LinuxThreadGroup* g,
                                     struct ProcessDescriptor* child,
                                     uint16_t thread_index);

/* TG-2d: how many live members of `g` are BLOCKED in FUTEX_WAIT on exactly
 * `uaddr` (0 when any member is elsewhere). The gate prints its checkpoint
 * marker only when this is the whole group, so the line means "every thread
 * is at the barrier" rather than "one thread arrived". */
uint32_t linux_group_futex_barrier_complete(struct LinuxThreadGroup* g,
                                            uint64_t uaddr);

/* I2's departure half: drop one live thread. Returns 1 when this was the
 * group's LAST live thread (the caller owes the one group destroy), 0 while
 * siblings remain. Never touches the descriptor or any group resource. */
int linux_group_leave_thread(struct LinuxThreadGroup* g);

/* I2's admission + identity stamp in one call: the child must be group-less,
 * the group live and below the cap, and the child's pid already assigned.
 * On success it becomes a non-leader member (tid = pid, tgid = group id,
 * group_index = this group's slot) and live_threads grows by one. Returns 0,
 * or -1 for a full/exiting group or an already-joined child (no count
 * change on any refusal). */
int linux_group_join_thread(struct LinuxThreadGroup* g,
                            struct ProcessDescriptor* child);

/* E7 P1-A: the group-wide forward lease is retired. It existed because the
 * environment had ONE channel pair, so two forwards in flight raced for one
 * reply; a fence, a waiter mask and a syscall restart were how that
 * serialization was made fair. Each thread now owns a pair (process.h's
 * linux_ch_w/linux_ch_r, minted in linux_clone_thread()), so the hazard is
 * gone rather than arbitrated — there is no lease to acquire, wait on or
 * hand over, and no waiter to restart. */

/* ─── E7 TG-1 I2: kernel-local clone planning ─────────────────────────────
 * Pure functions, so the Go-shape validation and the child's first ring-3
 * context are host-testable without a boot. `linux_clone_plan()` validates
 * flags/stack/TLS and chooses the child's fs_base (the TLS argument when
 * CLONE_SETTLS is set, otherwise the caller's current base). It returns 0 or
 * -LINUX_EINVAL; every refusal is before any table mutation. */
struct LinuxClonePlan {
    uint64_t flags;        /* the validated request word                  */
    uint64_t child_stack;  /* user-canonical, non-zero (Go's g0 stack top) */
    uint64_t tls;          /* args[4], meaningful only with SETTLS        */
    uint64_t fs_base;      /* what the child's per-thread fs_base becomes */
    uint64_t ctid;         /* I5: args[3] when CLEARTID is set, else 0    */
    uint64_t parent_tid;   /* P1-B: args[2] when PARENT_SETTID, else 0    */
    uint64_t child_tid;    /* P1-B: args[3] when CHILD_SETTID, else 0     */
};

int linux_clone_plan(uint64_t flags, uint64_t child_stack, uint64_t tls,
                     uint64_t ctid, uint64_t ptid, uint64_t parent_fs_base,
                     struct LinuxClonePlan* out);

/* ─── P1-B: clone3 (435) ──────────────────────────────────────────────────
 * The struct override: Linux's `struct clone_args`, eleven u64s, whose `size`
 * argument says how many of them the caller's kernel understands. The plan
 * this produces is the SAME `LinuxClonePlan` the legacy word produces (one
 * validator, one trap path), so a shape clone3 can express and clone cannot
 * is refused here rather than half-honoured later: pidfd, exit_signal
 * (CLONE_THREAD requires 0), set_tid/set_tid_size (no PID namespaces) and
 * cgroup must all be zero. `stack`+`stack_size` is Linux's own two-field
 * spelling of the child's stack TOP, so a non-zero size is folded into the
 * one address the legacy call names. */
#define LINUX_CLONE3           435u
#define LINUX_CLONE_ARGS_VER0  64u   /* the prefix every caller must fill */
#define LINUX_CLONE_ARGS_SIZE  88u   /* through `cgroup`                   */

struct LinuxCloneArgs {
    uint64_t flags;
    uint64_t pidfd;
    uint64_t child_tid;
    uint64_t parent_tid;
    uint64_t exit_signal;
    uint64_t stack;
    uint64_t stack_size;
    uint64_t tls;
    uint64_t set_tid;
    uint64_t set_tid_size;
    uint64_t cgroup;
};

/* Pure: `size` is the caller's word, the struct is what was copied in.
 * Returns 0 and fills `out` (through linux_clone_plan, the one validator), or
 * -LINUX_EINVAL naming nothing it cannot honour. */
int linux_clone3_plan(const struct LinuxCloneArgs* a, uint64_t size,
                      uint64_t parent_fs_base, struct LinuxClonePlan* out);

/* Synthesize the child's 20-word TaskContext: every GPR zero except rsi (the
 * clone wrapper's post-syscall SP source), rax = 0 (the child's clone return),
 * rip = the caller's return RIP, rsp = the child stack, CS/SS = the ring-3
 * selectors and IF on. No page is mapped and no user stack is allocated. */
void linux_clone_build_context(struct TaskContext* ctx, uint64_t parent_rip,
                               uint64_t child_stack);

/* The process-table half of clone (implemented in process.c beside the
 * allocator): create one suspended descriptor in `parent`'s group, sharing
 * the group's cr3, with a fresh syscall stack and the planned context. It
 * does not forward to the sidecar and does not clone a page table. Returns 0
 * and the child's tid, or a Linux errno (-EINVAL/-EAGAIN). */
int linux_clone_thread(struct ProcessDescriptor* parent,
                       const struct LinuxClonePlan* plan,
                       uint64_t parent_rip, uint32_t* out_tid);

/* TG-2d: build the held siblings a replay's record names, under `leader`'s
 * existing group and root, at the exact captured thread indexes. Every
 * syscall stack is allocated before the first descriptor is touched, so a
 * resource refusal leaves the process table unchanged. Returns 0, or -1 when
 * the index set, group capacity or descriptor/stack resources do not allow the
 * whole set. */
int linux_restore_group_siblings(struct ProcessDescriptor* leader,
                                 const uint16_t* thread_indexes,
                                 uint32_t n);

/* ─── E7 TG-1 I5: the thread-exit glue's contract ─────────────────────────
 * CLONE_CHILD_CLEARTID and set_tid_address are ONE word to Linux: the
 * address a dying thread writes 0 into and then futex-wakes, which is exactly
 * how pthread_join works (the parent stores the child's tid there and waits on
 * it). set_robust_list (273) is the second half of the same idea: a list of
 * futex words this thread owns, each left as FUTEX_OWNER_DIED|tid on death so
 * a robust mutex's next owner learns the previous one died holding it.
 *
 * The decisions are pure and host-tested (tests/linux_clone_host_test.c); the
 * effects are two validated user copies plus a futex wake, which only
 * process.c can perform (it owns the page table and the scheduler):
 *
 *   linux_thread_exit_glue(pd)  clear the word, walk the list, wake.
 *
 * I5b: that glue runs on EVERY death funnel, not only a thread's own exit —
 * linux_descriptor_release() (exit(60) and the deferred-kill sweep),
 * linux_group_release_all() (the loop above forget_group, covering
 * exit_group, a kill and a sibling's fault) and process_exit(). The words are
 * TAKEN, not read, so the second funnel to reach a thread is a no-op instead
 * of a second clear under a joiner; §10.24 has the group and fault arms and
 * §10.25 the boot evidence that a parked joiner is woken on each.
 *
 * What is deliberately NOT promised: the parent-side flags (PARENT_SETTID,
 * CHILD_SETTID) and `list_op_pending`. Both are named in §10.23. */
#define LINUX_SET_TID_ADDRESS  218u
#define LINUX_SET_ROBUST_LIST  273u
#define LINUX_ROBUST_LIST_HEAD_BYTES 24u   /* list(8) + futex_offset(8) + pending(8) */
#define LINUX_ROBUST_LIST_LIMIT 2048u      /* Linux's own ROBUST_LIST_LIMIT       */
#define LINUX_FUTEX_OWNER_DIED 0x40000000u
#define LINUX_FUTEX_TID_MASK   0x3FFFFFFFu

/* The word a CLONE_CHILD_CLEARTID / set_tid_address call names: 0 (Linux's
 * "no clear") or a canonical user address. A word that fails this is stored
 * as 0, so the exit glue is never handed an address it would try to write. */
int linux_ctid_ok(uint64_t word);

/* I5b: take the two words this thread still owes at death, and FORGET them.
 *
 * There is more than one funnel a Linux thread can die through — its own
 * exit(60), the group's teardown (exit_group, a kill, a sibling's fault) and
 * the deferred-kill sweep — and Linux clears in do_exit on every one of them.
 * Rather than betting on exactly one site running, the glue is written to be
 * idempotent: this call hands out the words once and clears them, so a second
 * funnel (or the same one twice) is a no-op instead of a second clear over a
 * word a joiner may already have reused.
 *
 * Returns 1 when there was anything to do (either word set), 0 when this
 * thread owes nothing. Touches ONLY those two fields; it is pure descriptor
 * state, which is what lets the host test drive it with no page tables. */
int linux_thread_take_exit_words(struct ProcessDescriptor* pd, uint64_t* ctid,
                                 uint64_t* robust);

/* set_robust_list's two arguments: the length must be the 24-byte head this
 * shim understands (glibc's sizeof(struct robust_list_head)) and the head
 * must be a canonical, 8-aligned user address. */
int linux_robust_list_ok(uint64_t head, uint64_t len);

/* The word a dying owner leaves behind, or 0 when this entry is not ours:
 * Linux writes FUTEX_OWNER_DIED|tid only over a word this thread owns and
 * leaves an unlocked (0) or foreign word alone. Pure, so the walk's decision
 * is host-testable without any page tables. */
uint32_t linux_robust_died_word(uint32_t word, uint32_t tid);

/* One robust-list entry's futex address: entry + the head's futex_offset.
 * Returns 0 with *out set, or -LINUX_EINVAL when the sum is not a canonical
 * user address (a forged offset must not become a kernel write). */
int linux_robust_word_addr(uint64_t entry, int64_t futex_offset, uint64_t* out);

/* The group's ONE resource teardown: cap table twice-refused, page table
 * freed once, group slot released. The caller finishes the descriptor's own
 * syscall-stack/identity cleanup (process_exit, process_kill and the deferred
 * schedule path do). A second call is a no-op, so a duplicated exit path
 * cannot double-free the address space. */
void linux_group_destroy(struct LinuxThreadGroup* g);

/* P1-E vfork: true when another live Linux group still uses cr3. A vfork
 * child runs on its parent's page table until exec or exit; the teardown
 * and exec paths use this to destroy the root only when no group still
 * shares it. */
int linux_group_cr3_shared_by_other(const struct LinuxThreadGroup* g,
                                    uint64_t cr3);

/* Clear the descriptor's group identity after the group is destroyed or when
 * a slot is (re)initialised. Never touches group resources. */
void linux_group_clear_identity(struct ProcessDescriptor* pd);

/* TG-2c: release every held member of one restored group in ONE pass. The
 * replay's create arms the hold per descriptor; releasing by task name would
 * find only the first sibling (all group members share a name). This clears
 * restore_held on every member without yielding, promotes a held member to
 * SUSPENDED, and deliberately leaves a FORM_FUTEX member BLOCKED — its wait
 * must be woken by the barrier, not by the restore's release. Returns the
 * number of descriptors released. */
uint32_t linux_group_release_restored(uint32_t group_id);

/* ─── Shared-memory accessors ──────────────────────────────────────────────
 * All return 0 / no-op for a descriptor with no group, which keeps every
 * non-Linux caller branch-free. */
uint64_t linux_group_heap_base(const struct ProcessDescriptor* pd);
uint64_t linux_group_heap_limit(const struct ProcessDescriptor* pd);
uint64_t linux_group_brk(const struct ProcessDescriptor* pd);
void     linux_group_set_brk(struct ProcessDescriptor* pd, uint64_t brk);
uint64_t linux_group_mmap_top(const struct ProcessDescriptor* pd);
void     linux_group_set_mmap_top(struct ProcessDescriptor* pd, uint64_t top);
uint64_t linux_group_image_lo(const struct ProcessDescriptor* pd);
uint64_t linux_group_image_hi(const struct ProcessDescriptor* pd);
uint64_t linux_group_dir_pos(const struct ProcessDescriptor* pd);
void     linux_group_set_dir_pos(struct ProcessDescriptor* pd, uint64_t pos);
void     linux_group_add_dir_pos(struct ProcessDescriptor* pd, uint64_t add);

#endif /* LINUX_THREAD_H */
