#!/usr/bin/env bash
# tests/thread_group_check.sh — E7 TG-1 I5: the source contract of the thread
# group, its clone/futex/openat slice, and the per-thread forward lease.
#
# ─── Why this exists ───────────────────────────────────────────────────────
# I1–I4 are host-tested and live-probed, but each of those checks drives one
# entry point. The contract that makes a cloned sibling work is a set of
# AGREEMENTS ACROSS FILES that no single host test sees:
#
#   - the group, not the descriptor, owns cr3, the cap table/cursors and the
#     one sidecar channel pair;
#   - clone accepts Go's exact six shared flags (plus optional SETTLS) and
#     builds the child's ring-3 context;
#   - the table rows exist with the classes the dispatcher arms;
#   - the forward lease serializes one in-flight request per group, parks a
#     busy sibling WITHOUT posting, restarts it at its own `syscall`, and
#     releases on reply, refusal and exit;
#   - process_find_current names the EXECUTING thread (not merely the first
#     RUNNING one), and channel resolution goes through the group's cap
#     owner;
#   - exactly one place tears down the shared page table and cap table.
#
# A future edit can keep every host test green while breaking one of these
# seams — for example by deleting the lease release on the no-channel path,
# or by letting cap_table_index stop resolving a group member. This guard is
# the cheap, source-only half that names the seam. The live half is the three
# native probes plus the E7 gate, and the mutation teeth for this file are in
# tests/thread_group_check_smoke.sh.
#
# Each clause names the consequence, not only the pattern, because a failure
# here has to say what a boot would lose. The file declarations at the top of
# the clause body (`NAME=path`) are also the seed contract for the smoke: it
# checks that its copies carry every file the guard reads.
#
# Source-only: no build, no boot, no toolchain, so it carries no GUARD-KIND.
#
# Run:  bash tests/thread_group_check.sh
#       THREAD_GROUP_CHECK_ROOT=<dir> to check a seeded tree (smoke).
# Exit: 0 pass, 1 violated.
set -uo pipefail

ROOT="${THREAD_GROUP_CHECK_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
cd "$ROOT" || exit 2

fails=0
ok()  { echo "ok:   $1"; }
bad() { echo "FAIL: $1"; fails=$((fails+1)); }

# need FILE PATTERN CLAUSE DESCRIPTION — one fixed-string read.
need() {
    local f="$1" pat="$2" name="$3" desc="$4"
    if [ ! -f "$f" ]; then
        bad "$name. $desc ($f missing)"
    elif grep -qF -- "$pat" "$f"; then
        ok "$name. $desc"
    else
        bad "$name. $desc (missing '$pat' in $f)"
    fi
}

# needre FILE REGEX CLAUSE DESCRIPTION — one extended-regex read.
needre() {
    local f="$1" re="$2" name="$3" desc="$4"
    if [ ! -f "$f" ]; then
        bad "$name. $desc ($f missing)"
    elif grep -Eq -- "$re" "$f"; then
        ok "$name. $desc"
    else
        bad "$name. $desc (no /$re/ in $f)"
    fi
}

# all_fixed FILE CLAUSE DESCRIPTION PATTERN... — one clause over many reads,
# listing every pattern the file no longer carries.
all_fixed() {
    local f="$1" name="$2" desc="$3" missing=""
    shift 3
    for pat in "$@"; do
        [ -f "$f" ] && grep -qF -- "$pat" "$f" || missing="$missing [$pat]"
    done
    if [ -z "$missing" ]; then
        ok "$name. $desc"
    else
        bad "$name. $desc (missing:$missing)"
    fi
}

# all_regex FILE CLAUSE DESCRIPTION REGEX...
all_regex() {
    local f="$1" name="$2" desc="$3" missing=""
    shift 3
    for re in "$@"; do
        [ -f "$f" ] && grep -Eq -- "$re" "$f" || missing="$missing [/$re/]"
    done
    if [ -z "$missing" ]; then
        ok "$name. $desc"
    else
        bad "$name. $desc (missing:$missing)"
    fi
}

LTH=kernel/linux_thread.h
LTC=kernel/linux_thread.c
LAH=kernel/linux_abi.h
LAC=kernel/linux_abi.c
PDH=kernel/process.h
PDC=kernel/process.c
CAPC=kernel/cap.c
DISP=kernel/syscall_dispatch.c
CHC=kernel/chan.c
EPH=kernel/env_payload.h
EPC=kernel/env_payload.c
CAN=kernel/chan.c
LRS=user/sidecar/src/linux.rs
GHT=tests/linux_thread_group_host_test.c
CHT=tests/linux_clone_host_test.c
FHT=tests/linux_futex_host_test.c
SHT=tests/linux_syscall_table_host_test.c
PHT=tests/linux_personality_host_test.c
TCP=tests/linux_thread_probe_check.sh
FCP=tests/linux_futex_probe_check.sh
OCP=tests/linux_openat_probe_check.sh
TFIX=user/sidecar/fixtures/e7_thread_probe.S
FFIX=user/sidecar/fixtures/e7_futex_probe.S
OFIX=user/sidecar/fixtures/e7_openat_probe.S
LRE=user/sidecar/src/entry.rs
LRL=user/sidecar/src/lib.rs

# ─── A. Inputs ─────────────────────────────────────────────────────────────
missing=""
for f in "$LTH" "$LTC" "$LAH" "$LAC" "$PDH" "$PDC" "$CAPC" "$DISP" "$CAN" \
         "$LRS" "$GHT" "$CHT" "$FHT" "$SHT" "$PHT" \
         "$TCP" "$FCP" "$OCP" "$TFIX" "$FFIX" "$OFIX" "$LRE" "$LRL"; do
    [ -f "$f" ] || missing="$missing $f"
done
if [ -z "$missing" ]; then
    ok "A1. every file this guard reads exists"
else
    bad "A1. guard input missing:$missing"
fi

# ─── B. The group owns the shared state, and one site destroys it ─────────
# A field that drifts back onto the descriptor is a per-thread copy of shared
# state: two heaps, two cursor pairs, two cr3s, or a lease state per thread.
all_regex "$LTH" "B1" "the group struct owns cr3 and the shared cursors" \
    'uint64_t[[:space:]]+cr3;' \
    'uint64_t[[:space:]]+heap_base;' \
    'uint64_t[[:space:]]+heap_limit;' \
    'uint64_t[[:space:]]+brk_cur;' \
    'uint64_t[[:space:]]+mmap_top;' \
    'uint64_t[[:space:]]+image_lo;' \
    'uint64_t[[:space:]]+image_hi;' \
    'uint64_t[[:space:]]+dir_pos;' \
    'uint8_t[[:space:]]+live_threads;' \
    'uint32_t[[:space:]]+leader_pid;' \
    'uint32_t[[:space:]]+cap_owner_pid;'

all_fixed "$LTC" "B2" "create stamps the group id, leader, cap owner, root and identity" \
    'g->group_id = pd->pid;' \
    'g->leader_pid = pd->pid;' \
    'g->cap_owner_pid = pd->pid;' \
    'g->cr3 = pd->cr3;' \
    'g->live_threads = 1;' \
    'pd->tid = pd->pid;' \
    'pd->tgid = pd->pid;'

all_fixed "$LTC" "B3" "join gives the child the group's root, identity and a clean resume slot" \
    'child->cr3 = g->cr3;' \
    'child->tid = child->pid;' \
    'child->tgid = g->group_id;' \
    'child->sysret_result = 0;'

all_fixed "$LTC" "B4" "the group's ONE destroy tears down the cap table and page table" \
    'cap_table_teardown(g->cap_owner_pid);' \
    'user_destroy_page_table(g->cr3);'
need "$PDC" "linux_group_destroy(g);" "B4b" \
    "every group teardown routes through linux_group_destroy"

# ─── C. clone's accepted shape and the child context ──────────────────────
all_regex "$LTH" "C1" "the six Go shared flags are defined" \
    '#define[[:space:]]+LINUX_CLONE_VM[[:space:]]+0x00000100ull' \
    '#define[[:space:]]+LINUX_CLONE_FS[[:space:]]+0x00000200ull' \
    '#define[[:space:]]+LINUX_CLONE_FILES[[:space:]]+0x00000400ull' \
    '#define[[:space:]]+LINUX_CLONE_SIGHAND[[:space:]]+0x00000800ull' \
    '#define[[:space:]]+LINUX_CLONE_THREAD[[:space:]]+0x00010000ull' \
    '#define[[:space:]]+LINUX_CLONE_SYSVSEM[[:space:]]+0x00040000ull'

go_block="$(sed -n '/#define LINUX_CLONE_GO_FLAGS/,/LINUX_CLONE_THREAD)/p' "$LTH" 2>/dev/null)"
if printf '%s\n' "$go_block" | grep -qF 'LINUX_CLONE_VM' &&
   printf '%s\n' "$go_block" | grep -qF 'LINUX_CLONE_FS' &&
   printf '%s\n' "$go_block" | grep -qF 'LINUX_CLONE_FILES' &&
   printf '%s\n' "$go_block" | grep -qF 'LINUX_CLONE_SIGHAND' &&
   printf '%s\n' "$go_block" | grep -qF 'LINUX_CLONE_SYSVSEM' &&
   printf '%s\n' "$go_block" | grep -qF 'LINUX_CLONE_THREAD' &&
   ! printf '%s\n' "$go_block" | grep -qF 'LINUX_CLONE_SETTLS'; then
    ok "C1b. the mandatory mask is exactly the six shared flags (SETTLS stays optional)"
else
    bad "C1b. LINUX_CLONE_GO_FLAGS no longer holds exactly VM|FS|FILES|SIGHAND|SYSVSEM|THREAD without SETTLS"
fi

# I5 added CLONE_CHILD_CLEARTID and P1-B added the two settid promises, so
# the allowlist spans four lines: SETTLS, the clear word, then the parent's
# and the child's writes.
need "$LTH" 'LINUX_CLONE_ALLOWED  (LINUX_CLONE_GO_FLAGS | LINUX_CLONE_SETTLS | \' "C2" \
    "the accepted set is the mandatory six plus optional SETTLS"
need "$LTH" '                              LINUX_CLONE_CHILD_CLEARTID | \' "C2b" \
    "…plus I5's CLONE_CHILD_CLEARTID, whose word the exit glue clears"
need "$LTH" '                              LINUX_CLONE_PARENT_SETTID | \' "C2b" \
    "…plus P1-B's PARENT_SETTID, whose word the parent reads back"
need "$LTH" '                              LINUX_CLONE_CHILD_SETTID)' "C2b" \
    "…and CHILD_SETTID, whose word is the one the exit clears"
need "$LTC" 'if (flags & ~LINUX_CLONE_ALLOWED) return -LINUX_EINVAL;' "C2b" \
    "clone refuses an unaccepted flag before touching any table"
need "$LTC" 'if ((flags & LINUX_CLONE_GO_FLAGS) != LINUX_CLONE_GO_FLAGS)' "C2c" \
    "clone requires every shared flag, not a subset"
all_fixed "$LTC" "C3" "the child's first ring-3 context is rax=0 at the parent RIP on its own stack" \
    'ctx->rax   = 0;' \
    'ctx->rip   = parent_rip;' \
    'ctx->rsp   = child_stack;'

# ─── D. The measured rows and the openat path plan ────────────────────────
all_regex "$LAC" "D1" "the six TG-1 table rows carry their classes" \
    '\{[[:space:]]*39,[[:space:]]*LSC_TASK,' \
    '\{[[:space:]]*56,[[:space:]]*LSC_THREAD,' \
    '\{[[:space:]]*60,[[:space:]]*LSC_TASK,' \
    '\{[[:space:]]*186,[[:space:]]*LSC_TASK,' \
    '\{[[:space:]]*202,[[:space:]]*LSC_FUTEX,' \
    '\{[[:space:]]*257,[[:space:]]*LSC_FD,'

need "$LAH" '#define LINUX_OPENAT      257u' "D2" \
    "openat's number is owned in the ABI header"
all_fixed "$LAC" "D2b" "openat/newfstatat/readlinkat/unlinkat/utimensat's pathname is args[1], not the dirfd" \
    'p.src  = (num == LINUX_OPENAT || num == LINUX_NEWFSTATAT ||' \
    'num == LINUX_READLINKAT || num == LINUX_UNLINKAT ||' \
    'num == LINUX_UTIMENSAT)' \
    '? args[1] : args[0];'
need "$LRS" 'const LINUX_AT_FDCWD: i64 = -100;' "D3" \
    "the sidecar names Linux's AT_FDCWD value"
need "$LRS" 'LINUX_OPEN | LINUX_OPENAT => {' "D3b" \
    "openat shares open's VFS arm"
need "$LRS" 'if at && args[0] as u32 as i32 as i64 != LINUX_AT_FDCWD {' "D3c" \
    "a non-AT_FDCWD openat is refused by name, never resolved against a guess (at 32-bit signed width: the int dirfd arrives zero-extended, and the wide compare refused a legal AT_FDCWD — measured live by TG-1's gate boot)"
need "$LRS" 'let base = if at { 1 } else { 0 };' "D3d" \
    "openat reads flags/mode one argument above open's"
need "$LRS" 'LINUX_OPEN | LINUX_OPENAT | LINUX_STAT | LINUX_LSTAT | LINUX_UNLINK |' "D4" \
    "the request-range bound accepts openat's path payload"
need "$LAH" '#define SYS_LINUX_LEASE_RESUME 0x4C4C5345u' "D5" \
    "the lease park sentinel is the named LLSE value"

# ─── E. Per-thread identity and group-aware channel resolution ────────────
need "$PDC" 'proc_table[i].syscall_stack_top == per_cpu_data[0].kernel_rsp' "E1" \
    "process_find_current matches the executing thread's syscall-stack top"
need "$CAN" 'pid = proc_group_cap_owner(pid);' "E2" \
    "chan_table_for_pid resolves a cloned sibling to the group's cap owner"
need "$CAPC" 'pid = proc_group_cap_owner(pid);' "E3" \
    "cap_table_index resolves a group member to the leader's table"

# ─── F. P1-A: one forward pair per thread; the group lease is retired ─────
# The requirement is absence, so the first clause pins ABSENCE: a fence that
# is merely never taken is not retired, and a boot cannot tell the difference
# until a sibling's forward hangs behind a dead lease. Then each half of the
# replacement gets its own owner: mint (cap.c), store+announce (process.c),
# resolve (cap.c), carry across a checkpoint (env_payload), register and poll
# (the sidecar), and the live marker that only a per-thread pair can print.
if grep -q 'linux_group_fwd_\|fwd_busy\|fwd_owner_tid\|fwd_wait_mask\|linux_forward_lease' \
      "$LTH" "$LTC" "$PDC" "$DISP" 2>/dev/null; then
    bad "F1. the group-wide forward lease is still present (a fence between threads is what P1-A retires)"
else
    ok "F1. the group-wide forward lease is gone: no state, no transitions, no acquire, no park, no restart"
fi

all_fixed "$PDH" "F2" "a thread carries its OWN pair's two handles, flagged rather than sentinel-matched (slot 0 is valid, so a sentinel would read a zeroed leader as slot 0)" \
    'uint8_t    linux_pair_owned;' \
    'uint16_t   linux_ch_w;' \
    'uint16_t   linux_ch_r;'

all_fixed "$CAPC" "F3" "the pair is minted between the group pair's far end and the new tid, into the group's shared table" \
    'int cap_linux_peer(uint32_t leader_pid, uint32_t* out_peer) {' \
    'int cap_linux_thread_pair(uint32_t leader_pid, uint32_t tid,' \
    'cap_chan_create(peer, tid, out_far_r, out_far_w, out_r, out_w)'

all_fixed "$CAPC" "F4" "resolution prefers the thread's own slots, and the leader is found by ENDPOINT (after a clone the count-based shape rule would see N+1 pairs)" \
    'proc_table[pi].linux_pair_owned' \
    'cap_linux_group_pair(pid, out_ch_w, out_ch_r)'

need "$CAPC" 'linux_group_stamp_forward_peer(pd, parent_pid);' "F4b" \
    "the group pair's far end is stamped on the group by the ONE create that minted it, so it cannot drift from the pair"
need "$CAPC" 'peer = linux_group_forward_peer(leader_pid);' "F4c" \
    "cap_linux_peer reads that stamp instead of re-deriving the peer from a channel endpoint (the scan picks the console pair, and the mint then binds a table for the wrong pid)"

all_fixed "$CHC" "F5" "the announcement rides the GROUP pair and carries the SIDECAR's two ends" \
    'req.num = LINUX_THREAD_PAIR_TAG;' \
    'req.args[1] = (uint64_t)far_r;' \
    'req.args[2] = (uint64_t)far_w;'

all_fixed "$PDC" "F6" "clone mints, stores and announces before the slot is schedulable, and refuses rather than degrading to the group pair" \
    'cap_linux_thread_pair(g->leader_pid, child->tid,' \
    'child->linux_pair_owned = 1;' \
    'k_linux_thread_pair_announce(g->leader_pid, child->tid,' \
    'return -LINUX_EAGAIN;'

need "$EPH" 'uint8_t  fwd_pair;' "F7" \
    "the checkpoint payload carries the per-thread pair FACT (handles are re-minted, so a carried number would be a stale index)"
need "$EPC" 'tk.fwd_pair = (pd && pd->linux_pair_owned) ? 1u : 0u;' "F7b" \
    "capture reads the fact off the descriptor being captured, not off a group"

all_fixed "$LRS" "F8" "the sidecar keys a forward table by pair, with the parked exchange on the PAIR so one thread's read cannot starve a sibling's forward" \
    'struct Forward {' \
    'fwd: [Forward; MAX_LINUX_FORWARDS],' \
    'num == LINUX_THREAD_PAIR_TAG' \
    'for f in 0..MAX_LINUX_FORWARDS {'

need "$LRS" 'for e in tasks()[i].fwd.iter_mut() {' "F8b" \
    "a registration fills a free forward slot"
need "$LRS" 'tasks()[i].fwd[f].used = false;' "F8c" \
    "a thread's close drops only that thread's forward, not the environment's row"

all_fixed "$TFIX" "F9" "the probe's child forwards on its own pair while the leader is parked in its join futex" \
    'E7TG-CHILD-FWD-OK' \
    'jle     .Lfail'

# ─── G. The live probes and the host tests are still wired ────────────────
all_fixed "$TFIX" "G1" "the two-thread probe still carries its live markers" \
    'E7TG-START' 'E7TG-CHILD-OK' 'E7TG-SHARED-OK' 'E7TG-FAIL'
all_fixed "$TFIX" "G1d" "the thread probe keeps its increment-47 limit markers" \
    'E7TG-PARTIAL-OK' 'E7TG-LIMIT-OK' '.Lpartial_masks:' 'cmp     $-11, %rax'
all_fixed "$FFIX" "G1b" "the futex probe still carries its live markers" \
    'E7FX-START' 'E7FX-WAIT-OK' 'E7FX-TIMEOUT-OK' \
    'E7FX-BITSET-TIMEOUT-OK' 'E7FX-BITSET-OK' 'E7FX-OK'
all_fixed "$OFIX" "G1c" "the openat probe still carries its live markers" \
    'E7OA-START' 'E7OA-OPEN-OK' 'E7OA-CLOSE-OK' 'E7OA-OK'
all_fixed "$LRE" "G2" "the sidecar boot spawns all three native probes" \
    'crate::e7_thread_probe::spawn' \
    'crate::e7_futex_probe::spawn' \
    'crate::e7_openat_probe::spawn'
all_fixed "$LRL" "G2b" "the sidecar declares all three probe modules" \
    'pub mod e7_thread_probe;' \
    'pub mod e7_futex_probe;' \
    'pub mod e7_openat_probe;'
need "$GHT" 'linux_group_release_restored' "G3" \
    "the group host test still drives coordinated restore release"
[ -s "$CHT" ] && ok "G3b. the clone host test exists" || bad "G3b. tests/linux_clone_host_test.c is missing"
[ -s "$FHT" ] && ok "G3c. the futex host test exists" || bad "G3c. tests/linux_futex_host_test.c is missing"
[ -s "$SHT" ] && ok "G3d. the ABI table host test exists" || bad "G3d. tests/linux_syscall_table_host_test.c is missing"
[ -s "$PHT" ] && ok "G3e. the personality host test exists" || bad "G3e. tests/linux_personality_host_test.c is missing"

# ─── H. Increment 47: thread limits (8 per group; all-or-nothing flags) ──
need "$LTH" '#define LINUX_THREADS_MAX 8' "H1" \
    "the per-group admission cap is 8 live threads"
all_fixed "$LTC" "H2" "clone (56) and clone3 (435) both refuse a subset of the six shared flags through the one planner" \
    'if ((flags & LINUX_CLONE_GO_FLAGS) != LINUX_CLONE_GO_FLAGS)' \
    'return linux_clone_plan(a->flags, stack_top, a->tls, a->child_tid,' \
    'int linux_clone3_plan(const struct LinuxCloneArgs* a, uint64_t size,'
need "$PDC" 'if (g->live_threads >= LINUX_THREADS_MAX) return -LINUX_EAGAIN;' "H3" \
    "the creating thread refuses a ninth live member with EAGAIN before a child exists"
all_fixed "$TFIX" "H4" "the live probe requests all six partial masks and fills a group to eight before requiring -EAGAIN" \
    'E7TG-PARTIAL-OK' 'E7TG-LIMIT-OK' '.Lpartial_masks:' 'cmp     $-11, %rax'

# ─── I. Increment 48: namespaces, set_tid and /proc stay out by name ─────
all_fixed "$LTH" "I1" "the seven namespace/cgroup bits are named and outside the clone allowlist" \
    '#define LINUX_CLONE_NEWNS      0x00020000ull' \
    '#define LINUX_CLONE_NEWCGROUP  0x02000000ull' \
    '#define LINUX_CLONE_NEWUTS     0x04000000ull' \
    '#define LINUX_CLONE_NEWIPC     0x08000000ull' \
    '#define LINUX_CLONE_NEWUSER    0x10000000ull' \
    '#define LINUX_CLONE_NEWPID     0x20000000ull' \
    '#define LINUX_CLONE_NEWNET     0x40000000ull' \
    '#define LINUX_CLONE_NEW_FLAGS'
need "$LTC" 'if (a->set_tid != 0 || a->set_tid_size != 0) return -LINUX_EINVAL;' "I2" \
    "clone3 refuses every set_tid list by name"
all_fixed "$TFIX" "I3" "the live probe exercises namespace flags, set_tid and /proc absence" \
    'E7TG-NS-OK' 'E7TG-NS3-OK' 'E7TG-SETTID-OK' 'E7TG-NOPROC-OK' \
    '.Lns_masks:' '/proc/self/stat' '/proc/self/status' '/proc/self/maps'
all_fixed "tests/linux_thread_probe_check.sh" "I4" "the live check asserts all four increment-48 markers" \
    'E7TG-NS-OK' 'E7TG-NS3-OK' 'E7TG-SETTID-OK' 'E7TG-NOPROC-OK'
if grep -qF '"/proc' user/sidecar/src/linux.rs user/vfs/src/vfs.rs user/vfs/src/ramfs.rs 2>/dev/null; then
    bad "I5. a /proc special case appeared in the sidecar or VFS; item 6 keeps /proc absent by name"
else
    ok "I5. the sidecar and VFS carry no /proc special case"
fi

# ─── Verdict ──────────────────────────────────────────────────────────────
echo "thread_group_check: $fails failure(s)"
[ "$fails" -eq 0 ]
