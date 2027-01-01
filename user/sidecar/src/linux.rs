//! linux.rs — the sidecar core's Linux-syscall answers (E7 increment 3,
//! AeroSLS-Linux-ABI-Shim-Design-v0.1.md §3.3 step 6).
//!
//! A Linux-personality task's syscalls arrive here as the kernel's 72-byte
//! `SLSLinuxSyscallRequest` on the messenger channel that task was spawned
//! with (`Kernel::linux_spawn`'s CHAN_R). Answering is the whole of D1's
//! point: the sidecar performs — or refuses — the operation through what it
//! already has (its own policy, its own `Kernel` syscalls, its own authority),
//! and replies with the same struct carrying `ret`/`status`; the kernel maps
//! `status` through the §5.7 errno table on the way back, so a CAP code never
//! reaches the task as anything but a Linux errno.
//!
//! The answers this increment knows (§5.6's census, answered honestly):
//!   - `set_tid_address` (218): store-and-ignore — single-threaded, so the
//!     register echo is the complete POSIX answer;
//!   - `exit_group` (231): the sidecar REAPS (§5.6's exit class) — the task is
//!     parked awaiting this exchange, so a `proc_kill` is an immediate
//!     teardown and the frames return to the partition. No reply is owed:
//!     the task never runs again. If the pid cannot be resolved the task is
//!     answered rather than left parked forever;
//!   - `arch_prctl` (158, §5.3): the POLICY half of the one kernel semantic —
//!     SET_FS is GRANTED only for a user-canonical address (the kernel
//!     re-checks that bound at the wrmsr), everything else — SET_GS (no GSR
//!     in this kernel), GET_FS/GET_GS (the value lives in the kernel's field,
//!     not here, and neither is in the census), unknown cmd words — is
//!     answered ENOSYS with its number logged, honest by the rule below;
//!   - `read`/`poll` (0/7 — E7 increment 24, the input class's waiting
//!     half): a console read with no buffered input PARKS its request
//!     until typed input (or the console's close) arrives; poll scans the
//!     caller's fd array against the task's table and the console, answers
//!     at once when a descriptor is ready or the timeout is 0, and
//!     otherwise holds the array until readiness or the deadline. A
//!     rewritten array crosses back on every poll that has one — a timeout
//!     answers zero revents, never an invented readiness;
//!   - `write` (1, the fd class's byte crossing — E7 increment 5): the
//!     bytes live in the CHILD's address space (a separate cr3 by §3.5),
//!     so the KERNEL copied them out into the message behind this
//!     72-byte header (kernel/linux_abi.c's plan + copy); this side owns
//!     the POLICY half — the task's fd table (fds 0/1/2 are its console,
//!     POSIX Sidecar Phase 2 §3-§4), an unknown descriptor is EBADF, and
//!     the attached count must equal args[2] exactly or the request is
//!     malformed;
//!   - `brk` (12, the mem class's bump pointer — E7 increment 6, §5.4):
//!     the BUDGET SPAN is this side's ledger (it authored the manifest's
//!     BUDGET record; the kernel stamped its own copy of the span at
//!     create), so a growth inside the span is granted and echoed as the
//!     new break, and everything else answers the UNCHANGED current
//!     break — Linux's own brk failure shape, never an errno;
//!   - `mprotect` (10, §5.4 and §10.15): a real page-protection change.
//!     This side owns the prot shape and the W^X refusal (EPERM — the
//!     refusal H2's Node exclusion IS), while the kernel owns the page
//!     walk and the soft leaf; both ends answer the same ladder so
//!     neither alone is load-bearing;
//!   - `rt_sigaction` (13) / `rt_sigprocmask` (14) / `tkill` (200) — the
//!     signal seam (§10.13's step 2): the act/set bytes arrive ATTACHED
//!     (the kernel copied them out of the child; this side never reads
//!     the child's memory), the WHOLE 32-byte sigaction is RECORDED per
//!     signal — handler address included, and returned verbatim by a
//!     later oldact query — but a handler is never INVOKED (v1 has no
//!     signal frame and no rt_sigreturn): a delivery to a handler
//!     disposition is ENOSYS by name, the mask records
//!     BLOCK/UNBLOCK/SETMASK exactly, and delivery
//!     is REAL: a tkill to the task's own tid whose signal is unblocked
//!     with a default-terminate action kills the task through exit_group's
//!     own reap path (no reply — it never runs again), while a blocked
//!     signal pends and is delivered when a later rt_sigprocmask's new
//!     mask reveals it — which is exactly how musl's `raise()` dies on
//!     real Linux (block → tkill → unblock → the default action runs).
//!     Refused by name with the number logged: handler invocation (no
//!     frames/sigreturn), stop-by-default delivery, and a tid that is not
//!     this task's own (ESRCH — cross-task signals are unscoped, never
//!     silently re-targeted at the sender). The oldact/oldset out-pointer
//!     is NO LONGER refused: E7 increment 12 landed §10.10's copy-IN gap —
//!     the old disposition/mask travels back as this reply's PAYLOAD
//!     (Answer::ReplyBytes), the kernel copies it into the span its own
//!     first trap validated, and service() bounds the bytes against the
//!     forwarded out-pointer before anything is sent;
//!   - `mmap` (9, the mem class's anonymous-map half — E7 increment 16,
//!     §5.4): the ledger's cursor decides the address for an anonymous
//!     private map inside the budget span (or the caller's own FIXED
//!     address echoes back when it is inside the span), PROT_NONE maps
//!     no frames, W|X is EPERM and every un-served shape is refused by
//!     name with the request's words on the line — the kernel's
//!     first-trap ladder repeated as this side's twin, and the kernel's
//!     verdict re-checks every grant against its own span and its own
//!     cursors, so neither end is load-bearing alone;
//!   - `munmap` (11, the mem class's last seam — E7 increment 25,
//!     §5.4): the sidecar answers WHETHER (a page-aligned, nonzero,
//!     non-overflowing range inside the stamped span and at or above
//!     the break), and the kernel's page tables decide which pages are
//!     PRESENT — a double unmap is success, the frames return to the
//!     partition, and neither cursor moves (a freed range is never
//!     re-handed in v1);
//!   - everything else — `open`/`close`/`lseek` and the rest of the fd
//!     class (Phase 2 §3-§4), `clock_gettime` (needs the clock plus
//!     a child-buffer write) and any number outside the census —
//!     is answered `ENOSYS` with its number logged, §11 Q5's recommended
//!     policy: visible and cheap, never a silent success.
//!
//! Nothing here interprets a Linux syscall beyond choosing that answer: the
//! kernel's forward carries argument POSITIONS only, and the sidecar owns
//! every semantic decision (the §3.3 step-6 contract — there is exactly one
//! POSIX implementation and it is not in the kernel).

use alloc::boxed::Box;
use aerosls_blockcache::BufferAlloc;
use aerosls_proto::kabi::{GrantedCap, Kernel};
use aerosls_proto::sockops::SocketOps;
use aerosls_proto::{NET_ERR_ADDRINUSE, NET_ERR_ADDRNOTAVAIL, NET_ERR_CAP,
    NET_ERR_CONNRESET, NET_ERR_INUSE, NET_ERR_INVAL, NET_ERR_IO,
    NET_ERR_MSGSIZE, NET_ERR_NOMEM, NET_ERR_NOTCONN, NET_ERR_PIPE,
    NET_ERR_PROTO, NET_ERR_WOULDBLOCK};
use aerosls_vfs::aerofs::FileType;
use aerosls_vfs::{CharNode, DirEnt, Errno, PollFd, Stat, Vfs,
    POLLIN, POLLNVAL, POLLOUT}; /* E7 increment 5: the fd
                              * table's console slot — service() holds the
                              * handle because only the entry loop has the
                              * CharNode. Step 4 (the file class): the VFS
                              * itself — every DECISION of the thirteen
                              * arms is this layer's; this module only
                              * translates (§5.6). */

/// The wire size of `kernel/linux_abi.h`'s struct, pinned as literals in
/// `tests/linux_personality_host_test.c` (72 = num 8 + args 48 + ret 8 +
/// status 4 + pad 4) — this module and that test are the two ends of one
/// ABI.
pub const LINUX_SYSCALL_REQ_BYTES: usize = 72;

/// The environment this environment's Linux children cross on the spawn
/// (§5.2's environment-crossing record, `SIDECAR_TAG_ARGENV`): the POSIX
/// sidecar's own default shell environment — `PATH=/bin` (applets'
/// bare-command search path) and `HOME=/root` — the same two pairs
/// `applets.rs`'s `sh` initializes on its first prompt. The three e7 spawn
/// sites author their record's envp from THIS list so the twins cannot
/// drift, and the answer is honest about time: these spawns run at boot,
/// before any shell exists, so a later `export` lives in the shell task's
/// own env region and never crossed (or pretended to). Clause O7 pins the
/// list and its three users.
pub const LINUX_DEFAULT_ENV: &[&str] = &["PATH=/bin", "HOME=/root"];

/// CAP_E* (kernel/cap.h, negatives): the family this sidecar answers with,
/// because linux_errno_from_cap maps every one of them into musl's errno
/// window. Values pinned by tools/aeroidl/tests/cross_lang_constants.rs.
const E_NOSYS: i32 = -10;      /* CAP_ENOSYS  -> -ENOSYS  (§5.7) */
const E_CONFLICT: i32 = -11;   /* CAP_ECONFLICT -> -EBUSY: the reaper could not
                                * resolve its own child — a state conflict, not
                                * a permission or an absence of policy */
const E_INVAL: i32 = -1;      /* CAP_EINVAL -> -EINVAL (§5.7): the §5.3 address
                                * bound — a non-canonical FS base is a bad
                                * VALUE, not an unimplemented command */
const E_BADF: i32 = -2;       /* CAP_EBADF -> -EBADF (§5.7): the fd table has
                                * no slot for this descriptor — the fd
                                * class's own policy answer (increment 5),
                                * pinned at cap.h's -2 so the map delivers
                                * 9, not an invented number */
const E_REVOKED: i32 = 2;     /* CAP_ERR_REVOKED -> -EIO (§5.7): the console
                                * channel died under the write — cap.h's
                                * literal 2, a POSITIVE CAP_ERR_ status */
const E_PERM: i32 = -12;      /* CAP_EPERM -> -EPERM (§5.7): §5.4's W|X
                                * refusal — pinned at cap.h's -12 so the
                                * map delivers 1, never an invented number */
const E_NOMEM: i32 = -7;      /* CAP_ENOMEM -> -ENOMEM (§5.7): the mem
                                * class's budget shape (increment 16) — a
                                * FIXED ask outside the span, or a cursor
                                * that cannot fit the request */
const STATUS_OK: i32 = 0;      /* CAP_ERR_OK: the reply carries a real `ret` */

/// E7 increment 10 (the signal seam, §10.13's step 2): CAP_ERR_TARGET
/// (kernel/cap.h's literal 7) pinned so tkill's "no such thread" reaches
/// the task as -ESRCH through §5.7, never as an invented number.
const E_TARGET: i32 = 7; /* CAP_ERR_TARGET -> -ESRCH (§5.7) */

/// The sig seam's numbers and sizes — twins of kernel/linux_abi.h's
/// LINUX_RT_SIGACTION / LINUX_RT_SIGPROCMASK / LINUX_SIGACT_BYTES /
/// LINUX_SIGSET_BYTES (the Rust side cannot include that header, so the
/// literals repeat, commented as twins; guard clause R pins both halves
/// and the kernel's plan derives the SAME attach length from these
/// same words: num and args[1] != 0).
const LINUX_RT_SIGACTION: u64 = 13;
/// E7 increment 29: rt_sigreturn. Classified from
/// tools/linux_rt_sigreturn_census.txt (a handler that returns), and the
/// only number in the sig class whose job is to UNDO a delivery.
const LINUX_RT_SIGRETURN: u64 = 15;
const LINUX_RT_SIGPROCMASK: u64 = 14;
/// sigaltstack (131) — the census's third signal row. Rust std's
/// stack-overflow setup queries this before it allocates its guard
/// page; an ENOSYS answer makes std skip the mmap+mprotect pair
/// silently. The arm below answers the query with SS_DISABLE and
/// accepts an install without recording a stack this v1 never
/// delivers on.
const LINUX_SIGALTSTACK: u64 = 131;
const STACK_T_BYTES: usize = 24; /* ss_sp u64, ss_flags i32 + pad, ss_size u64 */
const SS_DISABLE: u16 = 2;       /* stack_t.ss_flags: no alternative stack */
const LINUX_TKILL: u64 = 200;
/// E7 increment 38: kill (62) and tgkill (234) are self-target producers
/// in v1; the kernel stages the same 80-byte delivery reply as tkill.
const LINUX_KILL: u64 = 62;
const LINUX_TGKILL: u64 = 234;
/// E7 increment 42: the two siginfo-carrying signal producers. The kernel
/// copies the caller's 128-byte siginfo_t behind the header (args[2] for
/// rt_sigqueueinfo, args[3] for rt_tgsigqueueinfo); the payload is queued
/// per real-time instance.
const LINUX_RT_SIGQUEUEINFO: u64 = 129;
const LINUX_RT_TGSIGQUEUEINFO: u64 = 297;
const SIGINFO_BYTES: usize = 128;
const SI_TKILL_CODE: i32 = -6;
/// mmap(9) — armed since E7 increment 16 (§5.4's anonymous-map half):
/// the 9 arm below answers the measured allocator's shapes from the
/// ledger, and every refusal's LOG line carries the request's own
/// numbers (addr/len/prot/flags) so "the allocator asked for X and this
/// shim answered Y" is read off the line, never reconstructed.
const LINUX_MMAP: u64 = 9;
/// munmap(11) — E7 increment 25 (§5.4's last memory seam): the 11 arm
/// answers WHETHER over the ledger's span and break; the kernel's page
/// tables decide which pages are present, so a double unmap is success.
const LINUX_MUNMAP: u64 = 11;
/// clock_gettime (228) — the census's vDSO-backstopped row, and a REAL
/// trap here because this kernel ships no vDSO (§5.5). The reply is one
/// Linux `struct timespec` (two LE i64s) at args[1]; the kernel's plan
/// and deliver own the 16-byte copy-out.
const LINUX_CLOCK_GETTIME: u64 = 228;
const TIMESPEC_BYTES: usize = 16;
/// 2026-01-07T00:00:00Z — the day after the six staged old backups, so
/// the backup's timestamped name cannot collide with one of them. The
/// gate pins the value instead of reading a wall clock; a fixed epoch is
/// what makes the run's file name reproducible.
const GATE_EPOCH_SECS: u64 = 1_767_744_000;
const SIGACT_BYTES: usize = 32; /* kernel-ABI struct sigaction: four u64s */
const SIGACT_WORDS: usize = SIGACT_BYTES / 8;
const SIGSET_BYTES: u64 = 8;    /* the sigset this seam crosses            */
/// E7 increment 34: the word in args[5] that makes a forwarded rt_sigprocmask
/// a REVEAL PROBE rather than a call: the kernel owns the mask for a
/// trap-delivered handler (it moved it, it answers the arithmetic), but the
/// pending set and the dispositions that decide what unblocking a pending
/// signal means are this side's — so the kernel forwards a control request
/// carrying the mask it computed in args[4], and this arm runs the reveal
/// ladder while leaving `sig.mask` alone. The kernel's
/// `LINUX_SIG_REVEAL_TAG` is the same number (guard clause AD holds the two).
const SIG_MASK_REVEAL_TAG: u64 = 0x5347_5256;   /* "SGRV" */

/// How far a signal number may run: Linux x86-64 signals are 1..=64
/// (1..31 standard, 32..64 real-time; 0 is tkill's existence probe and
/// rt_sigaction's EINVAL case, never an index).
const SIG_MAX: usize = 64;

/// x86-64 real-time signals are 32..=64. Standard signals collapse to one
/// pending bit; real-time signals queue multiple instances up to this bound.
const SIG_RT_MIN: u64 = 32;
const RT_QUEUE_MAX: u8 = 16;
const RT_SIGNAL_COUNT: usize = SIG_MAX - SIG_RT_MIN as usize + 1;

/// The per-instance part of a queued real-time signal's siginfo: si_code,
/// sender pid and si_value. si_uid is 0 in this shim (all identities are
/// root), so it need not be stored per entry.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
struct SigPayload {
    code: i32,
    pid: u32,
    value: u64,
}
impl SigPayload {
    const NONE: SigPayload = SigPayload { code: 0, pid: 0, value: 0 };
}

fn sig_is_rt(no: u64) -> bool {
    no >= SIG_RT_MIN && no <= SIG_MAX as u64
}

/// How a recorded `sa_handler` word classifies for DELIVERY — the only
/// decision the recorded bytes feed. SIG_DFL (0) and SIG_IGN (1) are
/// Linux's two reserved handler words; any other word is a handler
/// address, which this shim RECORDS (so oldact returns exactly what was
/// installed) and never invokes: there is no signal frame and no
/// rt_sigreturn, so a handler-disposed delivery is refused by name rather
/// than performed as a default action the caller did not install.
const DISPO_DFL: u8 = 0;
const DISPO_IGN: u8 = 1;
const DISPO_HANDLER: u8 = 2;

/// A signal's DEFAULT action as POSIX defines it per signal number. The
/// three v1 outcomes are each honest: IGNORE — the default has no
/// observable effect, so answering 0 IS the complete delivery;
/// TERMINATE — the kill arm runs (the CORE class kills without writing a
/// dump: this kernel has no core-file path, named in §10.13 rather than
/// faked); STOP — not landed, refused by name: silently killing a
/// stop-default signal would be a different signal than the caller asked
/// for.
const ACT_IGNORE: u8 = 0;
const ACT_TERMINATE: u8 = 1;
const ACT_STOP: u8 = 2;

fn default_action(sig: u64) -> u8 {
    match sig {
        17 | 18 | 23 | 28 => ACT_IGNORE, /* CHLD CONT URG WINCH */
        19 | 20 | 21 | 22 => ACT_STOP,   /* STOP TSTP TTIN TTOU  */
        1..=64 => ACT_TERMINATE, /* the rest, incl. the CORE class and RT 32..64 */
        _ => ACT_STOP, /* unreachable: every arm range-checks first */
    }
}

/// E7 increment 5 (the fd class): the number that may carry attached
/// bytes, and the bound the kernel's LINUX_FD_WRITE_CHUNK (1024) mirrors
/// — a request whose count is larger than the chunk, or whose payload
/// length is not exactly args[2], is malformed by this side's own twin
/// arithmetic rather than trusted because it arrived.
const LINUX_WRITE: u64 = 1;
const FD_PAYLOAD_CAP: usize = 1024;

/// E7 step 4 (the file class, §5.6): the census's thirteen numbers as
/// this side sees them — literals repeated from kernel/linux_abi.h (the
/// Rust side cannot include that header; guard clause P pins both
/// halves), and read (0) joins them: the fd class's read arm routes
/// through this module now, where the fd table lives.
const LINUX_READ: u64 = 0;
const LINUX_OPEN: u64 = 2;
/// openat (257), E7 TG-1 I4: the gate's measured path open. The pathname
/// is args[1] (args[0] is the dirfd), so the SAME path payload the kernel's
/// plan attaches serves both open shapes; v1 resolves AT_FDCWD only and
/// refuses any other dirfd by name rather than pretending to walk it.
const LINUX_OPENAT: u64 = 257;
const LINUX_AT_FDCWD: i64 = -100;
const LINUX_CLOSE: u64 = 3;
const LINUX_STAT: u64 = 4;
const LINUX_LSTAT: u64 = 6;
const LINUX_LSEEK: u64 = 8;
const LINUX_FCNTL: u64 = 72;
const LINUX_ACCESS: u64 = 21;
const LINUX_FSYNC: u64 = 74;
const LINUX_FTRUNCATE: u64 = 77;
const LINUX_RENAME: u64 = 82;
const LINUX_MKDIR: u64 = 83;
const LINUX_RMDIR: u64 = 84;
/* umask (95): BusyBox mkdir -p wraps its mkdir calls in umask(0) / umask(old).
 * The goal is a per-task mask (not a fixed 0 answer) so the restore call gets
 * the mask the task actually had. Creation modes stay the caller's mode, as
 * the VFS has always kept them. */
const LINUX_UMASK: u64 = 95;
const LINUX_LINK: u64 = 86;
const LINUX_UNLINK: u64 = 87;
const LINUX_CHMOD: u64 = 90;
const LINUX_GETGROUPS: u64 = 115;
const LINUX_UTIMENSAT: u64 = 280;
const LINUX_AT_SYMLINK_NOFOLLOW: u32 = 0x100;
const LINUX_UNLINKAT: u64 = 263;
const LINUX_AT_REMOVEDIR: u32 = 0x200;
const LINUX_GETDENTS64: u64 = 217;
/// Increment 45: the syscall-gap batch's fd/local numbers.
const LINUX_PIPE: u64 = 22;
const LINUX_DUP: u64 = 32;
const LINUX_DUP2: u64 = 33;
const LINUX_SOCKETPAIR: u64 = 53;
const LINUX_UNAME: u64 = 63;
const LINUX_GETTIMEOFDAY: u64 = 96;
const LINUX_NANOSLEEP: u64 = 35;
const LINUX_CLOCK_NANOSLEEP: u64 = 230;
const LINUX_TIMER_ABSTIME: u64 = 1;
const LINUX_DUP3: u64 = 292;
const LINUX_PIPE2: u64 = 293;
const LINUX_UTSNAME_BYTES: usize = 390;
const LINUX_TIMEVAL_BYTES: usize = 16;
const LINUX_PIPE_FD_BYTES: usize = 8;

/// The Python census's ten rows (boot probe: fixtures/e7_abi_rows_probe.S).
/// Literals repeated from kernel/linux_abi.h (the twin discipline above);
/// each has an arm below, and the kernel plans the reply's destination.
const LINUX_FSTAT: u64 = 5;
const LINUX_IOCTL: u64 = 16;
const LINUX_TCGETS: u64 = 0x5401;
const LINUX_TIOCGWINSZ: u64 = 0x5413;
/// Linux x86-64 struct winsize: four u16 fields (rows, cols, xpixel, ypixel).
/// The kernel's LINUX_WINSIZE_BYTES is the same number.
const LINUX_WINSIZE_BYTES: usize = 8;
/// musl's struct termios: four tcflag_t, c_line, c_cc[32], two speed fields
/// (16 + 1 + 32, padded to a 4-byte boundary, + 8). The kernel's
/// LINUX_TERMIOS_BYTES is the same number.
const LINUX_TERMIOS_BYTES: usize = 60;
const LINUX_READV: u64 = 19;
/* writev (20): musl's __stdio_write flushes stdio with writev(fd, iov, 2)
 * (the buffered bytes plus the pending tail). The kernel gathers the
 * iovecs into one payload up to LINUX_FD_WRITE_CHUNK and carries the
 * gathered byte count in args[3] (r10, unused by writev's own three
 * arguments), so this side performs the payload exactly like write. */
const LINUX_WRITEV: u64 = 20;
const LINUX_GETCWD: u64 = 79;
const LINUX_READLINK: u64 = 89;
const LINUX_GETUID: u64 = 102;
const LINUX_GETGID: u64 = 104;
const LINUX_GETEUID: u64 = 107;
const LINUX_GETEGID: u64 = 108;
const LINUX_GETRANDOM: u64 = 318;
/// The one cap getcwd/readlink/getrandom share with the kernel's plan
/// (LINUX_STR_REPLY_CAP).
const STR_REPLY_CAP: usize = 256;

/// M2 (dynamic linking, §6.1): the ld.so-capable numbers beside getrandom
/// and set_robust_list — twins of kernel/linux_abi.h's LINUX_SCHED_
/// GETAFFINITY / LINUX_NEWFSTATAT / LINUX_READLINKAT / LINUX_PRLIMIT64 /
/// LINUX_RSEQ and the two fixed reply sizes.
const LINUX_SCHED_GETAFFINITY: u64 = 204;
const LINUX_NEWFSTATAT: u64 = 262;
const LINUX_READLINKAT: u64 = 267;
const LINUX_PRLIMIT64: u64 = 302;
const LINUX_RSEQ: u64 = 334;
const AFFINITY_BYTES: usize = 8;
const RLIMIT_BYTES: usize = 16;

/// M1 — the Linux network bridge. The eight numbers are kernel/linux_abi.h's
/// LSC_NET rows; the literals repeat there because this side cannot include
/// that header (the same twin discipline as the fd class's numbers). Their
/// SEMANTICS are not repeated: every arm below is a translation onto the
/// SocketOps trait, exactly as the file class's arms translate onto the VFS.
const LINUX_SOCKET: u64 = 41;
const LINUX_CONNECT: u64 = 42;
const LINUX_ACCEPT: u64 = 43;
const LINUX_SENDTO: u64 = 44;
const LINUX_SENDMSG: u64 = 46;
const LINUX_RECVMSG: u64 = 47;
const LINUX_GETSOCKNAME: u64 = 51;
const LINUX_SETSOCKOPT: u64 = 54;
const LINUX_GETSOCKOPT: u64 = 55;
const LINUX_RECVFROM: u64 = 45;
const LINUX_SHUTDOWN: u64 = 48;
const LINUX_SENDTO_DEST_MARKER: u64 = 1;
const LINUX_BIND: u64 = 49;
const LINUX_LISTEN: u64 = 50;

/// The Linux ABI's IPv4 shapes, and the one transform this side owns: a
/// sockaddr_in carries sin_family in HOST order but sin_port/sin_addr in
/// NETWORK order, while SocketOps takes both as Host-order values. The
/// kernel attaches exactly 16 bytes for connect/bind; recvfrom/accept reply
/// with a 20-byte trailer (the 16-byte struct then the u32 addrlen) so the
/// kernel can write all of the caller's destinations from one payload.
const LINUX_SOCKADDR_IN_BYTES: usize = 16;
const LINUX_NET_ADDR_BYTES: usize = 20;
const SOCKOPT_MAX: usize = 16;
const SOCKADDR_MAX: usize = 128;
const MSGHDR_BYTES: usize = 56;
const IOVEC_BYTES: usize = 16;
const NET_RECV_MAX: usize = FD_PAYLOAD_CAP - LINUX_NET_ADDR_BYTES;
const AF_INET: u16 = 2;
const SOCK_STREAM: u16 = 1;
const O_RDWR: u32 = 2;
const O_NONBLOCK: u32 = 0x800;

/// The Go gate's netpoll startup (TG-0, measured in
/// tools/go_thread_gate_census.txt): epoll_ctl (233), epoll_pwait (281),
/// eventfd2 (290) and epoll_create1 (291) — every one a
/// required-by-runtime row (ENOSYS is fatal before main), which is why
/// the shim records them rather than refusing them. The bits they carry
/// are the kernel's own: EPOLL_CLOEXEC and EFD_CLOEXEC are O_CLOEXEC
/// (0x80000), EFD_NONBLOCK is O_NONBLOCK (0x800), and the three epoll
/// ops are 1/2/3 (uapi/linux/eventpoll.h).
const LINUX_EPOLL_CTL: u64 = 233;
const LINUX_EPOLL_PWAIT: u64 = 281;
const LINUX_EVENTFD2: u64 = 290;
const LINUX_EPOLL_CREATE1: u64 = 291;
const EPOLL_CLOEXEC: u64 = 0x80000;
const EPOLL_CTL_ADD: u64 = 1;
const EPOLL_CTL_DEL: u64 = 2;
const EPOLL_CTL_MOD: u64 = 3;
const EPOLLIN: u32 = 0x1;
const EPOLLOUT: u32 = 0x4;
const EPOLLERR: u32 = 0x8;
const EPOLLHUP: u32 = 0x10;
const EFD_CLOEXEC: u64 = 0x80000;
const EFD_NONBLOCK: u64 = 0x800;
const LINUX_EPOLL_MAX_EVENTS: usize = 16;
const LINUX_EPOLL_EVENT_BYTES: usize = 12;
const LINUX_EPOLL_PAYLOAD_BYTES: usize = LINUX_EPOLL_MAX_EVENTS * LINUX_EPOLL_EVENT_BYTES;

/// poll (7) — E7 increment 24: the array's shape is the kernel's too
/// (kernel/linux_abi.h's LINUX_POLL_MAX_FDS / LINUX_POLLFD_BYTES). The
/// Rust side cannot include that header, so the literals repeat as twins:
/// struct pollfd is fd: i32, events: i16, revents: i16; 16 entries cap
/// one call so neither end's frame can grow unbounded.
const LINUX_POLL: u64 = 7;
const POLLERR: u16 = 0x0008;
const LINUX_POLL_MAX_FDS: usize = 16;
const LINUX_POLLFD_BYTES: usize = 8;
const LINUX_POLL_PAYLOAD_BYTES: usize = LINUX_POLL_MAX_FDS * LINUX_POLLFD_BYTES;

/// P1-A: the registration tag `clone` posts on the environment's own pair so
/// this sidecar learns a thread's own forward pair. Not a syscall number —
/// the kernel's table never carries it, and nothing is answered for it.
const LINUX_THREAD_PAIR_TAG: u64 = 0x4C54_5031;   /* "LTP1" */
/// P1-E process lifecycle: kernel-local fork posts this tag on the parent's
/// group pair with args[0]=child pid, args[1]=our recv handle, args[2]=our
/// send handle, and the child's generated name behind the 72-byte header.
/// The sidecar clones the parent's LinuxTask row (fd table, signal state,
/// brk ledger, vfs task) into a fresh row so the child has its own state.
const LINUX_FORK_TAG: u64 = 0x4C46_4B31;           /* "LFK1" */
/// P1-E execve commit: the kernel accepted the image, so the sidecar now
/// applies the exec cleanup. Sent before the new image runs, so a failed
/// kernel apply leaves the sidecar's descriptors and signal state untouched.
const LINUX_EXEC_COMMIT_TAG: u64 = 0x4C45_434B;     /* "LECK" */
const LINUX_FORK: u64 = 57;
const LINUX_VFORK: u64 = 58;
const LINUX_WAIT4: u64 = 61;
const LINUX_WAITID: u64 = 247;
const LINUX_WNOHANG: u32 = 1;
const LINUX_SIGCHLD: u64 = 17;
const E_CHILD: i32 = -34;      /* CAP_ECHILD -> -ECHILD */
const E_NOEXEC: i32 = -35;     /* CAP_ENOEXEC -> -ENOEXEC */
const E_2BIG: i32 = -36;       /* CAP_E2BIG -> -E2BIG */
const LINUX_EXECVE: u64 = 59;
const LINUX_STAGE_RELEASE_TAG: u64 = 0x4C53524C; /* "LSRL" */
pub const LINUX_STAGE_ARENA_BYTES: usize = 1024 * 1024;
const LINUX_EXEC_IMAGE_CAP: usize = 1048576;
const LINUX_EXEC_FILE_MAX: usize = 1048576;
const LINUX_MMAP_FILE_CAP: usize = 1048576;
const LINUX_STAGE_DESC_BYTES: usize = 16;
const LINUX_STAGE_DESC_MAGIC: u32 = 0x534C5345; /* "SLSE" */
const LINUX_SIGINFO_BYTES: usize = 32;
const CHILD_MAX: usize = 8;

#[derive(Clone, Copy)]
struct ChildState {
    used: bool,
    pid: u32,
    exited: bool,
    status: u32,
}
impl ChildState {
    const EMPTY: ChildState = ChildState { used: false, pid: 0, exited: false, status: 0 };
}

/// What a parked task's pending exchange is (E7 increment 24): the
/// request has been read and its reply is deliberately NOT sent yet —
/// the child is parked awaiting it, so no second request can arrive.
const PENDING_NONE: u8 = 0;
const PENDING_READ: u8 = 1;
const PENDING_POLL: u8 = 2;
const PENDING_WAIT: u8 = 3;
const PENDING_SLEEP: u8 = 4;
const PENDING_EPOLL: u8 = 5;
const PENDING_FDREAD: u8 = 6;

/// The path cap — the twin of kernel/linux_abi.h's LINUX_PATH_CAP and
/// the shim's NAMED divergence from PATH_MAX 4096 (the kernel refuses a
/// longer path at the first trap; this side validates the NULs it was
/// given rather than trusting a length it cannot check).
const LINUX_PATH_CAP: usize = 1024;
/// The recv buffer's attach ceiling: rename carries TWO paths back to
/// back behind the header (the twin of LINUX_FWD_ATTACH_CAP). The
/// write/sig payloads are smaller and fit unchanged.
const RECV_ATTACH_CAP: usize = 2 * (LINUX_PATH_CAP + 1);
/// The compact Stat payload (the twin of LINUX_STAT_PAYLOAD_BYTES): the
/// sidecar never sees musl's 144-byte layout — kernel/linux_abi.c's
/// linux_stat_bytes is the only place the two layouts meet.
const STAT_PAYLOAD_BYTES: usize = 24;
/// The sidecar's directory-listing payload cap (the twin of
/// LINUX_DENTS_PAYLOAD_CAP): names, not records — the kernel packs the
/// Linux records, and a short getdents is POSIX-legal (the caller
/// loops, and end-of-directory is 0 bytes).
const DENTS_PAYLOAD_CAP: usize = 1024;

/// The §5.7 map, this side: vfs::Errno → the CAP code whose kernel-side
/// arm delivers the right Linux errno. Total over vfs::Errno (the match
/// is exhaustive — a new errno is a compile error, not a silent EIO),
/// and every code here is one linux_errno_from_cap maps FORWARD to the
/// vfs errno's own number (guard clause P pins the round-trip in the
/// host test). Codes the existing family already names keep its
/// constants: CAP_ERR_NOTFOUND 1, CAP_ERR_REVOKED 2 (EIO),
/// CAP_EINVAL -1, CAP_EBADF -2, CAP_ENOMEM -7, CAP_ENOSPC -8,
/// CAP_ENOSYS -10, CAP_ECONFLICT -11 (EBUSY), CAP_EPERM -12, and the
/// file class's own (-13)..(-20). Divergences are named where they
/// exist: EDQUOT and EFBIG read as ENOSPC (both are "the store says
/// no"; the quota's own number is owed to v0.2's storage work), EMFILE
/// reads as ENFILE (a fixed table is system-scoped — cap.h's own note),
/// ENOTTY/EADDRINUSE/EXDEV/ENOPROTOOPT read as EINVAL/ENOSYS — none is
/// reachable from the census, and a wrong number would be worse than a
/// named one.
fn cap_of(e: Errno) -> i32 {
    const CAP_ERR_NOTFOUND: i32 = 1;
    match e {
        Errno::ENoent => CAP_ERR_NOTFOUND,
        Errno::EIo => E_REVOKED,           /* -EIO                    */
        Errno::EAcces => E_ACCES,          /* -EACCES (not EPERM)     */
        Errno::EBadf => E_BADF,
        Errno::EIsdir => E_ISDIR,
        Errno::ENotdir => E_NOTDIR,
        Errno::EExist => E_EXIST,
        Errno::ENotempty => E_NOTEMPTY,
        Errno::ENospc => E_NOSPC,
        Errno::EDquot => E_NOSPC,          /* named divergence        */
        Errno::ERofs => E_ROFS,
        Errno::EFbig => E_NOSPC,           /* named divergence        */
        Errno::EInval => E_INVAL,
        Errno::ENametoolong => E_NAMETOOLONG,
        Errno::ENomem => E_NOMEM,
        Errno::EAgain => E_AGAIN,
        Errno::EBusy => E_CONFLICT,        /* -EBUSY                  */
        Errno::EMfile => E_TABLEFULL,      /* ENFILE: a fixed table   */
        Errno::ENoexec => E_NOEXEC,
        Errno::ESPipe => E_SPIPE,
        Errno::EPipe => E_REVOKED,         /* no pipe fds yet; EIO    */
        Errno::ESRCH => E_TARGET,          /* -ESRCH                  */
        Errno::ENotty => E_INVAL,          /* named divergence        */
        Errno::EAddrInuse => E_INVAL,      /* named divergence        */
        Errno::EXDev => E_INVAL,           /* named divergence        */
        Errno::EAfNoSupport => E_NOSYS,    /* named divergence        */
        Errno::ENotsock => E_NOTSOCK,
        Errno::ENosys => E_NOSYS,
    }
}

/// The file class's CAP codes (cap.h's (-13)..(-20) and the existing
/// family members these arms use) — the values the reply's status
/// field carries, pinned here as twins.
const E_ACCES: i32 = -16;
const E_ISDIR: i32 = -15;
const E_NOTDIR: i32 = -14;
const E_EXIST: i32 = -13;
const E_NOTEMPTY: i32 = -19;
const E_ROFS: i32 = -17;
const E_SPIPE: i32 = -18;
const E_NAMETOOLONG: i32 = -20;
/* M1 network errno family (kernel/cap.h's CAP_E* twins). Distinct codes
 * matter here: a TCP caller branches on ECONNRESET vs ETIMEDOUT vs
 * ENOTCONN, and collapsing them into EIO loses the only recoverable
 * information the bridge can give it. */
const E_ADDRINUSE: i32 = -21;
const E_ADDRNOTAVAIL: i32 = -22;
const E_CONNRESET: i32 = -23;
const E_NOTCONN: i32 = -24;
const E_ISCONN: i32 = -25;
const E_DESTADDRREQ: i32 = -26;
const E_MSGSIZE: i32 = -27;
const E_PIPE: i32 = -28;
const E_CONNREFUSED: i32 = -29;
const E_NETUNREACH: i32 = -30;
const E_HOSTUNREACH: i32 = -31;
const E_AFNOSUPPORT: i32 = -32;
const E_NOTSOCK: i32 = -37;   /* CAP_ENOTSOCK -> -ENOTSOCK */
const E_AGAIN: i32 = -3;      /* CAP_EAGAIN  -> -EAGAIN (a read with
                               * nothing buffered; console reads park
                               * since increment 24)                   */
const E_NOSPC: i32 = -8;      /* CAP_ENOSPC  -> -ENOSPC                   */
const E_INTR: i32 = -33;     /* CAP_EINTR -> -EINTR (E7 increment 27): a
                              * parked forward was interrupted by a signal
                              * whose handler runs without SA_RESTART. Its
                              * own code, never EAGAIN's: a caller retries
                              * an EINTR and must not retry a would-block. */
const E_TABLEFULL: i32 = -4;  /* CAP_ETABLEFULL -> -ENFILE                */

/// The reply wire format: `kernel/linux_abi.h`'s SLSLinuxSyscallRequest,
/// field order C-guaranteed by `repr(C)`. Only num/ret/status are read by
/// the kernel's apply (`linux_syscall_apply_reply`), and args ride zeroed —
/// the request's own copy already lives on the kernel side.
#[repr(C)]
#[derive(Clone, Copy, Default)]
pub struct LinuxSyscallReq {
    pub num: u64,
    pub args: [u64; 6],
    pub ret: u64,
    pub status: i32,
    pub _pad: i32,
}

/* The one size that matters, checked at compile time: a layout drift from
 * the kernel's struct would make every reply unparseable (and the kernel's
 * size check would refuse it — the failure is loud, but it is nicer to not
 * build it at all). */
const _: () = assert!(core::mem::size_of::<LinuxSyscallReq>() == LINUX_SYSCALL_REQ_BYTES);

/// What the answer to one forwarded syscall IS. Debug exists for the unit
/// tests' failure messages only (cfg_attr — it never builds into the
/// target binary).
#[cfg_attr(test, derive(Debug))]
enum Answer {
    /// Reply with this ret/status (status 0 = ret is the value).
    Reply(u64, i32),
    /// write(2) — the fd class's perform half (increment 5): the fd
    /// lookup already succeeded, so `service` performs these `len`
    /// payload bytes on the task's console-backed slot and replies with
    /// the count actually taken. Only `service` touches the console — it
    /// holds the handle; this stays pure over the request and the table.
    Write(usize),
    /// E7 increment 12 (the reply payload, §10.13's step 3): the reply
    /// carries PAYLOAD bytes BACK into the child — rt_sigaction's oldact
    /// and rt_sigprocmask's oldset. Only `service` sends them (it owns the
    /// bound: the bytes must equal the clamp the forwarded out-pointer
    /// implies, or the answer goes out as num=0 → -EPROTO — the twin of
    /// the deliver's staged-len check, neither end load-bearing alone).
    /// The fixed buffer is the largest payload any current number owes
    /// (step 4 widened it to FD_PAYLOAD_CAP: getdents64's name list;
    /// `len` is the exact count that crosses — the buffer's upper bytes
    /// never leave this side, and payload_bound is the per-number bound
    /// over it).
    ReplyBytes(u64, usize, [u8; FD_PAYLOAD_CAP]),
    /// read(0) on the console with no buffered input (E7 increment 24):
    /// hold the request until input arrives or the console closes. The
    /// count is the caller's (already clamped by the kernel). `service`
    /// keeps it pending and answers from the bytes that actually arrive.
    ReadWait(usize),
    /// read(0) on a blocking VFS pipe with no data yet: hold the request on
    /// this Linux fd slot (first word) for the caller's count (second word)
    /// until a writer produces data or EOF.
    FileReadWait(usize, usize),
    /// poll(7) with a timeout that allows waiting (increment 24): the fd
    /// array snapshot, its byte length, and the absolute deadline in
    /// nanoseconds (0 = POSIX's -1, wait forever). `service` re-scans the
    /// array on every pass; readiness or the deadline answers it.
    PollWait([u8; LINUX_POLL_PAYLOAD_BYTES], usize, u64),
    /// epoll_pwait parked with no ready event yet: epfd, maxevents, deadline,
    /// and the pre-call mask to restore when a temporary sigmask was installed.
    EpollWait(u64, usize, u64, Option<u64>),
    /// nanosleep/clock_nanosleep with a future absolute deadline in ns.
    SleepWait(u64),
    /// exit_group: reap the task, reply nothing.
    Exit,
    /// P1-E wait4/waitid: no matching zombie yet and not WNOHANG. `service`
    /// holds the request on the forward until a child exits.
    WaitBlock(u32, i32, u32),
    /// E7 increment 10 (the signal seam): a signal's DEFAULT ACTION ran —
    /// reap the task through exit_group's own path and reply nothing. On
    /// real Linux the process dies inside the delivering syscall and never
    /// returns to its caller, so "no reply" is the faithful shape; the
    /// variant is distinct from `Exit` only so the serial log names WHICH
    /// decision killed the task — the boot's attribution reads the line,
    /// not an inference. The payload is the SIGNAL NUMBER itself (increment
    /// 14): the kill line prints `sig=<N>`, so WHICH signal killed the task
    /// is read off the line rather than reconstructed from which arms ran.
    SignalKill(u64),
    /// E7 increment 28 (P1-C's wire-up): the disposition is a HANDLER and it
    /// can run — the reply carries the 80-byte delivery request (the second
    /// element is the signo, for the log line). `service` sends it with
    /// `reply_bytes`, so the kernel sees 72 + 80 with a zero status and an
    /// echoing num: the shape chan.c's LINUX_STAGE_SIGFRAME arm validates
    /// before it builds a single byte of frame.
    SignalFrame([u8; SIGDELIVER_BYTES], u64),
}

/// One Linux task's §5.4 heap ledger: the budget span the create stamped
/// (the kernel's ProcessDescriptor carries the same four numbers as its
/// own mechanism-side copy — kernel/cap.c derives them from the manifest
/// this side authored; guard clause N2 pins both halves) and the two
/// cursors this side moves: brk's bump pointer `cur` growing up from the
/// base, and `mtop` — the anonymous-map cursor (increment 16) — born at
/// the limit and descending by every granted non-FIXED mmap, so brk's
/// ceiling is min(limit, mtop) here and at the kernel's verdict: a page
/// one side granted is a page the other may never map over. Pure over a
/// LOCAL copy — `service` writes `cur` and `mtop` back after the answer,
/// like the fd table's reads — so the arm below is assertable without a
/// table or a task.
struct MemBrk {
    base: u64,
    limit: u64,
    cur: u64,
    mtop: u64,
}

/// One Linux task's signal STATE (E7 increment 10, §10.13's step 2) — the
/// sidecar's half of D1: the dispositions, the blocked mask, the pending
/// bits, and the tid `tkill` is matched against. Pure over itself: every
/// arm below mutates it through `&mut`, `service` writes it back beside
/// the brk ledger, and the unit tests at this file's end drive the whole
/// seam without a table, a task or a boot.
///
/// `tid` deserves its own note because the seam's correctness rests on it:
/// this shim's tid IS `set_tid_address`'s answer (the arm below echoes
/// args[0]), and musl stores that return into `pt->tid` as an int32 — so
/// `tkill` hands back the sign-extended LOW 32 BITS of exactly this value.
/// The match therefore compares at u32 width, which is the only width at
/// which the two ends can be the same number.
#[derive(Clone, Copy)]
struct SigState {
    tid: u64,
    mask: u64,    /* blocked signals, bit (sig - 1), signals 1..=64 */
    /// E7 increment 29: the mask a handler's RETURN restores — the thread's
    /// blocked set as it was before the delivery. Kept here because this
    /// state is the authority for both 14 and 200, and rt_sigreturn's arm
    /// must undo exactly what the delivery did.
    saved_mask: u64,
    /// Whether a handler is currently entered (a 200 arm raised it and no
    /// 15 has returned from it yet). rt_sigreturn without one is refused by
    /// name: there is no frame to restore, and pretending otherwise would
    /// unblock signals a delivery never blocked.
    handler_active: bool,
    pending: u64, /* blocked signals that have arrived              */
    /// Queued instances for real-time signals 32..=64. A standard signal
    /// uses only its `pending` bit; an RT signal keeps its bit set while
    /// `rt_count[no]` is nonzero, so repeated sends survive to later
    /// deliveries instead of collapsing.
    rt_count: [u8; SIG_MAX + 1],
    /// FIFO payload per queued RT instance. Index 0 is the next instance
    /// to deliver; rt_count says how many entries are live. Standard
    /// signals 1..=31 keep one payload in `std_payload`; a second send while
    /// the bit is already pending is discarded (Linux collapses standard
    /// signals to one instance and keeps the first payload).
    rt_payload: [[SigPayload; RT_QUEUE_MAX as usize]; RT_SIGNAL_COUNT],
    std_payload: [SigPayload; SIG_RT_MIN as usize],
    /// The RECORDED `struct sigaction` per signal number, in the internal
    /// order [sa_handler, sa_flags, sa_mask, sa_restorer] (four u64 words).
    /// The x86-64 wire ABI is [handler, flags, restorer, mask], so the
    /// rt_sigaction arm swaps words 2/3 on the way in and old_act_bytes
    /// swaps them back on the way out. Record-only:
    /// the bytes exist so a later query gets exactly what was installed;
    /// nothing reads them to invoke a handler, because no signal frame
    /// or rt_sigreturn exists to build one with. A fresh entry is all
    /// zeroes — SIG_DFL, Linux's default.
    act: [[u64; SIGACT_WORDS]; SIG_MAX + 1],
}

impl SigState {
    const fn new() -> Self {
        SigState {
            tid: 0,
            mask: 0,
            saved_mask: 0,
            handler_active: false,
            pending: 0,
            rt_count: [0; SIG_MAX + 1],
            rt_payload: [[SigPayload::NONE; RT_QUEUE_MAX as usize]; RT_SIGNAL_COUNT],
            std_payload: [SigPayload::NONE; SIG_RT_MIN as usize],
            act: [[0u64; SIGACT_WORDS]; SIG_MAX + 1],
        }
    }
}

/// Classify a recorded handler word for the DELIVERY branches: SIG_DFL,
/// SIG_IGN, or a handler address this shim records but cannot invoke.
/// `no` is range-checked by every caller (the 13/14/200 arms all test
/// 1..=SIG_MAX first), so the index is total over its callers.
fn dispo(sig: &SigState, no: u64) -> u8 {
    match sig.act[no as usize][0] {
        0 => DISPO_DFL,
        1 => DISPO_IGN,
        _ => DISPO_HANDLER,
    }
}

/// Queue one pending instance. Returns false when an RT signal's bounded
/// queue is full; the caller reports EAGAIN and changes nothing. Standard
/// signals collapse to their single pending bit; the first pending payload
/// is retained and later sends are discarded.
fn sig_rt_index(no: u64) -> usize {
    (no - SIG_RT_MIN) as usize
}

fn sig_add_pending(sig: &mut SigState, no: u64) -> bool {
    sig_add_pending_with_payload(sig, no, SigPayload::NONE)
}

fn sig_add_pending_with_payload(sig: &mut SigState, no: u64,
                                payload: SigPayload) -> bool {
    if no == 0 || no > SIG_MAX as u64 {
        return false;
    }
    let bit = 1u64 << (no - 1);
    if sig_is_rt(no) {
        let c = sig.rt_count[no as usize];
        if c >= RT_QUEUE_MAX {
            return false;
        }
        let idx = sig_rt_index(no);
        sig.rt_payload[idx][c as usize] = payload;
        sig.rt_count[no as usize] = c + 1;
    } else if sig.pending & bit == 0 {
        sig.std_payload[no as usize] = payload;
    }
    sig.pending |= bit;
    true
}

/// The payload of the oldest queued instance for `no` (the one the next
/// delivery consumes). Standard signals return their single retained
/// payload while their pending bit is set.
fn sig_front_payload(sig: &SigState, no: u64) -> SigPayload {
    if no == 0 || no > SIG_MAX as u64 {
        return SigPayload::NONE;
    }
    if !sig_is_rt(no) {
        if sig.pending & (1u64 << (no - 1)) == 0 {
            return SigPayload::NONE;
        }
        return sig.std_payload[no as usize];
    }
    if sig.rt_count[no as usize] == 0 {
        return SigPayload::NONE;
    }
    sig.rt_payload[sig_rt_index(no)][0]
}

/// Consume one pending instance. An RT signal keeps its pending bit while
/// more instances remain queued; a standard signal clears the bit.
fn sig_consume_pending(sig: &mut SigState, no: u64) {
    if no == 0 || no > SIG_MAX as u64 {
        return;
    }
    let bit = 1u64 << (no - 1);
    if sig_is_rt(no) {
        let idx = sig_rt_index(no);
        let c = sig.rt_count[no as usize];
        if c > 1 {
            let mut i = 0usize;
            while i + 1 < c as usize {
                sig.rt_payload[idx][i] = sig.rt_payload[idx][i + 1];
                i += 1;
            }
            sig.rt_payload[idx][(c - 1) as usize] = SigPayload::NONE;
            sig.rt_count[no as usize] = c - 1;
            return;
        }
        sig.rt_payload[idx][0] = SigPayload::NONE;
        sig.rt_count[no as usize] = 0;
    } else {
        sig.std_payload[no as usize] = SigPayload::NONE;
    }
    sig.pending &= !bit;
}

/// Keep only the masked pending set, discarding queued RT depth for every
/// signal that leaves it (the ignored-reveal discard path).
fn sig_keep_pending_mask(sig: &mut SigState, keep: u64) {
    let dropped = sig.pending & !keep;
    sig.pending &= keep;
    for no in 1..=SIG_MAX {
        if dropped & (1u64 << (no - 1)) != 0 {
            if no >= SIG_RT_MIN as usize {
                sig.rt_count[no] = 0;
                sig.rt_payload[sig_rt_index(no as u64)][0] = SigPayload::NONE;
            } else {
                sig.std_payload[no] = SigPayload::NONE;
            }
        }
    }
}

/// A temporary or permanent mask change discards pending signals it reveals
/// whose disposition is SIG_IGN (or default-ignore): Linux drops them on the
/// mask change rather than delivering them. Other revealed signals stay in
/// the pending set for the caller's ladder.
fn sig_discard_ignored_revealed(sig: &mut SigState, new_mask: u64) {
    let mut revealed = sig.pending & !new_mask;
    let mut keep = sig.pending;
    while revealed != 0 {
        let bit = revealed.trailing_zeros();
        revealed &= !(1u64 << bit);
        let no = bit + 1;
        if dispo(sig, no as u64) == DISPO_IGN
            || default_action(no as u64) == ACT_IGNORE
        {
            keep &= !(1u64 << bit);
        }
    }
    if keep != sig.pending {
        sig_keep_pending_mask(sig, keep);
    }
}

fn sig_clear_pending(sig: &mut SigState) {
    sig.pending = 0;
    sig.rt_count = [0; SIG_MAX + 1];
    sig.rt_payload =
        [[SigPayload::NONE; RT_QUEUE_MAX as usize]; RT_SIGNAL_COUNT];
    sig.std_payload = [SigPayload::NONE; SIG_RT_MIN as usize];
}

/// E7 increment 34: the REVEAL ladder, one decision in one place. What does
/// unblocking down to `new_mask` do to the signals still pending? An IGN
/// disposition (or an ignore-by-default signal) is DISCARDED — that IS its
/// delivery; a default-terminate signal kills the task inside this very call;
/// a handler this v1 cannot invoke, and a default-stop signal, refuse the
/// call before anything moves. Returns (0 proceed, 1 kill, 2 refuse) and,
/// for a kill, WHICH signal earns it.
///
/// Called by the ordinary 14 arm (whose text this is verbatim) and by the
/// kernel's tagged probe, so a trap-delivered handler's unmask cannot mean
/// something a tkill-delivered handler's does not. It reads `sig` only: the
/// caller owns the mutation, so a refusal leaves the pending set and the
/// mask exactly as they were.
fn reveal_verdict(sig: &SigState, new_mask: u64) -> (u8, u64) {
    let mut revealed = sig.pending & !new_mask;
    while revealed != 0 {
        let bit = revealed.trailing_zeros();
        revealed &= !(1u64 << bit);
        let sig_no = bit + 1;
        if dispo(sig, sig_no as u64) == DISPO_IGN
            || default_action(sig_no as u64) == ACT_IGNORE
        {
            continue; /* discard — its delivery is a no-op */
        } else if dispo(sig, sig_no as u64) == DISPO_HANDLER {
            /* Verdict 3: the ordinary 14 arm delivers this handler frame
             * after committing the new mask. The tagged probe maps it to
             * E_NOSYS because a trap-delivered handler must not nest. */
            return (3, sig_no as u64);
        } else if default_action(sig_no as u64) == ACT_TERMINATE {
            return (1, sig_no as u64);
        } else {
            return (2, 0);
        }
    }
    (0, 0)
}

/// Linux's `SA_RESTART` (x86-64 UAPI): the handler runs, and the syscall
/// it interrupted is restarted rather than answered.
const SIG_SA_RESTART: u64 = 0x1000_0000;
/// SA_NODEFER / SA_SIGINFO and the sigaltstack disabled flag, x86-64 UAPI.
const SIG_SA_NODEFER: u64 = 0x4000_0000;
const SIG_SA_SIGINFO: u64 = 0x4;
const SIG_SS_DISABLE: u32 = 2;

/// E7 increments 28/42 (P1-C's wire-up): the 96-byte delivery request the
/// kernel's `struct LinuxSigDeliverReq` decodes — signo, si_code, si_addr,
/// handler, restorer, act flags, act mask, the thread's blocked mask, the
/// altstack, the SA_SIGINFO bit, and the per-instance siginfo fields
/// (si_pid/si_uid/si_value). Field order and widths are the kernel's, and
/// the kernel refuses any other length, so a mistake here is a refusal
/// rather than a handler entered with a made-up address. The altstack is
/// the disabled one (v1 does not track ss_sp/ss_size — the same limit
/// increment 26's header names).
const SIGDELIVER_BYTES: usize = 96;
fn sig_frame_bytes(signo: u64, payload: SigPayload, handler: u64,
                   restorer: u64, flags: u64, sa_mask: u64,
                   blocked: u64) -> [u8; SIGDELIVER_BYTES] {
    let mut b = [0u8; SIGDELIVER_BYTES];
    b[0..4].copy_from_slice(&(signo as u32).to_le_bytes());
    b[4..8].copy_from_slice(&payload.code.to_le_bytes());
    b[8..16].copy_from_slice(&0u64.to_le_bytes());         /* si_addr          */
    b[16..24].copy_from_slice(&handler.to_le_bytes());
    b[24..32].copy_from_slice(&restorer.to_le_bytes());
    b[32..40].copy_from_slice(&flags.to_le_bytes());
    b[40..48].copy_from_slice(&sa_mask.to_le_bytes());
    b[48..56].copy_from_slice(&blocked.to_le_bytes());
    b[56..64].copy_from_slice(&0u64.to_le_bytes());        /* alt_sp  = none  */
    b[64..72].copy_from_slice(&0u64.to_le_bytes());        /* alt_size        */
    b[72..76].copy_from_slice(&SIG_SS_DISABLE.to_le_bytes());
    b[76..80].copy_from_slice(
        &(if flags & SIG_SA_SIGINFO != 0 { 1u32 } else { 0u32 }).to_le_bytes());
    b[80..84].copy_from_slice(&payload.pid.to_le_bytes());
    b[84..88].copy_from_slice(&0u32.to_le_bytes());        /* si_uid = 0      */
    b[88..96].copy_from_slice(&payload.value.to_le_bytes());
    b
}

/// E7 increment 27 (P1-C, "the delivery") — THE PARK'S WAKE, as one rule.
/// A forward parked on a console read or a poll is answered -EINTR when a
/// signal has arrived that Linux would run a handler for and that handler
/// did not ask for a restart:
///
///   arrived and not blocked  (pending & !mask)
///   a HANDLER, not SIG_DFL/SIG_IGN  (a scalar has no frame to run in and a
///                                    default action has already been
///                                    reduced to a kill by the tkill arm)
///   no SA_RESTART            (with it, Linux restarts the syscall instead:
///                             still parked, and the signal waits for the
///                             next return to user space)
///
/// This is the sidecar's twin of the kernel's `linux_sig_park_is_eintr` —
/// two languages, one rule, and the guard's clause P5 holds them to the
/// same table. Returns the signal NUMBER so the log names which one woke
/// the park (an attribution that a bare -EINTR would lose).
fn park_interrupt(sig: &SigState) -> Option<u64> {
    let deliverable = sig.pending & !sig.mask;
    let mut no: u64 = 1;
    while no <= SIG_MAX as u64 {
        if deliverable & (1u64 << (no - 1)) != 0
            && dispo(sig, no) == DISPO_HANDLER
            && sig.act[no as usize][1] & SIG_SA_RESTART == 0
        {
            return Some(no);
        }
        no += 1;
    }
    None
}

/// P1-E async SIGCHLD: consume one pending, unblocked HANDLER signal and
/// return the 80-byte delivery request for its frame, moving `SigState` to
/// the handler's mask exactly as the tkill delivery arm does. Returns None
/// unless the signal is pending, unblocked, and has a real handler.
fn pending_handler_frame(sig: &mut SigState, no: u64) -> Option<[u8; SIGDELIVER_BYTES]> {
    if no == 0 || no > SIG_MAX as u64 {
        return None;
    }
    let bit = 1u64 << (no - 1);
    if sig.pending & bit == 0 || sig.mask & bit != 0
        || dispo(sig, no) != DISPO_HANDLER
    {
        return None;
    }
    let idx = no as usize;
    let before = sig.mask;
    let flags = sig.act[idx][1];
    let mut frame_mask = before | sig.act[idx][2] | bit;
    if flags & SIG_SA_NODEFER != 0 {
        frame_mask &= !bit;
    }
    sig.saved_mask = before;
    sig.handler_active = true;
    sig.mask = frame_mask;
    let payload = sig_front_payload(sig, no);
    sig_consume_pending(sig, no);
    Some(sig_frame_bytes(no, payload, sig.act[idx][0], sig.act[idx][3],
                         flags, sig.act[idx][2], before))
}

/// Lowest pending, unblocked signal with a real handler. Used by the parked
/// read/poll path so a signal from another task wakes its target the same way
/// SIGCHLD already did.
fn pending_handler_next(sig: &SigState) -> Option<u64> {
    let mut no: u64 = 1;
    while no <= SIG_MAX as u64 {
        let bit = 1u64 << (no - 1);
        if sig.pending & bit != 0 && sig.mask & bit == 0
            && dispo(sig, no) == DISPO_HANDLER
        {
            return Some(no);
        }
        no += 1;
    }
    None
}

/// The bytes an oldact reply payload carries (E7 increment 12, §10.13's
/// step 3; widened to the full record by the Go gate) — the kernel-ABI
/// struct sigaction exactly as this state recorded it: sa_handler,
/// sa_flags, sa_mask and sa_restorer, all four words returned verbatim,
/// so a caller that saves and restores an action sees the bytes it
/// installed. `no` is range-checked by every caller. Twin of the kernel's
/// staged clamp (32 bytes — LINUX_SIGACT_BYTES), which the deliver bounds
/// the copy against.
fn old_act_bytes(sig: &SigState, no: u64) -> [u8; FD_PAYLOAD_CAP] {
    let mut b = [0u8; FD_PAYLOAD_CAP];
    let a = &sig.act[no as usize];
    /* Internal [handler, flags, mask, restorer] -> x86-64 ABI
     * [handler, flags, restorer, mask]. */
    let wire = [a[0], a[1], a[3], a[2]];
    for (i, w) in wire.iter().enumerate() {
        b[i * 8..i * 8 + 8].copy_from_slice(&w.to_le_bytes());
    }
    b
}

/// A SUCCESSFUL sig answer, with the out-pointer's payload attached iff
/// the forwarded args[2] (the oldact/oldset pointer) was non-NULL — the
/// arm-side half of service()'s bound: a NULL out-pointer owes no bytes
/// and must carry none (the deliver refuses payload on a request that
/// staged none), a non-NULL one owes exactly the struct's size. The two
/// refusal paths above never reach here — an errno reply carries no
/// payload, which is the deliver's shape-1 rule on the other end.
fn sig_ok(args: &[u64; 6], old: [u8; FD_PAYLOAD_CAP]) -> Answer {
    if args[2] != 0 {
        Answer::ReplyBytes(0, SIGACT_BYTES, old)
    } else {
        Answer::Reply(0, STATUS_OK)
    }
}

/// The bytes an oldset reply payload carries (increment 12): the 8-byte
/// mask, little-endian, in the same fixed buffer ReplyBytes owns — `len`
/// (SIGSET_BYTES) is what crosses and what service()'s bound checks, so
/// the buffer's upper bytes never leave this side. Twin of the kernel's
/// staged 8-byte clamp (LINUX_SIGSET_BYTES).
fn sigset_payload(mask: u64) -> [u8; FD_PAYLOAD_CAP] {
    let mut b = [0u8; FD_PAYLOAD_CAP];
    b[..SIGSET_BYTES as usize].copy_from_slice(&mask.to_le_bytes());
    b
}

/// getrandom's bytes (318): a xorshift64* stream reseeded per call from its
/// own state. This shim has NO entropy source — the kernel exports none and
/// the seam carries no RNG — so the bytes are a PRNG, not secrets. They are
/// still a REAL answer: the call returns its count and fills the caller's
/// buffer, so an initializer that reads them works. The doc names the quality
/// gap; silence would be the lie.
fn prng_fill(buf: &mut [u8]) {
    static mut STATE: u64 = 0x9E37_79B9_7F4A_7C15;
    unsafe {
        let mut x = STATE;
        for chunk in buf.chunks_mut(8) {
            x ^= x << 13;
            x ^= x >> 7;
            x ^= x << 17;
            let b = x.to_le_bytes();
            chunk.copy_from_slice(&b[..chunk.len()]);
        }
        STATE = x;
    }
}

/// The census's first answers (see the module header for the honest
/// refusals). Pure over the request's registers, the task's fd table, a
/// local copy of its brk ledger AND its signal state (E7 increment 10 —
/// `service` writes both back, exactly as each is only ever changed by
/// the arm that owns it), and the payload bytes the kernel attached (the
/// act/set structs — this side never reads the child's memory itself).
/// Pid/name resolution and the console
/// handle belong to the caller (`service`), because they need `Kernel`
/// and the entry loop's objects.
/// The self-signal delivery ladder shared by tkill (200), kill (62) and
/// tgkill (234): validate the signal, discard SIG_IGN or default-ignore,
/// pend a blocked signal, enter a handler with its 80-byte frame request,
/// or run the default action. `no` is the signal number.
fn sig_self_deliver(sig: &mut SigState, no: u64, payload: SigPayload) -> Answer {
    if no == 0 {
        return Answer::Reply(0, STATUS_OK); /* existence probe */
    }
    if no > SIG_MAX as u64 {
        return Answer::Reply(0, E_INVAL);
    }
    if dispo(sig, no) == DISPO_IGN {
        return Answer::Reply(0, STATUS_OK); /* ignored: 0 IS the delivery */
    }
    let bit = 1u64 << (no - 1);
    if sig.mask & bit != 0 {
        if !sig_add_pending_with_payload(sig, no, payload) {
            return Answer::Reply(0, E_AGAIN); /* bounded RT queue is full */
        }
        return Answer::Reply(0, STATUS_OK); /* blocked: arrives as pending */
    }
    if dispo(sig, no) == DISPO_HANDLER {
        let idx = no as usize;
        let before = sig.mask;
        let flags = sig.act[idx][1];
        let mut frame_mask = before | sig.act[idx][2] | bit;
        if flags & SIG_SA_NODEFER != 0 {
            frame_mask &= !bit;
        }
        sig.saved_mask = before;
        sig.handler_active = true;
        sig.mask = frame_mask;
        return Answer::SignalFrame(
            sig_frame_bytes(no, payload, sig.act[idx][0], sig.act[idx][3],
                            flags, sig.act[idx][2], before),
            no);
    }
    match default_action(no) {
        ACT_TERMINATE => Answer::SignalKill(no),
        ACT_IGNORE => Answer::Reply(0, STATUS_OK),
        _ => Answer::Reply(0, E_NOSYS),
    }
}

/// What one task's signal state says about a signal sent from another task.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
enum TargetDecision {
    Reply(i32),
    Pending,
    Handler,
    Kill(u64),
}

fn sig_target_decide(sig: &SigState, no: u64) -> TargetDecision {
    if no == 0 {
        return TargetDecision::Reply(STATUS_OK);
    }
    if no > SIG_MAX as u64 {
        return TargetDecision::Reply(E_INVAL);
    }
    if dispo(sig, no) == DISPO_IGN {
        return TargetDecision::Reply(STATUS_OK);
    }
    let bit = 1u64 << (no - 1);
    if sig.mask & bit != 0 {
        return TargetDecision::Pending;
    }
    if dispo(sig, no) == DISPO_HANDLER {
        return TargetDecision::Handler;
    }
    match default_action(no) {
        ACT_TERMINATE => TargetDecision::Kill(no),
        ACT_IGNORE => TargetDecision::Reply(STATUS_OK),
        _ => TargetDecision::Reply(E_NOSYS),
    }
}

/// Resolve `kill(pid)` against the sidecar table's (pid, tid) identities.
/// `None` slots are unused rows or rows without a resolved pid.
fn match_kill_target(
    rows: &[Option<(u32, u32, u32)>; MAX_LINUX_TASKS],
    pid: u32,
) -> Option<usize> {
    if pid == 0 {
        return None;
    }
    for j in 0..MAX_LINUX_TASKS {
        if let Some((p, _, _)) = rows[j] {
            if p == pid {
                return Some(j);
            }
        }
    }
    None
}

/// Resolve `tgkill(tgid, tid)` against the same table. A row matches when
/// both the process id and its recorded tid agree.
fn match_tgkill_target(
    rows: &[Option<(u32, u32, u32)>; MAX_LINUX_TASKS],
    tgid: u32,
    tid: u32,
) -> Option<usize> {
    if tgid == 0 || tid == 0 {
        return None;
    }
    for j in 0..MAX_LINUX_TASKS {
        if let Some((p, t, _)) = rows[j] {
            if p == tgid && t == tid {
                return Some(j);
            }
        }
    }
    None
}

/// Resolve every row in process group `pgid`. Forked children inherit their
/// parent's pgid, so a group can hold a parent and its children/siblings.
fn match_pgid_targets(
    rows: &[Option<(u32, u32, u32)>; MAX_LINUX_TASKS],
    pgid: u32,
    out: &mut [usize; MAX_LINUX_TASKS],
) -> usize {
    if pgid == 0 {
        return 0;
    }
    let mut n = 0;
    for j in 0..MAX_LINUX_TASKS {
        if let Some((_, _, g)) = rows[j] {
            if g == pgid && n < out.len() {
                out[n] = j;
                n += 1;
            }
        }
    }
    n
}

fn answer(
    num: u64,
    args: &[u64; 6],
    fds: &[FdSlot],
    brk: &mut MemBrk,
    sig: &mut SigState,
    payload: &[u8],
) -> Answer {
    match num {
        /* The four identities (102/104/107/108, LSC_LOCAL — the Python
         * census's rows). This sidecar IS the identity model: one user, the
         * root uid/gid, with no /etc/passwd to read and no setuid path. So 0
         * is the truth here, not a stub — and euid/egid equal uid/gid
         * because nothing in this seam can change them. */
        LINUX_GETUID | LINUX_GETGID | LINUX_GETEUID | LINUX_GETEGID =>
            Answer::Reply(0, STATUS_OK),
        /* getcwd (79, LSC_FD but answered from a fact this side owns): the
         * task's working directory. v1 gives every Linux task the root as its
         * cwd (there is no chdir row), so "/" NUL-terminated is the whole
         * truth; the return is the bytes written, INCLUDING the NUL, as Linux
         * counts it. size < 2 cannot hold that answer — Linux says ERANGE,
         * whose number this seam's errno map does not carry, so EINVAL is
         * the named divergence rather than a truncated path. */
        LINUX_GETCWD => {
            if args[1] < 2 {
                return Answer::Reply(0, E_INVAL);
            }
            let mut b = [0u8; FD_PAYLOAD_CAP];
            b[0] = b'/';
            b[1] = 0;
            Answer::ReplyBytes(2, 2, b)
        }
        /* getrandom (318, LSC_LOCAL): fill the caller's buffer and answer
         * its count. The flags word is Linux's own allowlist
         * (GRND_NONBLOCK | GRND_RANDOM); anything else is EINVAL. Neither
         * served flag changes the answer here: there is nothing to block on
         * and one pool, so the word is checked and then ignored — named, not
         * silently dropped. */
        LINUX_GETRANDOM => {
            if args[2] & !0x3 != 0 {
                return Answer::Reply(0, E_INVAL);
            }
            let len = (args[1] as usize).min(STR_REPLY_CAP);
            if len == 0 {
                return Answer::Reply(0, STATUS_OK);
            }
            let mut b = [0u8; FD_PAYLOAD_CAP];
            prng_fill(&mut b[..len]);
            Answer::ReplyBytes(len as u64, len, b)
        }
        /* uname (63, LSC_LOCAL — increment 45): one 390-byte utsname
         * (six 65-byte fields). The shim's identity is this side's fact. */
        LINUX_UNAME => {
            if args[0] == 0 {
                return Answer::Reply(0, E_INVAL);
            }
            let mut b = [0u8; FD_PAYLOAD_CAP];
            let fields: [&[u8]; 6] = [
                b"Linux", b"aerosls", b"0.1.0-aerosls",
                b"#1 SMP", b"x86_64", b"(none)",
            ];
            for (i, f) in fields.iter().enumerate() {
                let off = i * 65;
                let n = f.len().min(65);
                b[off..off + n].copy_from_slice(&f[..n]);
            }
            Answer::ReplyBytes(0, LINUX_UTSNAME_BYTES, b)
        }
        /* gettimeofday (96, LSC_LOCAL — increment 45): the same pinned
         * epoch clock_gettime reports, as a 16-byte timeval. A non-NULL
         * timezone is refused by name (no timezone state exists). */
        LINUX_GETTIMEOFDAY => {
            if args[1] != 0 {
                return Answer::Reply(0, E_NOSYS);
            }
            if args[0] == 0 {
                return Answer::Reply(0, STATUS_OK);
            }
            let mut b = [0u8; FD_PAYLOAD_CAP];
            b[0..8].copy_from_slice(&GATE_EPOCH_SECS.to_le_bytes());
            b[8..16].copy_from_slice(&0u64.to_le_bytes());
            Answer::ReplyBytes(0, LINUX_TIMEVAL_BYTES, b)
        }
        /* M2: sched_getaffinity (204) — the sidecar is one CPU, so an
         * 8-byte mask with bit 0 is the whole truth. A cpusetsize below
         * the mask size is EINVAL, as Linux answers it. */
        LINUX_SCHED_GETAFFINITY => {
            if args[1] < AFFINITY_BYTES as u64 || args[2] == 0 {
                return Answer::Reply(0, E_INVAL);
            }
            let mut b = [0u8; FD_PAYLOAD_CAP];
            b[0] = 1;
            Answer::ReplyBytes(AFFINITY_BYTES as u64, AFFINITY_BYTES, b)
        }
        /* M2: prlimit64 (302) — ld.so's limit probe. A new-limit request
         * is refused by name (ENOSYS); the old limit is one 16-byte
         * {cur, max} pair when args[3] is non-NULL, else no payload.
         * The values are the shim's one coarse pair, the same for every
         * resource: this seam has no per-resource accounting. */
        LINUX_PRLIMIT64 => {
            if args[2] != 0 {
                return Answer::Reply(0, E_NOSYS);
            }
            if args[3] == 0 {
                return Answer::Reply(0, STATUS_OK);
            }
            let mut b = [0u8; FD_PAYLOAD_CAP];
            b[0..8].copy_from_slice(&1024u64.to_le_bytes());
            b[8..16].copy_from_slice(&4096u64.to_le_bytes());
            Answer::ReplyBytes(0, RLIMIT_BYTES, b)
        }
        /* M2: rseq (334) — registration is accepted with no thread state
         * behind it (the sidecar is single-threaded); the Linux shape is
         * a non-NULL 32-byte area with flags 0. Anything else is EINVAL. */
        LINUX_RSEQ => {
            if args[0] != 0 && args[1] == 32 && args[2] == 0 {
                Answer::Reply(0, STATUS_OK)
            } else {
                Answer::Reply(0, E_INVAL)
            }
        }
        /* set_tid_address (218, LSC_LOCAL): single-threaded — the "address
         * of the cleared TID" can never be written, so the complete and
         * truthful answer is the address itself (§5.6: stored, ignored).
         * E7 increment 10: that echo IS this shim's tid — musl stores the
         * return into pt->tid as an int32 and tkill hands its low 32 bits
         * back — so the answer is also RECORDED here: the seam's whole
         * notion of "this task" for tkill's match (SigState's note). */
        218 => {
            sig.tid = args[0];
            Answer::Reply(args[0], STATUS_OK)
        }
        /* clock_gettime (228, LSC_LOCAL — E7 increment 19): the seam has
         * no vDSO to backstop it, so the sidecar answers the call itself.
         * CLOCK_REALTIME is the pinned gate epoch; CLOCK_MONOTONIC is a
         * fixed NONZERO second. Go 1.25.1's runtime throws "nanotime
         * returning zero" when its monotonic read is zero, before the gate
         * can print G1.1. The workload needs a readable clock, not an
         * advancing one, so a fixed value is honest; it must never be 0.
         * Other clock ids are EINVAL, Linux's own answer
         * for a clock this shim does not carry. The kernel stages the
         * 16-byte destination and refuses a NULL/foreign span before any
         * post; args[1] == 0 here is unreachable, but answering EINVAL
         * (rather than fabricating a success) keeps the twin honest. */
        LINUX_CLOCK_GETTIME => {
            if args[1] == 0 {
                return Answer::Reply(0, E_INVAL);
            }
            let (sec, nsec): (u64, u64) = match args[0] {
                0 => (GATE_EPOCH_SECS, 0), /* CLOCK_REALTIME  */
                1 => (1, 0),               /* CLOCK_MONOTONIC: nonzero for Go */
                _ => return Answer::Reply(0, E_INVAL),
            };
            let mut b = [0u8; FD_PAYLOAD_CAP];
            b[0..8].copy_from_slice(&sec.to_le_bytes());
            b[8..16].copy_from_slice(&nsec.to_le_bytes());
            Answer::ReplyBytes(0, TIMESPEC_BYTES, b)
        }
        /* write (1, LSC_FD — the fd class, E7 increment 5): the fd table
         * decides, exactly as Phase 2 §3 puts the core between a
         * descriptor and its destination. 0/1/2 are the task's console
         * (a tty is bidirectional — Linux does not make write(0) an
         * EBADF); every other descriptor has no slot, and since
         * open/close are still ENOSYS (the default arm below) no other
         * slot can exist yet — so EBADF here is the whole truth, not a
         * shortcut. The BYTES are the payload the KERNEL copied out
         * (§3.5: they live in the child's cr3, which this side cannot
         * reach); the count is args[2], clamped by the kernel's plan and
         * cross-checked against the payload length by `service`. */
        1 => match fd_kind(fds, args[0]) {
            Some(FD_KIND_CONSOLE) => Answer::Write(args[2] as usize),
            /* A kind this increment does not perform — unreachable today
             * (only the console is ever registered); ENOSYS, not a fake. */
            Some(_) => Answer::Reply(0, E_NOSYS),
            None => Answer::Reply(0, E_BADF),
        },
        /* poll (7, LSC_FD — E7 increment 11, §10.13's step-2 coda): the
         * firstuser's LAST ENOSYS answer, and the run's line that §10.13
         * once annotated "munmap (7)" — the mislabel this increment
         * corrects (munmap is 11 and never fires before the kill;
         * num=00000007 is Rust std's lang_start_internal polling fds
         * {0,1,2} with a zero timeout before any handler exists, and an
         * errno outside its tolerated set aborts the task). The timeout
         * word is Linux's int in args[2], so the low 32 bits decide.
         *
         * timeout 0 — the probe — answers 0 EVENTS: this shim can read
         * buffered console input but has no waiting/poll readiness state
         * (§10.13's named input class), so "nothing ready" is the whole
         * truth it can tell, and
         * UNDER-reporting readiness can only send a caller back to its
         * own loop — never into an action built on readiness nobody
         * claimed. The array is never read and revents never written: a
         * count of 0 promises neither (POSIX defines revents only for
         * ready fds), so no copy crosses in either direction — the same
         * non-fault posture as write(fd, NULL, 0), and the copy-IN that
         * would carry revents back stays increment 8's named gap.
         *
         * a WAITING poll (ms > 0 or the -1 of forever) is ENOSYS by
         * name — the TWIN of the kernel's first-trap refusal (guard
         * clause S; mprotect's both-ends posture over a timeout word):
         * waiting needs a wake against input readiness state that does not exist,
         * and answering 0 to a 5000 ms poll would make the caller spin
         * its five seconds inside its own loop on a lie. */
        /* poll (7) is no longer answered here: E7 increment 24 routed it
         * through answer_file, where the fd table and the console live. A
         * poll that somehow reached this pure arm without a task's table
         * falls to the default ENOSYS rather than inventing readiness. */
        /* arch_prctl (158, LSC_MSR, §5.3): the POLICY side of the one
         * kernel semantic — mirror of kernel/linux_abi.h's bound (the Rust
         * side cannot include that header, so the literals are repeated,
         * commented as twins): GRANT `SET_FS` (0x1002) only for a
         * user-canonical address; a bad address is E_INVAL (a bad VALUE,
         * not an unimplemented command); SET_GS has no GSR in this kernel,
         * GET_GS returns a value only the kernel's field holds (and is not
         * in the census), GET_FS is intercepted kernel-local since increment
         * 59 (this arm is only its fallback), any other cmd word is ENOSYS. The kernel
         * re-checks canonicality at the wrmsr — the grant says WHETHER, the
         * mechanism still refuses a value it cannot write. */
        158 => match (args[0], args[1]) {
            (0x1002, a) if a <= 0x0000_7FFF_FFFF_FFFF => {
                Answer::Reply(0, STATUS_OK)
            }
            (0x1002, _) => Answer::Reply(0, E_INVAL),
            _ => Answer::Reply(0, E_NOSYS),
        },
        /* brk (12, LSC_MEM — §5.4, E7 increment 6): the bump pointer
         * inside the budget span, decided HERE because the span is this
         * side's policy (it authored the BUDGET record). args[0] == 0 is
         * the query and falls into the else below as a no-op: the
         * current break IS the answer. A growth inside the span is
         * granted and echoed as the new break; EVERYTHING else — past
         * the limit, at or below the current break (v1 GROWS ONLY: a
         * shrink is a refusal, not a crash), any nonsense low ask —
         * answers the UNCHANGED current break, which is Linux's own brk
         * failure shape: the syscall returns the current break rather
         * than an errno, and libc compares it against the request. The
         * KERNEL re-checks a grant against its own stamped span at the
         * reply (kernel/linux_abi.c's verdict, over the request the
         * first trap staged) — this arm decides WHETHER, the mechanism
         * still refuses a value it cannot map. */
        12 => {
            let want = args[0];
            /* The ceiling is the span's limit CAPPED by the anonymous-map
             * cursor (increment 16): an arena a granted mmap backed is a
             * page this growth may never map over — a re-map would leak
             * the frame and zero the arena's bytes. The kernel's brk
             * verdict caps by its OWN linux_mmap_top, and each side's
             * cap is what makes the other's grant safe (guard V5). */
            if want > brk.cur && want <= brk.mtop {
                brk.cur = want;
                Answer::Reply(want, STATUS_OK)
            } else {
                Answer::Reply(brk.cur, STATUS_OK)
            }
        }
        /* mmap (9, LSC_MEM — E7 increment 16, §5.4's anonymous-map half):
         * the ledger's POLICY half decides, the kernel's verdict
         * re-checks every grant against its own stamped span and its own
         * two cursors at the reply (neither end load-bearing). The
         * word-shape ladder is the kernel's first-trap refusal repeated
         * as this side's own twin (guard clause V pins both): W|X is
         * EPERM (mprotect's §5.4 rule over a prot word), PROT_EXEC alone
         * and un-served shapes are ENOSYS by name, a malformed word is
         * EINVAL, a FIXED address outside the span is ENOMEM — the
         * budget shape §5.4 names. A pass either echoes the caller's own
         * FIXED address (inside the span — last map wins, as Linux
         * itself resolves it; the cursor does not move) or takes a page
         * from the cursor descending from the span's top: strictly above
         * the break, at or below the cursor, which then descends past
         * it so no later grant re-hands this range. PROT_NONE backs no
         * frames at the reply (a reservation whose every access faults)
         * but consumes the same span. MAP_NORESERVE and MAP_STACK are
         * accepted and ignored — documented no-op hints on x86-64, so
         * ignoring them IS Linux's behavior, not a shortcut. */
        9 => {
            const PROT_WRITE: u64 = 0x2;
            const PROT_EXEC: u64 = 0x4;
            const PROT_MASK: u64 = 0x7;
            const MAP_PRIVATE: u64 = 0x02;
            const MAP_FIXED: u64 = 0x10;
            const MAP_ANONYMOUS: u64 = 0x20;
            /* The closed allowlist: PRIVATE|FIXED|ANON plus the two
             * hints. SHARED (0x1) and every unknown bit are simply NOT
             * in it — refused by name, the flags on the log line. */
            const MAP_ALLOW: u64 = MAP_PRIVATE | MAP_FIXED | MAP_ANONYMOUS
                                 | 0x1000  /* MAP_NORESERVE: hint, ignored */
                                 | 0x20000; /* MAP_STACK:    hint, ignored */
            let (addr, len, prot, flags) =
                (args[0], args[1], args[2], args[3]);
            let len_r = match len.checked_add(0xFFF) {
                Some(v) if len != 0 => v & !0xFFFu64,
                _ => return Answer::Reply(0, E_INVAL),
            };
            let is_anon = flags & MAP_ANONYMOUS != 0;
            let file_fd_bad = !is_anon && match fd_slot(fds, args[4]) {
                Some(s) if s.kind == FD_KIND_FILE => false,
                _ => true,
            };
            if prot & !PROT_MASK != 0 {
                Answer::Reply(0, E_INVAL)
            } else if prot & PROT_WRITE != 0 && prot & PROT_EXEC != 0 {
                Answer::Reply(0, E_PERM)
            } else if flags & MAP_PRIVATE == 0 || flags & !MAP_ALLOW != 0 {
                Answer::Reply(0, E_NOSYS)
            } else if is_anon && prot & PROT_EXEC != 0 {
                Answer::Reply(0, E_NOSYS)
            } else if !is_anon && file_fd_bad {
                Answer::Reply(0, E_BADF)
            } else if !is_anon &&
                       (args[5] & 0xFFF != 0 || args[5] > i64::MAX as u64) {
                Answer::Reply(0, E_INVAL)
            } else if !is_anon && len_r > LINUX_MMAP_FILE_CAP as u64 {
                Answer::Reply(0, E_NOMEM)
            } else if flags & MAP_FIXED != 0 {
                if addr & 0xFFF != 0 {
                    Answer::Reply(0, E_INVAL)
                } else if addr < brk.base || addr > brk.limit
                       || len_r > brk.limit - addr {
                    Answer::Reply(0, E_NOMEM)
                } else {
                    Answer::Reply(addr, STATUS_OK)
                }
            } else {
                /* A non-fixed addr is a HINT, as on Linux: when the caller
                 * names a page-aligned range that is still free at the top
                 * of the span, the kernel returns exactly that range. Go's
                 * runtime depends on this for its arena hints: it asks for
                 * a 64 MiB arena at each hint, and treats a different
                 * address as "hint rejected", unmaps it, and tries the
                 * next hint until the probe loop exhausts the span. The
                 * measured Go 1.25.1 startup therefore needs the hint
                 * honored, not a fresh cursor pick. addr == 0 and hints
                 * that do not fit keep the descending-cursor behavior. */
                let hint = addr & !0xFFFu64;
                if addr != 0 && addr == hint
                   && hint >= brk.cur && hint <= brk.mtop
                   && len_r <= brk.mtop - hint {
                    /* A hint is NOT the allocation cursor: Linux places
                     * later NULL maps elsewhere, and Go relies on that —
                     * after its 64 MiB arena hint it asks for its 32 MiB
                     * heap and small runtime maps with addr == 0. Keeping
                     * mtop here leaves those a free range; lowering it to
                     * the hint would exhaust the span. */
                    Answer::Reply(hint, STATUS_OK)
                } else {
                    match brk.mtop.checked_sub(len_r) {
                        Some(top) if top >= brk.cur => {
                            brk.mtop = top;
                            Answer::Reply(top, STATUS_OK)
                        }
                        _ => Answer::Reply(0, E_NOMEM),
                    }
                }
            }
        }
        /* munmap (11, LSC_MEM — E7 increment 25, §5.4's last memory
         * seam): the sidecar answers WHETHER, and its ladder is the
         * kernel's first-trap refusal repeated as this side's own twin
         * (guard clause X pins both). The kernel's page tables are the
         * truth about which pages are PRESENT, so a double unmap is
         * success; no mapping ledger is kept here. v1's policy: a
         * page-aligned, nonzero, non-overflowing range inside the
         * stamped span and at or above the current break — the break's
         * pages belong to brk. Either cursor moving would be a
         * re-hand, so neither does. */
        11 => {
            let (addr, len) = (args[0], args[1]);
            let len_r = match len.checked_add(0xFFF) {
                Some(v) if len != 0 => v & !0xFFFu64,
                _ => return Answer::Reply(0, E_INVAL),
            };
            if addr & 0xFFF != 0 {
                Answer::Reply(0, E_INVAL)
            } else if addr < brk.base || addr > brk.limit
                   || len_r > brk.limit - addr {
                Answer::Reply(0, E_INVAL)
            } else if addr < brk.cur {
                Answer::Reply(0, E_INVAL)
            } else {
                Answer::Reply(0, STATUS_OK)
            }
        }
        /* mprotect (10, LSC_MEM — E7 §10.15): the policy half of a real
         * permission change. This side answers the shape and the W|X
         * rule; it does not choose an address, allocate a frame, or move
         * either MemBrk cursor. The kernel re-runs the same shape ladder
         * and then prewalks the task's page table, because a window can
         * contain a hole and only the kernel knows which leaves exist.
         * `PROT_NONE` is a valid transition here; the kernel represents
         * it as a present, supervisor-only soft leaf. */
        10 => {
            let prot = args[2];
            let len = args[1];
            let addr = args[0];
            if prot & !0x7u64 != 0 {
                Answer::Reply(0, E_INVAL)
            } else if prot & 0x2 != 0 && prot & 0x4 != 0 {
                Answer::Reply(0, E_PERM)
            } else if len == 0 || addr & 0xFFF != 0 ||
                      len.checked_add(0xFFF).is_none() {
                Answer::Reply(0, E_INVAL)
            } else {
                Answer::Reply(0, STATUS_OK)
            }
        }
        /* exit_group (231, LSC_EXIT): the sidecar reaps, the frames return
         * (§5.6) — handled by service(), which owns the pid lookup. */
        231 => Answer::Exit,
        /* rt_sigaction (13, LSC_SIG — E7 increment 10, §10.13's step 2;
         * the out-pointer half landed in increment 12): the KERNEL copied
         * `act` out of the child (32 bytes behind the header), so nothing
         * here reads the child's memory. The kernel's first-trap refusals
         * are checked here as this side's OWN twins — the W|X posture one
         * level down: both ends, so neither alone is load-bearing. A foreign
         * sigsetsize is EINVAL (Linux's own number). act NULL with no
         * oldact is the no-op both Linux and this seam answer 0.
         *
         * The OUT-POINTER (increment 12): when oldact was passed, a
         * successful answer carries the OLD action back as this reply's
         * payload — captured BEFORE any mutation below (oldact is the
         * action as it WAS, and a refusal arm returns with the plain
         * reply, no bytes: the deliver only copies on success). RECORD-
         * ONLY (the Go gate): the whole 32-byte struct is stored per
         * signal — handler address, sa_flags, sa_mask, sa_restorer — so a
         * save/restore caller gets its exact bytes back. The handler is
         * never INVOKED: the 200/14 delivery arms refuse a handler
         * disposition by name, because v1 has no signal frame and no
         * rt_sigreturn. Nothing validates the handler's canonicality here
         * either — Linux accepts any word at install and faults only if
         * it ever calls it, and this shim never does. */
        LINUX_RT_SIGACTION => {
            if args[3] != SIGSET_BYTES {
                Answer::Reply(0, E_INVAL)
            } else if args[1] == 0 && args[2] == 0 {
                Answer::Reply(0, STATUS_OK) /* nothing in, nothing back */
            } else if args[0] == 0 || args[0] > SIG_MAX as u64 {
                Answer::Reply(0, E_INVAL)
            } else if args[1] == 0 {
                /* QUERY — act NULL, oldact set: the OLD disposition is the
                 * whole answer, carried back as the reply payload (this
                 * side never touches the child's memory — the kernel
                 * copies the bytes into the span its first trap validated).
                 * Legal for EVERY signal, SIGKILL/SIGSTOP included: only
                 * CHANGING those is EINVAL, and a range-checked query is
                 * also what keeps the dispo[] index below inside the
                 * table. */
                let old = old_act_bytes(sig, args[0]);
                Answer::ReplyBytes(0, SIGACT_BYTES, old)
            } else if args[0] == 9 || args[0] == 20 {
                /* SIGKILL / SIGSTOP: Linux itself refuses any change to
                 * these dispositions (EINVAL), whatever the act says. */
                Answer::Reply(0, E_INVAL)
            } else if payload.len() < SIGACT_BYTES {
                Answer::Reply(0, E_NOSYS) /* service's length check refuses these too */
            } else {
                /* oldact captured BEFORE the record moves: the caller must
                 * see the action as it was at entry, then the 32 installed
                 * bytes replace the record wholesale — handler address and
                 * the flags/mask/restorer that ride with it. */
                let old = old_act_bytes(sig, args[0]);
                /* x86-64 ABI [handler, flags, restorer, mask] -> internal
                 * [handler, flags, mask, restorer]. */
                let act = [
                    read_u64(payload, 0),
                    read_u64(payload, 8),
                    read_u64(payload, 24),
                    read_u64(payload, 16),
                ];
                sig.act[args[0] as usize] = act;
                sig_ok(args, old)
            }
        }
        /* rt_sigprocmask (14, LSC_SIG — the seam's other recorded half):
         * the same sigsetsize twin as 13, and — since increment 12 — the
         * same OLDSET-AS-PAYLOAD answer (the out-pointer's 8 bytes cross
         * back on success, captured before the mask moves; a refusal
         * carries none). The mask itself is
         * POSIX arithmetic — BLOCK / UNBLOCK / SETMASK — and then the
         * DELIVERY: what does the new mask REVEAL? A revealed pending
         * signal whose disposition is IGN (or whose default is ignore) is
         * discarded — that IS its delivery; a default-terminate signal
         * runs the kill arm RIGHT HERE with no reply, which is exactly
         * where musl's raise() dies on real Linux (block → tkill pends →
         * restore unmasks → the default action runs inside this syscall);
         * a default-stop signal — and a handler-disposed one, which this
         * shim records but cannot invoke — refuses the call by name BEFORE
         * any mutation: nothing moved, not even the mask. */
        LINUX_RT_SIGPROCMASK => {
            if args[3] != SIGSET_BYTES {
                Answer::Reply(0, E_INVAL)
            } else if args[5] == SIG_MASK_REVEAL_TAG {
                /* E7 increment 34: the KERNEL's tagged probe. A handler the
                 * #PF entered runs under a mask the kernel moved and keeps,
                 * so only the PENDING half of its unmask is this side's:
                 * args[4] is the mask the task moved to, and the ladder runs
                 * exactly as the arm below runs it. `sig.mask` is left
                 * ALONE — the kernel owns it for the window and restores the
                 * frame's at the return, so moving it here would recreate
                 * the divergence increment 33 closed. Status 0 means the
                 * reveal ran (nothing rides back: the kernel writes the
                 * oldset it holds), the kill variant is a default action
                 * dying inside this call, and E_NOSYS is a reveal this v1
                 * cannot perform, with the pending set untouched. */
                let new_mask = args[4];
                let (verdict, kill_sig) = reveal_verdict(sig, new_mask);
                match verdict {
                    1 => Answer::SignalKill(kill_sig),
                    2 => Answer::Reply(0, E_NOSYS),
                    3 => Answer::Reply(0, E_NOSYS),
                    _ => {
                        sig_keep_pending_mask(sig, new_mask);
                        Answer::Reply(0, STATUS_OK)
                    }
                }
            } else if args[1] == 0 && args[2] == 0 {
                Answer::Reply(0, STATUS_OK) /* nothing in, nothing back */
            } else if args[1] == 0 {
                /* QUERY — set NULL, oldset set: the CURRENT mask back as
                 * the reply payload (increment 12; Linux ignores `how`
                 * when the set pointer is NULL, and so does this arm — the
                 * query happens before the how match). */
                Answer::ReplyBytes(0, SIGSET_BYTES as usize,
                                   sigset_payload(sig.mask))
            } else if payload.len() < SIGSET_BYTES as usize {
                Answer::Reply(0, E_NOSYS) /* service's length check refuses these too */
            } else {
                let set = read_u64(payload, 0);
                let old = sig.mask;
                let old_bytes = sigset_payload(old); /* the oldset payload,
                                                    * captured BEFORE the
                                                    * mask moves */
                match args[0] {
                    0 | 1 | 2 => {
                        let new_mask = match args[0] {
                            0 => old | set,  /* SIG_BLOCK    */
                            1 => old & !set, /* SIG_UNBLOCK  */
                            _ => set,        /* SIG_SETMASK  */
                        };
                        /* Pass 1: what does the new mask REVEAL? The ladder
                         * is one decision in one place (reveal_verdict), so
                         * the kernel's tagged probe runs exactly the rule
                         * this arm has always run — an IGN discard, a
                         * default-terminate KILL right here (no reply, this
                         * syscall never returns to its caller), or a refusal
                         * that leaves the mask and the pending set alone. */
                        let (verdict, kill_sig) = reveal_verdict(sig, new_mask);
                        match verdict {
                            1 => Answer::SignalKill(kill_sig),
                            2 => Answer::Reply(0, E_NOSYS),
                            3 => {
                                /* Increment 44: the ordinary unblock
                                 * delivers a revealed pending handler
                                 * directly. Keep that signal's pending bit
                                 * for pending_handler_frame to consume, drop
                                 * the other revealed bits as before, move
                                 * the mask, then build the frame with
                                 * `blocked = new_mask`. The kernel writes
                                 * oldset from its staged mask and commits
                                 * the handler frame in the same reply. */
                                let handler_no = kill_sig;
                                let keep = new_mask
                                    | (1u64 << (handler_no - 1));
                                sig_keep_pending_mask(sig, keep);
                                sig.mask = new_mask;
                                match pending_handler_frame(sig, handler_no) {
                                    Some(frame) =>
                                        Answer::SignalFrame(frame, handler_no),
                                    None => Answer::Reply(0, E_NOSYS),
                                }
                            }
                            _ => {
                                /* Pass 2: apply — the revealed discards
                                 * leave the pending set (pending &= mask
                                 * keeps only what is STILL blocked), then
                                 * the mask moves. Both refusals above
                                 * return before this line: a failed call
                                 * never half-changes the mask. */
                                sig_keep_pending_mask(sig, new_mask);
                                sig.mask = new_mask;
                                if args[2] != 0 {
                                    Answer::ReplyBytes(0,
                                                       SIGSET_BYTES as usize,
                                                       old_bytes)
                                } else {
                                    Answer::Reply(0, STATUS_OK)
                                }
                            }
                        }
                    }
                    _ => Answer::Reply(0, E_INVAL), /* a `how` Linux does not have */
                }
            }
        }
        /* sigaltstack (131 — the census's third signal row): Rust std's
         * stack-overflow setup first QUERIES the old stack. Answering
         * ENOSYS there makes std return before its own guard-page
         * mmap+mprotect, so the real firstuser's measured guard call
         * never reached the seam. The query returns one stack_t with
         * SS_DISABLE and no sp/size — the honest state, because no
         * alternative stack exists yet. An install is accepted as a
         * no-op: v1 has no signal frames and never delivers on an
         * alternative stack, but returning success is what lets the
         * caller continue into the guard-page setup this increment
         * observes. The old-pointer case still answers the OLD state
         * (disabled), captured before the install would change it. */
        LINUX_SIGALTSTACK => {
            if args[1] != 0 {
                /* ReplyBytes owns the fd-class general buffer; only the
                 * first STACK_T_BYTES cross (payload_bound says 24). */
                let mut old = [0u8; FD_PAYLOAD_CAP];
                old[8..10].copy_from_slice(&SS_DISABLE.to_le_bytes());
                Answer::ReplyBytes(0, STACK_T_BYTES, old)
            } else {
                Answer::Reply(0, STATUS_OK)
            }
        }
        /* tkill (200 — the seam's DELIVERY): the tid must be the one this
         * task's own set_tid_address answer declared, compared at u32
         * width (musl stores that echo into pt->tid as an int32 and tkill
         * sign-extends it back — SigState's note holds the arithmetic).
         * A tid that matches nothing answers ESRCH — Linux's own answer
         * for a thread that does not exist; cross-task signals stay
         * unscoped, never silently re-targeted at the sender. sig 0 is
         * Linux's existence probe: validate the tid, deliver nothing. The
         * delivery decision is then exactly two questions: is it
         * blocked (it PENDS — raise() observes 0 and the action runs at
         * the next unblock, which is the arm above), and is its
         * disposition/default one this v1 can honestly perform? */
        LINUX_TKILL => {
            if sig.tid == 0 || args[0] as u32 != sig.tid as u32 {
                Answer::Reply(0, E_TARGET)
            } else {
                sig_self_deliver(sig, args[1], SigPayload::NONE)
            }
        }
        /* kill (62) and tgkill (234) — E7 increment 38's self-target
         * producers. The recorded tid is the only target v1 can name:
         * kill accepts pid 0 (own process group) or its own tid, and
         * tgkill requires both tgid and tid to equal that tid. Other
         * targets answer ESRCH, never a silent re-target; other-process
         * signals stay open. The signal decision is sig_self_deliver. */
        LINUX_KILL => {
            if sig.tid == 0 || (args[0] as u32 != sig.tid as u32 && args[0] != 0) {
                Answer::Reply(0, E_TARGET)
            } else {
                sig_self_deliver(sig, args[1], SigPayload::NONE)
            }
        }
        LINUX_TGKILL => {
            if sig.tid == 0 || args[0] == 0 || args[1] == 0
                || args[0] as u32 != sig.tid as u32
                || args[1] as u32 != sig.tid as u32
            {
                Answer::Reply(0, E_TARGET)
            } else {
                sig_self_deliver(sig, args[2], SigPayload::NONE)
            }
        }
        /* rt_sigreturn (15): the handler's restorer issues it, and the only
         * thing this side owes the return trip is its own MASK — the frame
         * itself is the kernel's (it reads it through the validated copy and
         * resumes there). No active handler means there is no frame to
         * return from: refused by name, with nothing mutated. */
        LINUX_RT_SIGRETURN => {
            if !sig.handler_active {
                Answer::Reply(0, E_INVAL)
            } else {
                sig.mask = sig.saved_mask;
                sig.handler_active = false;
                Answer::Reply(0, STATUS_OK)
            }
        }
        /* Everything else, named in the module header: ENOSYS + a logged
         * number, never a silent success and never a fabricated value. */
        _ => Answer::Reply(0, E_NOSYS),
    }
}

/// One slot of a Linux task's fd table (E7 increment 5 — the fd class's
/// sidecar half: Phase 2 §3's table, at the granularity §3.5 allows — this
/// registry entry IS the task). `kind` grows with the class: only the
/// console exists while open() is ENOSYS, and an unknown kind answers
/// ENOSYS rather than pretending to perform something it cannot.
#[derive(Clone, Copy)]
struct FdSlot {
    used: bool,
    kind: u8,
    /// E7 step 4: for the File kind, the VFS fd this descriptor names
    /// (the VFS table is the task model's own — one VFS task per Linux
    /// task, allocated at spawn). M1: for the Socket kind, the P2
    /// driver's socket id from SocketOps — the same backing-id role, one
    /// table over both object families. Console slots leave it 0.
    vfs_fd: u32,
    /// The LINUX open flags this descriptor answers F_GETFL with, and
    /// whose O_CLOEXEC bit is F_GETFD/F_SETFD's own state (the VFS's
    /// u16 flag word cannot hold either — that widening IS this
    /// increment, justified by the census's three measured opens, all
    /// carrying O_CLOEXEC and one carrying O_DIRECTORY).
    flags: u32,
    /// EPOLL-kind slots only: which descriptors are registered in this
    /// epoll instance, bit `fd` (16 slots fit a u16). epoll_ctl's
    /// ADD/DEL/MOD answers come from these bits — a duplicate ADD is
    /// EEXIST, a DEL/MOD of a non-member ENOENT — and close() clears the
    /// bit so a reused fd number never inherits a membership.
    members: u16,
    /// G1.5 evidence: the running CRC-32 (internal, un-finalized) of the
    /// bytes this file slot has actually written, and their count. The
    /// copy destination closes with the fixture's 64 KiB, so its close
    /// line carries the checksum of what crossed the file class rather
    /// than only the fixture's own byte count. Console/epoll slots keep
    /// the initial state and are never logged.
    sum: u32,
    sum_len: u64,
    /// The store kind's read offset: the live region view is consumed like a
    /// file (lseek moves this, read advances it), so a second read continues
    /// where the first stopped while every byte still comes from the region
    /// at read time.
    off: u64,
    /// E7 increment 52: eventfd counter (other kinds leave it 0).
    ev_count: u64,
    /// E7 increment 52: per-member epoll registration (events u32, data u64),
    /// indexed by the watched fd number; only EPOLL slots use them.
    reg_events: [u32; LINUX_MAX_FDS],
    reg_data: [u64; LINUX_MAX_FDS],
}

const FD_KIND_CONSOLE: u8 = 0;
const FD_KIND_FILE: u8 = 1;
const FD_KIND_EVENTFD: u8 = 2;
const FD_KIND_EPOLL: u8 = 3;
const FD_KIND_SOCKET: u8 = 4;
/// App-Bundles A1: `/app.store`, the imported app's store, served from the
/// READ-only MEM grant init sent. Not a VFS file: there is no inode and no
/// copy, so a read sees the store as it is at that moment.
const FD_KIND_STORE: u8 = 5;
const LINUX_MAX_FDS: usize = 16;

/// The messenger write end back to this sidecar's creator (init), and whether
/// the store-read notice has been sent. Installed by `entry.rs` beside the
/// receive end the launch arrives on.
static mut PARENT_W: Option<u32> = None;
static mut STORE_NOTIFIED: bool = false;

/// A1d tooth: with `AB_STORE_NOTICE_TOOTH=1` at BUILD time the sidecar never
/// sends the store-read notice, so init's wait times out and it writes the
/// marker without the order. tests/app_bundle_import_tooth_check.sh builds
/// that ISO and requires the boot gate to redden with the unproven-order line.
/// `option_env!` makes rustc record the value as a build input, so switching
/// it rebuilds this crate.
const STORE_NOTICE_ENABLED: bool = option_env!("AB_STORE_NOTICE_TOOTH").is_none();

/// Install the write end the store-read notice goes out on.
pub fn set_parent_chan(w: Option<u32>) {
    // SAFETY: single-threaded sidecar, called once at boot before any fd.
    unsafe { PARENT_W = w }
}

/// Tell init the app has read the store at `off`. Sent ONCE per boot, after
/// the bytes were copied: the read happened, so the boot's own write that
/// follows can never be what this read saw.
fn notify_store_read(off: u64) {
    #[cfg(feature = "target")]
    // SAFETY: single-threaded; the flag and the slot are set on this thread.
    unsafe {
        if !STORE_NOTICE_ENABLED || STORE_NOTIFIED
            || off != crate::app_launch::STORE_MARKER_OFF {
            return;
        }
        if let Some(w) = PARENT_W {
            STORE_NOTIFIED = true;
            use aerosls_proto::kabi::{Kernel, RealKernel};
            let _ = RealKernel.send(w, crate::app_launch::MSG_STORE_READ, 0,
                                    &[], &[], 0);
        }
    }
    #[cfg(not(feature = "target"))]
    let _ = off;
}

/// Serial log, as the rest of this sidecar writes it. The host build has no
/// `entry` module (the real entry point is target-only), so the stub keeps
/// this module part of the host-testable library.
#[cfg(feature = "target")]
use crate::entry::klog;
#[cfg(not(feature = "target"))]
fn klog(_tag: &[u8], _val: u32, _extra: &[u8]) {}

/// The granted store region, installed by `app_launch::spawn` before the
/// child is created. `(base, len)` are the grant's identity-mapped range; 0
/// means no store was imported this boot and `/app.store` answers ENOSYS.
static mut STORE_VIEW: (u64, u64) = (0, 0);

/// Install the store view (see `STORE_VIEW`).
pub fn set_store_view(base: u64, len: u64) {
    // SAFETY: single-threaded sidecar; the writer runs before the spawn that
    // can open the path.
    unsafe { STORE_VIEW = (base, len) }
}

fn store_view() -> (u64, u64) {
    unsafe { STORE_VIEW }
}

/// Linux's own open-flag numbers as x86-64 musl hands them (measured by
/// the candidate's three opens under qemu-x86_64 -strace — the flag
/// contract is the trace, §5.6): O_LARGEFILE rides every musl open and
/// is a NO-OP on 64-bit (accepted, ignored — named); O_DIRECTORY and
/// O_CLOEXEC select the dir-open arm and the cloexec bit; O_NONBLOCK is
/// accepted and has no effect on regular-file reads (date opens
/// /etc/localtime with it); everything NOT in this mask is refused by
/// NAME at open (ENOSYS), never silently dropped — the trigger the
/// design's flag table named ("widen the flag word") is consumed right
/// here, by the measurement.
const LO_LARGEFILE: u32 = 0x8000;
const LO_DIRECTORY: u32 = 0x10000;
const LO_CLOEXEC: u32 = 0x80000;
const LO_NONBLOCK: u32 = 0x800;
const LO_KNOWN: u32 = 0x3 | 0x40 | 0x80 | 0x200 | 0x400
    | LO_LARGEFILE | LO_DIRECTORY | LO_CLOEXEC | LO_NONBLOCK;

/// fcntl's four answered commands (the census's fcntl rows are all
/// F_SETFD(1); F_GETFD/F_GETFL round out the four the design names).
/// F_SETFL moves only O_NONBLOCK: regular-file reads/writes are already
/// non-blocking, and every other flag change stays ENOSYS by name
/// (F_DUPFD included) — a fabricated answer to a command nobody
/// measured is the placeholder failure in a new shape.
const F_DUPFD: u64 = 0;
const F_SETFD: u64 = 2;
const F_GETFD: u64 = 1;
const F_GETFL: u64 = 3;
const F_SETFL: u64 = 4;
const F_DUPFD_CLOEXEC: u64 = 1030;

/// Resolve a descriptor against a task's table — pure over the slice, so
/// every branch (slot present, slot empty, descriptor out of range) is
/// guard clause M4's to hold rather than an observation from one boot.
fn fd_kind(fds: &[FdSlot], fd: u64) -> Option<u8> {
    fd_slot(fds, fd).map(|s| s.kind)
}

fn fd_slot(fds: &[FdSlot], fd: u64) -> Option<&FdSlot> {
    if fd >= LINUX_MAX_FDS as u64 {
        return None;
    }
    let s = &fds[fd as usize];
    if s.used { Some(s) } else { None }
}

/// Mint the lowest free Linux fd for a VFS fd (open's own allocation
/// rule), refusing the table-full shape as EBADF-family: Linux would
/// say EMFILE, which this seam maps through cap.h's ETABLEFULL (-4 →
/// ENFILE — the fixed-table honesty cap.h itself notes).
fn alloc_fd(fds: &mut [FdSlot], kind: u8, vfs_fd: u32, flags: u32) -> Result<u64, i32> {
    for (i, s) in fds.iter_mut().enumerate() {
        if !s.used {
            *s = FdSlot { used: true, kind, vfs_fd, flags, members: 0,
                          sum: 0xFFFF_FFFF, sum_len: 0, off: 0,
                          ev_count: 0, reg_events: [0; LINUX_MAX_FDS],
                          reg_data: [0; LINUX_MAX_FDS] };
            return Ok(i as u64);
        }
    }
    Err(E_TABLEFULL)
}

fn alloc_fd_slot(fds: &mut [FdSlot], slot: FdSlot) -> Result<u64, i32> {
    for (i, s) in fds.iter_mut().enumerate() {
        if !s.used {
            *s = slot;
            return Ok(i as u64);
        }
    }
    Err(E_TABLEFULL)
}

/// Increment 45: duplicate one descriptor's backing object. Files go through
/// the VFS's own dup (sharing offset and pipe-end liveness); console/eventfd
/// are stateless copies. Sockets and epoll instances stay ENOSYS by name:
/// their close-side reference counts are not in this table.
fn dup_backing<K: Kernel, A: BufferAlloc>(
    vfs: &mut Vfs<K, A>,
    vt: u32,
    old: &FdSlot,
    cloexec: bool,
) -> Result<FdSlot, i32> {
    let mut ns = *old;
    ns.flags = (old.flags & !LO_CLOEXEC)
        | if cloexec { LO_CLOEXEC } else { 0 };
    ns.members = 0;
    ns.sum = 0xFFFF_FFFF;
    ns.sum_len = 0;
    ns.off = 0;
    ns.reg_events = [0; LINUX_MAX_FDS];
    ns.reg_data = [0; LINUX_MAX_FDS];
    match old.kind {
        FD_KIND_FILE => {
            ns.vfs_fd = vfs.dup(vt, old.vfs_fd).map_err(cap_of)?;
        }
        FD_KIND_CONSOLE | FD_KIND_EVENTFD => {}
        _ => return Err(E_NOSYS),
    }
    Ok(ns)
}

/// eventfd write: exactly one LE u64 adds to the counter; u64::MAX is
/// EINVAL and overflow is EAGAIN (the nonblocking overflow answer).
fn eventfd_write_answer(fds: &mut [FdSlot], idx: usize, len: usize,
                        payload: &[u8]) -> Answer {
    if len != 8 || payload.len() != 8 {
        return Answer::Reply(0, E_INVAL);
    }
    let add = read_u64(payload, 0);
    if add == u64::MAX {
        return Answer::Reply(0, E_INVAL);
    }
    match fds[idx].ev_count.checked_add(add) {
        Some(v) => {
            fds[idx].ev_count = v;
            Answer::Reply(8, STATUS_OK)
        }
        None => Answer::Reply(0, E_AGAIN),
    }
}

/// eventfd read: count must hold one u64; a zero counter answers EAGAIN
/// (v1 never parks an eventfd read) and a nonzero counter drains whole.
fn eventfd_read_answer(fds: &mut [FdSlot], idx: usize, count: usize) -> Answer {
    if count < 8 {
        return Answer::Reply(0, E_INVAL);
    }
    if fds[idx].ev_count == 0 {
        return Answer::Reply(0, E_AGAIN);
    }
    let v = fds[idx].ev_count;
    fds[idx].ev_count = 0;
    let mut b = [0u8; FD_PAYLOAD_CAP];
    b[..8].copy_from_slice(&v.to_le_bytes());
    Answer::ReplyBytes(8, 8, b)
}

/// The message length one request must arrive with — pure over (num,
/// args), the TWIN of the kernel's attach decision: write carries
/// `args[2]` bytes behind the header (the clamp that rode IN the
/// description), rt_sigaction/rt_sigprocmask carry their fixed-size
/// struct/set when an act/set pointer was actually passed, everything
/// else is exactly the 72-byte description it has always been. Both ends
/// deriving this from the same words is what makes a drifted attach
/// detectable as a wrong LENGTH (the malformed arm, num=0 → -EPROTO)
/// instead of silently dropping or misaligning bytes. Unit-tested at this
/// file's end; guard clause R pins it against the kernel's plan.
fn expected_req_len(num: u64, args: &[u64; 6]) -> usize {
    match num {
        LINUX_WRITE | LINUX_SENDTO =>
            LINUX_SYSCALL_REQ_BYTES + args[2] as usize,
        /* writev: the kernel gathers the iovecs and carries the gathered
         * count in args[3], so the attach length is that word. */
        LINUX_WRITEV =>
            LINUX_SYSCALL_REQ_BYTES + args[3] as usize,
        /* M1: connect/bind's one attached shape is the 16-byte sockaddr. */
        LINUX_CONNECT | LINUX_BIND =>
            LINUX_SYSCALL_REQ_BYTES + LINUX_SOCKADDR_IN_BYTES,
        LINUX_NANOSLEEP | LINUX_CLOCK_NANOSLEEP =>
            LINUX_SYSCALL_REQ_BYTES + TIMESPEC_BYTES,
        LINUX_SENDMSG => LINUX_SYSCALL_REQ_BYTES + args[1] as usize,
        LINUX_SETSOCKOPT if args[4] <= SOCKOPT_MAX as u64 =>
            LINUX_SYSCALL_REQ_BYTES + args[4] as usize,
        /* poll: the caller's whole array rides behind the header. An nfds
         * above the cap is the kernel's first-trap EINVAL; this side keeps
         * the arithmetic total by expecting the plain header for it (the
         * arm then refuses the shape EINVAL rather than reading bytes it
         * did not expect). */
        LINUX_POLL if args[1] <= LINUX_POLL_MAX_FDS as u64 =>
            LINUX_SYSCALL_REQ_BYTES + args[1] as usize * LINUX_POLLFD_BYTES,
        LINUX_EPOLL_CTL if args[1] == EPOLL_CTL_ADD || args[1] == EPOLL_CTL_MOD =>
            LINUX_SYSCALL_REQ_BYTES + LINUX_EPOLL_EVENT_BYTES,
        LINUX_EPOLL_PWAIT if args[4] != 0 && args[5] == SIGSET_BYTES =>
            LINUX_SYSCALL_REQ_BYTES + SIGSET_BYTES as usize,
        LINUX_RT_SIGACTION if args[1] != 0 => LINUX_SYSCALL_REQ_BYTES + SIGACT_BYTES,
        LINUX_RT_SIGPROCMASK if args[1] != 0 => LINUX_SYSCALL_REQ_BYTES + SIGSET_BYTES as usize,
        LINUX_RT_SIGQUEUEINFO if args[2] != 0 =>
            LINUX_SYSCALL_REQ_BYTES + SIGINFO_BYTES,
        LINUX_RT_TGSIGQUEUEINFO if args[3] != 0 =>
            LINUX_SYSCALL_REQ_BYTES + SIGINFO_BYTES,
        _ => LINUX_SYSCALL_REQ_BYTES,
    }
}

/// The message-length RANGE one request may arrive with (step 4): the
/// fixed numbers keep their one length (expected_req_len, still the
/// kernel plan's twin); the path numbers carry a string's own length
/// behind the header — 1 byte (the empty string's NUL) up to the cap
/// (both caps for rename) — mirroring the kernel's path plan bounds.
/// A length outside the range is the malformed arm (num=0 → -EPROTO),
/// so an attach that drifted from the plan is loud at BOTH ends.
fn expected_req_range(num: u64, args: &[u64; 6]) -> (usize, usize) {
    const H: usize = LINUX_SYSCALL_REQ_BYTES;
    match num {
        LINUX_OPEN | LINUX_OPENAT | LINUX_STAT | LINUX_LSTAT | LINUX_UNLINK |
        LINUX_MKDIR | LINUX_RMDIR | LINUX_UNLINKAT | LINUX_ACCESS
        | LINUX_READLINK | LINUX_EXECVE | LINUX_NEWFSTATAT | LINUX_READLINKAT
        | LINUX_CHMOD | LINUX_UTIMENSAT =>
            (H + 1, H + LINUX_PATH_CAP + 1),
        LINUX_RENAME | LINUX_LINK => (H + 2, H + RECV_ATTACH_CAP),
        _ => (expected_req_len(num, args), expected_req_len(num, args)),
    }
}

/// The per-number bound over a REPLY payload (the twin of the kernel's
/// reply-plan stages): the sig class owes exactly its struct's size
/// when an out-pointer was passed, stat owes exactly the compact Stat,
/// read owes at most its own count (count-truth: the payload IS the
/// byte count, so `ret == len` is the deliver's shape rule), getdents64
/// owes at most the name-list cap. A payload the bound refuses never
/// crosses (service answers num=0 → -EPROTO) — the deliver's staged-len
/// check is the same rule on the other end; neither is load-bearing
/// alone.
fn payload_bound(num: u64, args: &[u64; 6], len: usize) -> bool {
    match num {
        LINUX_RT_SIGACTION => args[2] != 0 && len == SIGACT_BYTES,
        LINUX_RT_SIGPROCMASK => args[2] != 0 && len == SIGSET_BYTES as usize,
        /* An install with no old-stack pointer is the other Linux shape:
         * Go's runtime calls sigaltstack(&new, nil) after its query. The
         * arm already answers it with STATUS_OK; the length gate must not
         * turn that legal no-out-pointer call into EINVAL. */
        LINUX_SIGALTSTACK => if args[1] == 0 { len == 0 }
                             else { len == STACK_T_BYTES },
        LINUX_STAT | LINUX_LSTAT | LINUX_FSTAT =>
            args[1] != 0 && len == STAT_PAYLOAD_BYTES,
        /* M2: newfstatat's statbuf is args[2], its path rides the payload. */
        LINUX_NEWFSTATAT => args[2] != 0 && len == STAT_PAYLOAD_BYTES,
        /* ioctl's reply shapes: TCGETS writes one termios and TIOCGWINSZ
         * writes one eight-byte winsize, both through a non-NULL args[2]. */
        LINUX_IOCTL => args[2] != 0 &&
            ((args[1] == LINUX_TCGETS && len == LINUX_TERMIOS_BYTES) ||
             (args[1] == LINUX_TIOCGWINSZ && len == LINUX_WINSIZE_BYTES)),
        /* readv's count rides in args[3] (unused by its own three
         * arguments — the kernel stamps the clamped iovec length there). */
        LINUX_READV => len <= args[3] as usize && len <= FD_PAYLOAD_CAP,
        /* The string and entropy replies are count-truth: the bytes ARE the
         * return value, and none may exceed the caller's own buffer. */
        LINUX_GETCWD => args[0] != 0 && len >= 1 &&
            len <= args[1] as usize && len <= STR_REPLY_CAP,
        LINUX_GETGROUPS => if args[0] == 0 { len == 0 } else { len == 4 },
        LINUX_READLINK => args[1] != 0 && len <= args[2] as usize &&
            len <= STR_REPLY_CAP,
        LINUX_READLINKAT => args[2] != 0 && args[3] != 0 &&
            len <= args[3] as usize && len <= STR_REPLY_CAP,
        LINUX_SCHED_GETAFFINITY => args[2] != 0 && len == AFFINITY_BYTES,
        LINUX_PRLIMIT64 => if args[3] == 0 { len == 0 }
                           else { len == RLIMIT_BYTES },
        LINUX_GETRANDOM => args[0] != 0 && len <= args[1] as usize &&
            len <= STR_REPLY_CAP,
        LINUX_READ => args[1] != 0 && len <= args[2] as usize
            && len <= FD_PAYLOAD_CAP,
        LINUX_GETDENTS64 => args[1] != 0 && len <= DENTS_PAYLOAD_CAP,
        LINUX_CLOCK_GETTIME => args[1] != 0 && len == TIMESPEC_BYTES,
        LINUX_UNAME => args[0] != 0 && len == LINUX_UTSNAME_BYTES,
        LINUX_GETTIMEOFDAY => if args[0] == 0 { len == 0 }
                              else { len == LINUX_TIMEVAL_BYTES },
        LINUX_PIPE | LINUX_PIPE2 => args[0] != 0 && len == LINUX_PIPE_FD_BYTES,
        LINUX_SOCKETPAIR => args[3] != 0 && len == LINUX_PIPE_FD_BYTES,
        LINUX_WAIT4 => len == 0 || (args[1] != 0 && len == 4),
        LINUX_WAITID => args[2] != 0 && len == LINUX_SIGINFO_BYTES,
        /* M1: accept's reply is the fixed 20-byte address trailer when
         * the caller asked for an address; recvfrom's is its data plus
         * that trailer, and the data count is the return value (the
         * kernel's shape rule checks ret == len - 20). */
        LINUX_ACCEPT => args[1] != 0 && args[2] != 0 &&
            len == LINUX_NET_ADDR_BYTES,
        LINUX_RECVFROM => args[1] != 0 && args[2] != 0 &&
            len >= LINUX_NET_ADDR_BYTES &&
            len - LINUX_NET_ADDR_BYTES <=
                (args[2] as usize).min(NET_RECV_MAX),
        /* poll: the full array comes back so the kernel can rewrite the
         * caller's revents in place; a partial array would leave the tail
         * carrying pre-call garbage. */
        LINUX_POLL => args[1] != 0 && args[1] <= LINUX_POLL_MAX_FDS as u64
            && len == args[1] as usize * LINUX_POLLFD_BYTES,
        LINUX_EPOLL_PWAIT => args[1] != 0 && len % LINUX_EPOLL_EVENT_BYTES == 0
            && len / LINUX_EPOLL_EVENT_BYTES <= LINUX_EPOLL_MAX_EVENTS
            && len / LINUX_EPOLL_EVENT_BYTES <= args[2] as usize,
        LINUX_NANOSLEEP | LINUX_CLOCK_NANOSLEEP => len == 0,
        LINUX_SETSOCKOPT => len == 0,
        LINUX_SENDMSG => len == 0,
        LINUX_RECVMSG => len <= args[1] as usize && len <= FD_PAYLOAD_CAP,
        LINUX_GETSOCKNAME => if args[1] == 0 { len == 4 }
            else { len >= 4 && len - 4 <= args[5] as usize },
        LINUX_GETSOCKOPT => if args[3] == 0 { len == 4 }
            else { len >= 4 && len - 4 <= args[5] as usize },
        _ => false,
    }
}

/// Scan one epoll instance's members and pack ready events into out.
/// Readiness comes from each member's kind: an eventfd's counter (EPOLLIN)
/// and write side (EPOLLOUT), the console's buffered input, a SocketOps
/// socket's poll word, a VFS descriptor's poll word (pipes, unix socketpairs,
/// PTYs, character devices), and a nested epoll instance when its own scan
/// finds a ready event. Each registration carries the caller's event mask
/// and data word. Returns the number of records written.
fn epoll_scan<F>(fds: &[FdSlot], epfd: u64, maxev: usize,
                 out: &mut [u8; LINUX_EPOLL_PAYLOAD_BYTES],
                 net: &mut Option<&mut Box<dyn SocketOps>>,
                 console: &CharNode,
                 file_revents: &mut F) -> usize
where F: FnMut(u32, u16) -> Option<u16>
{
    let mut seen = 0u64;
    epoll_scan_depth(fds, epfd, maxev, out, net, console, file_revents,
                     0, &mut seen)
}

/// The recursive half: `seen` marks the epoll instances on this scan path so
/// a two-epoll registration cycle cannot recurse forever, and `depth` caps
/// nesting at four levels. A nested epoll member is ready for EPOLLIN when
/// its own scan finds a ready event; an epoll descriptor is always writable.
#[allow(clippy::too_many_arguments)]
fn epoll_scan_depth<F>(fds: &[FdSlot], epfd: u64, maxev: usize,
                       out: &mut [u8; LINUX_EPOLL_PAYLOAD_BYTES],
                       net: &mut Option<&mut Box<dyn SocketOps>>,
                       console: &CharNode,
                       file_revents: &mut F, depth: u32,
                       seen: &mut u64) -> usize
where F: FnMut(u32, u16) -> Option<u16>
{
    let ep = match fd_slot(fds, epfd) {
        Some(s) if s.kind == FD_KIND_EPOLL => *s,
        _ => return 0,
    };
    let bit = if (epfd as usize) < LINUX_MAX_FDS { 1u64 << epfd } else { 0 };
    if *seen & bit != 0 {
        return 0;
    }
    *seen |= bit;
    let mut n = 0usize;
    for j in 0..LINUX_MAX_FDS {
        if n >= maxev {
            break;
        }
        if ep.members & (1u16 << j) == 0 {
            continue;
        }
        let target = match fds.get(j) {
            Some(s) if s.used => s,
            _ => continue,
        };
        let want = ep.reg_events[j];
        let ready: u32 = match target.kind {
            FD_KIND_EVENTFD => {
                let mut r = 0u32;
                if target.ev_count > 0 && want & EPOLLIN != 0 { r |= EPOLLIN; }
                if want & EPOLLOUT != 0 { r |= EPOLLOUT; }
                r
            }
            FD_KIND_CONSOLE => {
                let mut r = 0u32;
                if want & EPOLLIN != 0 && console.read_ready() { r |= EPOLLIN; }
                if want & EPOLLOUT != 0 { r |= EPOLLOUT; }
                r
            }
            FD_KIND_SOCKET => match net.as_deref_mut() {
                Some(net) => match net.poll(target.vfs_fd) {
                    Ok(ev) => {
                        let mut r = 0u32;
                        if want & EPOLLIN != 0 && ev & 0x1 != 0 { r |= EPOLLIN; }
                        if want & EPOLLOUT != 0 && ev & 0x4 != 0 { r |= EPOLLOUT; }
                        r
                    }
                    Err(_) => EPOLLERR,
                },
                None => 0,
            },
            FD_KIND_EPOLL => {
                let mut r = 0u32;
                if want & EPOLLOUT != 0 { r |= EPOLLOUT; }
                if want & EPOLLIN != 0 && depth < 4 {
                    let mut inner = [0u8; LINUX_EPOLL_PAYLOAD_BYTES];
                    if epoll_scan_depth(fds, j as u64, 1, &mut inner, net,
                                        console, file_revents, depth + 1,
                                        seen) > 0 {
                        r |= EPOLLIN;
                    }
                }
                r
            }
            _ => match file_revents(target.vfs_fd, want as u16) {
                Some(ev) => {
                    let mut r = 0u32;
                    if want & EPOLLIN != 0 && ev & 0x1 != 0 { r |= EPOLLIN; }
                    if want & EPOLLOUT != 0 && ev & 0x4 != 0 { r |= EPOLLOUT; }
                    if ev & 0x8 != 0 { r |= EPOLLERR; }
                    if ev & 0x10 != 0 { r |= EPOLLHUP; }
                    r
                }
                None => 0,
            },
        };
        if ready != 0 {
            let off = n * LINUX_EPOLL_EVENT_BYTES;
            out[off..off + 4].copy_from_slice(&ready.to_le_bytes());
            out[off + 4..off + 12].copy_from_slice(&ep.reg_data[j].to_le_bytes());
            n += 1;
        }
    }
    *seen &= !bit;
    n
}

/// The event substrate's four measured numbers (TG-0) — pure over the
/// task's fd table, the way answer() is pure over the signal state. The
/// shape is Go's netpoll startup exactly: epoll_create1(EPOLL_CLOEXEC),
/// eventfd2(0, EFD_CLOEXEC|EFD_NONBLOCK), epoll_ctl(epfd, ADD, efd), then
/// epoll_pwait. Increment 52 gives eventfd a real counter and read/write,
/// and epoll_pwait a real event source: a ready event returns its records,
/// timeout 0 answers 0, and a blocking wait (timeout -1 or ms) parks as
/// Answer::EpollWait re-scanned by service until readiness or deadline.
fn answer_event<F>(num: u64, args: &[u64; 6], fds: &mut [FdSlot],
                   payload: &[u8], now_ns: u64, sig: &mut SigState,
                   net: &mut Option<&mut Box<dyn SocketOps>>,
                   console: &CharNode,
                   is_pollable: &mut dyn FnMut(u32) -> bool,
                   file_revents: &mut F) -> Answer
where F: FnMut(u32, u16) -> Option<u16> {
    fn slot(fds: &[FdSlot], fd: u64) -> Result<FdSlot, i32> {
        fd_slot(fds, fd).copied().ok_or(E_BADF)
    }
    match num {
        LINUX_EPOLL_CREATE1 => {
            if args[0] & !EPOLL_CLOEXEC != 0 {
                Answer::Reply(0, E_INVAL) /* Linux's own unknown-flag answer */
            } else {
                match alloc_fd(fds, FD_KIND_EPOLL, 0,
                               (args[0] as u32) & LO_CLOEXEC) {
                    Ok(fd) => Answer::Reply(fd, STATUS_OK),
                    Err(x) => Answer::Reply(0, x),
                }
            }
        }
        LINUX_EVENTFD2 => {
            if args[1] & !(EFD_CLOEXEC | EFD_NONBLOCK) != 0 {
                Answer::Reply(0, E_INVAL)
            } else {
                match alloc_fd(fds, FD_KIND_EVENTFD, 0, args[1] as u32) {
                    Ok(fd) => {
                        fds[fd as usize].ev_count = args[0] as u32 as u64;
                        Answer::Reply(fd, STATUS_OK)
                    }
                    Err(x) => Answer::Reply(0, x),
                }
            }
        }
        LINUX_EPOLL_CTL => {
            let ep = match slot(fds, args[0]) {
                Ok(s) => s,
                Err(x) => return Answer::Reply(0, x),
            };
            if ep.kind != FD_KIND_EPOLL {
                return Answer::Reply(0, E_INVAL); /* not an epoll instance */
            }
            if args[2] >= LINUX_MAX_FDS as u64 {
                return Answer::Reply(0, E_BADF);
            }
            if args[2] == args[0] {
                return Answer::Reply(0, E_INVAL); /* an epoll cannot watch itself */
            }
            let target = match slot(fds, args[2]) {
                Ok(s) => s,
                Err(x) => return Answer::Reply(0, x),
            };
            let bit = 1u16 << (args[2] as u16);
            let member = ep.members & bit != 0;
            let watchable = match target.kind {
                FD_KIND_EVENTFD | FD_KIND_EPOLL | FD_KIND_SOCKET
                | FD_KIND_CONSOLE => true,
                FD_KIND_FILE => is_pollable(target.vfs_fd),
                _ => false,
            };
            let (ev, data) = if args[1] == EPOLL_CTL_ADD
                               || args[1] == EPOLL_CTL_MOD {
                if payload.len() != LINUX_EPOLL_EVENT_BYTES {
                    return Answer::Reply(0, E_INVAL);
                }
                (u32::from_le_bytes([payload[0], payload[1], payload[2], payload[3]]),
                 read_u64(payload, 4))
            } else {
                (0u32, 0u64)
            };
            let ti = args[2] as usize;
            match args[1] {
                EPOLL_CTL_ADD => {
                    if member {
                        Answer::Reply(0, cap_of(Errno::EExist))
                    } else if watchable {
                        fds[args[0] as usize].members |= bit;
                        fds[args[0] as usize].reg_events[ti] = ev;
                        fds[args[0] as usize].reg_data[ti] = data;
                        Answer::Reply(0, STATUS_OK)
                    } else {
                        /* A regular file (the census's EPERM line: fd 4
                         * there is the copy's file) — Linux's own answer. */
                        Answer::Reply(0, E_PERM)
                    }
                }
                EPOLL_CTL_DEL => {
                    if member {
                        fds[args[0] as usize].members &= !bit;
                        fds[args[0] as usize].reg_events[ti] = 0;
                        fds[args[0] as usize].reg_data[ti] = 0;
                        Answer::Reply(0, STATUS_OK)
                    } else {
                        Answer::Reply(0, cap_of(Errno::ENoent))
                    }
                }
                EPOLL_CTL_MOD => {
                    if !member {
                        Answer::Reply(0, cap_of(Errno::ENoent))
                    } else if watchable {
                        fds[args[0] as usize].reg_events[ti] = ev;
                        fds[args[0] as usize].reg_data[ti] = data;
                        Answer::Reply(0, STATUS_OK)
                    } else {
                        Answer::Reply(0, E_PERM)
                    }
                }
                _ => Answer::Reply(0, E_INVAL),
            }
        }
        LINUX_EPOLL_PWAIT => {
            let ep = match slot(fds, args[0]) {
                Ok(s) => s,
                Err(x) => return Answer::Reply(0, x),
            };
            if ep.kind != FD_KIND_EPOLL {
                Answer::Reply(0, E_INVAL)
            } else if args[2] == 0 || args[2] > i32::MAX as u64 {
                Answer::Reply(0, E_INVAL) /* maxevents must be positive */
            } else {
                /* NULL sigmask: the ordinary wait. Non-NULL sigmask: Linux
                 * copies the 8-byte set in, refuses a foreign sigsetsize
                 * EINVAL, replaces the mask for the duration of the wait and
                 * restores the pre-call mask on every return. */
                let mut old_sigmask: Option<u64> = None;
                if args[4] != 0 {
                    if args[5] != SIGSET_BYTES {
                        return Answer::Reply(0, E_INVAL);
                    }
                    if payload.len() < SIGSET_BYTES as usize {
                        return Answer::Reply(0, E_NOSYS);
                    }
                    let new_mask = read_u64(payload, 0);
                    let (verdict, kill_sig) = reveal_verdict(sig, new_mask);
                    match verdict {
                        1 => return Answer::SignalKill(kill_sig),
                        2 => return Answer::Reply(0, E_NOSYS),
                        _ => {}
                    }
                    sig_discard_ignored_revealed(sig, new_mask);
                    old_sigmask = Some(sig.mask);
                    sig.mask = new_mask;
                }
                let maxev = core::cmp::min(args[2] as usize,
                                           LINUX_EPOLL_MAX_EVENTS);
                let mut out = [0u8; LINUX_EPOLL_PAYLOAD_BYTES];
                let ready = epoll_scan(fds, args[0], maxev, &mut out,
                                       net, console, file_revents);
                let timeout_ms = args[3] as i32;
                if ready > 0 || timeout_ms == 0 {
                    if let Some(old) = old_sigmask {
                        sig.mask = old;
                    }
                    let n = ready * LINUX_EPOLL_EVENT_BYTES;
                    let mut b = [0u8; FD_PAYLOAD_CAP];
                    b[..n].copy_from_slice(&out[..n]);
                    Answer::ReplyBytes(ready as u64, n, b)
                } else {
                    Answer::EpollWait(args[0], maxev,
                                      poll_deadline(now_ns, timeout_ms),
                                      old_sigmask)
                }
            }
        }
        _ => Answer::Reply(0, E_NOSYS),
    }
}

/// E7 step 4 (the file class): the thirteen arms, each a TRANSLATION
/// over the VFS — flag words into vfs flags, vfs errnos into CAP codes
/// (cap_of), vfs results into the reply's own shape. `fds` is the
/// caller's local copy of the task's table, written back by service
/// like brk's ledger; `vt` is this task's VFS task. The console kind
/// keeps its rule: write performs on the handle (service's own arm);
/// read drains whatever the entry loop has already pushed into the
/// console, and answers EAGAIN when the buffer is empty. Waiting for
/// input is still the named input-class remainder (§10.13): this arm
/// never fabricates readiness or holds the sidecar's single service
/// thread on a future byte.
/// nanosleep/clock_nanosleep: parse the kernel-attached timespec and turn
/// it into an immediate success or an absolute deadline in the kernel's
/// monotonic now_ns base. Relative sleeps always park; absolute sleeps
/// compare against the same base (CLOCK_REALTIME adds the pinned epoch).
/// Unknown clock ids, unknown flags, negative seconds or nsec >= 1e9 are
/// EINVAL. A signal interrupt returns EINTR without filling `rem`.
fn sleep_answer(num: u64, args: &[u64; 6], payload: &[u8],
                now_ns: u64) -> Answer {
    if payload.len() < TIMESPEC_BYTES {
        return Answer::Reply(0, E_INVAL);
    }
    let sec = read_u64(payload, 0);
    let nsec = read_u64(payload, 8);
    if sec > i64::MAX as u64 || nsec >= 1_000_000_000 {
        return Answer::Reply(0, E_INVAL);
    }
    let dur = match sec.checked_mul(1_000_000_000)
                  .and_then(|v| v.checked_add(nsec)) {
        Some(v) => v,
        None => return Answer::Reply(0, E_INVAL),
    };
    let mut deadline: Option<u64> = None;
    if num == LINUX_CLOCK_NANOSLEEP {
        let clk = args[0];
        let flags = args[1];
        if clk != 0 && clk != 1 {
            return Answer::Reply(0, E_INVAL);
        }
        if flags & !LINUX_TIMER_ABSTIME != 0 {
            return Answer::Reply(0, E_INVAL);
        }
        if flags & LINUX_TIMER_ABSTIME != 0 {
            let now_clk = if clk == 0 {
                GATE_EPOCH_SECS.saturating_mul(1_000_000_000)
                    .saturating_add(now_ns)
            } else {
                now_ns
            };
            if dur <= now_clk {
                return Answer::Reply(0, STATUS_OK);
            }
            deadline = Some(now_ns.saturating_add(dur - now_clk));
        } else if dur != 0 {
            deadline = Some(now_ns.saturating_add(dur));
        }
    } else if dur != 0 {
        deadline = Some(now_ns.saturating_add(dur));
    }
    match deadline {
        Some(d) => Answer::SleepWait(d),
        None => Answer::Reply(0, STATUS_OK),
    }
}

fn answer_file<K: Kernel, A: BufferAlloc>(
    num: u64,
    args: &[u64; 6],
    fds: &mut [FdSlot],
    vt: u32,
    vfs: &mut Vfs<K, A>,
    net: &mut Option<&mut Box<dyn SocketOps>>,
    payload: &[u8],
    sig: &mut SigState,
    console: &CharNode,
    now_ns: u64,  /* increment 24: the monotonic clock a poll deadline
                   * is measured from (the KERNEL's SYS_SLS_NOW_NS; a fake
                   * kernel's 0 simply never expires a finite wait) */
    gate: bool,   /* increment 21: this is the gate profile's first user */
    umask: u16,   /* the task's Linux umask, applied to creation modes */
) -> Answer {
    /* The descriptor each fd-numbered arm looks up once: EBADF by the
     * slot rule (guard M4's twin over the new table shape). The COPY
     * matters — FdSlot is Copy, so an arm that flips a flag bit after
     * the lookup (F_SETFD) mutates the table without a borrow of it
     * still live. */
    fn slot_of(fds: &[FdSlot], fd: u64) -> Result<FdSlot, i32> {
        fd_slot(fds, fd).copied().ok_or(E_BADF)
    }
    match num {
        /* poll (7, LSC_FD — E7 increment 24, the waiting half): the
         * KERNEL copied the caller's pollfd array in (linux_fd_write_plan)
         * and will copy the rewritten array back into the same span. This
         * side decides readiness: the task's fd table names each
         * descriptor, the console's own read_ready() answers its slots,
         * and the VFS answers a file-backed slot with its POLLIN/POLLOUT/
         * POLLNVAL word. A ready descriptor or a zero timeout answers at
         * once; otherwise Answer::PollWait parks the array until service()
         * sees readiness or the deadline passes. Only revents is written —
         * the caller's events mask is never changed, and a negative fd is
         * ignored with revents 0 (POSIX's own rule). */
        /* Increment 46: sendmsg/recvmsg's one-iovec shape over either a
         * VFS Unix socketpair (FD_KIND_FILE) or a SocketOps TCP socket. */
        LINUX_SENDMSG => match slot_of(fds, args[0]) {
            Ok(s) => {
                let len = args[1] as usize;
                if len != payload.len() {
                    return Answer::Reply(0, E_INVAL);
                }
                if len == 0 {
                    return Answer::Reply(0, STATUS_OK);
                }
                match s.kind {
                    FD_KIND_SOCKET => match net.as_deref_mut() {
                        Some(net) => match net.send(s.vfs_fd, payload) {
                            Ok(n) => Answer::Reply(n as u64, STATUS_OK),
                            Err(e) => Answer::Reply(0, net_status(e)),
                        },
                        None => Answer::Reply(0, E_NOSYS),
                    },
                    FD_KIND_FILE => match vfs.write(vt, s.vfs_fd, payload) {
                        Ok(n) => Answer::Reply(n as u64, STATUS_OK),
                        Err(e) => Answer::Reply(0, cap_of(e)),
                    },
                    _ => Answer::Reply(0, E_NOTSOCK),
                }
            }
            Err(x) => Answer::Reply(0, x),
        },
        LINUX_RECVMSG => match slot_of(fds, args[0]) {
            Ok(s) => {
                let cap = (args[1] as usize).min(FD_PAYLOAD_CAP);
                if cap == 0 {
                    return Answer::Reply(0, STATUS_OK);
                }
                let mut b = [0u8; FD_PAYLOAD_CAP];
                match s.kind {
                    FD_KIND_SOCKET => match net.as_deref_mut() {
                        Some(net) => match net.recv(s.vfs_fd, &mut b[..cap]) {
                            Ok(n) => Answer::ReplyBytes(n as u64, n, b),
                            Err(e) => Answer::Reply(0, net_status(e)),
                        },
                        None => Answer::Reply(0, E_NOSYS),
                    },
                    FD_KIND_FILE => match vfs.read(vt, s.vfs_fd, &mut b[..cap]) {
                        Ok(n) => Answer::ReplyBytes(n as u64, n, b),
                        Err(e) => Answer::Reply(0, cap_of(e)),
                    },
                    _ => Answer::Reply(0, E_NOTSOCK),
                }
            }
            Err(x) => Answer::Reply(0, x),
        },
        LINUX_SETSOCKOPT => match slot_of(fds, args[0]) {
            Ok(s) => {
                if payload.len() != args[4] as usize {
                    return Answer::Reply(0, E_INVAL);
                }
                let level = args[1] as u32;
                let optname = args[2] as u32;
                match s.kind {
                    FD_KIND_SOCKET => match net.as_deref_mut() {
                        Some(net) => match net.setsockopt(s.vfs_fd, level,
                                                         optname, payload) {
                            Ok(()) => Answer::Reply(0, STATUS_OK),
                            Err(e) => Answer::Reply(0, net_status(e)),
                        },
                        None => Answer::Reply(0, E_NOSYS),
                    },
                    FD_KIND_FILE => match vfs.setsockopt(vt, s.vfs_fd, level,
                                                         optname, payload) {
                        Ok(()) => Answer::Reply(0, STATUS_OK),
                        Err(e) => Answer::Reply(0, cap_of(e)),
                    },
                    _ => Answer::Reply(0, E_NOTSOCK),
                }
            }
            Err(x) => Answer::Reply(0, x),
        },
        LINUX_GETSOCKOPT => match slot_of(fds, args[0]) {
            Ok(s) => {
                let cap = (args[5] as usize).min(SOCKOPT_MAX);
                let mut b = [0u8; FD_PAYLOAD_CAP];
                let level = args[1] as u32;
                let optname = args[2] as u32;
                let actual = match s.kind {
                    FD_KIND_SOCKET => match net.as_deref_mut() {
                        Some(net) => match net.getsockopt(s.vfs_fd, level,
                                                          optname, &mut b[..cap]) {
                            Ok(n) => n,
                            Err(e) => return Answer::Reply(0, net_status(e)),
                        },
                        None => return Answer::Reply(0, E_NOSYS),
                    },
                    FD_KIND_FILE => match vfs.getsockopt(vt, s.vfs_fd, level,
                                                         optname, &mut b[..cap]) {
                        Ok(n) => n,
                        Err(e) => return Answer::Reply(0, cap_of(e)),
                    },
                    _ => return Answer::Reply(0, E_NOTSOCK),
                };
                let dlen = if args[3] == 0 { 0 } else { actual.min(cap) };
                b[dlen..dlen + 4].copy_from_slice(&(actual as u32).to_le_bytes());
                Answer::ReplyBytes(0, dlen + 4, b)
            }
            Err(x) => Answer::Reply(0, x),
        },
        LINUX_GETSOCKNAME => match slot_of(fds, args[0]) {
            Ok(s) => {
                let cap = (args[5] as usize).min(SOCKADDR_MAX);
                let mut raw = [0u8; SOCKADDR_MAX];
                let actual: usize;
                match s.kind {
                    FD_KIND_SOCKET => match net.as_deref_mut() {
                        Some(net) => {
                            let (ip, port) = net.local_addr(s.vfs_fd)
                                .unwrap_or((0, 0));
                            raw[0..2].copy_from_slice(&AF_INET.to_le_bytes());
                            raw[2..4].copy_from_slice(&port.to_be_bytes());
                            raw[4..8].copy_from_slice(&ip.to_be_bytes());
                            actual = LINUX_SOCKADDR_IN_BYTES;
                        }
                        None => return Answer::Reply(0, E_NOSYS),
                    },
                    FD_KIND_FILE => match vfs.getsockname(vt, s.vfs_fd) {
                        Ok(v) => {
                            actual = v.len().min(SOCKADDR_MAX);
                            raw[..actual].copy_from_slice(&v[..actual]);
                        }
                        Err(e) => return Answer::Reply(0, cap_of(e)),
                    },
                    _ => return Answer::Reply(0, E_NOTSOCK),
                }
                let dlen = if args[1] == 0 { 0 } else { actual.min(cap) };
                let mut b = [0u8; FD_PAYLOAD_CAP];
                b[..dlen].copy_from_slice(&raw[..dlen]);
                b[dlen..dlen + 4].copy_from_slice(&(actual as u32).to_le_bytes());
                Answer::ReplyBytes(0, dlen + 4, b)
            }
            Err(x) => Answer::Reply(0, x),
        },
        LINUX_POLL => poll_answer(fds, net, console, payload, args, now_ns,
            |vfs_fd, events| {
                let mut pf = [PollFd { fd: vfs_fd, events, revents: 0 }];
                match vfs.poll(vt, &mut pf) {
                    Ok(_) => Some(pf[0].revents),
                    Err(_) => None,
                }
            }),
        /* pipe/pipe2 (22/293, increment 45): the VFS's own pipe pair, mapped
         * into two Linux fd slots. pipe2 accepts only the named flags. */
        LINUX_PIPE | LINUX_PIPE2 => {
            let pflags = if num == LINUX_PIPE2 { args[1] as u32 } else { 0 };
            if pflags & !(LO_CLOEXEC | O_NONBLOCK) != 0 {
                return Answer::Reply(0, E_INVAL);
            }
            match vfs.pipe(vt) {
                Ok((rv, wv)) => {
                    let cf = pflags & (LO_CLOEXEC | O_NONBLOCK);
                    let rfd = match alloc_fd(fds, FD_KIND_FILE, rv, cf) {
                        Ok(f) => f,
                        Err(x) => {
                            let _ = vfs.close(vt, rv);
                            let _ = vfs.close(vt, wv);
                            return Answer::Reply(0, x);
                        }
                    };
                    let wfd = match alloc_fd(fds, FD_KIND_FILE, wv, 1 | cf) {
                        Ok(f) => f,
                        Err(x) => {
                            fds[rfd as usize].used = false;
                            let _ = vfs.close(vt, rv);
                            let _ = vfs.close(vt, wv);
                            return Answer::Reply(0, x);
                        }
                    };
                    let mut b = [0u8; FD_PAYLOAD_CAP];
                    b[0..4].copy_from_slice(&(rfd as u32).to_le_bytes());
                    b[4..8].copy_from_slice(&(wfd as u32).to_le_bytes());
                    Answer::ReplyBytes(0, LINUX_PIPE_FD_BYTES, b)
                }
                Err(e) => Answer::Reply(0, cap_of(e)),
            }
        }
        /* socketpair (53, increment 45): AF_UNIX SOCK_STREAM only, backed by
         * the VFS's connected Unix-socket pair. */
        LINUX_SOCKETPAIR => {
            let ty = args[1] as u32;
            if args[0] != 1 || (ty & 0xf) != 1 || args[2] != 0 {
                return Answer::Reply(0, E_INVAL);
            }
            if ty & !(0xf | LO_CLOEXEC | O_NONBLOCK) != 0 {
                return Answer::Reply(0, E_NOSYS);
            }
            match vfs.unix_socket_pair(vt) {
                Ok((av, bv)) => {
                    let cf = ty & (LO_CLOEXEC | O_NONBLOCK);
                    let afd = match alloc_fd(fds, FD_KIND_FILE, av,
                                             O_RDWR | cf) {
                        Ok(f) => f,
                        Err(x) => {
                            let _ = vfs.close(vt, av);
                            let _ = vfs.close(vt, bv);
                            return Answer::Reply(0, x);
                        }
                    };
                    let bfd = match alloc_fd(fds, FD_KIND_FILE, bv,
                                             O_RDWR | cf) {
                        Ok(f) => f,
                        Err(x) => {
                            fds[afd as usize].used = false;
                            let _ = vfs.close(vt, av);
                            let _ = vfs.close(vt, bv);
                            return Answer::Reply(0, x);
                        }
                    };
                    let mut b = [0u8; FD_PAYLOAD_CAP];
                    b[0..4].copy_from_slice(&(afd as u32).to_le_bytes());
                    b[4..8].copy_from_slice(&(bfd as u32).to_le_bytes());
                    Answer::ReplyBytes(0, LINUX_PIPE_FD_BYTES, b)
                }
                Err(e) => Answer::Reply(0, cap_of(e)),
            }
        }
        /* dup/dup2/dup3 (32/33/292, increment 45): share the VFS backing
         * object; dup2/dup3 place it at the requested Linux slot. */
        LINUX_DUP | LINUX_DUP2 | LINUX_DUP3 => {
            let oldf = args[0];
            let newf = args[1];
            let old = match slot_of(fds, oldf) {
                Ok(s) => s,
                Err(x) => return Answer::Reply(0, x),
            };
            let mut cloexec = false;
            if num == LINUX_DUP3 {
                let dflags = args[2] as u32;
                if dflags & !LO_CLOEXEC != 0 {
                    return Answer::Reply(0, E_INVAL);
                }
                if oldf == newf {
                    return Answer::Reply(0, E_INVAL);
                }
                cloexec = dflags & LO_CLOEXEC != 0;
            }
            let ns = match dup_backing(vfs, vt, &old, cloexec) {
                Ok(s) => s,
                Err(x) => return Answer::Reply(0, x),
            };
            if num == LINUX_DUP {
                match alloc_fd_slot(fds, ns) {
                    Ok(fd) => Answer::Reply(fd, STATUS_OK),
                    Err(x) => {
                        if ns.kind == FD_KIND_FILE {
                            let _ = vfs.close(vt, ns.vfs_fd);
                        }
                        Answer::Reply(0, x)
                    }
                }
            } else {
                if newf >= LINUX_MAX_FDS as u64 {
                    if ns.kind == FD_KIND_FILE {
                        let _ = vfs.close(vt, ns.vfs_fd);
                    }
                    return Answer::Reply(0, E_BADF);
                }
                if oldf == newf {
                    if ns.kind == FD_KIND_FILE {
                        let _ = vfs.close(vt, ns.vfs_fd);
                    }
                    return Answer::Reply(newf, STATUS_OK);
                }
                let ni = newf as usize;
                if fds[ni].used {
                    let prev = fds[ni];
                    if prev.kind == FD_KIND_FILE {
                        if let Err(e) = vfs.close(vt, prev.vfs_fd) {
                            if ns.kind == FD_KIND_FILE {
                                let _ = vfs.close(vt, ns.vfs_fd);
                            }
                            return Answer::Reply(0, cap_of(e));
                        }
                    } else if prev.kind == FD_KIND_SOCKET {
                        if let Some(n) = net.as_deref_mut() {
                            let _ = n.close_socket(prev.vfs_fd);
                        }
                    }
                    for e in fds.iter_mut() {
                        if e.kind == FD_KIND_EPOLL {
                            e.members &= !(1u16 << ni);
                        }
                    }
                }
                fds[ni] = ns;
                Answer::Reply(newf, STATUS_OK)
            }
        }
        /* write (1): the file-class half of increment 5's console write.
         * The bytes arrived behind the request (the kernel's copy-out),
         * the fd table decides the destination, and the VFS's own write
         * returns the count — count-truth, like read in the other
         * direction. A console descriptor keeps the console arm's
         * Answer::Write (service drains it to the console); every other
         * kind falls to the fd table's own refusal. */
        LINUX_WRITE | LINUX_WRITEV => match slot_of(fds, args[0]) {
            Ok(s) if s.kind == FD_KIND_CONSOLE => Answer::Write(
                if num == LINUX_WRITE { args[2] } else { args[3] } as usize),
            Ok(s) if s.kind == FD_KIND_FILE => {
                let i = args[0] as usize;
                let vfd = s.vfs_fd;
                match vfs.write(vt, vfd, payload) {
                    Ok(n) => {
                        #[cfg(feature = "e7_go_gate")]
                        if n > 0 {
                            let got = n.min(payload.len());
                            fds[i].sum =
                                gate_crc32_update(fds[i].sum, &payload[..got]);
                            fds[i].sum_len += n as u64;
                        }
                        Answer::Reply(n as u64, STATUS_OK)
                    }
                    Err(e) => Answer::Reply(0, cap_of(e)),
                }
            }
            /* M1: write on a socket is send — the Linux fd class's one
             * table, a second backing family. */
            Ok(s) if s.kind == FD_KIND_SOCKET => match net.as_deref_mut() {
                Some(n) => match n.send(s.vfs_fd, payload) {
                    Ok(got) => Answer::Reply(got as u64, STATUS_OK),
                    Err(e) => Answer::Reply(0, net_status(e)),
                },
                None => Answer::Reply(0, E_NOSYS),
            },
            /* eventfd write: exactly one LE u64 adds to the counter. */
            Ok(s) if s.kind == FD_KIND_EVENTFD => {
                let _ = s;
                eventfd_write_answer(fds, args[0] as usize,
                                     args[2] as usize, payload)
            }
            Ok(_) => Answer::Reply(0, E_NOSYS),
            Err(x) => Answer::Reply(0, x),
        },
        /* read (0): data crosses back as the reply's PAYLOAD —
         * count-truth, the twin of write's attach (the kernel stages
         * the destination at the first trap and copies only within the
         * clamp; the deliver's rax is the payload's own length). The
         * clamp rides IN the description (args[2]), so header, payload
         * and the count the task sees are one truth. A console fd reads
         * the entry loop's already-buffered input; empty input is EAGAIN
         * (or EOF once the console channel has closed), never a invented
         * zero-byte success. */
        LINUX_READ => match slot_of(fds, args[0]) {
            Ok(s) if s.kind == FD_KIND_CONSOLE =>
                console_read_answer(console, args[2] as usize),
            /* The store view: copied out of the granted region AT THIS
             * MOMENT, so a write that landed after the import is visible and
             * a read past the bundle's extent is not EOF — a one-time copy
             * of the extent could do neither. */
            Ok(s) if s.kind == FD_KIND_STORE =>
                store_read_answer(fds, args[0] as usize, args[2] as usize),
            /* M1: read on a socket is recv; data crosses back as the
             * reply's payload, count-truth like the file arm. */
            /* eventfd read: drains the whole counter as one LE u64; an
             * empty counter answers EAGAIN (v1 never parks an eventfd read). */
            Ok(s) if s.kind == FD_KIND_EVENTFD => {
                let _ = s;
                eventfd_read_answer(fds, args[0] as usize,
                                    args[2] as usize)
            }
            Ok(s) if s.kind == FD_KIND_SOCKET => {
                let want = (args[2] as usize).min(FD_PAYLOAD_CAP);
                if want == 0 {
                    return Answer::ReplyBytes(0, 0, [0u8; FD_PAYLOAD_CAP]);
                }
                match net.as_deref_mut() {
                    Some(n) => {
                        let mut buf = [0u8; FD_PAYLOAD_CAP];
                        match n.recv(s.vfs_fd, &mut buf[..want]) {
                            Ok(got) => Answer::ReplyBytes(got as u64, got, buf),
                            Err(e) => Answer::Reply(0, net_status(e)),
                        }
                    }
                    None => Answer::Reply(0, E_NOSYS),
                }
            }
            Ok(s) if s.kind == FD_KIND_FILE => {
                let want = (args[2] as usize).min(FD_PAYLOAD_CAP);
                /* E7 increment 21: the continuation's evidence. The offset
                 * the VFS is about to hand back IS src_off, and the gate
                 * workload's copy is a sequence of reads from fd 3 — so the
                 * gate tenant logs it, one line per read. The run's proof is
                 * then readable off the serial log without trusting anything
                 * reconstructed: boot 1's lines stop at 0x20000 (the fourth
                 * read is the one the kernel holds at, so it never reaches
                 * this arm), and boot 2's first line is 0x30000 — the
                 * continuation, not a re-run. */
                if gate {
                    if let Some(off) = vfs.offset_of(vt, s.vfs_fd) {
                        gate_read_log(off);
                    }
                }
                let mut buf = [0u8; FD_PAYLOAD_CAP];
                match vfs.read(vt, s.vfs_fd, &mut buf[..want]) {
                    Ok(n) => Answer::ReplyBytes(n as u64, n, buf),
                    Err(e) => {
                        /* A blocking pipe with no data yet parks instead of
                         * failing: BusyBox cat/ash treat -EAGAIN as a fatal
                         * read error. O_NONBLOCK keeps the immediate EAGAIN. */
                        if e == Errno::EAgain && s.flags & LO_NONBLOCK == 0
                            && want > 0 {
                            Answer::FileReadWait(args[0] as usize, want)
                        } else {
                            Answer::Reply(0, cap_of(e))
                        }
                    }
                }
            }
            /* The event substrate records no readable bytes this shim can
             * produce (no event source, no counter state): ENOSYS by name
             * rather than a VFS read through a zero vfs_fd — which would
             * read an unrelated file's fd 0. */
            Ok(_) => Answer::Reply(0, E_NOSYS),
            Err(x) => Answer::Reply(0, x),
        },
        /* open (2): the measured flag contract (§5.6 — qemu -strace on
         * the real candidate): O_RDONLY|O_LARGEFILE|O_CLOEXEC and
         * O_WRONLY|O_CREAT|O_LARGEFILE|O_TRUNC|O_CLOEXEC, mode 0666;
         * O_DIRECTORY selects the dir arm (opendir's shape — the VFS's
         * plain open refuses a directory with EISDIR by design). Every
         * bit outside the measured set is refused by NAME (ENOSYS) —
         * never silently dropped — and the mode rides to the VFS
         * masked by the task's umask (Linux's create rule). */
        LINUX_OPEN | LINUX_OPENAT => {
            /* openat shares open's VFS arm exactly: args[0] is the dirfd
             * (AT_FDCWD only in v1 — any other dirfd is refused by name,
             * never resolved against a guess), so flags are args[2] and
             * mode args[3]. The path payload is identical because the
             * kernel's plan reads openat's pathname from args[1]. */
            let at = num == LINUX_OPENAT;
            /* Linux's dirfd is an `int`, and the u64 that crosses here
             * carries it ZERO-EXTENDED: a caller's `mov edi, -100` leaves
             * the top 32 bits clear, so AT_FDCWD arrives as
             * 0x00000000FFFFFF9C. The comparison is therefore at 32-bit
             * signed width — comparing `args[0] as i64` refused a LEGAL
             * AT_FDCWD, which TG-1's first instrumented gate boot measured
             * (Go's runtime open of the THP hint file, answered ENOSYS). */
            if at && args[0] as u32 as i32 as i64 != LINUX_AT_FDCWD {
                return Answer::Reply(0, E_NOSYS);
            }
            let base = if at { 1 } else { 0 };
            let Some(path) = path_arg(payload, 0) else {
                return Answer::Reply(0, E_NOSYS); /* unterminated: service's
                                                   * range let it through;
                                                   * the NUL rule refuses */
            };
            let flags = args[base + 1] as u32;
            let (vf, cloexec, want_dir) = match translate_open_flags(flags) {
                Ok(t) => t,
                Err(x) => return Answer::Reply(0, x),
            };
            /* O_LARGEFILE (0x8000) is accepted and IGNORED: off_t is
             * 64-bit here, so the bit carries no information — musl
             * ORs it into every open, and refusing it would refuse the
             * candidate's first open by name. */
            /* App-Bundles A1: the imported app's store. The path names the
             * live store view, not a VFS file — no inode is created and no
             * bytes are copied, so every later read sees the store as it is
             * then. O_WRONLY/O_RDWR is EACCES: the grant init sent is
             * READ-only, and this arm must not widen it. */
            if !want_dir && path == crate::app_launch::EXTENT_PATH {
                let (sbase, slen) = store_view();
                if sbase == 0 || slen == 0 {
                    return Answer::Reply(0, E_NOSYS);
                }
                if flags & 0x3 != 0 {
                    return Answer::Reply(0, E_ACCES);
                }
                return match alloc_fd(fds, FD_KIND_STORE, 0, flags) {
                    Ok(li) => Answer::Reply(li, STATUS_OK),
                    Err(x) => Answer::Reply(0, x),
                };
            }
            let opened = if want_dir {
                vfs.open_dir(vt, path)
            } else {
                let mode = (args[base + 2] as u16) & !umask;
                vfs.open(vt, path, vf, mode)
            };
            match opened {
                Ok(vfd) => {
                    if cloexec {
                        vfs.set_cloexec(vt, vfd, true).ok();
                    }
                    match alloc_fd(fds, FD_KIND_FILE, vfd, flags) {
                        Ok(li) => Answer::Reply(li, STATUS_OK),
                        Err(x) => {
                            vfs.close(vt, vfd).ok(); /* mint failed: the
                                                     * VFS fd goes back */
                            Answer::Reply(0, x)
                        }
                    }
                }
                Err(e) => Answer::Reply(0, cap_of(e)),
            }
        }
        /* close (3): the slot is spent on this side, the VFS fd on
         * that side — the descriptor's two halves close together, and
         * double-close is EBADF (the slot says so, as ever). */
        LINUX_CLOSE => {
            let i = args[0] as usize;
            let Some(s) = fds.get(i).filter(|s| s.used) else {
                return Answer::Reply(0, E_BADF);
            };
            if s.kind == FD_KIND_FILE {
                if let Err(e) = vfs.close(vt, s.vfs_fd) {
                    return Answer::Reply(0, cap_of(e));
                }
                /* G1.5 evidence at the destination's own close: the
                 * running CRC-32 covers exactly the bytes this file slot
                 * accepted, so the line names the copied data, not a
                 * re-read or a fixture assertion. Input closes with zero
                 * writes and stays silent. Compile-time gate-profile only:
                 * ordinary Linux file I/O pays no per-write checksum and
                 * its close log is unchanged. */
                #[cfg(feature = "e7_go_gate")]
                if fds[i].sum_len > 0 {
                    gate_copy_sum_log(fds[i].sum_len,
                                      fds[i].sum ^ 0xFFFF_FFFF);
                }
            } else if s.kind == FD_KIND_SOCKET {
                /* M1: the descriptor's two halves close together — the
                 * Linux slot here, the P2 driver's socket on the other
                 * side of SocketOps. */
                if let Some(n) = net.as_deref_mut() {
                    if let Err(e) = n.close_socket(s.vfs_fd) {
                        return Answer::Reply(0, net_status(e));
                    }
                }
            }
            /* An epoll member that closes leaves every set: a later fd
             * number must not inherit a membership it never registered
             * (a stale bit would make ADD answer EEXIST). */
            for s in fds.iter_mut() {
                if s.kind == FD_KIND_EPOLL {
                    s.members &= !(1u16 << i);
                }
            }
            fds[i].used = false;
            Answer::Reply(0, STATUS_OK)
        }
        /* fstat (5, LSC_FD — the Python census's row): stat BY DESCRIPTOR.
         * A console slot has no VFS object, so its metadata is this side's
         * own fact — a character device owned by root, size 0, no mtime.
         * A file slot asks the VFS's fstat (the descriptor's object, so a
         * rename between open and fstat still stats the right inode). Any
         * other kind (socket, epoll, eventfd, store) answers EINVAL rather
         * than inventing a mode Linux would not give it. */
        LINUX_FSTAT => match slot_of(fds, args[0]) {
            Ok(s) => fstat_answer(s, |fd| vfs.fstat(vt, fd)),
            Err(x) => Answer::Reply(0, x),
        },
        /* ioctl (16, LSC_FD — the Python census's row): TWO requests have an
         * answer, TCGETS and TIOCGWINSZ, both on the console. The console has
         * no line discipline (this seam carries no termios state anywhere), so
         * the honest termios is the RAW one: c_cflag = B38400|CS8|CREAD,
         * everything else zero — no ICANON, no ECHO — with c_cc[VMIN] = 1,
         * which is exactly how the console reads. The console also has no
         * fixed geometry, so TIOCGWINSZ answers the zeroed struct winsize a
         * tty reports before any size is set (all four fields 0). Any other
         * request, and any non-console descriptor, answers EINVAL (Linux's
         * ENOTTY has no CAP code in this seam's map; the number is the named
         * divergence). */
        LINUX_IOCTL => match slot_of(fds, args[0]) {
            Ok(s) if s.kind == FD_KIND_CONSOLE => {
                if args[2] == 0 {
                    return Answer::Reply(0, E_INVAL);
                }
                if args[1] == LINUX_TCGETS {
                    Answer::ReplyBytes(0, LINUX_TERMIOS_BYTES, termios_payload())
                } else if args[1] == LINUX_TIOCGWINSZ {
                    Answer::ReplyBytes(0, LINUX_WINSIZE_BYTES,
                                       winsize_payload())
                } else {
                    Answer::Reply(0, E_INVAL)
                }
            }
            Ok(_) => Answer::Reply(0, E_INVAL),
            Err(x) => Answer::Reply(0, x),
        },
        /* readv (19, LSC_FD — the Python census's row): ONE iovec, the shape
         * the kernel stages (iov_base/iov_len, with the clamped length in
         * args[3]). A console slot reads like read does; a non-console slot
         * answers EINVAL rather than pretending a gather. A wait is EAGAIN by
         * name: only read's own park machinery exists here, so parking a
         * readv would wake on a reply with read's number and break the echo. */
        LINUX_READV => match slot_of(fds, args[0]) {
            Ok(s) if s.kind == FD_KIND_CONSOLE => {
                let want = args[3] as usize;
                match console_read_answer(console, want) {
                    Answer::ReadWait(_) => Answer::Reply(0, E_AGAIN),
                    other => other,
                }
            }
            Ok(_) => Answer::Reply(0, E_INVAL),
            Err(x) => Answer::Reply(0, x),
        },
        /* readlink (89, LSC_FD — the Python census's row): this VFS has no
         * symlink objects at all (ramfs's FileType is fifo/char/dir/file), so
         * no path can have a target. The honest answers are therefore the
         * two Linux gives in that world: ENOENT when the path does not exist,
         * EINVAL when it does (the census's own measured shape, "/"). The
         * kernel still plans a reply destination, so a future symlink object
         * needs only this arm. */
        LINUX_READLINK | LINUX_READLINKAT => {
            /* readlinkat (267) shares the arm: the kernel attaches its
             * pathname (args[1]) as the same one-string payload, and the
             * dirfd in args[0] is AT_FDCWD in the served shape. */
            let Some(path) = path_arg(payload, 0) else {
                return Answer::Reply(0, E_NOSYS);
            };
            match vfs.stat(vt, path) {
                Ok(_) => Answer::Reply(0, E_INVAL),
                Err(e) => Answer::Reply(0, cap_of(e)),
            }
        }
        /* stat (4) / lstat (6): one VFS arm, two numbers. This VFS has
         * no symlink follow at all (no symlink objects exist), so
         * stat == lstat IS the truth, not a shortcut — and the reply
         * carries the compact Stat (the kernel serializes musl's
         * layout; this side never sees it). */
        LINUX_STAT | LINUX_LSTAT | LINUX_NEWFSTATAT => {
            /* newfstatat (262) shares stat's arm: the kernel attaches the
             * pathname from args[1], and its statbuf (args[2]) is where
             * the reply lands. There are no symlinks in this VFS, so the
             * follow-flag word changes nothing. */
            let Some(path) = path_arg(payload, 0) else {
                return Answer::Reply(0, E_NOSYS);
            };
            match vfs.stat(vt, path) {
                Ok(st) => {
                    let mut buf = [0u8; FD_PAYLOAD_CAP];
                    buf[..STAT_PAYLOAD_BYTES]
                        .copy_from_slice(&stat_payload(&st));
                    Answer::ReplyBytes(0, STAT_PAYLOAD_BYTES, buf)
                }
                /* The environment console's BusyBox ash looks up a command
                 * with stat() on PATH before execve(); its applets live in
                 * the single multi-call fixture, not in the rootfs, so an
                 * armed shell sees each fixture applet as a zero-byte
                 * executable (the bytes come from the execve fallback). */
                Err(Errno::ENoent)
                    if applet_exec_fallback(path) => {
                    let st = Stat {
                        mode: aerosls_vfs::aerofs::S_IFREG | 0o755,
                        uid: 0,
                        gid: 0,
                        size: 0,
                        mtime: 1,
                        ty: FileType::File,
                    };
                    let mut buf = [0u8; FD_PAYLOAD_CAP];
                    buf[..STAT_PAYLOAD_BYTES]
                        .copy_from_slice(&stat_payload(&st));
                    Answer::ReplyBytes(0, STAT_PAYLOAD_BYTES, buf)
                }
                Err(e) => Answer::Reply(0, cap_of(e)),
            }
        }
        /* lseek (8): whence is Linux's own 0/1/2 — the VFS's SEEK_*
         * constants ARE those numbers, so the word crosses untouched.
         * A console slot is ESPIPE, the number Linux gives. SEEK_HOLE/
         * SEEK_DATA (3/4) are not in the VFS's set and answer EINVAL —
         * the census's two lseeks are both SEEK_CUR. */
        LINUX_LSEEK => match slot_of(fds, args[0]) {
            Ok(s) if s.kind == FD_KIND_FILE => {
                match vfs.lseek(vt, s.vfs_fd, args[1] as i64, args[2] as u32) {
                    Ok(off) => Answer::Reply(off, STATUS_OK),
                    Err(e) => Answer::Reply(0, cap_of(e)),
                }
            }
            /* The store view's offset: SEEK_SET/CUR/END over the region's
             * length, negative results EINVAL as Linux itself answers. */
            Ok(s) if s.kind == FD_KIND_STORE => {
                let (_, slen) = store_view();
                let want = match args[2] {
                    0 => args[1] as i64,
                    1 => (s.off as i64).wrapping_add(args[1] as i64),
                    2 => (slen as i64).wrapping_add(args[1] as i64),
                    _ => return Answer::Reply(0, E_INVAL),
                };
                if want < 0 {
                    Answer::Reply(0, E_INVAL)
                } else {
                    let i = args[0] as usize;
                    if let Some(slot) = fds.get_mut(i) {
                        slot.off = want as u64;
                    }
                    Answer::Reply(want as u64, STATUS_OK)
                }
            }
            Ok(_) => Answer::Reply(0, E_SPIPE),
            Err(x) => Answer::Reply(0, x),
        },
        /* fcntl (72): the four answered commands — F_GETFD/F_SETFD
         * over the slot's own cloexec bit (the VFS's u16 flag word
         * cannot hold O_CLOEXEC; the bit lives HERE, which is the
         * widening the design's flag table demanded), F_GETFL echoing
         * the open flags, F_SETFL mutating only O_NONBLOCK (the one
         * mutable flag this VFS fd can honestly echo; a changed
         * O_APPEND is ENOSYS by name because the VFS mints flags at
         * open and has no setter). Everything else — F_DUPFD
         * included — ENOSYS by name. */
        LINUX_FCNTL => match slot_of(fds, args[0]) {
            Ok(s) => match args[1] {
                F_GETFD => Answer::Reply(
                    if s.flags & LO_CLOEXEC != 0 { 1 } else { 0 },
                    STATUS_OK),
                F_SETFD => {
                    let i = args[0] as usize;
                    if args[2] & !1 != 0 {
                        Answer::Reply(0, E_INVAL) /* FD_CLOEXEC is 0 or 1 */
                    } else {
                        if args[2] & 1 != 0 {
                            fds[i].flags |= LO_CLOEXEC;
                        } else {
                            fds[i].flags &= !LO_CLOEXEC;
                        }
                        Answer::Reply(0, STATUS_OK)
                    }
                }
                F_GETFL => Answer::Reply(
                    (s.flags & !LO_CLOEXEC) as u64, STATUS_OK),
                F_SETFL => {
                    /* Linux ignores the immutable open flags here and
                     * mutates O_APPEND/O_NONBLOCK. This VFS fd has no
                     * append setter, so only O_NONBLOCK may move; the
                     * stored bit is what a later F_GETFL echoes, and
                     * dst/console writes already never park on it. */
                    let req = args[2] as u32;
                    let i = args[0] as usize;
                    if req & !(LO_KNOWN | LO_NONBLOCK) != 0
                        || (req ^ s.flags) & 0x400 != 0
                    {
                        Answer::Reply(0, E_NOSYS)
                    } else {
                        fds[i].flags =
                            (s.flags & !LO_NONBLOCK) | (req & LO_NONBLOCK);
                        Answer::Reply(0, STATUS_OK)
                    }
                }
                F_DUPFD | F_DUPFD_CLOEXEC => {
                    let min = args[2] as usize;
                    if min >= LINUX_MAX_FDS {
                        return Answer::Reply(0, E_INVAL);
                    }
                    let cloexec = args[1] == F_DUPFD_CLOEXEC;
                    let ns = match dup_backing(vfs, vt, &s, cloexec) {
                        Ok(v) => v,
                        Err(x) => return Answer::Reply(0, x),
                    };
                    match fds.iter().enumerate().skip(min)
                        .find(|(_, sl)| !sl.used).map(|(i, _)| i) {
                        Some(i) => {
                            fds[i] = ns;
                            Answer::Reply(i as u64, STATUS_OK)
                        }
                        None => {
                            if ns.kind == FD_KIND_FILE {
                                let _ = vfs.close(vt, ns.vfs_fd);
                            }
                            Answer::Reply(0, E_TABLEFULL)
                        }
                    }
                }
                _ => Answer::Reply(0, E_NOSYS),
            },
            Err(x) => Answer::Reply(0, x),
        },
        /* fsync (74): the VFS's own rule — ramfs answers 0 (the
         * shmem-faithful no-op; there is no device to flush and
         * Linux's tmpfs fsync is a no-op), a device-backed slot answers
         * ENOSYS by name until the block cache has a flush entry point
         * (unreachable from the census's single fsync row, which lands
         * on /tmp). */
        LINUX_FSYNC => match slot_of(fds, args[0]) {
            Ok(s) if s.kind == FD_KIND_FILE => {
                match vfs.fsync(vt, s.vfs_fd) {
                    Ok(()) => Answer::Reply(0, STATUS_OK),
                    Err(e) => Answer::Reply(0, cap_of(e)),
                }
            }
            Ok(_) => Answer::Reply(0, E_SPIPE),
            Err(x) => Answer::Reply(0, x),
        },
        /* ftruncate (77): by fd, through the node's own (fs, ino) — a
         * renamed path truncates the object the descriptor names, as
         * POSIX requires (the VFS's truncate_at, not truncate(path)).
         * The census's shape: ftruncate(fd, 67108864) after the sparse
         * SEEK_CURs — the size lands exactly. */
        LINUX_FTRUNCATE => match slot_of(fds, args[0]) {
            Ok(s) if s.kind == FD_KIND_FILE => {
                match vfs.truncate_at(vt, s.vfs_fd, args[1]) {
                    Ok(()) => Answer::Reply(0, STATUS_OK),
                    Err(e) => Answer::Reply(0, cap_of(e)),
                }
            }
            Ok(_) => Answer::Reply(0, E_SPIPE),
            Err(x) => Answer::Reply(0, x),
        },
        /* rename (82): both paths ride back to back; the split is the
         * FIRST NUL, and each string is validated (NUL within cap,
         * UTF-8) before either is used — the twin of the kernel's
         * two-string attach. The VFS refuses a cross-mount rename and
         * a rename onto a non-empty directory by its own rules (the
         * design's named refusals, delivered through cap_of). */
        LINUX_RENAME => {
            let Some((old, new)) = path_pair(payload) else {
                return Answer::Reply(0, E_NOSYS);
            };
            match vfs.rename(vt, old, new) {
                Ok(()) => Answer::Reply(0, STATUS_OK),
                Err(e) => Answer::Reply(0, cap_of(e)),
            }
        }
        /* mkdir (83): the measured shape is mkdir(dir, 0777) with the
         * EEXIST tolerated by the caller (create_dir_all's own retry) —
         * so EEXIST must cross as 17, which is why the file class
         * brought its own CAP codes (cap.h's (-13) family). */
        LINUX_MKDIR => {
            let Some(path) = path_arg(payload, 0) else {
                return Answer::Reply(0, E_NOSYS);
            };
            let mode = (args[1] as u16) & !umask;
            match vfs.mkdir(vt, path, mode) {
                Ok(()) => Answer::Reply(0, STATUS_OK),
                Err(e) => Answer::Reply(0, cap_of(e)),
            }
        }
        /* unlink (87): the VFS's own rules (a directory is EISDIR, a
         * missing name ENOENT — each crosses under its own number now).
         * The census unlinks three pruned backups, all files. */
        /* access (21): BusyBox rm without -f asks whether the parent
         * directory is writable before it descends. The VFS answers the
         * existence check and refuses W_OK on a read-only filesystem
         * with EROFS, as Linux does — for root too. The guest's only uid
         * is 0, so R_OK and W_OK are otherwise granted, and X_OK needs
         * some execute bit set. Any bit above R_OK|W_OK|X_OK is EINVAL.
         * An armed BusyBox console's /bin/<applet> is a zero-byte PATH
         * marker, so a read/execute check on it succeeds here just as
         * stat answers it in the stat arm (which makes `which` work). */
        LINUX_ACCESS => {
            let Some(path) = path_arg(payload, 0) else {
                return Answer::Reply(0, E_NOSYS);
            };
            let mode = args[1] as u32;
            if mode & !7 != 0 {
                return Answer::Reply(0, E_INVAL);
            }
            match vfs.access(vt, path, mode) {
                Ok(()) => {
                    if mode & 1 == 0 {
                        return Answer::Reply(0, STATUS_OK);
                    }
                    match vfs.stat(vt, path) {
                        Ok(st) if st.mode & 0o111 != 0 => {
                            Answer::Reply(0, STATUS_OK)
                        }
                        Ok(_) => Answer::Reply(0, E_ACCES),
                        Err(e) => Answer::Reply(0, cap_of(e)),
                    }
                }
                Err(Errno::ENoent)
                    if applet_exec_fallback(path) && mode & 2 == 0 =>
                    Answer::Reply(0, STATUS_OK),
                Err(e) => Answer::Reply(0, cap_of(e)),
            }
        }
        /* chmod (90): BusyBox chmod calls chmod(path, mode). The VFS's
         * own chmod keeps the file-type bits and refuses a read-only
         * store with EROFS. */
        LINUX_CHMOD => {
            let Some(path) = path_arg(payload, 0) else {
                return Answer::Reply(0, E_NOSYS);
            };
            match vfs.chmod(vt, path, args[1] as u16) {
                Ok(()) => Answer::Reply(0, STATUS_OK),
                Err(e) => Answer::Reply(0, cap_of(e)),
            }
        }
        /* link (86): BusyBox ln hard link calls link(old, new); the two
         * paths ride back to back like rename. Ramfs answers hard links;
         * a v2 aerofs store has no link count and answers ENOSYS. */
        LINUX_LINK => {
            let Some((old, new)) = path_pair(payload) else {
                return Answer::Reply(0, E_NOSYS);
            };
            match vfs.link(vt, old, new) {
                Ok(()) => Answer::Reply(0, STATUS_OK),
                Err(e) => Answer::Reply(0, cap_of(e)),
            }
        }
        /* utimensat (280): BusyBox touch asks utimensat(AT_FDCWD, path,
         * times, flags). The directory fd must be AT_FDCWD, flags only
         * AT_SYMLINK_NOFOLLOW (a current time is stamped), and the times
         * pointer is not staged: every successful call sets mtime to the
         * monotonic clock in seconds. A missing path is ENOENT so touch
         * takes its open(O_CREAT) path. */
        LINUX_UTIMENSAT => {
            if args[0] as u32 as i32 as i64 != LINUX_AT_FDCWD {
                return Answer::Reply(0, E_NOSYS);
            }
            if args[3] as u32 & !LINUX_AT_SYMLINK_NOFOLLOW != 0 {
                return Answer::Reply(0, E_INVAL);
            }
            let Some(path) = path_arg(payload, 0) else {
                return Answer::Reply(0, E_NOSYS);
            };
            let secs = (now_ns / 1_000_000_000) as u32;
            match vfs.utime(vt, path, secs) {
                Ok(()) => Answer::Reply(0, STATUS_OK),
                Err(e) => Answer::Reply(0, cap_of(e)),
            }
        }
        /* getgroups (115): BusyBox id asks for the supplementary groups.
         * This side's identity model is one uid/gid (0) and one group. */
        LINUX_GETGROUPS => {
            if args[0] == 0 {
                return Answer::Reply(1, STATUS_OK);
            }
            if args[1] == 0 {
                return Answer::Reply(0, E_INVAL);
            }
            let mut b = [0u8; FD_PAYLOAD_CAP];
            b[..4].copy_from_slice(&0u32.to_le_bytes());
            Answer::ReplyBytes(1, 4, b)
        }
        LINUX_UNLINK => {
            let Some(path) = path_arg(payload, 0) else {
                return Answer::Reply(0, E_NOSYS);
            };
            match vfs.unlink(vt, path) {
                Ok(()) => Answer::Reply(0, STATUS_OK),
                Err(e) => Answer::Reply(0, cap_of(e)),
            }
        }
        /* rmdir (84): the VFS's own rule — directories only, only when
         * empty (ENOTDIR / ENOTEMPTY cross under their own numbers). */
        LINUX_RMDIR => {
            let Some(path) = path_arg(payload, 0) else {
                return Answer::Reply(0, E_NOSYS);
            };
            match vfs.rmdir(vt, path) {
                Ok(()) => Answer::Reply(0, STATUS_OK),
                Err(e) => Answer::Reply(0, cap_of(e)),
            }
        }
        /* unlinkat (263): the *at spelling of unlink and rmdir that
         * musl/BusyBox call (rm -r, rm -rf, rmdir). args[0] is the dirfd
         * — AT_FDCWD only in v1, checked at 32-bit signed width like
         * openat, any other dirfd refused by name — args[1] is the
         * pathname (the kernel attaches it) and args[2] is the flag
         * word: AT_REMOVEDIR selects rmdir, 0 selects unlink, any other
         * bit is EINVAL by name. */
        LINUX_UNLINKAT => {
            if args[0] as u32 as i32 as i64 != LINUX_AT_FDCWD {
                return Answer::Reply(0, E_NOSYS);
            }
            let Some(path) = path_arg(payload, 0) else {
                return Answer::Reply(0, E_NOSYS);
            };
            let flags = args[2] as u32;
            if flags & !LINUX_AT_REMOVEDIR != 0 {
                return Answer::Reply(0, E_INVAL);
            }
            let res = if flags & LINUX_AT_REMOVEDIR != 0 {
                vfs.rmdir(vt, path)
            } else {
                vfs.unlink(vt, path)
            };
            match res {
                Ok(()) => Answer::Reply(0, STATUS_OK),
                Err(e) => Answer::Reply(0, cap_of(e)),
            }
        }
        /* getdents64 (217): the sidecar sends the LISTING (names,
         * inodes, types) and the KERNEL packs the linux_dirent64
         * records — d_reclen math stays kernel-side, the sidecar never
         * sees a Linux layout (§5.6's trust boundary). args[5] is the
         * kernel-staged cursor (the syscall's own three arguments leave
         * that word unused): the tail from that entry index onward,
         * capped by the payload bound so one reply cannot run unbounded
         * — a short tail is POSIX-legal, the caller loops, and an empty
         * tail is end-of-directory (0 bytes packed, 0 entries). */
        LINUX_GETDENTS64 => match slot_of(fds, args[0]) {
            Ok(s) if s.kind == FD_KIND_FILE => {
                match vfs.read_dir_at(vt, s.vfs_fd, args[5]) {
                    Ok(ents) => {
                        let mut buf = [0u8; FD_PAYLOAD_CAP];
                        let n = dents_payload(&ents, &mut buf);
                        Answer::ReplyBytes(0, n, buf)
                    }
                    Err(e) => Answer::Reply(0, cap_of(e)),
                }
            }
            Ok(_) => Answer::Reply(0, E_NOTDIR),
            Err(x) => Answer::Reply(0, x),
        },
        /* The Go gate's event substrate (TG-0): four measured numbers,
         * answered pure over the fd table — create the epoll instance and
         * the eventfd, register the eventfd, and answer the zero-timeout
         * probe with 0 events. See answer_event. */
        LINUX_EPOLL_CTL | LINUX_EPOLL_PWAIT | LINUX_EVENTFD2
        | LINUX_EPOLL_CREATE1 => answer_event(num, args, fds, payload, now_ns,
            sig, net, console,
            &mut |vfs_fd| vfs.epoll_pollable(vt, vfs_fd).unwrap_or(false),
            &mut |vfs_fd, events| {
                let mut pf = [PollFd { fd: vfs_fd, events, revents: 0 }];
                match vfs.poll(vt, &mut pf) {
                    Ok(_) => Some(pf[0].revents),
                    Err(_) => None,
                }
            }),
        /* Unreachable: service routes only the numbers above here.
         * ENOSYS keeps the no-silent-success rule total. */
        _ => Answer::Reply(0, E_NOSYS),
    }
}

/// M1 — the socket lookup: a Linux fd resolves to the P2 driver's socket
/// id only when the slot names the Socket kind. A missing slot and a
/// non-socket descriptor both answer EBADF here (the fd table's own
/// refusal; ENOTSOCK is a refinement M1 does not need).
fn socket_id(fds: &[FdSlot], fd: u64) -> Result<u32, i32> {
    match fd_slot(fds, fd) {
        Some(s) if s.kind == FD_KIND_SOCKET => Ok(s.vfs_fd),
        _ => Err(E_BADF),
    }
}

/// Map a NET_ERR_* status onto the CAP code whose kernel-side arm delivers
/// the matching Linux errno. The network family is deliberately not
/// collapsed: EADDRINUSE, ECONNRESET, ENOTCONN, EMSGSIZE and EPIPE each
/// have a distinct CAP twin (kernel/cap.h), so a caller's error path sees
/// the same number Linux would have given it. NET_ERR_INUSE remains EBUSY;
/// it is the service's "socket already in use" shape, not EADDRINUSE.
fn net_status(e: u16) -> i32 {
    match e {
        NET_ERR_INVAL | NET_ERR_PROTO => E_INVAL,
        NET_ERR_ADDRINUSE => E_ADDRINUSE,
        NET_ERR_ADDRNOTAVAIL => E_ADDRNOTAVAIL,
        NET_ERR_CONNRESET => E_CONNRESET,
        NET_ERR_NOTCONN => E_NOTCONN,
        NET_ERR_MSGSIZE => E_MSGSIZE,
        NET_ERR_PIPE => E_PIPE,
        NET_ERR_INUSE => E_CONFLICT,
        NET_ERR_IO => E_REVOKED,
        NET_ERR_NOMEM => E_NOMEM,
        NET_ERR_CAP => E_PERM,
        NET_ERR_WOULDBLOCK => E_AGAIN,
        _ => E_REVOKED,
    }
}

/// Parse the 16 bytes the kernel attached for connect/bind: sin_family is
/// Host order, sin_port and sin_addr are network order. Only AF_INET is
/// served; a shorter span or another family is EINVAL (the kernel already
/// refused a non-16-byte addrlen at the first trap).
fn parse_sockaddr_in(payload: &[u8]) -> Result<(u32, u16), i32> {
    if payload.len() < LINUX_SOCKADDR_IN_BYTES {
        return Err(E_INVAL);
    }
    let family = u16::from_le_bytes([payload[0], payload[1]]);
    if family != AF_INET {
        return Err(E_INVAL);
    }
    let port = u16::from_be_bytes([payload[2], payload[3]]);
    let ip = u32::from_be_bytes([payload[4], payload[5], payload[6], payload[7]]);
    Ok((ip, port))
}

/// M1 — the eight network arms, translated onto SocketOps. The fd table is
/// the caller's local copy (written back by service, like the file class);
/// `net` is the manifest's network client, and its ABSENCE is ENOSYS by
/// name — an environment without a `network` cap cannot pretend to have a
/// network stack. The kernel has already copied out the sockaddr/data the
/// child's address space forced; every semantic decision is here.
fn answer_net(
    net: &mut Option<&mut Box<dyn SocketOps>>,
    num: u64,
    args: &[u64; 6],
    fds: &mut [FdSlot],
    payload: &[u8],
) -> Answer {
    let Some(net) = net.as_deref_mut() else {
        return Answer::Reply(0, E_NOSYS); /* no network cap in the manifest */
    };
    match num {
        /* socket(domain, type, protocol): AF_INET + SOCK_STREAM only, with
         * Linux's own type-flag word (CLOEXEC kept, NONBLOCK kept as the
         * client's own non-waiting behavior). A protocol of 0 or TCP is
         * the same stream. Every other shape is refused EINVAL by name. */
        LINUX_SOCKET => {
            let ty = args[1] as u32;
            if args[0] != AF_INET as u64 || (ty & 0xf) != SOCK_STREAM as u32 {
                return Answer::Reply(0, E_INVAL);
            }
            if args[2] != 0 && args[2] != 6 {
                return Answer::Reply(0, E_INVAL); /* non-TCP protocol */
            }
            if ty & !(0xf | LO_CLOEXEC | O_NONBLOCK) != 0 {
                return Answer::Reply(0, E_NOSYS); /* flag not named */
            }
            match net.socket(SOCK_STREAM) {
                Ok(id) => match alloc_fd(fds, FD_KIND_SOCKET, id,
                                         O_RDWR | (ty & (LO_CLOEXEC | O_NONBLOCK))) {
                    Ok(fd) => Answer::Reply(fd, STATUS_OK),
                    Err(x) => {
                        let _ = net.close_socket(id);
                        Answer::Reply(0, x)
                    }
                },
                Err(e) => Answer::Reply(0, net_status(e)),
            }
        }
        LINUX_CONNECT | LINUX_BIND => {
            let id = match socket_id(fds, args[0]) {
                Ok(id) => id,
                Err(x) => return Answer::Reply(0, x),
            };
            let (ip, port) = match parse_sockaddr_in(payload) {
                Ok(v) => v,
                Err(x) => return Answer::Reply(0, x),
            };
            let r = if num == LINUX_CONNECT {
                net.connect(id, ip, port)
            } else {
                net.bind(id, ip, port)
            };
            match r {
                Ok(()) => Answer::Reply(0, STATUS_OK),
                Err(e) => Answer::Reply(0, net_status(e)),
            }
        }
        LINUX_LISTEN => {
            let id = match socket_id(fds, args[0]) {
                Ok(id) => id,
                Err(x) => return Answer::Reply(0, x),
            };
            /* backlog is a hint this driver does not consume (the same
             * no-op Linux permits); the call still means "start listening". */
            match net.listen(id) {
                Ok(()) => Answer::Reply(0, STATUS_OK),
                Err(e) => Answer::Reply(0, net_status(e)),
            }
        }
        LINUX_ACCEPT => {
            let id = match socket_id(fds, args[0]) {
                Ok(id) => id,
                Err(x) => return Answer::Reply(0, x),
            };
            match net.accept_peer(id) {
                Ok((new_id, rip, rport)) => match alloc_fd(fds, FD_KIND_SOCKET, new_id, O_RDWR) {
                    Ok(fd) => {
                        if args[1] == 0 {
                            /* addr (and therefore addrlen) was NULL: the
                             * kernel staged no payload, so the new fd is
                             * the whole answer. */
                            Answer::Reply(fd, STATUS_OK)
                        } else {
                            let mut b = [0u8; FD_PAYLOAD_CAP];
                            b[0..2].copy_from_slice(&AF_INET.to_le_bytes());
                            b[2..4].copy_from_slice(&rport.to_be_bytes());
                            b[4..8].copy_from_slice(&rip.to_be_bytes());
                            b[16..20].copy_from_slice(
                                &(LINUX_SOCKADDR_IN_BYTES as u32).to_le_bytes());
                            Answer::ReplyBytes(fd, LINUX_NET_ADDR_BYTES, b)
                        }
                    }
                    Err(x) => {
                        let _ = net.close_socket(new_id);
                        Answer::Reply(0, x)
                    }
                },
                Err(e) => Answer::Reply(0, net_status(e)),
            }
        }
        /* sendto on a connected TCP socket is send; Linux ignores the
         * destination address in that shape. The kernel packed a non-NULL
         * destination into args[4]/args[5] at the first trap; decode it
         * here only to reject a malformed bridge request, then let
         * NetClient decide whether the socket state makes the send legal. */
        LINUX_SENDTO => {
            let id = match socket_id(fds, args[0]) {
                Ok(id) => id,
                Err(x) => return Answer::Reply(0, x),
            };
            let dest = if args[4] != 0 {
                if args[5] != LINUX_SENDTO_DEST_MARKER {
                    return Answer::Reply(0, E_INVAL);
                }
                Some(((args[4] >> 16) as u32, (args[4] & 0xffff) as u16))
            } else {
                None
            };
            match net.send_to(id, payload, dest) {
                Ok(n) => Answer::Reply(n as u64, STATUS_OK),
                Err(e) => Answer::Reply(0, net_status(e)),
            }
        }
        /* recvfrom: data first, then the 20-byte trailer. NetClient keeps
         * the peer for connected and accepted sockets; fill the source
         * address from it so recvfrom reports the sender, not zeroes. */
        LINUX_RECVFROM => {
            let id = match socket_id(fds, args[0]) {
                Ok(id) => id,
                Err(x) => return Answer::Reply(0, x),
            };
            let want = (args[2] as usize).min(NET_RECV_MAX);
            if want == 0 {
                return Answer::Reply(0, STATUS_OK); /* zero-length receive */
            }
            let peer = net.peer_addr(id);
            let mut b = [0u8; FD_PAYLOAD_CAP];
            match net.recv(id, &mut b[..want]) {
                Ok(got) => {
                    let t = got;
                    b[t..t + 2].copy_from_slice(&AF_INET.to_le_bytes());
                    if let Some((ip, port)) = peer {
                        b[t + 2..t + 4].copy_from_slice(&port.to_be_bytes());
                        b[t + 4..t + 8].copy_from_slice(&ip.to_be_bytes());
                    }
                    b[t + 16..t + 20].copy_from_slice(
                        &(LINUX_SOCKADDR_IN_BYTES as u32).to_le_bytes());
                    Answer::ReplyBytes(got as u64,
                                       got + LINUX_NET_ADDR_BYTES, b)
                }
                Err(e) => Answer::Reply(0, net_status(e)),
            }
        }
        LINUX_SHUTDOWN => {
            let id = match socket_id(fds, args[0]) {
                Ok(id) => id,
                Err(x) => return Answer::Reply(0, x),
            };
            if args[1] > 2 {
                return Answer::Reply(0, E_INVAL);
            }
            match net.shutdown(id, args[1] as u8) {
                Ok(()) => Answer::Reply(0, STATUS_OK),
                Err(e) => Answer::Reply(0, net_status(e)),
            }
        }
        _ => Answer::Reply(0, E_NOSYS),
    }
}

/// The console half of read(0): the entry loop has already pushed whatever
/// arrived from the kernel's console channel into this node, so the arm can
/// answer from bytes that exist now. A zero-byte request is a success even
/// when the buffer is empty; an empty buffer PARKS the request, and a closed console
/// channel is EOF. The kernel's reply shape carries the count as both rax and
/// payload length, so `n` is the whole truth here as well.
/// The store view's read half: copy `want` bytes (clamped) out of the granted
/// region AT THIS MOMENT. EOF is a zero-count success (POSIX), never EAGAIN:
/// the region's length is fixed, so there is nothing to wait for.
fn store_read_answer(fds: &mut [FdSlot], idx: usize, want: usize) -> Answer {
    let want = want.min(FD_PAYLOAD_CAP);
    let (base, len) = store_view();
    let s = match fds.get_mut(idx) {
        Some(s) if s.used && s.kind == FD_KIND_STORE => s,
        _ => return Answer::Reply(0, E_BADF),
    };
    if want == 0 {
        return Answer::ReplyBytes(0, 0, [0u8; FD_PAYLOAD_CAP]);
    }
    if base == 0 || s.off >= len {
        return Answer::Reply(0, STATUS_OK);
    }
    let n = core::cmp::min(want as u64, len - s.off) as usize;
    let mut buf = [0u8; FD_PAYLOAD_CAP];
    // SAFETY: the kernel's grant hook identity-mapped `base..base+len` into
    // this address space before the child was created; `n` stays inside it.
    unsafe {
        core::ptr::copy_nonoverlapping((base + s.off) as *const u8,
                                       buf.as_mut_ptr(), n);
    }
    klog(b"[APP] store read off=", s.off as u32, b"");
    notify_store_read(s.off);
    s.off += n as u64;
    Answer::ReplyBytes(n as u64, n, buf)
}

fn console_read_answer(console: &CharNode, want: usize) -> Answer {
    let want = want.min(FD_PAYLOAD_CAP);
    if want == 0 {
        return Answer::ReplyBytes(0, 0, [0u8; FD_PAYLOAD_CAP]);
    }
    /* E7 increment 24: no buffered input means the request WAITS — the
     * child is parked awaiting this exchange, so parking the request here
     * is the blocking read POSIX describes, not a busy loop and not a
     * fabricated zero-byte EOF. A closed console is ready (EOF), so the
     * read below answers 0 for it. */
    if !console.read_ready() {
        return Answer::ReadWait(want);
    }
    let mut buf = [0u8; FD_PAYLOAD_CAP];
    match console.read(&mut buf[..want]) {
        Ok(n) => Answer::ReplyBytes(n as u64, n, buf),
        Err(e) => Answer::Reply(0, cap_of(e)),
    }
}

/// E7 increment 24: the absolute deadline of a poll wait. POSIX's -1 is
/// "no deadline" (0 here — the sentinel poll_expired never treats as
/// elapsed), and any non-negative millisecond count becomes now plus that
/// many nanoseconds, saturating rather than wrapping a huge ask.
fn poll_deadline(now_ns: u64, timeout_ms: i32) -> u64 {
    if timeout_ms < 0 {
        0
    } else {
        now_ns.saturating_add((timeout_ms as u64).saturating_mul(1_000_000))
    }
}

/// Has a poll wait's deadline passed? A zero deadline is POSIX's forever:
/// no elapsed clock can expire it.
fn poll_expired(deadline: u64, now_ns: u64) -> bool {
    deadline != 0 && now_ns >= deadline
}

/// Scan one pollfd array against a task's fd table and the console,
/// rewriting each entry's revents. Pure over the table, the console and
/// the closure that answers a VFS-backed descriptor (`Some(revents)` from
/// Vfs::poll, `None` for a descriptor the VFS cannot name — POLLNVAL).
///
/// POSIX's rules this implements literally: a negative fd is ignored
/// (revents 0, not an error); a descriptor with no slot is POLLNVAL
/// whatever was asked; the console reads ready when input is buffered or
/// the channel has closed, and never blocks a write; events the caller did
/// not ask for are not reported, except the error bits the VFS's own poll
/// already treats as always-reported. Returns the count of fds with
/// non-zero revents — the value Linux returns.
fn poll_scan<F>(
    fds: &[FdSlot],
    net: &mut Option<&mut Box<dyn SocketOps>>,
    arr: &mut [u8; LINUX_POLL_PAYLOAD_BYTES],
    nfds: usize,
    console: &CharNode,
    file_revents: &mut F,
) -> usize
where
    F: FnMut(u32, u16) -> Option<u16>,
{
    let mut ready = 0usize;
    for i in 0..nfds {
        let off = i * LINUX_POLLFD_BYTES;
        let fd = i32::from_le_bytes([
            arr[off], arr[off + 1], arr[off + 2], arr[off + 3],
        ]);
        let events = u16::from_le_bytes([arr[off + 4], arr[off + 5]]);
        let revents: u16 = if fd < 0 {
            0 /* POSIX: a negative fd is ignored */
        } else {
            match fd_slot(fds, fd as u64) {
                None => POLLNVAL,
                Some(s) if s.kind == FD_KIND_CONSOLE => {
                    let mut r = 0u16;
                    if events & POLLIN != 0 && console.read_ready() {
                        r |= POLLIN;
                    }
                    /* A console's write side never blocks. */
                    if events & POLLOUT != 0 {
                        r |= POLLOUT;
                    }
                    r
                }
                Some(s) if s.kind == FD_KIND_SOCKET => {
                    match net.as_deref_mut() {
                        Some(n) => match n.poll(s.vfs_fd) {
                            Ok(ev) => {
                                let mut r = 0u16;
                                if events & POLLIN != 0 && ev & 0x1 != 0 { r |= POLLIN; }
                                if events & POLLOUT != 0 && ev & 0x4 != 0 { r |= POLLOUT; }
                                r
                            }
                            Err(_) => POLLERR,
                        },
                        None => POLLNVAL,
                    }
                }
                /* E7 increment 52: an eventfd is readable when its counter
                 * is nonzero and always writable; an epoll instance has no
                 * poll readiness of its own here. */
                Some(s) if s.kind == FD_KIND_EVENTFD => {
                    let mut r = 0u16;
                    if events & POLLIN != 0 && s.ev_count > 0 { r |= POLLIN; }
                    if events & POLLOUT != 0 { r |= POLLOUT; }
                    r
                }
                Some(s) if s.kind == FD_KIND_EPOLL => 0,
                Some(s) => match file_revents(s.vfs_fd, events) {
                    Some(r) => r,
                    None => POLLNVAL,
                },
            }
        };
        arr[off + 6..off + 8].copy_from_slice(&revents.to_le_bytes());
        if revents != 0 {
            ready += 1;
        }
    }
    ready
}

/// The poll(7) answer for one request (E7 increment 24): readiness now, a
/// zero-timeout snapshot, or a parked wait with its deadline. `payload` is
/// the array the kernel copied in; nfds and the timeout come from the
/// forwarded words, never from the payload's length alone. The full array
/// crosses back on every reply that has fds, because the kernel writes it
/// into the caller's own span and a partial array would leave the tail
/// carrying pre-call revents.
fn poll_answer<F>(
    fds: &[FdSlot],
    net: &mut Option<&mut Box<dyn SocketOps>>,
    console: &CharNode,
    payload: &[u8],
    args: &[u64; 6],
    now_ns: u64,
    mut file_revents: F,
) -> Answer
where
    F: FnMut(u32, u16) -> Option<u16>,
{
    let nfds = args[1] as usize;
    if nfds > LINUX_POLL_MAX_FDS {
        return Answer::Reply(0, E_INVAL);
    }
    let len = nfds * LINUX_POLLFD_BYTES;
    if payload.len() < len {
        /* The service range already made the attach length the kernel
         * plan's twin; a mismatch here is malformed, never read past. */
        return Answer::Reply(0, E_NOSYS);
    }
    let mut arr = [0u8; LINUX_POLL_PAYLOAD_BYTES];
    arr[..len].copy_from_slice(&payload[..len]);
    let ready = poll_scan(fds, net, &mut arr, nfds, console, &mut file_revents);
    let timeout_ms = args[2] as i32;
    if ready > 0 || timeout_ms == 0 {
        if nfds == 0 {
            Answer::Reply(0, STATUS_OK)
        } else {
            /* ReplyBytes' buffer is the fd class's general 1024-byte
             * payload; only the poll array's own len crosses. */
            let mut out = [0u8; FD_PAYLOAD_CAP];
            out[..len].copy_from_slice(&arr[..len]);
            Answer::ReplyBytes(ready as u64, len, out)
        }
    } else {
        Answer::PollWait(arr, len, poll_deadline(now_ns, timeout_ms))
    }
}

/// Translate a Linux open-flag word into (vfs flags, cloexec, dir-open
/// selector) — the MEASURED contract (qemu -strace on the real
/// candidate), pure so the guard suite can pin it without a boot:
/// the candidate's three opens all fit, an accmode of 3 is EINVAL
/// (Linux's own number), and any bit outside the measured set is
/// ENOSYS BY NAME — refused, never silently dropped (the trigger the
/// design's flag table named, consumed here). O_LARGEFILE rides every
/// musl open and is accepted as a NO-OP: off_t is 64-bit, so the bit
/// carries no information, and refusing it would refuse the
/// candidate's first open by name.
fn translate_open_flags(flags: u32) -> Result<(u16, bool, bool), i32> {
    if flags & 0x3 == 0x3 {
        return Err(E_INVAL); /* O_ACCMODE 3: no such access mode */
    }
    if flags & !LO_KNOWN != 0 {
        return Err(E_NOSYS); /* an unmeasured bit, refused by name */
    }
    let want_dir = flags & LO_DIRECTORY != 0;
    let cloexec = flags & LO_CLOEXEC != 0;
    let mut vf: u16 = (flags & 0x3) as u16;
    if flags & 0x40 != 0 { vf |= aerosls_vfs::O_CREAT; }
    if flags & 0x80 != 0 { vf |= aerosls_vfs::O_EXCL; }
    if flags & 0x200 != 0 { vf |= aerosls_vfs::O_TRUNC; }
    if flags & 0x400 != 0 { vf |= aerosls_vfs::O_APPEND; }
    Ok((vf, cloexec, want_dir))
}

/// Split the path payload at its NULs: one string for the single-path
/// numbers, both strings for rename. Validated BY NAME — a missing NUL
/// (the kernel's plan always attaches one) or a non-UTF-8 byte is
/// refused rather than read past or lossily coerced; the cap is the
/// kernel's own (LINUX_PATH_CAP per string, so a payload can never
/// name more than the plan staged).
fn path_arg(payload: &[u8], which: usize) -> Option<&str> {
    let mut start = 0usize;
    for _ in 0..which {
        start += payload.get(start..)?.iter().position(|&b| b == 0)? + 1;
    }
    let rest = payload.get(start..)?;
    let end = rest.iter().position(|&b| b == 0)?;
    if end > LINUX_PATH_CAP {
        return None;
    }
    core::str::from_utf8(&rest[..end]).ok()
}

static mut EXEC_FILE: [u8; LINUX_EXEC_FILE_MAX] = [0; LINUX_EXEC_FILE_MAX];
static mut EXEC_INTERP_PATH: [u8; LINUX_PATH_CAP + 1] =
    [0; LINUX_PATH_CAP + 1];
static mut STAGE_BASE: usize = 0;
static mut STAGE_LEN: usize = 0;
static mut STAGE_BUSY: bool = false;

/// Install the identity-mapped sidecar budget arena used to stage large exec
/// images and file-backed mmap payloads for the kernel. Called once from
/// entry.rs before any Linux task can run.
pub fn set_stage_arena(base: usize, len: usize) {
    unsafe {
        *core::ptr::addr_of_mut!(STAGE_BASE) = base;
        *core::ptr::addr_of_mut!(STAGE_LEN) = len;
    }
}
fn stage_base() -> u64 {
    unsafe { *core::ptr::addr_of!(STAGE_BASE) as u64 }
}
fn stage_slice() -> Option<&'static mut [u8]> {
    unsafe {
        let b = *core::ptr::addr_of!(STAGE_BASE);
        let l = *core::ptr::addr_of!(STAGE_LEN);
        if b == 0 || l == 0 { None }
        else { Some(core::slice::from_raw_parts_mut(b as *mut u8, l)) }
    }
}
fn stage_busy() -> bool { unsafe { *core::ptr::addr_of!(STAGE_BUSY) } }
fn set_stage_busy(v: bool) { unsafe { *core::ptr::addr_of_mut!(STAGE_BUSY) = v; } }
fn stage_desc(kaddr: u64, len: u32) -> [u8; LINUX_STAGE_DESC_BYTES] {
    let mut d = [0u8; LINUX_STAGE_DESC_BYTES];
    d[0..8].copy_from_slice(&kaddr.to_le_bytes());
    d[8..12].copy_from_slice(&len.to_le_bytes());
    d[12..16].copy_from_slice(&LINUX_STAGE_DESC_MAGIC.to_le_bytes());
    d
}
/// M2: the exec reply container's magic and header — the twin of
/// kernel/elf64_load.h's ELF_EXEC_IMAGE_MAGIC / ELF_EXEC_IMAGE_HDR_BYTES.
const EXEC_IMAGE_HDR: usize = 16;
const EXEC_IMAGE_MAGIC: [u8; 8] = *b"SLSEXE2\0";

fn ex_rd16(b: &[u8], o: usize) -> u16 {
    u16::from_le_bytes([b[o], b[o + 1]])
}
fn ex_rd32(b: &[u8], o: usize) -> u32 {
    u32::from_le_bytes([b[o], b[o + 1], b[o + 2], b[o + 3]])
}
fn ex_rd64(b: &[u8], o: usize) -> u64 {
    u64::from_le_bytes([b[o], b[o + 1], b[o + 2], b[o + 3],
                        b[o + 4], b[o + 5], b[o + 6], b[o + 7]])
}

/// Pack an ELF64 file (ET_EXEC or ET_DYN/PIE) into the compact image the
/// kernel's one message can carry: the header and program headers at offset
/// 0, then each PT_LOAD's file bytes packed with only 16-byte alignment
/// between them. The kernel maps the result with elf64_map_image, so p_offset
/// is rewritten to the packed offset while p_vaddr, p_filesz and p_memsz
/// stay unchanged. Refuses non-ELF64, other e_types, bad header tables,
/// out-of-bounds segments, or a packed image over the output buffer.
fn exec_pack_elf(file: &[u8], out: &mut [u8]) -> Result<usize, i32> {
    const PT_LOAD: u32 = 1;
    if file.len() < 64 || out.len() < 64 { return Err(E_NOEXEC); }
    if &file[0..4] != b"\x7fELF" || file[4] != 2 || file[5] != 1 {
        return Err(E_NOEXEC);
    }
    let etype = ex_rd16(file, 16);
    if etype != 2 && etype != 3 { return Err(E_NOEXEC); } /* ET_EXEC / ET_DYN */
    if ex_rd16(file, 18) != 62 { return Err(E_NOEXEC); }
    let phoff = ex_rd64(file, 32) as usize;
    let phnum = ex_rd16(file, 56) as usize;
    let phent = ex_rd16(file, 54) as usize;
    if phnum == 0 || phnum > 32 || phent != 56 { return Err(E_NOEXEC); }
    let hdr_size = 64 + phnum * 56;
    if phoff.checked_add(phnum * 56).map_or(true, |e| e > file.len()) ||
        hdr_size > out.len() {
        return Err(E_NOEXEC);
    }
    let mut new_off = [0u64; 32];
    let mut cur = 0usize;
    let mut has_load0 = false;
    /* First pass: a zero-offset LOAD carries the headers itself; keep it at
     * offset 0 so e_phoff lies inside its file span (AT_PHDR's anchor). */
    for ph in 0..phnum {
        let o = phoff + ph * 56;
        if ex_rd32(file, o) != PT_LOAD { continue; }
        let off = ex_rd64(file, o + 8) as usize;
        let fsz = ex_rd64(file, o + 32) as usize;
        if off == 0 && fsz >= hdr_size {
            if fsz > out.len() || fsz > file.len() { return Err(E_2BIG); }
            out[..fsz].copy_from_slice(&file[..fsz]);
            new_off[ph] = 0;
            cur = fsz;
            has_load0 = true;
            break;
        }
    }
    if !has_load0 {
        if hdr_size > out.len() { return Err(E_2BIG); }
        cur = hdr_size;
    }
    /* Append every other LOAD's file bytes. */
    for ph in 0..phnum {
        let o = phoff + ph * 56;
        if ex_rd32(file, o) != PT_LOAD { new_off[ph] = ex_rd64(file, o + 8); continue; }
        let off = ex_rd64(file, o + 8) as usize;
        let fsz = ex_rd64(file, o + 32) as usize;
        let msz = ex_rd64(file, o + 40) as usize;
        if fsz == 0 { new_off[ph] = off as u64; continue; }
        if msz < fsz || off.checked_add(fsz).map_or(true, |e| e > file.len()) {
            return Err(E_NOEXEC);
        }
        if has_load0 && off == 0 && new_off[ph] == 0 { continue; }
        let dst = (cur + 15) & !15usize;
        if dst.checked_add(fsz).map_or(true, |e| e > out.len()) {
            return Err(E_2BIG);
        }
        out[dst..dst + fsz].copy_from_slice(&file[off..off + fsz]);
        new_off[ph] = dst as u64;
        cur = dst + fsz;
    }
    /* Header + patched program headers at offset 0. */
    out[0..64].copy_from_slice(&file[0..64]);
    out[32..40].copy_from_slice(&64u64.to_le_bytes());
    for ph in 0..phnum {
        let src = phoff + ph * 56;
        let dst = 64 + ph * 56;
        out[dst..dst + 56].copy_from_slice(&file[src..src + 56]);
        out[dst + 8..dst + 16].copy_from_slice(&new_off[ph].to_le_bytes());
    }
    Ok(cur.max(hdr_size))
}

/// Read one file through the task's VFS into `buf`. Returns its length or a
/// CAP-family negative code.
fn exec_read_file<K: Kernel, A: BufferAlloc>(vfs: &mut Vfs<K, A>, vt: u32,
                                              path: &str,
                                              buf: &mut [u8]) -> Result<usize, i32> {
    let fd = match vfs.open(vt, path, 0, 0) {
        Ok(f) => f,
        Err(e) => return Err(cap_of(e)),
    };
    let mut len = 0usize;
    let mut fail: Option<i32> = None;
    loop {
        if len >= buf.len() {
            fail = Some(E_2BIG);
            break;
        }
        match vfs.read(vt, fd, &mut buf[len..]) {
            Ok(0) => break,
            Ok(n) => len += n,
            Err(e) => { fail = Some(cap_of(e)); break; }
        }
    }
    let _ = vfs.close(vt, fd);
    if let Some(e) = fail { return Err(e); }
    Ok(len)
}

/// M2: find the PT_INTERP pathname in an ELF64 file. Returns the path bytes
/// without the trailing NUL, None when there is no PT_INTERP, or E_NOEXEC
/// for a bad header table, more than one PT_INTERP, an out-of-bounds span,
/// an unterminated path, an interior NUL, or a path over LINUX_PATH_CAP.
fn exec_interp_path(file: &[u8]) -> Result<Option<&[u8]>, i32> {
    const PT_INTERP: u32 = 3;
    if file.len() < 64 || &file[0..4] != b"\x7fELF" || file[4] != 2 || file[5] != 1 {
        return Err(E_NOEXEC);
    }
    let phoff = ex_rd64(file, 32) as usize;
    let phnum = ex_rd16(file, 56) as usize;
    let phent = ex_rd16(file, 54) as usize;
    if phnum == 0 || phnum > 32 || phent != 56 { return Err(E_NOEXEC); }
    if phoff.checked_add(phnum * 56).map_or(true, |e| e > file.len()) {
        return Err(E_NOEXEC);
    }
    let mut found: Option<&[u8]> = None;
    for ph in 0..phnum {
        let o = phoff + ph * 56;
        if ex_rd32(file, o) != PT_INTERP { continue; }
        let off = ex_rd64(file, o + 8) as usize;
        let fsz = ex_rd64(file, o + 32) as usize;
        if found.is_some() || fsz < 2 || fsz > LINUX_PATH_CAP + 1 ||
            off.checked_add(fsz).map_or(true, |e| e > file.len()) {
            return Err(E_NOEXEC);
        }
        let bytes = &file[off..off + fsz];
        if bytes[fsz - 1] != 0 || bytes[..fsz - 1].contains(&0) ||
            core::str::from_utf8(&bytes[..fsz - 1]).is_err() {
            return Err(E_NOEXEC);
        }
        found = Some(&bytes[..fsz - 1]);
    }
    Ok(found)
}

/// True when the armed BusyBox console shell asked for one of its applets.
fn applet_exec_fallback(path: &str) -> bool {
    crate::console_shell::armed() && crate::console_shell::is_applet_path(path)
}

/// Read the main image through the task's VFS, pack it, and — when it has a
/// PT_INTERP — resolve that interpreter path in the same VFS, pack it, and
/// return the SLSEXE2 container (16-byte header, packed main, packed
/// interpreter) in EXEC_PACK. Returns the payload length or a CAP-family
/// negative code. A static image keeps the legacy single packed ELF.
fn exec_load<K: Kernel, A: BufferAlloc>(vfs: &mut Vfs<K, A>, vt: u32,
                                         path: &str) -> Result<usize, i32> {
    let file = unsafe { &mut *core::ptr::addr_of_mut!(EXEC_FILE) };
    let mut len = match exec_read_file(vfs, vt, path, file) {
        Ok(0) if applet_exec_fallback(path) => 0,
        Ok(n) => n,
        Err(_) if applet_exec_fallback(path) => 0,
        Err(e) => return Err(e),
    };
    if len == 0 && applet_exec_fallback(path) {
        /* The environment console's BusyBox shell: /bin/<applet> is only a
         * zero-byte PATH-lookup marker; the multi-call fixture is the image. */
        let bb = crate::console_shell::fixture();
        if bb.len() > file.len() {
            return Err(E_2BIG);
        }
        file[..bb.len()].copy_from_slice(bb);
        len = bb.len();
    }
    let pack = stage_slice().ok_or(E_NOMEM)?;
    let ipath_buf = unsafe { &mut *core::ptr::addr_of_mut!(EXEC_INTERP_PATH) };

    let mut has_interp = false;
    let mut interp_len = 0usize;
    match exec_interp_path(&file[..len])? {
        Some(p) => {
            ipath_buf[..p.len()].copy_from_slice(p);
            ipath_buf[p.len()] = 0;
            interp_len = p.len();
            has_interp = true;
        }
        None => {}
    }

    /* Pack the main image after the container header's 16 bytes. */
    if len < 64 || pack.len() < EXEC_IMAGE_HDR + 64 { return Err(E_NOEXEC); }
    let ml = exec_pack_elf(&file[..len], &mut pack[EXEC_IMAGE_HDR..])?;
    if !has_interp {
        if ml > LINUX_EXEC_IMAGE_CAP { return Err(E_2BIG); }
        pack.copy_within(EXEC_IMAGE_HDR..EXEC_IMAGE_HDR + ml, 0);
        return Ok(ml);
    }

    let ipath = core::str::from_utf8(&ipath_buf[..interp_len])
        .map_err(|_| E_NOEXEC)?;
    let ilen = exec_read_file(vfs, vt, ipath, file)?;
    let il = exec_pack_elf(&file[..ilen], &mut pack[EXEC_IMAGE_HDR + ml..])?;
    let total = EXEC_IMAGE_HDR + ml + il;
    if total > LINUX_EXEC_IMAGE_CAP || total > pack.len() {
        return Err(E_2BIG);
    }
    pack[0..8].copy_from_slice(&EXEC_IMAGE_MAGIC);
    pack[8..12].copy_from_slice(&(ml as u32).to_le_bytes());
    pack[12..16].copy_from_slice(&(il as u32).to_le_bytes());
    Ok(total)
}

/// P1-E execve: mark every used descriptor with FD_CLOEXEC closed and
/// record its index in `out`. Epoll memberships naming a closed descriptor
/// are removed from the remaining sets. Returns the number recorded.
fn exec_cloexec_plan(fds: &mut [FdSlot], out: &mut [u32; LINUX_MAX_FDS]) -> usize {
    let mut n = 0usize;
    for i in 0..fds.len().min(LINUX_MAX_FDS) {
        if !fds[i].used || fds[i].flags & LO_CLOEXEC == 0 { continue; }
        out[n] = i as u32;
        n += 1;
        fds[i].used = false;
        fds[i].members = 0;
        for j in 0..fds.len().min(LINUX_MAX_FDS) {
            if fds[j].kind == FD_KIND_EPOLL {
                fds[j].members &= !(1u16 << i);
            }
        }
    }
    n
}

/// P1-E execve: apply Linux's signal rules for a new image. The task id, the
/// blocked mask and pending signals stay. Active handler state clears (the
/// new image is not inside a frame). Caught handlers reset to SIG_DFL; an
/// ignored (SIG_IGN == 1) disposition is kept.
fn exec_signal_reset(sig: &mut SigState) {
    sig.saved_mask = 0;
    sig.handler_active = false;
    for no in 0..sig.act.len() {
        if sig.act[no][0] == 1 { continue; } /* keep SIG_IGN */
        sig.act[no] = [0u64; SIGACT_WORDS];
    }
}

/// Send execve's success reply: the 72-byte header plus the packed image from
/// EXEC_PACK, through the one static send buffer (single-threaded sidecar).
fn send_exec_reply<K: Kernel>(k: &K, ch_w: u32, tag: u32, len: usize) {
    let desc = stage_desc(stage_base(), len as u32);
    set_stage_busy(true);
    reply_bytes(k, ch_w, tag, LINUX_EXECVE, 0, &desc);
}

/// Read `len_r` bytes from a file descriptor's backing VFS file starting at
/// `off` into the identity-mapped stage arena, preserving the fd's offset.
fn stage_mmap_file<K: Kernel, A: BufferAlloc>(
    vfs: &mut Vfs<K, A>, vt: u32, fds: &[FdSlot], fd: u64, off: u64,
    len_r: u64,
) -> Result<u32, i32> {
    let slot = match fd_slot(fds, fd) {
        Some(s) if s.kind == FD_KIND_FILE => *s,
        _ => return Err(E_BADF),
    };
    if len_r > LINUX_MMAP_FILE_CAP as u64 { return Err(E_NOMEM); }
    let st = stage_slice().ok_or(E_NOMEM)?;
    if len_r as usize > st.len() { return Err(E_NOMEM); }
    let saved = vfs.offset_of(vt, slot.vfs_fd);
    if vfs.lseek(vt, slot.vfs_fd, off as i64, 0).is_err() {
        return Err(E_INVAL);
    }
    let want = len_r as usize;
    let mut done = 0usize;
    let mut err: Option<i32> = None;
    while done < want {
        match vfs.read(vt, slot.vfs_fd, &mut st[done..want]) {
            Ok(0) => break,
            Ok(n) => done += n,
            Err(e) => { err = Some(cap_of(e)); break; }
        }
    }
    if let Some(sv) = saved {
        let _ = vfs.lseek(vt, slot.vfs_fd, sv as i64, 0);
    }
    if let Some(e) = err { return Err(e); }
    Ok(done as u32)
}

fn path_pair(payload: &[u8]) -> Option<(&str, &str)> {
    let old = path_arg(payload, 0)?;
    let new = path_arg(payload, 1)?;
    Some((old, new))
}

/// fstat's answer (5) — the routing arm is a pure function of the descriptor
/// and a lookup, so the console's mode, the file's VFS stat and the refused
/// kinds are host-testable without a VFS. The console has no VFS object: it
/// is a character device owned by root, size 0, no mtime. Any other kind
/// (socket, epoll, eventfd, store) answers EINVAL rather than inventing a
/// mode Linux would not give it.
fn fstat_answer<F>(slot: FdSlot, fstat: F) -> Answer
where
    F: FnOnce(u32) -> Result<Stat, Errno>,
{
    let st = match slot.kind {
        FD_KIND_CONSOLE => Stat {
            mode: 0o020000 | 0o600, /* S_IFCHR | rw------- */
            uid: 0,
            gid: 0,
            size: 0,
            mtime: 0,
            ty: FileType::Char,
        },
        FD_KIND_FILE => match fstat(slot.vfs_fd) {
            Ok(st) => st,
            Err(e) => return Answer::Reply(0, cap_of(e)),
        },
        _ => return Answer::Reply(0, E_INVAL),
    };
    let mut buf = [0u8; FD_PAYLOAD_CAP];
    buf[..STAT_PAYLOAD_BYTES].copy_from_slice(&stat_payload(&st));
    Answer::ReplyBytes(0, STAT_PAYLOAD_BYTES, buf)
}

/// ioctl(TCGETS)'s answer bytes (16) — the console has no line discipline in
/// this seam, so the honest termios is the RAW one: c_cflag at offset 8 is
/// B38400|CS8|CREAD, c_cc (which starts after c_line at 17) carries
/// VMIN = 1, and everything else is zero (no ICANON, no ECHO). The kernel
/// writes only LINUX_TERMIOS_BYTES of this buffer, and its host test pins
/// that constant against musl's struct termios.
fn termios_payload() -> [u8; FD_PAYLOAD_CAP] {
    let mut b = [0u8; FD_PAYLOAD_CAP];
    b[8..12].copy_from_slice(&0xBFu32.to_le_bytes()); /* c_cflag */
    b[17 + 6] = 1; /* c_cc[VMIN] = 1 (c_cc starts at 17) */
    b
}

/// ioctl(TIOCGWINSZ)'s answer bytes (8): the console has no fixed geometry,
/// so all four u16 fields (rows, cols, xpixel, ypixel) are zero — the zeroed
/// struct winsize a tty reports before any size is set. The kernel writes
/// only LINUX_WINSIZE_BYTES of this buffer.
fn winsize_payload() -> [u8; FD_PAYLOAD_CAP] {
    [0u8; FD_PAYLOAD_CAP]
}

/// The compact Stat payload (the twin of LINUX_STAT_PAYLOAD_BYTES, the
/// kernel's linux_stat_bytes reads these exact offsets): mode/uid/gid
/// as the vfs::Stat carries them, size, and the one timestamp it has.
fn stat_payload(st: &Stat) -> [u8; STAT_PAYLOAD_BYTES] {
    let mut b = [0u8; STAT_PAYLOAD_BYTES];
    b[0..2].copy_from_slice(&st.mode.to_le_bytes());
    b[2..4].copy_from_slice(&st.uid.to_le_bytes());
    b[4..6].copy_from_slice(&st.gid.to_le_bytes());
    b[8..16].copy_from_slice(&st.size.to_le_bytes());
    b[16..20].copy_from_slice(&st.mtime.to_le_bytes());
    b
}

/// Linux d_type values (the kernel passes them through verbatim into
/// linux_dirent64.d_type) — the vfs FileType's mapping, decided here
/// once.
fn dt_of(ty: FileType) -> u8 {
    match ty {
        FileType::Fifo => 1,  /* DT_FIFO */
        FileType::Char => 2,  /* DT_CHR  */
        FileType::Dir => 4,   /* DT_DIR  */
        FileType::File => 8,  /* DT_REG  */
    }
}

/// The directory-listing payload: u32 count, then per entry u64 ino,
/// u8 ty (DT_*), u16 name_len, name bytes — the kernel's
/// linux_dirent_pack reads this exact shape. Entries are appended until
/// the payload cap would break mid-record: the tail continues on the
/// next call (the kernel advances its cursor only by what it packed).
fn dents_payload(ents: &[DirEnt], buf: &mut [u8; FD_PAYLOAD_CAP]) -> usize {
    let mut off = 4usize;
    let mut count = 0u32;
    for e in ents {
        let nl = e.name.len();
        if nl == 0 || nl > 255 {
            continue; /* a name the record format cannot carry */
        }
        let need = 11 + nl;
        if off + need > DENTS_PAYLOAD_CAP {
            break;
        }
        buf[off..off + 8].copy_from_slice(&e.ino.to_le_bytes());
        buf[off + 8] = dt_of(e.ty);
        buf[off + 9..off + 11].copy_from_slice(&(nl as u16).to_le_bytes());
        buf[off + 11..off + 11 + nl].copy_from_slice(e.name.as_bytes());
        off += need;
        count += 1;
    }
    buf[0..4].copy_from_slice(&count.to_le_bytes());
    off
}

/// One Linux-personality child whose forwards this sidecar answers. The
/// registry is the spawn path's bookkeeping, not the kernel's: syscall 328
/// hands back only the CALLER's channel handles, and the reaper needs a
/// name to resolve a pid (`sidecar_pid`) — the kernel keeps no process-name
/// authority decision here that its own gates do not already own.
#[derive(Clone, Copy)]   /* Copy so the table can be a const-initialized
                         * static array ([..; N] repeat needs it) */
struct LinuxTask {
    used: bool,
    ch_r: u32,   /* the child's forwards arrive here (our recv handle)   */
    ch_w: u32,   /* replies leave here (our send handle)                 */
    name: [u8; 48],
    name_len: usize,
    partition: u32,  /* the registry scope every name->pid resolve below
                      * passes: 0 = THIS sidecar's own partition, the
                      * kernel's reading of a 0 request partition. It is
                      * not "PARTITION_SYSTEM": the child is spawned with
                      * target 0 (inherit), so it lives where we live. */
    vfs_task: u32,  /* step 4: this task's VFS task id — the table the
                     * thirteen file-class arms operate over. Allocated
                     * at spawn (track's caller: the spawn path owns a
                     * ProcManager), freed at exit beside the slot.     */
    fds: [FdSlot; LINUX_MAX_FDS],   /* increment 5: the task's fd table  */
    brk_base: u64,  /* increment 6: the §5.4 ledger — the span this side */
    brk_limit: u64, /* authored into the manifest and the kernel stamped */
    brk_cur: u64,   /* into its own descriptor, and the bump pointer     */
                    /* this side moves (the kernel's brk_cur is the      */
                    /* mechanism's twin — the probe proves they agree)   */
    brk_mtop: u64,  /* increment 16: the anonymous-map cursor — born at  */
                    /* the limit, descending by every granted non-FIXED  */
                    /* mmap (the kernel's linux_mmap_top is its twin)    */
    umask: u16,     /* per-task Linux umask: returned by umask(95), reset */
                    /* to 022 at track, inherited by fork and kept by exec */
    sig: SigState,  /* increment 10: the signal seam's per-task state —  */
                    /* dispositions, mask, pending, and the tid tkill    */
                    /* matches (recorded from this task's OWN 218 echo)  */
    gate: bool,     /* increment 19: the tenant gate profile's child —   */
                    /* its console bytes are mirrored to the serial log  */
                    /* (the non-gate profiles mirror at the entry loop's */
                    /* drain instead) and its per-read line is enabled   */
    /* E7 increment 24 (the waiting half): a console read or a timed poll
     * whose reply is deliberately NOT sent yet. The child is parked in
     * the kernel awaiting this exchange, so `pending` also means "no
     * further request can arrive"; `service` checks readiness and the
     * deadline before it polls the channel. Nothing here is inherited by
     * a reused slot (track() resets all of it). */
    /* P1-A: one pair per THREAD, so one entry per pair, and the parked
     * exchange (read/poll) lives on the PAIR rather than on the task. With
     * one `pending` for the whole task a leader parked in a console read
     * would starve a sibling's forward — the one-thread-at-a-time behaviour
     * the per-thread pairs exist to delete. `fwd[0]` is the environment's own
     * pair (the one track() is handed); the rest are registered by the
     * kernel's LINUX_THREAD_PAIR_TAG message when a clone mints a pair. */
    fwd: [Forward; MAX_LINUX_FORWARDS],
    pid: u32,
    pgid: u32,        /* process group id: 0 until resolved; fork inherits it */
    parent_idx: i8,   /* index of the forked child's parent task, -1 = root */
    children: [ChildState; CHILD_MAX],
}

const MAX_LINUX_FORWARDS: usize = 12;

/// One forward pair: the sidecar's end of one channel pair, plus the parked
/// exchange that pair owes. Every request is answered on the pair it arrived
/// on, which is what makes a per-thread answer unambiguous.
#[derive(Clone, Copy)]
struct Forward {
    used: bool,
    ch_r: u32,   /* this thread's forwards arrive here (our recv handle) */
    ch_w: u32,   /* replies leave here (our send handle)                 */
    pending: u8,      /* PENDING_NONE / PENDING_READ / PENDING_POLL       */
    pending_tag: u32, /* the tag the reply must echo                      */
    pending_arg: u64, /* read: the clamped count; poll: nfds              */
    pending_len: usize, /* poll: array bytes (nfds * 8; 0 for a pure sleep) */
    pending_deadline: u64, /* poll: absolute ns, 0 = wait forever          */
    pending_bytes: [u8; LINUX_POLL_PAYLOAD_BYTES], /* poll: the snapshot */
    pending_wait_which: u32, /* PENDING_WAIT: waitid which (0 for wait4) */
    pending_wait_pid: i32,   /* PENDING_WAIT: pid word */
    pending_wait_opts: u32,  /* PENDING_WAIT: options word */
    pending_waitid: bool,    /* PENDING_WAIT: 1 = waitid, 0 = wait4 */
    pending_sigmask: Option<u64>, /* PENDING_EPOLL: pre-call mask to restore */
}

impl Forward {
    const EMPTY: Forward = Forward {
        used: false, ch_r: 0, ch_w: 0, pending: PENDING_NONE,
        pending_tag: 0, pending_arg: 0, pending_len: 0, pending_deadline: 0,
        pending_bytes: [0; LINUX_POLL_PAYLOAD_BYTES],
        pending_wait_which: 0, pending_wait_pid: 0, pending_wait_opts: 0,
        pending_waitid: false,
        pending_sigmask: None,
    };
}

/* 32: the boot spawns more than sixteen Linux probes now, and a forked child
 * needs a free row for its own registration and wait state. */
const MAX_LINUX_TASKS: usize = 32;

#[allow(static_mut_refs)]   /* single-threaded sidecar, entry-loop confined */
fn tasks() -> &'static mut [LinuxTask; MAX_LINUX_TASKS] {
    static mut TABLE: [LinuxTask; MAX_LINUX_TASKS] = [LinuxTask {
        used: false,
        ch_r: 0,
        ch_w: 0,
        fwd: [Forward::EMPTY; MAX_LINUX_FORWARDS],
        name: [0; 48],
        name_len: 0,
        partition: 0,
        vfs_task: 0,
        fds: [FdSlot { used: false, kind: 0, vfs_fd: 0, flags: 0,
                       members: 0, sum: 0xFFFF_FFFF, sum_len: 0, off: 0,
                       ev_count: 0, reg_events: [0; LINUX_MAX_FDS],
                       reg_data: [0; LINUX_MAX_FDS] };
              LINUX_MAX_FDS],
        brk_base: 0,
        brk_limit: 0,
        brk_cur: 0,
        brk_mtop: 0,
        umask: 0o022,
        sig: SigState::new(),
        gate: false,
        pid: 0,
        pgid: 0,
        parent_idx: -1,
        children: [ChildState::EMPTY; CHILD_MAX],
    }; MAX_LINUX_TASKS];
    unsafe { &mut TABLE }
}

/// True while a tracked task with this exact name still holds a slot.
/// The entry loop uses this to run the clone-using probes one at a time
/// after the first census wave exits, when PROC_MAX has room for a sibling.
#[allow(static_mut_refs)]
pub fn is_active(name: &str) -> bool {
    let n = name.as_bytes();
    let all = tasks();
    for t in all.iter() {
        if !t.used {
            continue;
        }
        let len = t.name_len.min(t.name.len());
        if len == n.len() && &t.name[..len] == n {
            return true;
        }
    }
    false
}

/// Register a spawned Linux child so `service()` answers it. The spawn
/// caller (`Kernel::linux_spawn`) records the returned handles here — before
/// or after the child first runs, both safe: the child's forward parks
/// until a reply, and its message simply waits in the channel queue until
/// the next `service()` pass drains it. Returns false when the table is
/// full (the child then parks unanswered, which its first forward's
/// -EAGAIN/… never happens — it stays parked; a spawn path SHOULD check).
pub fn track(
    ch_r: u32,
    ch_w: u32,
    name: &str,
    partition: u32,
    heap_base: u64,
    heap_limit: u64,
    vfs_task: u32,   /* step 4: the VFS task id the file-class arms
                      * operate over — allocated by the spawn path
                      * (it owns the ProcManager) before the track   */
    gate: bool,      /* increment 19: this is the gate profile's first
                      * user — mirror its console output to the serial
                      * log (non-gate profiles mirror at the loop drain) */
) -> bool {
    let nlen = name.len().min(48);
    for t in tasks().iter_mut() {
        if t.used {
            continue;
        }
        t.used = true;
        t.ch_r = ch_r;
        t.ch_w = ch_w;
        t.name[..nlen].copy_from_slice(&name.as_bytes()[..nlen]);
        t.name_len = nlen;
        t.partition = partition;
        t.vfs_task = vfs_task;
        /* The §5.4 ledger is born with the task: the span the spawn
         * caller derived from the manifest it authored (the kernel's
         * create stamped its own copy from the same record — the two
         * are one truth, mirrored because the Rust side cannot include
         * kernel/linux_abi.h). The break starts at the span's base:
         * nothing is mapped above the stack until a brk grants it. */
        t.brk_base = heap_base;
        t.brk_limit = heap_limit;
        t.brk_cur = heap_base;
        /* The anonymous-map cursor is born at the span's top (increment
         * 16): brk grows up from the base, a granted mmap descends from
         * the limit, and the two can never meet — the kernel stamps
         * linux_mmap_top from the same manifest record. */
        t.brk_mtop = heap_limit;
        t.umask = 0o022;
        t.gate = gate;
        /* The signal state is born with the task, like the fd table and
         * the ledger below: a reused registry slot must not inherit its
         * predecessor's dispositions, mask, pending bits or TID — an
         * inherited tid would answer ESRCH-vs-deliver wrongly for the
         * next child, which is the stale-state failure this reset exists
         * to refuse (proc_clear_resume_state's discipline, sidecar side). */
        t.sig = SigState::new();
        t.pid = 0;
        t.pgid = 0;
        t.parent_idx = -1;
        t.children = [ChildState::EMPTY; CHILD_MAX];
        /* A reused slot must not inherit a parked exchange either: the
         * tag belongs to a child that is gone, and answering it would put
         * a reply on the next child's channel. Same discipline as sig. */
        t.fwd = [Forward::EMPTY; MAX_LINUX_FORWARDS];
        t.fwd[0] = Forward { used: true, ch_r, ch_w, ..Forward::EMPTY };
        /* The fd table is born with the task: fds 0, 1, 2 — its console,
         * registered at spawn like every process's stdio. All three
         * accept writes (a tty is bidirectional; write(0) is not EBADF
         * on Linux), and the slots are what later increments grow by
         * open()'s hand. */
                t.fds = [FdSlot { used: false, kind: 0, vfs_fd: 0, flags: 0,
                       members: 0, sum: 0xFFFF_FFFF, sum_len: 0, off: 0,
                       ev_count: 0, reg_events: [0; LINUX_MAX_FDS],
                       reg_data: [0; LINUX_MAX_FDS] };
                  LINUX_MAX_FDS];
        for slot in t.fds.iter_mut().take(3) {
            slot.used = true;
            slot.kind = FD_KIND_CONSOLE;
        }
        return true;
    }
    false
}

/// Append every tracked child's recv channel to a wait set (the entry
/// loop's quiesce park): a child's forward must WAKE the sidecar, not spin
/// it. Silent no-op when `chans` is full — the service() poll in the loop
/// above still runs every pass, so a full wait set costs latency, never
/// correctness.
pub fn append_wait(chans: &mut [u32], n: &mut usize) {
    for t in tasks().iter() {
        if !t.used {
            continue;
        }
        for f in t.fwd.iter() {
            if f.used && *n < chans.len() {
                chans[*n] = f.ch_r;
                *n += 1;
            }
        }
    }
}

/// E7 increment 24: the nearest finite poll deadline, in nanoseconds from
/// `now`, or TIMEOUT_NONE when no parked poll has one (a blocking console
/// read and POSIX's -1 poll wait on readiness alone). The entry loop hands
/// this to `Kernel::wait`, so a timed poll wakes the sidecar when it
/// expires; without it a 5000 ms poll would sleep until some unrelated
/// channel woke the loop, which is not the timeout the caller asked for.
/// The kernel clock is ~10 ms granular, so a short deadline lands within
/// one tick — a resolver, not a real-time guarantee.
/// P1-E wait matching: 0 = any child (P_ALL / wait4 pid -1 or 0), 1 = exact
/// P_PID (wait4 pid > 0 / waitid which P_PID). Other which values match
/// nothing and are refused by the caller.
fn child_matches(which: u32, pid_word: i32, child_pid: u32) -> bool {
    match which {
        0 => true,
        1 => pid_word > 0 && pid_word as u32 == child_pid,
        _ => false,
    }
}

fn wait_status(status: u32) -> u32 {
    (status & 0xff) << 8
}

/// The pure wait decision over the parent task's child records. A zombie is
/// reaped here (its ChildState slot is cleared); a living match without
/// WNOHANG asks service() to park; no match is ECHILD. wait4 returns the
/// child pid and optionally writes the 16-bit wait status; waitid returns 0
/// and always writes a 32-byte siginfo_t prefix (si_signo, si_code, pid,
/// uid, status).
fn wait_answer(i: usize, num: u64, which: u32, pid_word: i32,
               options: u32, status_ptr: bool) -> Answer {
    let is_waitid = num == LINUX_WAITID;
    if !is_waitid && pid_word < -1 {
        return Answer::Reply(0, E_CHILD);
    }
    if is_waitid && which > 1 {
        return Answer::Reply(0, E_INVAL);
    }
    let t = &mut tasks()[i];
    let mut zombie: Option<usize> = None;
    let mut live = false;
    for (ci, c) in t.children.iter().enumerate() {
        if !c.used || !child_matches(which, pid_word, c.pid) {
            continue;
        }
        if c.exited {
            if zombie.is_none() {
                zombie = Some(ci);
            }
        } else {
            live = true;
        }
    }
    if let Some(ci) = zombie {
        let c = t.children[ci];
        t.children[ci].used = false;
        let ws = wait_status(c.status);
        if is_waitid {
            let mut b = [0u8; FD_PAYLOAD_CAP];
            b[0..4].copy_from_slice(&(LINUX_SIGCHLD as u32).to_le_bytes());
            b[8..12].copy_from_slice(&1u32.to_le_bytes()); /* CLD_EXITED */
            b[16..20].copy_from_slice(&c.pid.to_le_bytes());
            b[24..28].copy_from_slice(&(c.status & 0xff).to_le_bytes());
            return Answer::ReplyBytes(0, LINUX_SIGINFO_BYTES, b);
        }
        if status_ptr {
            let mut b = [0u8; FD_PAYLOAD_CAP];
            b[0..4].copy_from_slice(&ws.to_le_bytes());
            return Answer::ReplyBytes(c.pid as u64, 4, b);
        }
        return Answer::Reply(c.pid as u64, STATUS_OK);
    }
    if options & LINUX_WNOHANG != 0 {
        if is_waitid {
            return Answer::ReplyBytes(0, LINUX_SIGINFO_BYTES, [0u8; FD_PAYLOAD_CAP]);
        }
        /* wait4 with WNOHANG and no exited child returns 0 without a
         * status write; Linux leaves the caller's status word untouched. */
        return Answer::Reply(0, STATUS_OK);
    }
    if live {
        return Answer::WaitBlock(which, pid_word, options);
    }
    Answer::Reply(0, E_CHILD)
}

pub fn next_wait_ns<K: Kernel>(k: &K) -> u64 {
    let now = k.now_ns();
    let mut best = aerosls_proto::kabi::TIMEOUT_NONE;
    for t in tasks().iter() {
        if !t.used {
            continue;
        }
        for f in t.fwd.iter() {
            if f.used && (f.pending == PENDING_POLL && f.pending_deadline != 0
                          || f.pending == PENDING_EPOLL && f.pending_deadline != 0
                          || f.pending == PENDING_SLEEP && f.pending_deadline != 0) {
                let rem = f.pending_deadline.saturating_sub(now);
                if rem < best {
                    best = rem;
                }
            }
        }
    }
    best
}

/// Little-endian read — the wire is the kernel's x86-64 struct, so LE is
/// native, but reading it byte-wise keeps the parse honest about that
/// instead of aliasing a packed buffer as a struct.
fn read_u64(buf: &[u8], off: usize) -> u64 {
    u64::from_le_bytes([
        buf[off],
        buf[off + 1],
        buf[off + 2],
        buf[off + 3],
        buf[off + 4],
        buf[off + 5],
        buf[off + 6],
        buf[off + 7],
    ])
}

/// The reply is the SAME struct back — num echoed, ret/status filled, args
/// zeroed — which is exactly what kernel/chan.c's `k_linux_deliver`
/// validates (72 bytes, num echo enforced by `linux_syscall_apply_reply`)
/// before mapping `status` through the §5.7 table. A send failure here can
/// only mean the child's end died mid-call: its own death woke its waiters,
/// so dropping the reply costs nothing but the log line.
fn reply<K: Kernel>(k: &K, ch_w: u32, tag: u32, num: u64, ret: u64, status: i32) {
    let mut payload = [0u8; LINUX_SYSCALL_REQ_BYTES];
    payload[0..8].copy_from_slice(&num.to_le_bytes());
    payload[56..64].copy_from_slice(&ret.to_le_bytes());
    payload[64..68].copy_from_slice(&status.to_le_bytes());
    if k.send(ch_w, tag, 0, &payload, &[], aerosls_proto::kabi::TIMEOUT_NONE).is_err() {
        /* No task context here: reply() is called from every arm of
         * service(), so the name is not in scope and this line says so
         * by name (`child=?`) rather than by silence. */
        enosys_log(0xF1F1, b"", b"[POSIX] linux reply send failed\n");
    }
}

/// The reply WITH a payload behind the header (E7 increment 12): the same
/// little-endian field writes as `reply()` — num at 0, ret at 56, status
/// left zeroed at 64 — then the payload bytes appended at 72, sent as one
/// message: exactly the shape kernel/chan.c's deliver validates (72 + n,
/// n bounded by the staged clamp, ret's shape checked against the
/// number). A send failure is reply()'s own (the child's end died
/// mid-call; dropping the reply costs nothing but the log line).
fn reply_bytes<K: Kernel>(k: &K, ch_w: u32, tag: u32, num: u64, ret: u64,
                          bytes: &[u8]) {
    let mut payload = [0u8; LINUX_SYSCALL_REQ_BYTES + FD_PAYLOAD_CAP];
    debug_assert!(bytes.len() <= FD_PAYLOAD_CAP);
    payload[0..8].copy_from_slice(&num.to_le_bytes());
    payload[56..64].copy_from_slice(&ret.to_le_bytes());
    payload[LINUX_SYSCALL_REQ_BYTES..LINUX_SYSCALL_REQ_BYTES + bytes.len()]
        .copy_from_slice(bytes);
    let total = LINUX_SYSCALL_REQ_BYTES + bytes.len();
    if k.send(ch_w, tag, 0, &payload[..total], &[],
              aerosls_proto::kabi::TIMEOUT_NONE)
        .is_err()
    {
        enosys_log(0xF1F1, b"", b"[POSIX] linux reply (payload) send failed\n");
    }
}

/// P1-E async SIGCHLD: a delivery riding on a parked forward's reply. The
/// header echoes the request number and carries the kernel's signal-frame
/// status marker instead of a normal success status, so chan.c routes it to
/// the signal-frame apply even though poll/read staged no 80-byte payload.
const SIGFRAME_REPLY_STATUS: i32 = 0x4C53_4746; /* "LSGF" */
fn reply_sigframe<K: Kernel>(k: &K, ch_w: u32, tag: u32, num: u64,
                             frame: &[u8; SIGDELIVER_BYTES]) {
    let mut payload = [0u8; LINUX_SYSCALL_REQ_BYTES + SIGDELIVER_BYTES];
    payload[0..8].copy_from_slice(&num.to_le_bytes());
    payload[56..64].copy_from_slice(&0u64.to_le_bytes());
    payload[64..68].copy_from_slice(&SIGFRAME_REPLY_STATUS.to_le_bytes());
    payload[LINUX_SYSCALL_REQ_BYTES..LINUX_SYSCALL_REQ_BYTES + SIGDELIVER_BYTES]
        .copy_from_slice(frame);
    let total = LINUX_SYSCALL_REQ_BYTES + SIGDELIVER_BYTES;
    if k.send(ch_w, tag, 0, &payload[..total], &[],
              aerosls_proto::kabi::TIMEOUT_NONE)
        .is_err()
    {
        enosys_log(0xF1F1, b"", b"[POSIX] linux signal-frame reply send failed\n");
    }
}

/// Append `v` in decimal at `off`; returns the new offset. Total for any
/// u64 (20 digits max), so a future widening cannot print a truncated
/// number, and clamped to the buffer so a caller can compose a line
/// without measuring first.
fn dec_into(buf: &mut [u8], off: usize, v: u64) -> usize {
    let mut digits = [0u8; 20];
    let mut nd = 0usize;
    let mut x = v;
    loop {
        digits[nd] = b'0' + (x % 10) as u8;
        nd += 1;
        x /= 10;
        if x == 0 {
            break;
        }
    }
    let mut off = off;
    while nd > 0 && off < buf.len() {
        nd -= 1;
        buf[off] = digits[nd];
        off += 1;
    }
    off
}

/// Append `v` as 16 lowercase hex digits at `off`; returns the new
/// offset. Fixed width, no alloc, no fmt (the target build has neither)
/// — the mmap grant's answer line (increment 16) carries an ADDRESS,
/// which is unreadable in decimal on a serial log, and 16 digits covers
/// every canonical x86-64 user address without a length probe. Clamped
/// like dec_into, so a caller composes a line without measuring first.
fn hex_into(buf: &mut [u8], off: usize, v: u64) -> usize {
    const DIGITS: &[u8; 16] = b"0123456789abcdef";
    let mut o = off;
    let mut i = 0;
    while i < 16 && o < buf.len() {
        buf[o] = DIGITS[((v >> ((15 - i) * 4)) & 0xF) as usize];
        o += 1;
        i += 1;
    }
    o
}

/// Append `src` at `off`; returns the new offset (clamped to the buffer).
fn push_bytes(buf: &mut [u8], off: usize, src: &[u8]) -> usize {
    let n = src.len().min(buf.len().saturating_sub(off));
    buf[off..off + n].copy_from_slice(&src[..n]);
    off + n
}

/// Signed decimal at `off`: an openat dirfd is Linux's `int`, and its
/// interesting values are NEGATIVE (`AT_FDCWD` is -100), so the sign is
/// part of the fact being recorded. `unsigned_abs` keeps even i64::MIN
/// printable.
fn dec_i_into(buf: &mut [u8], off: usize, v: i64) -> usize {
    if v < 0 {
        let off = push_bytes(buf, off, b"-");
        dec_into(buf, off, v.unsigned_abs())
    } else {
        dec_into(buf, off, v as u64)
    }
}

/// A hexadecimal word at `off` WITHOUT the fixed 16-digit padding
/// `hex_into` prints for addresses: a flag word reads as itself
/// (`0x88000`), not as a wall of zeroes. Zero prints as `0`.
fn hex_short_into(buf: &mut [u8], off: usize, v: u64) -> usize {
    const DIGITS: &[u8; 16] = b"0123456789abcdef";
    let mut off = off;
    let mut started = false;
    for i in (0..16u32).rev() {
        let nib = ((v >> (i * 4)) & 0xF) as usize;
        if nib != 0 || started || i == 0 {
            off = push_bytes(buf, off, &[DIGITS[nib]]);
            started = true;
        }
    }
    off
}

/// The openat refusal line: ` -> ENOSYS openat dirfd=<signed> flags=0x<hex>`
/// plus any bit outside the measured set by name and the pathname the
/// kernel attached. TG-1's live run answered exactly ONE required number
/// with ENOSYS — 257 — so this line's job is to say WHICH of the arm's
/// refusals fired from the request itself rather than from a re-reading of
/// the arm's source: a dirfd that is not `AT_FDCWD` reads as its own signed
/// value, an unmeasured flag bit reads as `unmeasured=0x…`, and a pathname
/// the NUL rule cannot read reads as `<unreadable>`. Nothing here
/// re-decides the answer; it records the words that produced it.
fn fmt_openat_refusal_line(buf: &mut [u8], dirfd: i64, flags: u32,
                           payload: &[u8]) -> usize {
    let mut off = push_bytes(buf, 0, b" -> ENOSYS openat dirfd=");
    off = dec_i_into(buf, off, dirfd);
    off = push_bytes(buf, off, b" flags=0x");
    off = hex_short_into(buf, off, flags as u64);
    let unmeasured = flags & !LO_KNOWN;
    if unmeasured != 0 {
        off = push_bytes(buf, off, b" unmeasured=0x");
        off = hex_short_into(buf, off, unmeasured as u64);
    }
    off = push_bytes(buf, off, b" path=\"");
    match path_arg(payload, 0) {
        Some(p) => off = push_bytes(buf, off, p.as_bytes()),
        None => off = push_bytes(buf, off, b"<unreadable>"),
    }
    push_bytes(buf, off, b"\"\n")
}

/// One ENOSYS/protocol log line, host-build tolerant (entry.rs's klog is
/// the target-feature serial path; on host fakes the answers still run,
/// they just stay quiet).
///
/// Increment 14's composer: `prefix`, `sig_no` in decimal, `suffix` —
/// no alloc, no fmt (the target build has neither). Signal numbers are
/// 1..=SIG_MAX (two digits), but the digit loop is total for any u64 so
/// a widening cannot print a truncated number, and `sig=` sits at the
/// FRONT of every line this makes — enosys_log's 72-byte cap truncates
/// the tail, never the number that identifies the signal.
fn fmt_sig_line(buf: &mut [u8], prefix: &[u8], sig_no: u64, suffix: &[u8]) -> usize {
    let off = push_bytes(buf, 0, prefix);
    let off = dec_into(buf, off, sig_no);
    push_bytes(buf, off, suffix)
}

/// The granted anonymous-map line: ` ok mmap -> 0x<16 hex> len=<len>
/// prot=<prot>` plus a newline. The address is hex because an address is
/// unreadable in decimal; the request's length and protection stay decimal,
/// the same words the refusal lines carry and the firstuser guard checker
/// parses.
fn fmt_mmap_grant_line(buf: &mut [u8], addr: u64, len: u64, prot: u64) -> usize {
    let mut off = push_bytes(buf, 0, b" ok mmap -> 0x");
    off = hex_into(buf, off, addr);
    off = push_bytes(buf, off, b" len=");
    off = dec_into(buf, off, len);
    off = push_bytes(buf, off, b" prot=");
    off = dec_into(buf, off, prot);
    push_bytes(buf, off, b"\n")
}

/// The mmap refusal line: ` -> <errno> mmap(len=<len>, prot=<prot>,
/// flags=<flags>)`. The request's words are decimal, and the prefix names
/// whether the ENOSYS arm or the errno ladder refused the shape. The
/// returned buffer is the `extra` tail `enosys_log` writes; no trailing
/// newline is added here, matching the two callers' previous composition.
fn fmt_mmap_refusal_line(buf: &mut [u8], status: i32, len: u64, prot: u64,
                         flags: u64) -> usize {
    let mut off = push_bytes(buf, 0, b" -> ");
    off = push_bytes(buf, off,
        if status == E_NOSYS { b"ENOSYS mmap(len=" }
        else if status == E_PERM { b"EPERM mmap(len=" }
        else if status == E_INVAL { b"EINVAL mmap(len=" }
        else { b"ENOMEM mmap(len=" });
    off = dec_into(buf, off, len);
    off = push_bytes(buf, off, b", prot=");
    off = dec_into(buf, off, prot);
    off = push_bytes(buf, off, b", flags=");
    off = dec_into(buf, off, flags);
    push_bytes(buf, off, b")")
}

/// Increment 21: the gate tenant's file-class read offset, in hex (klog's
/// own encoding). Target builds only — the host fakes have no serial path,
/// exactly like enosys_log.
fn gate_read_log(off: u64) {
    #[cfg(feature = "target")]
    {
        crate::entry::klog(b"[E7-GATE] read off=", off as u32, b"");
    }
    #[cfg(not(feature = "target"))]
    {
        let _ = off;
    }
}

/// CRC-32 (IEEE 802.3, reflected, poly 0xEDB88320), carried as the
/// UN-FINALIZED state so successive file writes chain without a buffer.
/// The close line finalizes it with the same `^ 0xFFFF_FFFF` the proto
/// manifest CRC uses, so a host `zlib.crc32` over the fixture's 64 KiB of
/// 0x5A reproduces the published number exactly.
#[cfg(any(feature = "e7_go_gate", test))]
fn gate_crc32_update(mut crc: u32, data: &[u8]) -> u32 {
    for &b in data {
        crc ^= b as u32;
        for _ in 0..8 {
            crc = if crc & 1 != 0 {
                (crc >> 1) ^ 0xEDB8_8320
            } else {
                crc >> 1
            };
        }
    }
    crc
}

/// G1.5's explicit checksum evidence: the destination file's close names
/// the byte count it accepted and the CRC-32 of exactly those bytes.
#[cfg(feature = "e7_go_gate")]
fn gate_copy_sum_log(bytes: u64, crc: u32) {
    #[cfg(feature = "target")]
    {
        let mut extra = [0u8; 32];
        let mut off = push_bytes(&mut extra, 0, b"crc32=0x");
        off = hex_into(&mut extra, off, crc as u64);
        crate::entry::klog(b"[GTG] copy bytes", bytes as u32, &extra[..off]);
    }
    #[cfg(not(feature = "target"))]
    {
        let _ = (bytes, crc);
    }
}

fn enosys_log(tag_num: u32, child: &[u8], extra: &[u8]) {
    #[cfg(feature = "target")]
    {
        /* 192, not 72: the measured refusals carry their request's
         * own words (openat's dirfd/flags/path, mmap's len/prot/flags)
         * behind `child=<name>`, and a truncated line would hide the
         * fact it exists to record. */
        let mut line = [0u8; 192];
        let mut off = 0;
        line[off..off + 6].copy_from_slice(b"child=");
        off += 6;
        let name: &[u8] = if child.is_empty() { b"?" } else { child };
        let n = name.len().min(24);
        line[off..off + n].copy_from_slice(&name[..n]);
        off += n;
        let e = extra.len().min(line.len() - off);
        line[off..off + e].copy_from_slice(&extra[..e]);
        off += e;
        crate::entry::klog(b"[E7] linux: num=", tag_num, &line[..off]);
    }
    #[cfg(not(feature = "target"))]
    {
        let _ = (tag_num, child, extra);
    }
}

/// A parked child's endpoint went away while its request was pending
/// (E7 increment 24): the exchange can never be answered, so the slot goes
/// with the task — the recv CLOSE arm's own teardown, reached through a
/// PEEK because the pending request means `service` deliberately skips the
/// recv that would consume the close. Without this, a child killed while
/// blocked on a console read or a poll would leave a used slot and its VFS
/// task behind forever.
fn reap_pending_if_closed<K: Kernel, A: BufferAlloc>(
    k: &K,
    i: usize,
    f: usize,
    vfs: &mut Vfs<K, A>,
) {
    if let Ok(kind) = k.poll(tasks()[i].fwd[f].ch_r) {
        if kind == aerosls_proto::CH_KIND_CLOSE {
            let vt = tasks()[i].vfs_task;
            let _ = vfs.exit_task(vt);
            tasks()[i].used = false;
        }
    }
}

/// Drain every tracked child's channel: answer what is queued, reap what
/// exited. One non-blocking recv per child per pass — the same poll shape
/// as the console arm of the entry loop — so it is safe to call from the
/// loop's hot path, and the quiesce wait set (append_wait) is what turns a
/// parked sidecar into a woken one.
///
/// `console` is the entry loop's CharNode — the fd table's console slots
/// name it, this function performs on it (increment 5), and the loop's own
/// pump drains what lands there to the kernel console channel on the next
/// pass, so a write becomes serial output without a second path.
fn task_effective_pid<K: Kernel>(k: &K, idx: usize) -> u32 {
    if tasks()[idx].pid != 0 {
        return tasks()[idx].pid;
    }
    let mut name = [0u8; 48];
    let nlen = tasks()[idx].name_len;
    name[..nlen].copy_from_slice(&tasks()[idx].name[..nlen]);
    let n = core::str::from_utf8(&name[..nlen]).unwrap_or("");
    k.sidecar_pid(n, tasks()[idx].partition)
}

fn task_identity_rows<K: Kernel>(
    k: &K,
    caller: usize,
    caller_sig: &SigState,
) -> [Option<(u32, u32, u32)>; MAX_LINUX_TASKS] {
    let mut rows = [None; MAX_LINUX_TASKS];
    for j in 0..MAX_LINUX_TASKS {
        if !tasks()[j].used {
            continue;
        }
        let mut pid = task_effective_pid(k, j);
        if pid == 0 && j == caller && caller_sig.tid != 0 {
            pid = caller_sig.tid as u32;
        }
        let tid = tasks()[j].sig.tid as u32;
        let pgid = if tasks()[j].pgid != 0 {
            tasks()[j].pgid
        } else if pid != 0 {
            pid
        } else {
            tid
        };
        rows[j] = Some((pid, tid, pgid));
    }
    rows
}

fn deliver_target_handler<K: Kernel>(k: &K, target: usize, signo: u64,
                                     payload: SigPayload) -> Answer {
    let mut trial = tasks()[target].sig;
    if !sig_add_pending_with_payload(&mut trial, signo, payload) {
        return Answer::Reply(0, E_AGAIN);
    }
    let frame = match pending_handler_frame(&mut trial, signo) {
        Some(f) => f,
        None => {
            if !sig_add_pending_with_payload(&mut tasks()[target].sig, signo, payload) {
                return Answer::Reply(0, E_AGAIN);
            }
            return Answer::Reply(0, STATUS_OK);
        }
    };
    let mut parked: Option<(u32, u32, u64)> = None;
    for tf in 0..MAX_LINUX_FORWARDS {
        if !tasks()[target].fwd[tf].used {
            continue;
        }
        let p = tasks()[target].fwd[tf].pending;
        if p == PENDING_READ || p == PENDING_POLL || p == PENDING_EPOLL
            || p == PENDING_FDREAD {
            let num = match p {
                PENDING_READ | PENDING_FDREAD => LINUX_READ,
                PENDING_POLL => LINUX_POLL,
                _ => LINUX_EPOLL_PWAIT,
            };
            parked = Some((tasks()[target].fwd[tf].ch_w,
                           tasks()[target].fwd[tf].pending_tag, num));
            tasks()[target].fwd[tf].pending = PENDING_NONE;
            break;
        }
    }
    if let Some((ch_w, tag, num)) = parked {
        tasks()[target].sig = trial;
        let mut name = [0u8; 48];
        let nlen = tasks()[target].name_len;
        name[..nlen].copy_from_slice(&tasks()[target].name[..nlen]);
        let mut ex = [0u8; 64];
        let n = fmt_sig_line(&mut ex, b" sig=", signo,
                             b" handler -> frame on parked fd wait (target)\n");
        enosys_log(num as u32, &name[..nlen], &ex[..n]);
        reply_sigframe(k, ch_w, tag, num, &frame);
        return Answer::Reply(0, STATUS_OK);
    }
    let pid = task_effective_pid(k, target);
    if pid != 0 && k.linux_sig_futex_deliver(pid, &frame) {
        tasks()[target].sig = trial;
        let mut name = [0u8; 48];
        let nlen = tasks()[target].name_len;
        name[..nlen].copy_from_slice(&tasks()[target].name[..nlen]);
        let mut ex = [0u8; 64];
        let n = fmt_sig_line(&mut ex, b" sig=", signo,
                             b" handler -> frame on futex wait (target)\n");
        enosys_log(LINUX_KILL as u32, &name[..nlen], &ex[..n]);
        return Answer::Reply(0, STATUS_OK);
    }
    if !sig_add_pending_with_payload(&mut tasks()[target].sig, signo, payload) {
        return Answer::Reply(0, E_AGAIN);
    }
    Answer::Reply(0, STATUS_OK)
}
fn kill_target_row<K: Kernel, A: BufferAlloc>(
    k: &K,
    vfs: &mut Vfs<K, A>,
    target: usize,
    signo: u64,
) {
    let pid = task_effective_pid(k, target);
    if pid == 0 {
        return;
    }
    let pidx = tasks()[target].parent_idx;
    if pidx >= 0 {
        let pi = pidx as usize;
        if pi < MAX_LINUX_TASKS && tasks()[pi].used {
            let st = (signo as u32) & 0x7f;
            for c in tasks()[pi].children.iter_mut() {
                if c.used && c.pid == pid && !c.exited {
                    c.exited = true;
                    c.status = st;
                    break;
                }
            }
            tasks()[pi].sig.pending |= 1u64 << (LINUX_SIGCHLD - 1);
            let parent_pid = task_effective_pid(k, pi);
            let mut trial = tasks()[pi].sig;
            if let Some(frame) = pending_handler_frame(&mut trial, LINUX_SIGCHLD) {
                if parent_pid != 0 && k.linux_sig_futex_deliver(parent_pid, &frame) {
                    tasks()[pi].sig = trial;
                }
            }
        }
    }
    k.proc_kill(pid);
    let vt = tasks()[target].vfs_task;
    let _ = vfs.exit_task(vt);
    tasks()[target].used = false;
}

/// Apply a validated signal to one non-caller target row and report its
/// syscall status to the sender.
fn apply_cross_signal<K: Kernel, A: BufferAlloc>(
    k: &K,
    vfs: &mut Vfs<K, A>,
    target: usize,
    signo: u64,
    payload: SigPayload,
) -> i32 {
    match sig_target_decide(&tasks()[target].sig, signo) {
        TargetDecision::Reply(st) => st,
        TargetDecision::Pending => {
            if sig_add_pending_with_payload(&mut tasks()[target].sig, signo, payload) {
                STATUS_OK
            } else {
                E_AGAIN
            }
        }
        TargetDecision::Handler => match deliver_target_handler(k, target, signo, payload) {
            Answer::Reply(_, st) => st,
            _ => STATUS_OK,
        },
        TargetDecision::Kill(s) => {
            kill_target_row(k, vfs, target, s);
            STATUS_OK
        }
    }
}

/// Apply kill to every task row in process group `pgid`. The signal is
/// validated before any target mutates; the caller keeps sig_self_deliver so
/// a self handler frame or self-kill keeps its Answer.
fn kill_group_answer<K: Kernel, A: BufferAlloc>(
    k: &K,
    vfs: &mut Vfs<K, A>,
    caller: usize,
    rows: &[Option<(u32, u32, u32)>; MAX_LINUX_TASKS],
    pgid: u32,
    signo: u64,
    payload: SigPayload,
    caller_sig: &mut SigState,
) -> Answer {
    let mut targets = [0usize; MAX_LINUX_TASKS];
    let n = match_pgid_targets(rows, pgid, &mut targets);
    if n == 0 {
        return Answer::Reply(0, E_TARGET);
    }
    if signo > SIG_MAX as u64 {
        return Answer::Reply(0, E_INVAL);
    }
    if signo == 0 {
        return Answer::Reply(0, STATUS_OK);
    }
    let mut status = STATUS_OK;
    let mut caller_in_group = false;
    for idx in 0..n {
        let target = targets[idx];
        if target == caller {
            caller_in_group = true;
            continue;
        }
        let st = apply_cross_signal(k, vfs, target, signo, payload);
        if st != STATUS_OK && status == STATUS_OK {
            status = st;
        }
    }
    if caller_in_group {
        match sig_self_deliver(caller_sig, signo, payload) {
            Answer::Reply(_, st) => {
                if st != STATUS_OK && status == STATUS_OK {
                    status = st;
                }
            }
            other => return other,
        }
    }
    Answer::Reply(0, status)
}

/// Decode the 128-byte Linux siginfo_t that the kernel copied behind a
/// rt_sigqueueinfo / rt_tgsigqueueinfo request. Linux requires si_code to
/// be negative and not SI_TKILL (a caller cannot fake a kernel signal);
/// si_pid and si_uid are overwritten by the sender's identity below, while
/// si_code and si_value are queued with the instance.
fn sigqueue_payload(payload: &[u8]) -> Result<SigPayload, i32> {
    if payload.len() < SIGINFO_BYTES {
        return Err(E_INVAL);
    }
    let code = read_u64(payload, 8) as u32 as i32;
    if code >= 0 || code == SI_TKILL_CODE {
        return Err(E_PERM);
    }
    Ok(SigPayload {
        code,
        pid: 0,
        value: read_u64(payload, 24),
    })
}

fn kill_tgkill_answer<K: Kernel, A: BufferAlloc>(
    k: &K,
    vfs: &mut Vfs<K, A>,
    caller: usize,
    num: u64,
    args: &[u64; 6],
    payload: &[u8],
    caller_sig: &mut SigState,
) -> Answer {
    let rows = task_identity_rows(k, caller, caller_sig);
    let is_sigqueue = num == LINUX_RT_SIGQUEUEINFO || num == LINUX_RT_TGSIGQUEUEINFO;
    let mut sig_payload = SigPayload::NONE;
    if is_sigqueue {
        let mut p = match sigqueue_payload(payload) {
            Ok(p) => p,
            Err(e) => return Answer::Reply(0, e),
        };
        let sender = task_effective_pid(k, caller);
        p.pid = if sender != 0 { sender } else { caller_sig.tid as u32 };
        sig_payload = p;
    }
    if num == LINUX_KILL || num == LINUX_RT_SIGQUEUEINFO {
        let pid_i = args[0] as u32 as i32;
        let signo = args[1];
        if is_sigqueue && (signo == 0 || signo > SIG_MAX as u64) {
            return Answer::Reply(0, E_INVAL);
        }
        if pid_i < 0 {
            let pgid = (pid_i as i64).unsigned_abs() as u32;
            return kill_group_answer(k, vfs, caller, &rows, pgid, signo,
                                     sig_payload, caller_sig);
        }
        if pid_i == 0 {
            let pgid = match rows[caller] {
                Some((_, _, g)) => g,
                None => 0,
            };
            return kill_group_answer(k, vfs, caller, &rows, pgid, signo,
                                     sig_payload, caller_sig);
        }
        let mut t = match_kill_target(&rows, pid_i as u32);
        if t.is_none() && caller_sig.tid != 0
            && args[0] as u32 == caller_sig.tid as u32
        {
            t = Some(caller);
        }
        let target = match t {
            Some(t) => t,
            None => return Answer::Reply(0, E_TARGET),
        };
        if target == caller {
            return sig_self_deliver(caller_sig, signo, sig_payload);
        }
        return Answer::Reply(0, apply_cross_signal(k, vfs, target, signo,
                                                   sig_payload));
    }
    let tgid_i = args[0] as u32 as i32;
    let tid_i = args[1] as u32 as i32;
    let signo = args[2];
    if is_sigqueue && (signo == 0 || signo > SIG_MAX as u64) {
        return Answer::Reply(0, E_INVAL);
    }
    let mut t = if tgid_i <= 0 || tid_i <= 0 {
        None
    } else {
        match_tgkill_target(&rows, tgid_i as u32, tid_i as u32)
    };
    if t.is_none() && caller_sig.tid != 0
        && args[0] as u32 == caller_sig.tid as u32
        && args[1] as u32 == caller_sig.tid as u32
    {
        t = Some(caller);
    }
    let target = match t {
        Some(t) => t,
        None => return Answer::Reply(0, E_TARGET),
    };
    if target == caller {
        return sig_self_deliver(caller_sig, signo, sig_payload);
    }
    Answer::Reply(0, apply_cross_signal(k, vfs, target, signo, sig_payload))
}

/// Retry a parked blocking pipe read (PENDING_FDREAD). Returns true when the
/// wait is resolved (answered, or refused) and the pending bit cleared.
fn retry_file_read_wait<K: Kernel, A: BufferAlloc>(
    k: &K,
    vfs: &mut Vfs<K, A>,
    i: usize,
    f: usize,
    name_buf: &[u8],
    nlen: usize,
) -> bool {
    let tag = tasks()[i].fwd[f].pending_tag;
    let lfd = tasks()[i].fwd[f].pending_arg as usize;
    let want = tasks()[i].fwd[f].pending_len;
    let ch_w = tasks()[i].fwd[f].ch_w;
    let vt = tasks()[i].vfs_task;
    if lfd >= LINUX_MAX_FDS {
        tasks()[i].fwd[f].pending = PENDING_NONE;
        reply(k, ch_w, tag, LINUX_READ, 0, E_BADF);
        return true;
    }
    let s = tasks()[i].fds[lfd];
    if !s.used || s.kind != FD_KIND_FILE {
        tasks()[i].fwd[f].pending = PENDING_NONE;
        reply(k, ch_w, tag, LINUX_READ, 0, E_BADF);
        return true;
    }
    let mut buf = [0u8; FD_PAYLOAD_CAP];
    match vfs.read(vt, s.vfs_fd, &mut buf[..want.min(FD_PAYLOAD_CAP)]) {
        Ok(n) => {
            tasks()[i].fwd[f].pending = PENDING_NONE;
            enosys_log(LINUX_READ as u32, name_buf, b" ok + payload (pipe waited)\n");
            reply_bytes(k, ch_w, tag, LINUX_READ, n as u64, &buf[..n]);
            true
        }
        Err(e) if e == Errno::EAgain => false, /* still empty: stay parked */
        Err(e) => {
            tasks()[i].fwd[f].pending = PENDING_NONE;
            reply(k, ch_w, tag, LINUX_READ, 0, cap_of(e));
            true
        }
    }
}

pub fn service<K: Kernel, A: BufferAlloc>(
    k: &K,
    console: &CharNode,
    vfs: &mut Vfs<K, A>,
    net: Option<&mut Box<dyn SocketOps>>,
) {
    /* One clock sample per pass (E7 increment 24): every parked poll's
     * deadline below is measured against the same now, so two waits that
     * expire together resolve in the same pass. */
    let now_ns = k.now_ns();
    /* M1: reborrowed per task, never held across an iteration, so every
     * Linux task's network arm reaches the one manifest-owned client. */
    let mut net = net;
    for i in 0..MAX_LINUX_TASKS {
      for f in 0..MAX_LINUX_FORWARDS {
        if !tasks()[i].used || !tasks()[i].fwd[f].used {
            continue;
        }
        let ch_r = tasks()[i].fwd[f].ch_r;
        let ch_w = tasks()[i].fwd[f].ch_w;
        let partition = tasks()[i].partition;
        let mut name_buf = [0u8; 48];
        let nlen = tasks()[i].name_len;
        name_buf[..nlen].copy_from_slice(&tasks()[i].name[..nlen]);

        /* E7 increment 24 (the waiting half): a parked exchange has no
         * queued request — the child is blocked in the kernel awaiting
         * this reply — so readiness and the deadline are checked BEFORE
         * the recv. Still not resolvable: stay parked (a finite poll's
         * wake comes from the entry loop's next_wait_ns deadline; a
         * blocking read's from console input on the channel set). */
        /* E7 increment 27: a signal can end a park. Checked BEFORE readiness
         * — a readable console and an interrupting signal in the same pass is
         * a race with no wrong answer here, and answering the read would hide
         * the signal for as long as the caller keeps reading. The pending bit
         * is cleared because the wake consumes it: Linux delivers the signal,
         * it does not leave it queued for the next park as well. */
        if tasks()[i].fwd[f].pending != PENDING_NONE {
            /* P1-E async SIGCHLD: a parent parked in poll/read wakes to RUN
             * its SIGCHLD handler. The pending bit is consumed into a real
             * 80-byte frame reply (the same delivery request tkill builds),
             * not answered -EINTR. Only shared-fd waits (read/poll) take this
             * path; wait4 keeps its child-status answer. */
            let pending = tasks()[i].fwd[f].pending;
            if pending == PENDING_READ || pending == PENDING_POLL
                || pending == PENDING_EPOLL || pending == PENDING_FDREAD {
                if let Some(no) = pending_handler_next(&tasks()[i].sig) {
                    /* An epoll_pwait temporary sigmask is restored before
                     * the delivery decision: a signal the pre-call mask
                     * blocks still interrupts the wait with -EINTR and stays
                     * pending; a frame carries the pre-call mask. */
                    if pending == PENDING_EPOLL {
                        if let Some(old) = tasks()[i].fwd[f].pending_sigmask.take() {
                            let bit = 1u64 << (no - 1);
                            tasks()[i].sig.mask = old;
                            if old & bit != 0 {
                                let tag = tasks()[i].fwd[f].pending_tag;
                                tasks()[i].fwd[f].pending = PENDING_NONE;
                                let mut ex = [0u8; 64];
                                let n = fmt_sig_line(&mut ex, b" sig=", no,
                                    b" -> -EINTR mask restored on epoll wait
");
                                enosys_log(LINUX_EPOLL_PWAIT as u32,
                                           &name_buf[..nlen], &ex[..n]);
                                reply(k, ch_w, tag, LINUX_EPOLL_PWAIT, 0, E_INTR);
                                continue;
                            }
                        }
                    }
                    if let Some(frame) = pending_handler_frame(&mut tasks()[i].sig,
                                                                no) {
                        let tag = tasks()[i].fwd[f].pending_tag;
                        let num = match pending {
                            PENDING_READ | PENDING_FDREAD => LINUX_READ,
                            PENDING_POLL => LINUX_POLL,
                            _ => LINUX_EPOLL_PWAIT,
                        };
                        tasks()[i].fwd[f].pending = PENDING_NONE;
                        let mut ex = [0u8; 64];
                        let n = fmt_sig_line(&mut ex, b" sig=", no,
                                             b" handler -> frame on parked fd wait (target)
");
                        enosys_log(num as u32, &name_buf[..nlen], &ex[..n]);
                        reply_sigframe(k, ch_w, tag, num, &frame);
                        continue;
                    }
                }
            }
            if tasks()[i].fwd[f].pending == PENDING_EPOLL {
                if let Some(old) = tasks()[i].fwd[f].pending_sigmask.take() {
                    tasks()[i].sig.mask = old;
                }
            }
            /* P1-E: a zombie child's wait status is answered before a
             * pending SIGCHLD handler can turn the wait into -EINTR; the
             * shell must see the child's exit status, not a signal race. */
            if pending == PENDING_WAIT {
                let tag = tasks()[i].fwd[f].pending_tag;
                let which = tasks()[i].fwd[f].pending_wait_which;
                let pid_word = tasks()[i].fwd[f].pending_wait_pid;
                let opts = tasks()[i].fwd[f].pending_wait_opts;
                let is_waitid = tasks()[i].fwd[f].pending_waitid;
                let status_ptr = tasks()[i].fwd[f].pending_len != 0;
                let wnum = if is_waitid { LINUX_WAITID } else { LINUX_WAIT4 };
                match wait_answer(i, wnum, which, pid_word, opts, status_ptr) {
                    Answer::Reply(ret, status) => {
                        tasks()[i].fwd[f].pending = PENDING_NONE;
                        enosys_log(wnum as u32, &name_buf[..nlen], b" wait wake\n");
                        reply(k, ch_w, tag, wnum, ret, status);
                        continue;
                    }
                    Answer::ReplyBytes(ret, len, bytes) => {
                        tasks()[i].fwd[f].pending = PENDING_NONE;
                        enosys_log(wnum as u32, &name_buf[..nlen], b" wait wake\n");
                        reply_bytes(k, ch_w, tag, wnum, ret, &bytes[..len]);
                        continue;
                    }
                    _ => {}
                }
            }
            if let Some(no) = park_interrupt(&tasks()[i].sig) {
                let tag = tasks()[i].fwd[f].pending_tag;
                let num = match tasks()[i].fwd[f].pending {
                    PENDING_READ | PENDING_FDREAD => LINUX_READ,
                    PENDING_POLL => LINUX_POLL,
                    PENDING_EPOLL => LINUX_EPOLL_PWAIT,
                    _ => tasks()[i].fwd[f].pending_arg,
                };
                sig_consume_pending(&mut tasks()[i].sig, no);
                tasks()[i].fwd[f].pending = PENDING_NONE;
                let mut ex = [0u8; 64];
                let n = fmt_sig_line(&mut ex, b" sig=", no,
                                     b" -> -EINTR on a parked forward\n");
                enosys_log(num as u32, &name_buf[..nlen], &ex[..n]);
                reply(k, ch_w, tag, num, 0, E_INTR);
                continue;
            }
        }

        match tasks()[i].fwd[f].pending {
            PENDING_WAIT => {
                let tag = tasks()[i].fwd[f].pending_tag;
                let which = tasks()[i].fwd[f].pending_wait_which;
                let pid_word = tasks()[i].fwd[f].pending_wait_pid;
                let opts = tasks()[i].fwd[f].pending_wait_opts;
                let is_waitid = tasks()[i].fwd[f].pending_waitid;
                let status_ptr = tasks()[i].fwd[f].pending_len != 0;
                let wnum = if is_waitid { LINUX_WAITID } else { LINUX_WAIT4 };
                match wait_answer(i, wnum, which, pid_word, opts, status_ptr) {
                    Answer::Reply(ret, status) => {
                        tasks()[i].fwd[f].pending = PENDING_NONE;
                        enosys_log(wnum as u32, &name_buf[..nlen], b" wait wake\n");
                        reply(k, ch_w, tag, wnum, ret, status);
                    }
                    Answer::ReplyBytes(ret, len, bytes) => {
                        tasks()[i].fwd[f].pending = PENDING_NONE;
                        enosys_log(wnum as u32, &name_buf[..nlen], b" wait wake\n");
                        reply_bytes(k, ch_w, tag, wnum, ret, &bytes[..len]);
                    }
                    _ => {}
                }
                if tasks()[i].fwd[f].pending != PENDING_NONE {
                    reap_pending_if_closed(k, i, f, vfs);
                }
                continue;
            }
            PENDING_SLEEP => {
                let tag = tasks()[i].fwd[f].pending_tag;
                let num = tasks()[i].fwd[f].pending_arg;
                let deadline = tasks()[i].fwd[f].pending_deadline;
                if now_ns >= deadline {
                    tasks()[i].fwd[f].pending = PENDING_NONE;
                    enosys_log(num as u32, &name_buf[..nlen],
                               b" sleep wake\n");
                    reply(k, ch_w, tag, num, 0, STATUS_OK);
                }
                continue;
            }
            PENDING_READ => {
                let tag = tasks()[i].fwd[f].pending_tag;
                let want = tasks()[i].fwd[f].pending_arg as usize;
                match console_read_answer(console, want) {
                    Answer::ReadWait(_) => {} /* still empty: stay parked */
                    Answer::ReplyBytes(ret, len, bytes) => {
                        tasks()[i].fwd[f].pending = PENDING_NONE;
                        enosys_log(LINUX_READ as u32, &name_buf[..nlen],
                                   b" ok + payload (waited)\n");
                        reply_bytes(k, ch_w, tag, LINUX_READ, ret,
                                    &bytes[..len]);
                    }
                    Answer::Reply(ret, status) => {
                        tasks()[i].fwd[f].pending = PENDING_NONE;
                        enosys_log(LINUX_READ as u32, &name_buf[..nlen],
                                   b" read wait failed\n");
                        reply(k, ch_w, tag, LINUX_READ, ret, status);
                    }
                    _ => {
                        tasks()[i].fwd[f].pending = PENDING_NONE;
                        reply(k, ch_w, tag, LINUX_READ, 0, E_NOSYS);
                    }
                }
                if tasks()[i].fwd[f].pending != PENDING_NONE {
                    reap_pending_if_closed(k, i, f, vfs);
                    continue;
                }
            }
            PENDING_FDREAD => {
                if !retry_file_read_wait(k, vfs, i, f, &name_buf[..nlen], nlen) {
                    reap_pending_if_closed(k, i, f, vfs);
                }
                continue;
            }
            PENDING_EPOLL => {
                let tag = tasks()[i].fwd[f].pending_tag;
                let epfd = tasks()[i].fwd[f].pending_arg;
                let maxev = tasks()[i].fwd[f].pending_len;
                let deadline = tasks()[i].fwd[f].pending_deadline;
                let vt = tasks()[i].vfs_task;
                let fds_copy = tasks()[i].fds;
                let mut out = [0u8; LINUX_EPOLL_PAYLOAD_BYTES];
                let ready = epoll_scan(&fds_copy, epfd, maxev, &mut out,
                    &mut net, console,
                    &mut |vfs_fd, events| {
                        let mut pf = [PollFd { fd: vfs_fd, events,
                                              revents: 0 }];
                        match vfs.poll(vt, &mut pf) {
                            Ok(_) => Some(pf[0].revents),
                            Err(_) => None,
                        }
                    });
                if ready > 0 || poll_expired(deadline, now_ns) {
                    tasks()[i].fwd[f].pending = PENDING_NONE;
                    if let Some(old) = tasks()[i].fwd[f].pending_sigmask.take() {
                        tasks()[i].sig.mask = old;
                    }
                    enosys_log(LINUX_EPOLL_PWAIT as u32, &name_buf[..nlen],
                               b" epoll wake\n");
                    reply_bytes(k, ch_w, tag, LINUX_EPOLL_PWAIT,
                                ready as u64,
                                &out[..ready * LINUX_EPOLL_EVENT_BYTES]);
                } else {
                    reap_pending_if_closed(k, i, f, vfs);
                    continue;
                }
            }
            PENDING_POLL => {
                let tag = tasks()[i].fwd[f].pending_tag;
                let nfds = tasks()[i].fwd[f].pending_arg as usize;
                let len = tasks()[i].fwd[f].pending_len;
                let deadline = tasks()[i].fwd[f].pending_deadline;
                let vt = tasks()[i].vfs_task;
                let fds_copy = tasks()[i].fds;
                let mut arr = tasks()[i].fwd[f].pending_bytes;
                let ready = poll_scan(&fds_copy, &mut net, &mut arr, nfds, console,
                    &mut |vfs_fd, events| {
                        let mut pf = [PollFd { fd: vfs_fd, events,
                                              revents: 0 }];
                        match vfs.poll(vt, &mut pf) {
                            Ok(_) => Some(pf[0].revents),
                            Err(_) => None,
                        }
                    });
                if ready > 0 || poll_expired(deadline, now_ns) {
                    tasks()[i].fwd[f].pending = PENDING_NONE;
                    if len == 0 {
                        enosys_log(LINUX_POLL as u32, &name_buf[..nlen],
                                   b" poll timeout (no fds)\n");
                        reply(k, ch_w, tag, LINUX_POLL, 0, STATUS_OK);
                    } else {
                        enosys_log(LINUX_POLL as u32, &name_buf[..nlen],
                                   b" poll wake\n");
                        reply_bytes(k, ch_w, tag, LINUX_POLL,
                                    ready as u64, &arr[..len]);
                    }
                } else {
                    reap_pending_if_closed(k, i, f, vfs);
                    continue;
                }
            }
            _ => {}
        }

        /* The recv buffer now carries the fd class's attached bytes
         * behind the header: 72 + the mirror of LINUX_FD_WRITE_CHUNK.
         * Undersize would be ERR_BUFSZ — which does NOT consume the
         * message (transport spec §3.4) — so this capacity is what stops
         * a write from wedging its own channel. */
        let mut buf = [0u8; LINUX_SYSCALL_REQ_BYTES + RECV_ATTACH_CAP];
        let mut slots = [GrantedCap::default(); 1];
        let rr = match k.recv(ch_r, &mut buf, &mut slots) {
            Ok(rr) => rr,
            Err(_) => continue,   /* nothing queued (EAGAIN): next pass re-polls */
        };

        match rr.kind {
            /* The child died or closed its end: its forwards can no longer
             * come, and its channel slot is spent. Drop the registry entry
             * so a respawned child re-registers fresh. */
            aerosls_proto::CH_KIND_CLOSE => {
                /* The child's end is gone: its VFS task goes with the
                 * slot (step 4) — a respawned child re-registers and
                 * re-allocates fresh, like every other piece of state. */
                if f == 0 {
                    let was_used = tasks().get(i).map(|t| t.used).unwrap_or(false);
                    if was_used {
                        let pidx = tasks()[i].parent_idx;
                        let pid = tasks()[i].pid;
                        if pidx >= 0 {
                            let pi = pidx as usize;
                            if pi < MAX_LINUX_TASKS && tasks()[pi].used {
                                for c in tasks()[pi].children.iter_mut() {
                                    if c.used && c.pid == pid && !c.exited {
                                        c.exited = true;
                                        c.status = 0;
                                        break;
                                    }
                                }
                                tasks()[pi].sig.pending |= 1u64 << (LINUX_SIGCHLD - 1);
                            }
                        }
                        let vt = tasks()[i].vfs_task;
                        let _ = vfs.exit_task(vt);
                    }
                    tasks()[i].used = false;
                } else {
                    /* P1-A: one THREAD's pair, not the environment's. The
                     * thread is gone, so its entry goes; the environment's
                     * fds, brk ledger and registry row stay on `fwd[0]`. */
                    tasks()[i].fwd[f].used = false;
                }
                continue;
            }
            aerosls_proto::CH_KIND_MSG => {}
            _ => continue,
        }

        if rr.len < LINUX_SYSCALL_REQ_BYTES {
            /* Shorter than a header can never be a parseable request.
             * Answer with a well-formed reply whose num=0: it CANNOT echo
             * the in-flight request's number, so the kernel's apply
             * refuses it -EPROTO — the task errors out loud instead of
             * hanging on a reply that never fits the contract. */
            enosys_log(0xBAD0, &name_buf[..nlen], b"[POSIX] malformed request -> -EPROTO\n");
            reply(k, ch_w, rr.tag, 0, 0, E_NOSYS);
            continue;
        }

        let num = read_u64(&buf, 0);
        let mut args = [0u64; 6];
        for (ai, a) in args.iter_mut().enumerate() {
            *a = read_u64(&buf, 8 + 8 * ai);
        }

        /* ── P1-A: a thread's own pair, announced by clone ────────────
         * args[0] = tid, args[1] = our CHAN_R, args[2] = our CHAN_W. This is
         * REGISTRATION ONLY — it is not answered, because a reply would carry
         * this tag into the parked leader's expected-num match and could
         * never match it. A refused registration (table full) is logged and
         * the message dropped: the kernel side's pair still exists, but the
         * sidecar cannot poll a channel it has no entry for, so the thread's
         * first forward parks. Loud here, a silent hang there — one is a
         * budget problem, the other a mystery. */
        if num == LINUX_THREAD_PAIR_TAG {
            let tid = args[0];
            let far_r = args[1] as u32;
            let far_w = args[2] as u32;
            let mut registered = false;
            if far_r != far_w && far_r != 0 && far_w != 0 {
                for e in tasks()[i].fwd.iter_mut() {
                    if e.used {
                        continue;
                    }
                    *e = Forward { used: true, ch_r: far_r, ch_w: far_w,
                                   ..Forward::EMPTY };
                    registered = true;
                    break;
                }
            }
            let mut ex = [0u8; 48];
            let n = fmt_sig_line(&mut ex, b" tid=", tid, if registered {
                b" pair registered\n"
            } else {
                b" pair REFUSED (no slot)\n"
            });
            enosys_log(num as u32, &name_buf[..nlen], &ex[..n]);
            continue;
        }

        /* P1-E: fork registration. The kernel posts this on the parent's
         * group pair after it has copied the address space and minted the
         * child's forward pair. There is no reply: the tag is not a syscall
         * in flight. The child gets a full row copied from the parent (fd
         * table and brk ledger included) with its own name, pid, signal
         * state (pending cleared, tid = child pid), and forward pair. */
        if num == LINUX_FORK_TAG {
            let child_pid = args[0] as u32;
            let far_r = args[1] as u32;
            let far_w = args[2] as u32;
            let name_bytes = if rr.len > LINUX_SYSCALL_REQ_BYTES {
                &buf[LINUX_SYSCALL_REQ_BYTES..rr.len.min(LINUX_SYSCALL_REQ_BYTES + 48)]
            } else {
                &buf[0..0]
            };
            let mut registered = false;
            if child_pid != 0 && far_r != 0 && far_w != 0 && far_r != far_w {
                if let Some(j) = (0..MAX_LINUX_TASKS).find(|&x| !tasks()[x].used) {
                    let mut nt = tasks()[i];
                    if let Ok(vt) = vfs.clone_task(tasks()[i].vfs_task, 0) {
                        nt.used = true;
                        nt.pid = child_pid;
                        nt.pgid = if tasks()[i].pgid != 0 {
                            tasks()[i].pgid
                        } else {
                            task_effective_pid(k, i)
                        };
                        nt.parent_idx = i as i8;
                        nt.vfs_task = vt;
                        nt.name = [0u8; 48];
                        let cl = name_bytes.len().min(48);
                        nt.name[..cl].copy_from_slice(&name_bytes[..cl]);
                        nt.name_len = cl;
                        nt.fwd = [Forward::EMPTY; MAX_LINUX_FORWARDS];
                        nt.fwd[0] = Forward { used: true, ch_r: far_r, ch_w: far_w,
                                              ..Forward::EMPTY };
                        nt.sig.tid = child_pid as u64;
                        sig_clear_pending(&mut nt.sig);
                        nt.sig.saved_mask = 0;
                        nt.sig.handler_active = false;
                        nt.children = [ChildState::EMPTY; CHILD_MAX];
                        tasks()[j] = nt;
                        for c in tasks()[i].children.iter_mut() {
                            if !c.used {
                                c.used = true;
                                c.pid = child_pid;
                                c.exited = false;
                                c.status = 0;
                                break;
                            }
                        }
                        registered = true;
                    }
                }
            }
            let mut ex = [0u8; 48];
            let n = fmt_sig_line(&mut ex, b" child=", child_pid as u64, if registered {
                b" registered\n"
            } else {
                b" fork REFUSED (no slot)\n"
            });
            enosys_log(num as u32, &name_buf[..nlen], &ex[..n]);
            continue;
        }

        /* P1-E execve commit: the kernel accepted the image. Close
         * FD_CLOEXEC descriptors and reset signal state now; a failed
         * kernel apply never reaches this tag, so the old task keeps its
         * descriptors and signal state. No reply. */
        if num == LINUX_EXEC_COMMIT_TAG {
            let old_fds = tasks()[i].fds;
            let mut new_fds = old_fds;
            let mut closed = [0u32; LINUX_MAX_FDS];
            let nclosed = exec_cloexec_plan(&mut new_fds, &mut closed);
            for ci in 0..nclosed {
                let s = old_fds[closed[ci] as usize];
                if s.kind == FD_KIND_FILE {
                    let _ = vfs.close(tasks()[i].vfs_task, s.vfs_fd);
                } else if s.kind == FD_KIND_SOCKET {
                    if let Some(netd) = net.as_deref_mut() {
                        let _ = netd.close_socket(s.vfs_fd);
                    }
                }
            }
            tasks()[i].fds = new_fds;
            /* The kernel relocates the task heap span to the new exec
             * stack top; mirror that span so mmap/brk verdicts agree. */
            if args[1] > args[0] {
                tasks()[i].brk_base = args[0];
                tasks()[i].brk_limit = args[1];
                tasks()[i].brk_cur = args[0];
                tasks()[i].brk_mtop = args[1];
            }
            exec_signal_reset(&mut tasks()[i].sig);
            set_stage_busy(false);
            enosys_log(num as u32, &name_buf[..nlen], b" exec committed\n");
            continue;
        }
        if num == LINUX_STAGE_RELEASE_TAG {
            set_stage_busy(false);
            continue;
        }

        /* E7 increment 5 (the fd class), extended by increment 10 (the
         * signal seam): the message length a request MUST arrive with is
         * derived from num and args — the TWIN of the kernel's attach
         * decision (write: args[2] behind the header; act/set: 32/8
         * bytes when args[1] != 0). A drifted attach can only arrive as
         * a wrong length, and a wrong length is the malformed arm:
         * num=0, which the kernel's echo check refuses -EPROTO — loud,
         * never a silent success and never bytes silently dropped. */
        let (lo, hi) = expected_req_range(num, &args);
        if num == LINUX_WRITE
            && (args[2] as usize > FD_PAYLOAD_CAP || rr.len != lo)
        {
            enosys_log(num as u32, &name_buf[..nlen], b"[POSIX] write payload mismatch -> -EPROTO\n");
            reply(k, ch_w, rr.tag, 0, 0, E_NOSYS);
            continue;
        }
        if num == LINUX_WRITEV
            && (args[3] as usize > FD_PAYLOAD_CAP || rr.len != lo)
        {
            enosys_log(num as u32, &name_buf[..nlen], b"[POSIX] writev payload mismatch -> -EPROTO\n");
            reply(k, ch_w, rr.tag, 0, 0, E_NOSYS);
            continue;
        }
        /* The path numbers carry a VARIABLE attach (a string's own
         * length, both strings for rename) — a RANGE where every other
         * number has one length. Its bounds are the twin of the
         * kernel's path plan: at least one NUL's byte, at most the cap
         * (two for rename); the arm below validates the NULs
         * themselves, so an over-long or unterminated string is refused
         * by name rather than read past. */
        if rr.len < lo || rr.len > hi {
            enosys_log(0xBAD0, &name_buf[..nlen], b"[POSIX] malformed request -> -EPROTO\n");
            reply(k, ch_w, rr.tag, 0, 0, E_NOSYS);
            continue;
        }
        let payload: &[u8] = &buf[LINUX_SYSCALL_REQ_BYTES..rr.len];

        /* P1-E execve: read the path from the task's VFS and return a
         * compact ELF64 image in the reply payload. The kernel owns the
         * address-space swap, argv/envp stack and entry. */
        if num == LINUX_EXECVE {
            let mut elen = 0usize;
            let mut code = E_INVAL;
            if stage_busy() {
                reply(k, ch_w, rr.tag, num, 0, E_AGAIN);
                continue;
            }
            if let Some(path) = path_arg(payload, 0) {
                match exec_load(vfs, tasks()[i].vfs_task, path) {
                    Ok(n) => elen = n,
                    Err(e) => code = e,
                }
            }
            if elen > 0 {
                /* Send the image only. The sidecar's descriptors and signal
                 * state change at LINUX_EXEC_COMMIT_TAG, after the kernel
                 * accepts the image; a failed apply leaves them unchanged. */
                enosys_log(num as u32, &name_buf[..nlen],
                           b" execve image ready\n");
                send_exec_reply(k, ch_w, rr.tag, elen);
            } else {
                enosys_log(num as u32, &name_buf[..nlen],
                           b" execve refused\n");
                reply(k, ch_w, rr.tag, num, 0, code);
            }
            continue;
        }

        let mut fds = tasks()[i].fds;
        let mut mem = MemBrk {
            base: tasks()[i].brk_base,
            limit: tasks()[i].brk_limit,
            cur: tasks()[i].brk_cur,
            mtop: tasks()[i].brk_mtop,
        };
        let mut sigstate = tasks()[i].sig; /* Copy — the seam's ledger, */
                                           /* written back like brk's   */

        /* E7 step 4 (the file class): the thirteen numbers route to the
         * VFS bridge — every DECISION (rights, flags, errno) is the
         * VFS's, and this module translates. Everything else stays the
         * pure answer() it has always been; the fd table is written
         * back like brk's ledger (each arm mutates only what it owns:
         * open mints a slot, close spends it, fcntl flips one bit).
         * read (0) joins the bridge here — the fd table lives in this
         * module, so the fd class's read arm cannot stay kernel-side
         * (its data crosses back as the reply's payload, count-truth). */
        let old_mtop = tasks()[i].brk_mtop;
        let mut ans = if num == LINUX_KILL || num == LINUX_TGKILL
            || num == LINUX_RT_SIGQUEUEINFO || num == LINUX_RT_TGSIGQUEUEINFO {
            kill_tgkill_answer(k, vfs, i, num, &args, payload, &mut sigstate)
        } else if num == LINUX_NANOSLEEP || num == LINUX_CLOCK_NANOSLEEP {
            sleep_answer(num, &args, payload, now_ns)
        } else if num == LINUX_UMASK {
            let old = tasks()[i].umask;
            tasks()[i].umask = (args[0] as u16) & 0o777;
            Answer::Reply(old as u64, STATUS_OK)
        } else {
          match num {
            /* M1: the network class's eight numbers route to their own
             * translation over SocketOps; the file class below is
             * unchanged. */
            LINUX_SOCKET | LINUX_CONNECT | LINUX_ACCEPT | LINUX_SENDTO
            | LINUX_RECVFROM | LINUX_SHUTDOWN | LINUX_BIND | LINUX_LISTEN =>
                answer_net(&mut net, num, &args, &mut fds, payload),
            LINUX_WAIT4 => {
                let pid_word = args[0] as u32 as i32;
                let which = if pid_word > 0 { 1 } else { 0 };
                wait_answer(i, LINUX_WAIT4, which, pid_word,
                             args[2] as u32, args[1] != 0)
            }
            LINUX_WAITID => wait_answer(i, LINUX_WAITID, args[0] as u32,
                                         args[1] as u32 as i32,
                                         args[3] as u32, false),
            LINUX_READ | LINUX_WRITE | LINUX_WRITEV | LINUX_OPEN | LINUX_OPENAT | LINUX_CLOSE
            | LINUX_FSTAT | LINUX_IOCTL | LINUX_READV | LINUX_READLINK
            | LINUX_STAT | LINUX_NEWFSTATAT | LINUX_READLINKAT
            | LINUX_LSTAT | LINUX_LSEEK | LINUX_FCNTL | LINUX_FSYNC
            | LINUX_FTRUNCATE | LINUX_RENAME | LINUX_MKDIR | LINUX_RMDIR
            | LINUX_ACCESS | LINUX_CHMOD | LINUX_LINK | LINUX_UTIMENSAT
            | LINUX_GETGROUPS | LINUX_UNLINK | LINUX_UNLINKAT
            | LINUX_GETDENTS64 | LINUX_POLL | LINUX_EPOLL_CTL
            | LINUX_EPOLL_PWAIT | LINUX_EVENTFD2 | LINUX_EPOLL_CREATE1
            | LINUX_PIPE | LINUX_PIPE2 | LINUX_DUP | LINUX_DUP2
            | LINUX_DUP3 | LINUX_SOCKETPAIR
            | LINUX_SENDMSG | LINUX_RECVMSG | LINUX_GETSOCKNAME
            | LINUX_SETSOCKOPT | LINUX_GETSOCKOPT =>
                answer_file(num, &args, &mut fds, tasks()[i].vfs_task, vfs,
                            &mut net, payload, &mut sigstate, console, now_ns,
                            tasks()[i].gate, tasks()[i].umask),
            _ => answer(num, &args, &fds, &mut mem, &mut sigstate, payload),
          }
        };
        /* File-backed mmap: the grant decision (address, refusals) is in the
         * 9 arm; here the sidecar stages the file bytes into the arena and
         * sends a 16-byte physical descriptor. Anonymous maps stay payload-
         * free. A staging failure rolls the mmap cursor back before any
         * state is written back. */
        let mut mmap_stage: Option<(u64, u32)> = None;
        if num == LINUX_MMAP && args[3] & 0x20 == 0 {
            let file_ret = match &ans {
                Answer::Reply(ret, st) if *st == STATUS_OK && *ret != 0 => Some(*ret),
                _ => None,
            };
            if let Some(ret) = file_ret {
                if stage_busy() {
                    mem.mtop = old_mtop;
                    ans = Answer::Reply(0, E_AGAIN);
                } else if args[2] != 0 {
                    let len_r = match args[1].checked_add(0xFFF) {
                        Some(v) if args[1] != 0 => v & !0xFFFu64,
                        _ => 0u64,
                    };
                    match stage_mmap_file(vfs, tasks()[i].vfs_task, &fds,
                                          args[4], args[5], len_r) {
                        Ok(n) => { mmap_stage = Some((ret, n)); }
                        Err(e) => {
                            mem.mtop = old_mtop;
                            ans = Answer::Reply(0, e);
                        }
                    }
                }
            }
        }
        tasks()[i].fds = fds;
        /* The ledger survives the reply: only a granted growth moves it
         * (the arm's own rule), and the KERNEL's brk_cur is its own
         * twin — the probe's denial-echo check is what proves the two
         * never drift. The same holds for mtop (increment 16): only the
         * mmap arm descends it, and linux_mmap_top is its twin. The
         * base and limit are never written here: they are the span,
         * decided once, at spawn. */
        tasks()[i].brk_cur = mem.cur;
        tasks()[i].brk_mtop = mem.mtop;
        /* E7 increment 10: the signal state survives the reply the same
         * way — tid, mask, pending and dispositions are each written only
         * by the arm that owns them, and a refusal arm mutated nothing
         * (refusal-before-mutation), so this unconditional write-back
         * carries exactly the change that was granted. A SignalKill then
         * spends the whole entry below — the state goes with the slot. */
        tasks()[i].sig = sigstate;

        if let Some((ret, n)) = mmap_stage {
            let mut ex = [0u8; 96];
            let nlog = fmt_mmap_grant_line(&mut ex, ret, args[1], args[2]);
            enosys_log(num as u32, &name_buf[..nlen], &ex[..nlog]);
            let desc = stage_desc(stage_base(), n);
            set_stage_busy(true);
            reply_bytes(k, ch_w, rr.tag, num, ret, &desc);
            continue;
        }

        match ans {
            Answer::WaitBlock(which, pid_word, opts) => {
                let fwd = &mut tasks()[i].fwd[f];
                fwd.pending = PENDING_WAIT;
                fwd.pending_tag = rr.tag;
                fwd.pending_len = if args[1] != 0 { 1 } else { 0 };
                fwd.pending_wait_which = which;
                fwd.pending_wait_pid = pid_word;
                fwd.pending_wait_opts = opts;
                fwd.pending_waitid = num == LINUX_WAITID;
                enosys_log(num as u32, &name_buf[..nlen], b" wait parked\n");
                continue;
            }
            Answer::Reply(ret, status) => {
                if status == E_NOSYS {
                    if num == LINUX_MMAP {
                        /* The refusal's ARGUMENTS ride the line — the
                         * SIGABRT reading's other half: what the caller
                         * asked the kernel for, by name, so "the allocator
                         * wanted len=X prot=P flags=F and this shim cannot
                         * service it" is a line, not a reconstruction. */
                        let mut ex = [0u8; 56];
                        let n = fmt_mmap_refusal_line(
                            &mut ex, E_NOSYS, args[1], args[2], args[3]);
                        enosys_log(num as u32, &name_buf[..nlen], &ex[..n]);
                    } else if num == LINUX_OPENAT {
                        /* E7 TG-1's measurement: 257 is the ONE required
                         * number the live gate answered ENOSYS, and the
                         * generic line named only the number. The request's
                         * own words ride it — dirfd (signed), the raw flag
                         * word, any unmeasured bit, and the pathname — so
                         * "the shim refused this shape" is READ off the run,
                         * never reconstructed from the arm's source. */
                        let mut ex = [0u8; 128];
                        /* openat's args are (dirfd, pathname, flags, mode):
                         * the dirfd is an int (32-bit signed), and the
                         * flag word lives one argument above `open`'s. */
                        let n = fmt_openat_refusal_line(
                            &mut ex, (args[0] as u32 as i32) as i64,
                            args[2] as u32, payload);
                        enosys_log(num as u32, &name_buf[..nlen], &ex[..n]);
                    } else {
                        enosys_log(num as u32, &name_buf[..nlen], b" -> ENOSYS\n");
                    }
                } else if num == LINUX_MMAP && status != STATUS_OK {
                    /* The errno family of mmap refusals (increment 16):
                     * EPERM / EINVAL / ENOMEM rides with the same request
                     * words the ENOSYS line carries — WHICH shape the
                     * ladder or the ledger refused is read off the line.
                     * (A FIXED ask outside the span never reaches this
                     * line: the kernel's first trap refused it with the
                     * address on ITS line, before any post.) */
                    let mut ex = [0u8; 56];
                    let n = fmt_mmap_refusal_line(
                        &mut ex, status, args[1], args[2], args[3]);
                    enosys_log(num as u32, &name_buf[..nlen], &ex[..n]);
                } else if num == LINUX_MMAP {
                    /* A GRANTED map shows the address the ledger gave
                     * (increment 16) and the request's own length and
                     * protection — hex for the address, decimal for the
                     * request words — so the guard's three-page RW shape
                     * is read off the line before the one-page carve-out. */
                    let mut ex = [0u8; 96];
                    let n = fmt_mmap_grant_line(&mut ex, ret, args[1], args[2]);
                    enosys_log(num as u32, &name_buf[..nlen], &ex[..n]);
                } else if num == LINUX_MUNMAP && status != STATUS_OK {
                    /* Munmap's refusal family (increment 25): EINVAL is
                     * the only arm a well-formed request reaches — the
                     * span, the alignment, the break or the length,
                     * with the request's own words on the line. */
                    let mut ex = [0u8; 96];
                    let mut off = push_bytes(&mut ex, 0, b" -> ");
                    off = push_bytes(&mut ex, off,
                        if status == E_INVAL { b"EINVAL munmap(addr=0x" }
                        else               { b"refused munmap(addr=0x" });
                    off = hex_into(&mut ex, off, args[0]);
                    off = push_bytes(&mut ex, off, b", len=");
                    off = dec_into(&mut ex, off, args[1]);
                    off = push_bytes(&mut ex, off, b")\n");
                    enosys_log(num as u32, &name_buf[..nlen], &ex[..off]);
                } else if num == LINUX_MUNMAP {
                    /* Both success and a double unmap land here: the
                     * kernel's page tables are the truth, and 0 is the
                     * answer either way. The request words ride the
                     * line so the run's proof names the range, not the
                     * arm (increment 14/15's rule). */
                    let mut ex = [0u8; 96];
                    let mut off = push_bytes(&mut ex, 0, b" ok munmap addr=0x");
                    off = hex_into(&mut ex, off, args[0]);
                    off = push_bytes(&mut ex, off, b" len=");
                    off = dec_into(&mut ex, off, args[1]);
                    off = push_bytes(&mut ex, off, b"\n");
                    enosys_log(num as u32, &name_buf[..nlen], &ex[..off]);
                } else if num == LINUX_TKILL || num == LINUX_KILL
                          || num == LINUX_TGKILL
                          || num == LINUX_RT_SIGQUEUEINFO
                          || num == LINUX_RT_TGSIGQUEUEINFO {
                    /* tkill's SIG rides its line (increment 14): WHICH
                     * signal was asked for is the fact the pending →
                     * unblock flow later cashes in — read off the line,
                     * never reconstructed from which arms ran. The
                     * existence probe (sig 0) prints itself as itself.
                     * kill carries the signal in args[1], tgkill in args[2]. */
                    let mut ex = [0u8; 32];
                    let signo = if num == LINUX_TGKILL
                        || num == LINUX_RT_TGSIGQUEUEINFO { args[2] } else { args[1] };
                    let n = fmt_sig_line(&mut ex, b" ok sig=", signo, b"\n");
                    enosys_log(num as u32, &name_buf[..nlen], &ex[..n]);
                } else {
                    /* An answered syscall must be visible too: this line
                     * is the serial-log half of E7's round-trip proof
                     * (a real task's real request arrived, and its reply
                     * is on its way back through §5.7). */
                    enosys_log(num as u32, &name_buf[..nlen], b" ok\n");
                }
                reply(k, ch_w, rr.tag, num, ret, status);
            }
            Answer::ReplyBytes(ret, len, bytes) => {
                /* E7 increment 12 (the reply payload): the BOUND over the
                 * answer — a reply-payload number's bytes must equal the
                 * clamp the forwarded out-pointer implies (non-NULL
                 * args[2] = this number's fixed size), and only a request
                 * that ASKED for one may carry one. A mismatch is never
                 * sent: num=0 makes the kernel's echo refuse -EPROTO, so
                 * the answer errors out loud instead of bytes landing in
                 * a destination nothing validated — the twin of the
                 * deliver's staged-len check, neither end load-bearing
                 * alone. The deliver performs the copy (the kernel owns
                 * the child's pages); this side only decides the bytes. */
                /* The bound is now per-number (the sig class's exact
                 * size, stat's compact 24, read's own count, getdents'
                 * cap) — payload_bound derives it from the same words
                 * the kernel's reply plan stages, so a drifted clamp
                 * arrives here as a mismatch and goes out as num=0. */
                if !payload_bound(num, &args, len) || len > bytes.len() {
                    enosys_log(0xBAD1, &name_buf[..nlen],
                               b"[POSIX] reply payload mismatch -> -EPROTO\n");
                    reply(k, ch_w, rr.tag, 0, 0, E_NOSYS);
                    continue;
                }
                enosys_log(num as u32, &name_buf[..nlen], b" ok + payload\n");
                reply_bytes(k, ch_w, rr.tag, num, ret, &bytes[..len]);
            }
            Answer::Write(len) => {
                /* The perform half of step 6 (increment 5): the fd
                 * lookup said this descriptor names the console, and the
                 * payload is the kernel's copy out of the child — both
                 * halves of \"the kernel copy plus the sidecar's fd
                 * table\" meet here. The count the task sees is what the
                 * console took (a short write is POSIX-legal; the clamp
                 * above already made args[2] the payload's own length). */
                match console.write(&payload[..len]) {
                    Ok(n) => {
                        /* Increment 19: the gate tenant's console is its OWN
                         * environment console, which no attach surface is
                         * reading in this run. Mirror the child's bytes to
                         * the kernel serial log so the work-half measurement
                         * (Copying / Done / pruned) is observed, not inferred
                         * from a buffered stream nobody drained. Other
                         * profiles' console bytes are mirrored once, at the
                         * entry loop's drain (entry.rs), so a non-gate child
                         * is not written to serial twice. */
                        #[cfg(feature = "target")]
                        if tasks()[i].gate {
                            crate::entry::serial_write_raw(&payload[..len]);
                        }
                        /* Attribution — the SIGABRT reading's instrument:
                         * WHICH child wrote WHAT, on THIS line. Console
                         * output drains as one merged stream in flush
                         * order, so without the excerpt here a message in
                         * the drain belongs to any child of the
                         * environment. 24 bytes, printable bytes as-is and
                         * everything else as '.', so a short line's first
                         * words identify it and no control byte can break
                         * the log line. */
                        let mut ex = [0u8; 56];
                        let mut off = fmt_sig_line(&mut ex, b" write ok len=",
                                                   n as u64, b" |");
                        for &b in payload[..len].iter().take(24) {
                            if off + 1 >= ex.len() {
                                break;
                            }
                            ex[off] = if b.is_ascii_graphic() || b == b' ' {
                                b
                            } else {
                                b'.'
                            };
                            off += 1;
                        }
                        if off < ex.len() {
                            ex[off] = b'|';
                            off += 1;
                        }
                        enosys_log(num as u32, &name_buf[..nlen], &ex[..off]);
                        reply(k, ch_w, rr.tag, num, n as u64, STATUS_OK);
                    }
                    Err(_) => {
                        /* The console channel is dead: the write did not
                         * happen, and that is an I/O error — CAP_ERR_
                         * REVOKED's -EIO through §5.7 — never a success
                         * and never ENOSYS. */
                        enosys_log(num as u32, &name_buf[..nlen], b" write FAILED (console closed)\n");
                        reply(k, ch_w, rr.tag, num, 0, E_REVOKED);
                    }
                }
            }
            Answer::FileReadWait(lfd, want) => {
                /* A blocking pipe read with no data yet: park it on the fd
                 * slot and the caller's count; retried each pass and after
                 * the pass so a writer handled later in the same pass wakes
                 * the reader. */
                tasks()[i].fwd[f].pending = PENDING_FDREAD;
                tasks()[i].fwd[f].pending_tag = rr.tag;
                tasks()[i].fwd[f].pending_arg = lfd as u64;
                tasks()[i].fwd[f].pending_len = want;
                tasks()[i].fwd[f].pending_deadline = 0;
                enosys_log(num as u32, &name_buf[..nlen],
                           b" wait (pipe read)\n");
            }
            Answer::ReadWait(want) => {
                /* The console has no input yet (increment 24): park the
                 * request. Nothing is replied — the child is blocked in
                 * the kernel awaiting exactly this exchange — and the
                 * console channel is already in the entry loop's wait set,
                 * so the next typed byte wakes the sidecar and the pending
                 * block above answers from it. */
                tasks()[i].fwd[f].pending = PENDING_READ;
                tasks()[i].fwd[f].pending_tag = rr.tag;
                tasks()[i].fwd[f].pending_arg = want as u64;
                tasks()[i].fwd[f].pending_deadline = 0;
                enosys_log(num as u32, &name_buf[..nlen],
                           b" wait (console read)\n");
            }
            Answer::PollWait(arr, len, deadline) => {
                /* Nothing ready and the timeout allows waiting (increment
                 * 23): park the array and its deadline. The entry loop
                 * passes next_wait_ns to Kernel::wait, so a finite deadline
                 * wakes this loop; an infinite one wakes on console input
                 * like the read above. On wake the reply is the array with
                 * the revents this side actually observed (a timeout's
                 * array carries zeros — never invented readiness). */
                tasks()[i].fwd[f].pending = PENDING_POLL;
                tasks()[i].fwd[f].pending_tag = rr.tag;
                tasks()[i].fwd[f].pending_arg = args[1];
                tasks()[i].fwd[f].pending_len = len;
                tasks()[i].fwd[f].pending_bytes = arr;
                tasks()[i].fwd[f].pending_deadline = deadline;
                enosys_log(num as u32, &name_buf[..nlen],
                           b" wait (poll)\n");
            }
            Answer::EpollWait(epfd, maxev, deadline, old_sigmask) => {
                tasks()[i].fwd[f].pending = PENDING_EPOLL;
                tasks()[i].fwd[f].pending_tag = rr.tag;
                tasks()[i].fwd[f].pending_arg = epfd;
                tasks()[i].fwd[f].pending_len = maxev;
                tasks()[i].fwd[f].pending_deadline = deadline;
                tasks()[i].fwd[f].pending_sigmask = old_sigmask;
                enosys_log(num as u32, &name_buf[..nlen],
                           b" wait (epoll)\n");
            }
            Answer::SleepWait(deadline) => {
                tasks()[i].fwd[f].pending = PENDING_SLEEP;
                tasks()[i].fwd[f].pending_tag = rr.tag;
                tasks()[i].fwd[f].pending_arg = num;
                tasks()[i].fwd[f].pending_deadline = deadline;
                enosys_log(num as u32, &name_buf[..nlen], b" wait (sleep)\n");
            }
            Answer::Exit => {
                /* Visible like every other answer: exit_group is the one
                 * forward that gets NO reply, so without this line the
                 * reap would be invisible in the log. */
                let mut ex = [0u8; 48];
                let n = fmt_sig_line(&mut ex, b" exit_group status=",
                                     args[0], b"\n");
                enosys_log(num as u32, &name_buf[..nlen], &ex[..n]);
                /* exit_group: reap through the same name->pid lookup the
                 * environment destroy path uses (sidecar_pid is the
                 * liveness test — a name that no longer resolves is a
                 * task whose teardown already ran, so there is nothing
                 * left to kill and nothing owed). */
                let name = core::str::from_utf8(&name_buf[..nlen]).unwrap_or("");
                /* P1-E: a forked child was registered by the kernel's fork
                 * tag and has no separate kernel sidecar-registry entry, so
                 * its own recorded pid is authoritative. Spawned tasks keep
                 * the name->pid liveness lookup. */
                let pid = if tasks()[i].parent_idx >= 0 && tasks()[i].pid != 0 {
                    tasks()[i].pid
                } else {
                    k.sidecar_pid(name, partition)
                };
                if pid == 0 {
                    /* Cannot find it: answer rather than strand the task
                     * parked forever on a reply nobody will send. */
                    enosys_log(num as u32, &name_buf[..nlen], b" exit_group: NOT-FOUND (reap refused)\n");
                    reply(k, ch_w, rr.tag, num, 0, E_CONFLICT);
                } else {
                    /* P1-E: publish the exit status as a zombie in the
                     * parent's child record and queue SIGCHLD before the
                     * task row is released. A parent parked in wait4/waitid
                     * is answered by the PENDING_WAIT pass on the next
                     * service iteration. */
                    let pidx = tasks()[i].parent_idx;
                    if pidx >= 0 {
                        let pi = pidx as usize;
                        if pi < MAX_LINUX_TASKS && tasks()[pi].used {
                            let st = (args[0] as u32) & 0xff;
                            let mut recorded = false;
                            for c in tasks()[pi].children.iter_mut() {
                                if c.used && c.pid == pid && !c.exited {
                                    c.exited = true;
                                    c.status = st;
                                    recorded = true;
                                    break;
                                }
                            }
                            tasks()[pi].sig.pending |= 1u64 << (LINUX_SIGCHLD - 1);
                            /* P1-E async SIGCHLD for a parent blocked in
                             * futex: the kernel owns that wait, so offer it a
                             * trial delivery frame. Commit the sidecar's mask
                             * state only when the kernel accepted and woke the
                             * parent; poll/read keep their parked-forward path. */
                            let parent_pid = if tasks()[pi].pid != 0 {
                                tasks()[pi].pid
                            } else {
                                /* Root tasks are tracked with pid 0 until a
                                 * fork; resolve their kernel pid by name, the
                                 * same lookup the exit arm uses. */
                                let plen = tasks()[pi].name_len;
                                let mut pbuf = [0u8; 48];
                                pbuf[..plen].copy_from_slice(
                                    &tasks()[pi].name[..plen]);
                                let pname = core::str::from_utf8(
                                    &pbuf[..plen]).unwrap_or("");
                                k.sidecar_pid(pname, tasks()[pi].partition)
                            };
                            let mut trial = tasks()[pi].sig;
                            if let Some(frame) =
                                pending_handler_frame(&mut trial, LINUX_SIGCHLD)
                            {
                                if k.linux_sig_futex_deliver(parent_pid, &frame) {
                                    tasks()[pi].sig = trial;
                                    let mut fx = [0u8; 64];
                                    let fnlen = fmt_sig_line(&mut fx, b" sig=",
                                        LINUX_SIGCHLD,
                                        b" handler -> frame on futex\n");
                                    enosys_log(num as u32, &name_buf[..nlen],
                                               &fx[..fnlen]);
                                }
                            }
                            let mut zex = [0u8; 48];
                            let zn = fmt_sig_line(&mut zex, b" child=", pid as u64,
                                if recorded { b" zombie recorded\n" }
                                else { b" exit: no child record\n" });
                            enosys_log(num as u32, &name_buf[..nlen], &zex[..zn]);
                        }
                    }
                    /* The task is PROC_BLOCKED awaiting this very exchange
                     * (never RUNNING), so the kill is an immediate teardown
                     * — frames return to the partition (§5.6's exit class).
                     * No reply: the task will never run again, and its
                     * channel goes with its table. */
                    k.proc_kill(pid);
                    let _ = vfs.exit_task(tasks()[i].vfs_task);
                    tasks()[i].used = false;
                    /* G1.7 evidence: the row close is now a named
                     * observable event, not something inferred from the
                     * exit_group status line. Exactly one per reaped
                     * task; the gate's one exit_group is the only one.
                     * Gate profile only — ordinary logs stay unchanged. */
                    #[cfg(feature = "e7_go_gate")]
                    enosys_log(num as u32, &name_buf[..nlen],
                               b" exit_group row closed\n");
                }
            }
            Answer::SignalFrame(frame, signo) => {
                /* E7 increment 28 (P1-C's wire-up): the frame is the
                 * KERNEL's to build and write; this side names the handler
                 * and the act words, and the kernel re-checks every one of
                 * them. Logged BEFORE the reply so the boot's attribution
                 * reads `sig=<N> handler -> frame` — the line that tells
                 * "the handler was installed" from "the task happened to
                 * keep running". A failed send is reply()'s own case: the
                 * child's end died mid-call, and the kernel's close arm
                 * answers the parked task with -ESRCH. */
                let mut ex = [0u8; 64];
                let n = fmt_sig_line(&mut ex, b" sig=", signo,
                                     b" handler -> frame\n");
                enosys_log(num as u32, &name_buf[..nlen], &ex[..n]);
                if num == LINUX_RT_SIGPROCMASK {
                    /* Increment 44: an unblock reply rides on 14's RAW
                     * oldset plan, so mark it LSGF for the kernel's
                     * signal-frame reply branch. */
                    reply_sigframe(k, ch_w, rr.tag, num, &frame);
                } else {
                    reply_bytes(k, ch_w, rr.tag, num, 0, &frame);
                }
            }
            Answer::SignalKill(kill_sig) => {
                /* E7 increment 10 (§10.13's step 2): a signal's default
                 * action ran. The line names the SIGNAL NUMBER (increment
                 * 14 — the Answer carries it) before the reap — the log is
                 * what the boot's attribution reads, and this is the
                 * difference between "the seam delivered" and "the task
                 * happened to die". The reap itself is
                 * exit_group's own path, twin for twin: same
                 * name->pid liveness test, same immediate teardown for a
                 * target parked awaiting THIS exchange, same refusal to
                 * strand a task when the name resolves nowhere. No reply:
                 * on real Linux the process dies inside the delivering
                 * syscall and never returns to its caller. */
                let mut ex = [0u8; 48];
                let n = fmt_sig_line(&mut ex, b" sig=", kill_sig,
                                     b" default-action -> kill\n");
                enosys_log(num as u32, &name_buf[..nlen], &ex[..n]);
                let name = core::str::from_utf8(&name_buf[..nlen]).unwrap_or("");
                let pid = if tasks()[i].parent_idx >= 0 && tasks()[i].pid != 0 {
                    tasks()[i].pid
                } else {
                    k.sidecar_pid(name, partition)
                };
                if pid == 0 {
                    enosys_log(num as u32, &name_buf[..nlen], b" sig kill: NOT-FOUND (reap refused)\n");
                    reply(k, ch_w, rr.tag, num, 0, E_CONFLICT);
                } else {
                    k.proc_kill(pid);
                    let _ = vfs.exit_task(tasks()[i].vfs_task);
                    tasks()[i].used = false;
                }
            }
        }
      }
    }
    /* A pipe write handled later in this pass may have unblocked a reader
     * parked earlier in the same pass; retry all parked pipe reads now. */
    for i in 0..MAX_LINUX_TASKS {
        for f in 0..MAX_LINUX_FORWARDS {
            if !tasks()[i].used || !tasks()[i].fwd[f].used
                || tasks()[i].fwd[f].pending != PENDING_FDREAD {
                continue;
            }
            let mut nb = [0u8; 48];
            let nl = tasks()[i].name_len.min(48);
            nb[..nl].copy_from_slice(&tasks()[i].name[..nl]);
            let _ = retry_file_read_wait(k, vfs, i, f, &nb[..nl], nl);
        }
    }
    /* A child's exit_group handled later in this pass records a zombie that
     * a parent parked in wait4 earlier in the same pass could not see yet;
     * answer it now instead of leaving it until the next unrelated wake. */
    for i in 0..MAX_LINUX_TASKS {
        for f in 0..MAX_LINUX_FORWARDS {
            if !tasks()[i].used || !tasks()[i].fwd[f].used
                || tasks()[i].fwd[f].pending != PENDING_WAIT {
                continue;
            }
            let tag = tasks()[i].fwd[f].pending_tag;
            let ch_w = tasks()[i].fwd[f].ch_w;
            let which = tasks()[i].fwd[f].pending_wait_which;
            let pid_word = tasks()[i].fwd[f].pending_wait_pid;
            let opts = tasks()[i].fwd[f].pending_wait_opts;
            let is_waitid = tasks()[i].fwd[f].pending_waitid;
            let status_ptr = tasks()[i].fwd[f].pending_len != 0;
            let wnum = if is_waitid { LINUX_WAITID } else { LINUX_WAIT4 };
            let mut nb = [0u8; 48];
            let nl = tasks()[i].name_len.min(48);
            nb[..nl].copy_from_slice(&tasks()[i].name[..nl]);
            match wait_answer(i, wnum, which, pid_word, opts, status_ptr) {
                Answer::Reply(ret, status) => {
                    tasks()[i].fwd[f].pending = PENDING_NONE;
                    enosys_log(wnum as u32, &nb[..nl], b" wait wake\n");
                    reply(k, ch_w, tag, wnum, ret, status);
                }
                Answer::ReplyBytes(ret, len, bytes) => {
                    tasks()[i].fwd[f].pending = PENDING_NONE;
                    enosys_log(wnum as u32, &nb[..nl], b" wait wake\n");
                    reply_bytes(k, ch_w, tag, wnum, ret, &bytes[..len]);
                }
                _ => {}
            }
        }
    }
}
/* ─── E7 increment 10 (the signal seam): the pure half, driven ────────────
 * answer() has no Kernel, no channel and no task in its signature for
 * exactly this reason: the whole seam — the two refusals' twins, the mask
 * arithmetic, the tid match, pending/reveal, and the delivery decision —
 * is decisions over a request, a payload slice and a SigState. These tests
 * are the host teeth the boot cannot be (a wrong tid width or a mask that
 * moves on a refusal is invisible in any single trace); the boot then
 * measures the one flow these compose into: musl's raise() — block, tkill,
 * unblock — ending in kill with no [FAULT]. */
#[cfg(test)]
mod tests {
    use super::*;

    /// M1: a SocketOps implementation whose answers are fixed, so the
    /// eight arms' TRANSLATION is what the test observes — the fd table,
    /// the return shapes and the 20-byte trailer, never a driver.
    struct FakeNet;

    impl SocketOps for FakeNet {
        fn socket(&mut self, _: u16) -> Result<u32, u16> { Ok(1) }
        fn connect(&mut self, _: u32, _: u32, _: u16) -> Result<(), u16> { Ok(()) }
        fn send(&mut self, _: u32, data: &[u8]) -> Result<usize, u16> {
            Ok(data.len())
        }
        fn recv(&mut self, _: u32, buf: &mut [u8]) -> Result<usize, u16> {
            let n = buf.len().min(5);
            buf[..n].copy_from_slice(&b"hello"[..n]);
            Ok(n)
        }
        fn bind(&mut self, _: u32, _: u32, _: u16) -> Result<(), u16> { Ok(()) }
        fn listen(&mut self, _: u32) -> Result<(), u16> { Ok(()) }
        fn accept(&mut self, _: u32) -> Result<u32, u16> { Ok(2) }
        fn accept_peer(&mut self, _: u32) -> Result<(u32, u32, u16), u16> {
            Ok((2, 0x7F00_0001, 8080))
        }
        fn peer_addr(&self, _: u32) -> Option<(u32, u16)> {
            Some((0x7F00_0001, 8080))
        }
        fn close_socket(&mut self, _: u32) -> Result<(), u16> { Ok(()) }
        fn poll(&mut self, _: u32) -> Result<u16, u16> { Ok(1) }
        fn shutdown(&mut self, _: u32, _: u8) -> Result<(), u16> { Ok(()) }
    }

    /// Focused writev test: `answer_file` needs a VFS type even when the
    /// console branch never touches it, so this allocator is never called.
    struct TestAlloc;
    impl BufferAlloc for TestAlloc {
        fn alloc(&mut self, _len: usize)
            -> Result<(aerosls_proto::kabi::SendCap, u64), i32> { Err(-1) }
    }

    /// M1: every one of the eight numbers reaches SocketOps through the
    /// fd table, and the replies carry the shapes the kernel stages (a
    /// socket fd, a zero for the control calls, and the 20-byte address
    /// trailer for accept/recvfrom). This is the sidecar's half of the
    /// bridge, driven without a channel or a boot.
    #[test]
    fn m1_network_arms_translate_onto_socketops() {
        let mut fds = fds();
        let mut boxed: Box<dyn SocketOps> = Box::new(FakeNet);
        let mut net = Some(&mut boxed);

        let fd = match answer_net(&mut net, LINUX_SOCKET,
                                  &[AF_INET as u64, SOCK_STREAM as u64,
                                    0, 0, 0, 0], &mut fds, &[]) {
            Answer::Reply(fd, 0) => fd,
            _ => panic!("socket did not answer a fd"),
        };
        assert_eq!(fds[fd as usize].kind, FD_KIND_SOCKET);
        assert_eq!(fds[fd as usize].vfs_fd, 1);

        let sa = [2u8, 0, 0x1f, 0x90, 127, 0, 0, 1,
                  0, 0, 0, 0, 0, 0, 0, 0];
        match answer_net(&mut net, LINUX_CONNECT,
                         &[fd, 0, 16, 0, 0, 0], &mut fds, &sa) {
            Answer::Reply(0, 0) => {}
            _ => panic!("connect did not answer 0"),
        }
        match answer_net(&mut net, LINUX_BIND,
                         &[fd, 0, 16, 0, 0, 0], &mut fds, &sa) {
            Answer::Reply(0, 0) => {}
            _ => panic!("bind did not answer 0"),
        }
        match answer_net(&mut net, LINUX_LISTEN,
                         &[fd, 16, 0, 0, 0, 0], &mut fds, &[]) {
            Answer::Reply(0, 0) => {}
            _ => panic!("listen did not answer 0"),
        }
        match answer_net(&mut net, LINUX_SENDTO,
                         &[fd, 0, 2, 0, 0, 0], &mut fds, b"hi") {
            Answer::Reply(2, 0) => {}
            _ => panic!("sendto did not answer its byte count"),
        }
        /* A destination is packed by the kernel into args[4] with the
         * marker in args[5]; the sidecar decodes it and invokes send_to. */
        let packed = ((0x0A00_020Fu64) << 16) | 9999u64;
        match answer_net(&mut net, LINUX_SENDTO,
                         &[fd, 0, 2, 0, packed, LINUX_SENDTO_DEST_MARKER],
                         &mut fds, b"hi") {
            Answer::Reply(2, 0) => {}
            _ => panic!("sendto with a destination did not answer"),
        }
        assert!(matches!(answer_net(&mut net, LINUX_SENDTO,
                                     &[fd, 0, 2, 0, packed, 0], &mut fds, b"hi"),
                         Answer::Reply(0, E_INVAL)));

        let (ret, n, b) = match answer_net(&mut net, LINUX_ACCEPT,
                                           &[fd, 0x1000, 0x2000, 0, 0, 0],
                                           &mut fds, &[]) {
            Answer::ReplyBytes(r, l, b) => (r, l, b),
            _ => panic!("accept did not carry the address trailer"),
        };
        assert_eq!(ret, 1);          /* the next fd the table mints */
        assert_eq!(n, LINUX_NET_ADDR_BYTES);
        assert_eq!(&b[0..2], &AF_INET.to_le_bytes());
        assert_eq!(&b[2..4], &8080u16.to_be_bytes());
        assert_eq!(&b[4..8], &0x7F00_0001u32.to_be_bytes());
        assert_eq!(&b[16..20], &16u32.to_le_bytes());

        let (ret, n, b) = match answer_net(&mut net, LINUX_RECVFROM,
                                           &[fd, 0x3000, 8, 0, 0x4000, 0x5000],
                                           &mut fds, &[]) {
            Answer::ReplyBytes(r, l, b) => (r, l, b),
            _ => panic!("recvfrom did not carry data plus the trailer"),
        };
        assert_eq!(ret, 5);
        assert_eq!(n, 5 + LINUX_NET_ADDR_BYTES);
        assert_eq!(&b[..5], b"hello");
        assert_eq!(&b[5..7], &AF_INET.to_le_bytes());
        assert_eq!(&b[7..9], &8080u16.to_be_bytes());
        assert_eq!(&b[9..13], &0x7F00_0001u32.to_be_bytes());
        assert_eq!(&b[21..25], &16u32.to_le_bytes());

        match answer_net(&mut net, LINUX_SHUTDOWN,
                         &[fd, 1, 0, 0, 0, 0], &mut fds, &[]) {
            Answer::Reply(0, 0) => {}
            other => panic!("shutdown did not answer 0: {:?}", other),
        }
        assert!(matches!(answer_net(&mut net, LINUX_SHUTDOWN,
                                    &[fd, 3, 0, 0, 0, 0], &mut fds, &[]),
                         Answer::Reply(0, E_INVAL)));
    }

    #[test]
    fn socket_poll_maps_service_events_and_unknown_fds() {
        let console = CharNode::console();
        let mut fds = fds();
        fds[3] = FdSlot { used: true, kind: FD_KIND_SOCKET, vfs_fd: 9, flags: 0,
                          members: 0, sum: 0xFFFF_FFFF, sum_len: 0, off: 0,
                          ev_count: 0, reg_events: [0; LINUX_MAX_FDS],
                          reg_data: [0; LINUX_MAX_FDS] };
        let mut boxed: Box<dyn SocketOps> = Box::new(FakeNet);
        let mut net = Some(&mut boxed);
        let mut payload = [0u8; LINUX_POLL_PAYLOAD_BYTES];
        payload[..8].copy_from_slice(&pollfd(3, POLLIN | POLLOUT));
        let args = [0x1000u64, 1, 0, 0, 0, 0];
        match poll_answer(&fds, &mut net, &console, &payload[..8], &args, 0,
                          |_, _| panic!("a socket must not reach the VFS")) {
            Answer::ReplyBytes(ret, len, arr) => {
                assert_eq!((ret, len), (1, 8));
                assert_eq!(u16::from_le_bytes([arr[6], arr[7]]), POLLIN);
            }
            other => panic!("socket poll: {:?}", other),
        }
        assert_eq!(net_status(NET_ERR_CONNRESET), E_CONNRESET);
        assert_eq!(net_status(NET_ERR_ADDRINUSE), E_ADDRINUSE);
        assert_eq!(net_status(NET_ERR_NOTCONN), E_NOTCONN);
        assert_eq!(net_status(NET_ERR_PIPE), E_PIPE);
    }

    /// M1: the sockaddr transform and the network request/reply bounds —
    /// the pure halves both ends of the seam derive independently. A
    /// sockaddr_in is host-order family, network-order port/address; the
    /// attach lengths and reply shapes are the kernel plan's twins.
    #[test]
    fn m1_network_sockaddr_and_bounds() {
        let sa = [2u8, 0, 0x1f, 0x90, 127, 0, 0, 1,
                  0, 0, 0, 0, 0, 0, 0, 0];
        assert_eq!(parse_sockaddr_in(&sa), Ok((0x7F00_0001, 8080)));
        assert_eq!(parse_sockaddr_in(&sa[..8]), Err(E_INVAL));
        assert_eq!(expected_req_len(LINUX_CONNECT,
                                    &[0, 0, 16, 0, 0, 0]),
                   LINUX_SYSCALL_REQ_BYTES + LINUX_SOCKADDR_IN_BYTES);
        assert_eq!(expected_req_len(LINUX_SENDTO, &[0, 0, 7, 0, 0, 0]),
                   LINUX_SYSCALL_REQ_BYTES + 7);
        assert!(payload_bound(LINUX_ACCEPT, &[0, 1, 1, 0, 0, 0], 20));
        assert!(!payload_bound(LINUX_ACCEPT, &[0, 0, 1, 0, 0, 0], 20));
        assert!(payload_bound(LINUX_RECVFROM, &[0, 1, 32, 0, 0, 0], 20));
        assert!(!payload_bound(LINUX_RECVFROM, &[0, 1, 32, 0, 0, 0], 53));
    }

    fn fds() -> [FdSlot; LINUX_MAX_FDS] {
                [FdSlot { used: false, kind: 0, vfs_fd: 0, flags: 0, members: 0,
                  sum: 0xFFFF_FFFF, sum_len: 0, off: 0,
                  ev_count: 0, reg_events: [0; LINUX_MAX_FDS],
                  reg_data: [0; LINUX_MAX_FDS] }; LINUX_MAX_FDS]
    }

    /* E7 increment 27 (P1-C): the park's wake. Six cases, one per branch of
     * Linux's rule — the boot can only ever show the happy one (a handler
     * without SA_RESTART), and the other five are exactly the mistakes that
     * would turn a restartable read into a spurious EINTR, or an EINTR into
     * silence. */
    #[test]
    fn a_parked_forward_is_woken_only_by_a_handler_without_sa_restart() {
        let mut sig = SigState::new();
        sig.act[2][0] = 0x401000;            /* SIGINT -> a real handler */
        sig.pending = 1u64 << 1;             /* it arrived while parked  */

        assert_eq!(park_interrupt(&sig), Some(2),
                   "an installed handler with no SA_RESTART ends the park");

        sig.act[2][1] = SIG_SA_RESTART;
        assert_eq!(park_interrupt(&sig), None,
                   "SA_RESTART keeps the read parked: Linux restarts the syscall, and the signal waits for the next return to user space — answering -EINTR here would be a read() that fails where Linux's succeeds");

        sig.act[2][1] = 0;
        sig.mask = 1u64 << 1;
        assert_eq!(park_interrupt(&sig), None,
                   "a blocked signal is not deliverable, so it cannot end the park — it stays pending until the mask moves");

        sig.mask = 0;
        sig.act[2][0] = 1;                   /* SIG_IGN */
        assert_eq!(park_interrupt(&sig), None,
                   "SIG_IGN has no frame to run: the park is untouched");

        sig.act[2][0] = 0;                   /* SIG_DFL */
        assert_eq!(park_interrupt(&sig), None,
                   "and SIG_DFL never reaches this function in service() (the tkill arm already answered it with a kill), but the rule refuses it on its own terms too");

        sig.act[2][0] = 0x401000;
        sig.pending = 0;
        assert_eq!(park_interrupt(&sig), None,
                   "nothing arrived, nothing interrupts — the common case must cost a zero test, not a wake");

        /* The lowest signal wins, so the log names a deterministic one
         * when two arrive in the same pass (Linux would deliver 2 first). */
        sig.pending = (1u64 << 1) | (1u64 << 9);
        sig.act[10][0] = 0x402000;
        assert_eq!(park_interrupt(&sig), Some(2),
                   "the lowest-numbered deliverable signal is the one named");
    }

    /* P1-E async SIGCHLD: pending_handler_frame consumes a pending,
     * unblocked handler into an 80-byte delivery request and moves the
     * sidecar's signal state exactly like the tkill delivery arm: mask =
     * old mask | sa_mask | signal bit, saved_mask = old mask, pending bit
     * cleared, handler_active raised. */
    #[test]
    fn pending_sigchld_handler_delivery_transitions_signal_state() {
        let mut sig = fresh();
        let bit = 1u64 << (LINUX_SIGCHLD - 1);
        let before = 1u64 << 3;              /* SIGQUIT blocked before */
        let sa_mask = 1u64 << 1;             /* SIGINT blocked in handler */
        sig.mask = before;
        sig.saved_mask = 0xAAAA_AAAA;
        sig.pending = bit | (1u64 << 1);     /* SIGCHLD plus an unrelated SIGINT */
        sig.act[LINUX_SIGCHLD as usize] =
            [0x401000, 0, sa_mask, 0x402000];
        let frame = pending_handler_frame(&mut sig, LINUX_SIGCHLD)
            .expect("a pending unblocked handler builds a delivery request");
        assert_eq!(read_u64(&frame, 0) & 0xffff_ffff, LINUX_SIGCHLD);
        assert_eq!(read_u64(&frame, 16), 0x401000, "handler word");
        assert_eq!(read_u64(&frame, 24), 0x402000, "restorer word");
        assert_eq!(read_u64(&frame, 40), sa_mask, "sa_mask word");
        assert_eq!(read_u64(&frame, 48), before,
                   "frame's blocked set is the pre-handler mask");
        assert_eq!(sig.mask, before | sa_mask | bit,
                   "handler mask is old mask | sa_mask | the signal itself");
        assert_eq!(sig.saved_mask, before,
                   "rt_sigreturn will restore the pre-handler mask");
        assert_eq!(sig.pending & bit, 0,
                   "the pending bit is consumed by the delivery");
        assert_ne!(sig.pending & (1u64 << 1), 0,
                   "an unrelated pending signal is left pending");
        assert!(sig.handler_active,
                "the handler is active until rt_sigreturn");

        /* A second delivery finds the bit gone and mutates nothing. */
        let mask_after = sig.mask;
        let saved_after = sig.saved_mask;
        let pending_after = sig.pending;
        assert!(pending_handler_frame(&mut sig, LINUX_SIGCHLD).is_none());
        assert_eq!(sig.mask, mask_after);
        assert_eq!(sig.saved_mask, saved_after);
        assert_eq!(sig.pending, pending_after);
        assert!(sig.handler_active);

        /* Blocked, SIG_DFL and SIG_IGN signals never build a frame and
         * leave every field untouched. */
        let mut blocked = fresh();
        blocked.mask = bit;
        blocked.pending = bit;
        blocked.act[LINUX_SIGCHLD as usize] = [0x401000, 0, 0, 0x402000];
        assert!(pending_handler_frame(&mut blocked, LINUX_SIGCHLD).is_none());
        assert_eq!(blocked.mask, bit, "blocked signal: mask untouched");
        assert_eq!(blocked.pending, bit, "blocked signal stays pending");
        assert!(!blocked.handler_active, "blocked signal enters no handler");
        let mut dfl = fresh();
        dfl.pending = bit;
        assert!(pending_handler_frame(&mut dfl, LINUX_SIGCHLD).is_none());
        assert_eq!(dfl.pending, bit, "SIG_DFL leaves the pending bit");
        assert!(!dfl.handler_active);
        let mut ign = fresh();
        ign.pending = bit;
        ign.act[LINUX_SIGCHLD as usize][0] = 1;
        assert!(pending_handler_frame(&mut ign, LINUX_SIGCHLD).is_none());
        assert_eq!(ign.pending, bit, "SIG_IGN leaves the pending bit");
        assert!(!ign.handler_active);

        /* SA_NODEFER keeps the signal unblocked in the handler while the
         * saved mask still records the pre-handler set. */
        let mut nodefer = fresh();
        nodefer.pending = bit;
        nodefer.mask = before;
        nodefer.act[LINUX_SIGCHLD as usize] =
            [0x401000, SIG_SA_NODEFER, 0, 0x402000];
        assert!(pending_handler_frame(&mut nodefer, LINUX_SIGCHLD).is_some());
        assert_eq!(nodefer.mask, before,
                   "SA_NODEFER omits the signal's own bit from the handler mask");
        assert_eq!(nodefer.saved_mask, before,
                   "SA_NODEFER still saves the pre-handler mask");
        assert_eq!(nodefer.pending & bit, 0);
        assert!(nodefer.handler_active);
    }

    #[test]
    fn gate_copy_crc_matches_the_fixture_input() {
        let chunk = [0x5Au8; 4096];
        let mut crc = 0xFFFF_FFFFu32;
        for _ in 0..16 {
            crc = gate_crc32_update(crc, &chunk);
        }
        assert_eq!(crc ^ 0xFFFF_FFFF, 0xF489_848E,
                   "64 KiB of 0x5A has the zlib CRC-32 the close line publishes");
    }
    /* E7 increment 23: the three console descriptors every task is born
     * with (track() registers them), for the poll/read waiting tests. */
    fn console_fds() -> [FdSlot; LINUX_MAX_FDS] {
        let mut f = fds();
        for s in f.iter_mut().take(3) {
            s.used = true;
            s.kind = FD_KIND_CONSOLE;
        }
        f
    }
    fn pollfd(fd: i32, events: u16) -> [u8; LINUX_POLLFD_BYTES] {
        let mut b = [0u8; LINUX_POLLFD_BYTES];
        b[0..4].copy_from_slice(&fd.to_le_bytes());
        b[4..6].copy_from_slice(&events.to_le_bytes());
        b
    }
    fn ledger() -> MemBrk {
        MemBrk { base: 0, limit: 0, cur: 0, mtop: 0 }
    }
    /* The fixture span the mem-class tests share: 64 KiB exactly as the
     * probe's manifest stamps it (increment 16's ledger tests). */
    const SPAN_BASE: u64 = 0x807d000;
    const SPAN_LIMIT: u64 = SPAN_BASE + 0x10000;
    fn span() -> MemBrk {
        MemBrk { base: SPAN_BASE, limit: SPAN_LIMIT,
                 cur: SPAN_BASE, mtop: SPAN_LIMIT }
    }
    /* The fixture tid: what the candidate's set_tid_address answer echoes
     * (the address of __thread_list_lock, 0x807c398 in the committed
     * firstuser ELF). */
    const TID: u64 = 0x807c398;

    fn fresh() -> SigState {
        SigState { tid: TID, ..SigState::new() }
    }

    fn act_payload(handler: u64) -> [u8; SIGACT_BYTES] {
        let mut p = [0u8; SIGACT_BYTES];
        p[..8].copy_from_slice(&handler.to_le_bytes());
        p
    }
    fn set_payload(set: u64) -> [u8; SIGSET_BYTES as usize] {
        set.to_le_bytes()
    }

    #[test]
    fn clock_gettime_answers_the_pinned_epoch_and_nonzero_monotonic() {
        let mut brk = ledger();
        let mut sig = SigState::new();
        let a = answer(228, &[0, 0x5000, 0, 0, 0, 0], &fds(), &mut brk,
                       &mut sig, &[]);
        match a {
            Answer::ReplyBytes(ret, len, bytes) => {
                assert_eq!(ret, 0);
                assert_eq!(len, TIMESPEC_BYTES);
                assert_eq!(read_u64(&bytes, 0), GATE_EPOCH_SECS);
                assert_eq!(read_u64(&bytes, 8), 0);
            }
            _ => panic!("CLOCK_REALTIME did not answer a timespec: {:?}", a),
        }
        let a = answer(228, &[1, 0x5000, 0, 0, 0, 0], &fds(), &mut brk,
                       &mut sig, &[]);
        match a {
            Answer::ReplyBytes(ret, len, bytes) => {
                assert_eq!(ret, 0);
                assert_eq!(len, TIMESPEC_BYTES);
                assert_eq!(read_u64(&bytes, 0), 1,
                           "Go's nanotime throws on a zero monotonic read");
                assert_eq!(read_u64(&bytes, 8), 0);
            }
            _ => panic!("CLOCK_MONOTONIC did not answer a timespec: {:?}", a),
        }
        let a = answer(228, &[7, 0x5000, 0, 0, 0, 0], &fds(), &mut brk,
                       &mut sig, &[]);
        assert!(matches!(a, Answer::Reply(0, E_INVAL)),
                "an unknown clock id is EINVAL: {:?}", a);
        let a = answer(228, &[0, 0, 0, 0, 0, 0], &fds(), &mut brk,
                       &mut sig, &[]);
        assert!(matches!(a, Answer::Reply(0, E_INVAL)),
                "a NULL timespec is refused defensively: {:?}", a);
    }

    #[test]
    fn uname_and_gettimeofday_answer_the_shim_identity_and_epoch() {
        let mut brk = ledger();
        let mut sig = SigState::new();
        let a = answer(63, &[0x6000, 0, 0, 0, 0, 0], &fds(), &mut brk,
                       &mut sig, &[]);
        match a {
            Answer::ReplyBytes(ret, len, b) => {
                assert_eq!((ret, len), (0, LINUX_UTSNAME_BYTES));
                for (i, want) in [b"Linux".as_slice(), b"aerosls",
                                  b"0.1.0-aerosls", b"#1 SMP",
                                  b"x86_64", b"(none)"].iter().enumerate() {
                    let off = i * 65;
                    assert_eq!(&b[off..off + want.len()], *want,
                               "uname field {}", i);
                    assert_eq!(b[off + want.len()], 0,
                               "uname field {} is NUL-terminated", i);
                }
            }
            _ => panic!("uname did not answer a utsname: {:?}", a),
        }
        assert!(matches!(answer(63, &[0, 0, 0, 0, 0, 0], &fds(), &mut brk,
                                 &mut sig, &[]),
                         Answer::Reply(0, E_INVAL)),
                "a NULL utsname is refused defensively");

        let a = answer(96, &[0x6000, 0, 0, 0, 0, 0], &fds(), &mut brk,
                       &mut sig, &[]);
        match a {
            Answer::ReplyBytes(ret, len, b) => {
                assert_eq!((ret, len), (0, LINUX_TIMEVAL_BYTES));
                assert_eq!(read_u64(&b, 0), GATE_EPOCH_SECS);
                assert_eq!(read_u64(&b, 8), 0);
            }
            _ => panic!("gettimeofday did not answer a timeval: {:?}", a),
        }
        assert!(matches!(answer(96, &[0, 0, 0, 0, 0, 0], &fds(), &mut brk,
                                 &mut sig, &[]),
                         Answer::Reply(0, STATUS_OK)),
                "a NULL timeval is a successful no-op");
        assert!(matches!(answer(96, &[0x6000, 0x7000, 0, 0, 0, 0], &fds(),
                                 &mut brk, &mut sig, &[]),
                         Answer::Reply(0, E_NOSYS)),
                "a non-NULL timezone is refused by name");
    }

    #[test]
    fn nanosleep_clock_nanosleep_and_socket_gaps_have_bounds() {
        /* nanosleep: a positive duration parks on now + duration; zero is
         * an immediate success; a bad nsec is EINVAL. */
        let mut ts = [0u8; TIMESPEC_BYTES];
        ts[8..16].copy_from_slice(&10_000_000u64.to_le_bytes());
        match sleep_answer(LINUX_NANOSLEEP, &[0; 6], &ts, 500) {
            Answer::SleepWait(d) => assert_eq!(d, 500 + 10_000_000),
            a => panic!("nanosleep relative: {:?}", a),
        }
        let zero = [0u8; TIMESPEC_BYTES];
        assert!(matches!(sleep_answer(LINUX_NANOSLEEP, &[0; 6], &zero, 500),
                         Answer::Reply(0, STATUS_OK)),
                "a zero nanosleep is an immediate success");
        let mut bad = zero;
        bad[8..16].copy_from_slice(&1_000_000_000u64.to_le_bytes());
        assert!(matches!(sleep_answer(LINUX_NANOSLEEP, &[0; 6], &bad, 500),
                         Answer::Reply(0, E_INVAL)),
                "nsec >= 1e9 is EINVAL");
        /* clock_nanosleep: unknown clock/flags EINVAL; absolute past is
         * immediate, absolute future parks at now + remaining. */
        let mut abs = [0u8; TIMESPEC_BYTES];
        abs[8..16].copy_from_slice(&100u64.to_le_bytes());
        assert!(matches!(sleep_answer(LINUX_CLOCK_NANOSLEEP,
                                       &[1, 1, 0, 0, 0, 0], &abs, 50),
                         Answer::SleepWait(100)),
                "absolute monotonic future is now + (target - now)");
        assert!(matches!(sleep_answer(LINUX_CLOCK_NANOSLEEP,
                                       &[1, 1, 0, 0, 0, 0], &abs, 200),
                         Answer::Reply(0, STATUS_OK)),
                "absolute monotonic past is immediate");
        assert!(matches!(sleep_answer(LINUX_CLOCK_NANOSLEEP,
                                       &[7, 0, 0, 0, 0, 0], &zero, 50),
                         Answer::Reply(0, E_INVAL)),
                "unknown clock id is EINVAL");
        assert!(matches!(sleep_answer(LINUX_CLOCK_NANOSLEEP,
                                       &[1, 2, 0, 0, 0, 0], &zero, 50),
                         Answer::Reply(0, E_INVAL)),
                "unknown clock_nanosleep flags are EINVAL");

        /* Request-length bounds: twin of the kernel's attach/sidecar wire. */
        let mut a = [0u64; 6];
        assert_eq!(expected_req_len(LINUX_NANOSLEEP, &a), 72 + TIMESPEC_BYTES);
        assert_eq!(expected_req_len(LINUX_CLOCK_NANOSLEEP, &a),
                   72 + TIMESPEC_BYTES);
        a[1] = 4;
        assert_eq!(expected_req_len(LINUX_SENDMSG, &a), 72 + 4);
        a = [0; 6];
        a[4] = 4;
        assert_eq!(expected_req_len(LINUX_SETSOCKOPT, &a), 72 + 4);
        a[4] = (SOCKOPT_MAX + 1) as u64;
        assert_eq!(expected_req_len(LINUX_SETSOCKOPT, &a), 72);
        assert_eq!(expected_req_len(LINUX_RECVMSG, &a), 72);
        assert_eq!(expected_req_len(LINUX_GETSOCKNAME, &a), 72);
        assert_eq!(expected_req_len(LINUX_GETSOCKOPT, &a), 72);

        /* Reply-payload bounds. */
        assert!(payload_bound(LINUX_NANOSLEEP, &a, 0));
        assert!(!payload_bound(LINUX_NANOSLEEP, &a, 1));
        assert!(payload_bound(LINUX_RECVMSG, &[0, 8, 0, 0, 0, 0], 8));
        assert!(!payload_bound(LINUX_RECVMSG, &[0, 8, 0, 0, 0, 0], 9));
        assert!(payload_bound(LINUX_GETSOCKOPT,
                              &[0, 1, 3, 0x1000, 0x2000, 4], 8));
        assert!(!payload_bound(LINUX_GETSOCKOPT,
                               &[0, 1, 3, 0x1000, 0x2000, 4], 9));
        assert!(payload_bound(LINUX_GETSOCKNAME,
                              &[0, 0x1000, 0x2000, 0, 0, 16], 6));
        assert!(payload_bound(LINUX_GETSOCKNAME,
                              &[0, 0, 0x2000, 0, 0, 16], 4));
    }

    #[test]
    fn expected_req_len_is_the_kernels_twin() {
        let mut a = [0u64; 6];
        assert_eq!(expected_req_len(LINUX_WRITE, &a), 72);
        a[2] = 512;
        assert_eq!(expected_req_len(LINUX_WRITE, &a), 72 + 512);
        /* writev: the gathered byte count rides in args[3]. */
        a = [0; 6];
        a[3] = 6;
        assert_eq!(expected_req_len(LINUX_WRITEV, &a), 72 + 6);
        /* poll: the whole array rides behind the header; an nfds above
         * the cap keeps the arithmetic total (the arm refuses it EINVAL). */
        a = [0; 6];
        a[1] = 3;
        assert_eq!(expected_req_len(LINUX_POLL, &a), 72 + 24);
        a[1] = (LINUX_POLL_MAX_FDS + 1) as u64;
        assert_eq!(expected_req_len(LINUX_POLL, &a), 72);
        a = [0; 6];
        a[1] = 0x1000; /* an act/set pointer is present */
        assert_eq!(expected_req_len(LINUX_RT_SIGACTION, &a), 72 + SIGACT_BYTES);
        assert_eq!(expected_req_len(LINUX_RT_SIGPROCMASK, &a), 72 + 8);
        a[1] = 0; /* NULL act/set: the plain 72-byte description */
        assert_eq!(expected_req_len(LINUX_RT_SIGACTION, &a), 72);
        assert_eq!(expected_req_len(LINUX_TKILL, &a), 72);
        a[2] = 0x2000;
        assert_eq!(expected_req_len(LINUX_RT_SIGQUEUEINFO, &a),
                   72 + SIGINFO_BYTES);
        a[2] = 0;
        assert_eq!(expected_req_len(LINUX_RT_SIGQUEUEINFO, &a), 72);
        a[3] = 0x3000;
        assert_eq!(expected_req_len(LINUX_RT_TGSIGQUEUEINFO, &a),
                   72 + SIGINFO_BYTES);
        a[3] = 0;
        assert_eq!(expected_req_len(LINUX_RT_TGSIGQUEUEINFO, &a), 72);
        a = [0; 6];
        a[4] = 0x4000; /* epoll_pwait sigmask pointer present */
        a[5] = 8;
        assert_eq!(expected_req_len(LINUX_EPOLL_PWAIT, &a), 72 + 8);
        a[5] = 16; /* foreign sigsetsize: plain description (arm EINVAL) */
        assert_eq!(expected_req_len(LINUX_EPOLL_PWAIT, &a), 72);
        a[4] = 0;
        a[5] = 8;
        assert_eq!(expected_req_len(LINUX_EPOLL_PWAIT, &a), 72);
        assert_eq!(expected_req_len(999, &a), 72);
    }

    #[test]
    fn writev_flushes_musl_stdio_buffer_to_console() {
        /* musl's __stdio_write issues writev(fd, {buffer, tail}, 2). The
         * kernel gathers the iovecs into one payload and passes the total in
         * args[3]; the shim must treat it as a console write, not ENOSYS. */
        let console = CharNode::console();
        let mut fds = console_fds();
        let mut vfs = Vfs::<aerosls_kernel_sim::FakeKernel, TestAlloc>::new();
        let mut net: Option<&mut Box<dyn SocketOps>> = None;
        let mut sig = SigState::new();
        let payload = b"hello\n";
        let args = [1u64, 0x1000, 2, payload.len() as u64, 0, 0];
        match answer_file(LINUX_WRITEV, &args, &mut fds, 0, &mut vfs,
                          &mut net, payload, &mut sig, &console, 0, false, 0) {
            Answer::Write(n) => assert_eq!(n, payload.len(),
                "writev carries the whole gathered payload"),
            other => panic!("writev to console: {:?}", other),
        }
        /* A bad descriptor is still EBADF, and an empty gather is a
         * zero-byte success when the descriptor is valid. */
        let a = answer_file(LINUX_WRITEV, &[9, 0x1000, 2, 3, 0, 0],
                            &mut fds, 0, &mut vfs, &mut net, b"abc",
                            &mut sig, &console, 0, false, 0);
        assert!(matches!(a, Answer::Reply(0, E_BADF)), "writev bad fd: {:?}", a);
        let a = answer_file(LINUX_WRITEV, &[1, 0, 0, 0, 0, 0],
                            &mut fds, 0, &mut vfs, &mut net, b"",
                            &mut sig, &console, 0, false, 0);
        assert!(matches!(a, Answer::Write(0)), "writev zero iov: {:?}", a);
    }

    #[test]
    fn default_actions_match_posix() {
        /* terminate, incl. the CORE class (killed without a dump) and RT */
        for s in [1u64, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 13, 14, 15, 16, 32, 64] {
            assert_eq!(default_action(s), ACT_TERMINATE, "sig {}", s);
        }
        /* default-ignore */
        for s in [17u64, 18, 23, 28] {
            assert_eq!(default_action(s), ACT_IGNORE, "sig {}", s);
        }
        /* default-stop: not landed */
        for s in [19u64, 20, 21, 22] {
            assert_eq!(default_action(s), ACT_STOP, "sig {}", s);
        }
    }

    #[test]
    fn sigaction_refuses_foreign_size_and_carries_oldact_back_as_payload() {
        let mut sig = fresh();
        /* sigsetsize != 8: Linux's own EINVAL — a plain reply, never
         * bytes: a refusal carries no payload (the deliver's shape-1
         * rule on the other end). */
        let a = answer(13, &[6, 0x4000, 0, 4, 0, 0], &fds(), &mut ledger(),
                       &mut sig, &act_payload(0));
        assert!(matches!(a, Answer::Reply(0, E_INVAL)), "size twin: {:?}", a);
        /* oldact != NULL with a NULL act — the QUERY shape (increment 12):
         * the old disposition comes back as the reply's payload, DFL (0)
         * while nothing has been recorded. The copy-IN gap's answer. */
        let a = answer(13, &[6, 0, 0x5000, 8, 0, 0], &fds(), &mut ledger(),
                       &mut sig, &[]);
        match a {
            Answer::ReplyBytes(ret, len, bytes) => {
                assert_eq!(ret, 0, "a query returns 0, not a count");
                assert_eq!(len, SIGACT_BYTES, "the full struct crosses");
                assert_eq!(read_u64(&bytes, 0), 0, "SIG_DFL has not changed");
                assert!(bytes[8..].iter().all(|&b| b == 0),
                        "flags/restorer/mask were never stored — zero IS\n        the truth, not a default invented for the reply");
            }
            other => panic!("oldact query: {:?}", other),
        }
        /* the old DISPOSITION crosses, captured BEFORE the new one is
         * recorded: record IGN (no oldact), then record DFL WITH oldact —
         * the payload must carry IGN, the disposition as it WAS. */
        let a = answer(13, &[6, 0x4000, 0, 8, 0, 0], &fds(), &mut ledger(),
                       &mut sig, &act_payload(1));
        assert!(matches!(a, Answer::Reply(0, STATUS_OK)), "IGN: {:?}", a);
        assert_eq!(dispo(&sig, 6), DISPO_IGN);
        let a = answer(13, &[6, 0x4000, 0x5000, 8, 0, 0], &fds(),
                       &mut ledger(), &mut sig, &act_payload(0));
        match a {
            Answer::ReplyBytes(ret, len, bytes) => {
                assert_eq!((ret, len), (0, SIGACT_BYTES));
                assert_eq!(read_u64(&bytes, 0), 1,
                           "oldact is the disposition BEFORE this call");
            }
            other => panic!("oldact on success: {:?}", other),
        }
        assert_eq!(dispo(&sig, 6), DISPO_DFL, "and the new one landed");
        /* a HANDLER with oldact requested (TG-0): the install is RECORDED
         * — record-only, never invoked — and oldact carries the action as
         * it was, so a save/restore caller round-trips its own bytes. */
        let a = answer(13, &[6, 0x4000, 0x5000, 8, 0, 0], &fds(), &mut ledger(),
                       &mut sig, &act_payload(0x800abcd));
        match a {
            Answer::ReplyBytes(ret, len, bytes) => {
                assert_eq!((ret, len), (0, SIGACT_BYTES));
                assert_eq!(read_u64(&bytes, 0), 0,
                           "oldact is the DFL action installed above");
            }
            other => panic!("handler install's oldact: {:?}", other),
        }
        assert_eq!(dispo(&sig, 6), DISPO_HANDLER, "the handler is recorded");
        assert_eq!(sig.act[6][0], 0x800abcd, "verbatim");
        /* act NULL with no oldact: the no-op both sides answer 0 */
        let a = answer(13, &[6, 0, 0, 8, 0, 0], &fds(), &mut ledger(),
                       &mut sig, &[]);
        assert!(matches!(a, Answer::Reply(0, STATUS_OK)), "null act: {:?}", a);
    }

    #[test]
    fn sigaction_records_the_whole_action_but_never_invokes_a_handler() {
        let mut sig = fresh();
        /* SIG_DFL recorded */
        let a = answer(13, &[6, 0x4000, 0, 8, 0, 0], &fds(), &mut ledger(),
                       &mut sig, &act_payload(0));
        assert!(matches!(a, Answer::Reply(0, STATUS_OK)), "DFL: {:?}", a);
        assert_eq!(dispo(&sig, 6), DISPO_DFL);
        /* SIG_IGN recorded */
        let a = answer(13, &[6, 0x4000, 0, 8, 0, 0], &fds(), &mut ledger(),
                       &mut sig, &act_payload(1));
        assert!(matches!(a, Answer::Reply(0, STATUS_OK)), "IGN: {:?}", a);
        assert_eq!(dispo(&sig, 6), DISPO_IGN);
        /* A handler address is RECORDED — record-only, never invoked —
         * together with the sa_flags/sa_mask/sa_restorer that ride with
         * it, so a query returns the caller's action byte for byte. */
        let mut act = [0u8; SIGACT_BYTES];
        act[..8].copy_from_slice(&0x800abcdefu64.to_le_bytes());
        act[8..16].copy_from_slice(&0x0400_0004u64.to_le_bytes()); /* SA_SIGINFO|SA_RESTORER */
        act[16..24].copy_from_slice(&0x8001234u64.to_le_bytes());  /* restorer */
        act[24..32].copy_from_slice(&(1u64 << 4).to_le_bytes());   /* sa_mask */
        let a = answer(13, &[6, 0x4000, 0, 8, 0, 0], &fds(), &mut ledger(),
                       &mut sig, &act);
        assert!(matches!(a, Answer::Reply(0, STATUS_OK)), "handler: {:?}", a);
        assert_eq!(dispo(&sig, 6), DISPO_HANDLER);
        let q = answer(13, &[6, 0, 0x5000, 8, 0, 0], &fds(), &mut ledger(),
                       &mut sig, &[]);
        match q {
            Answer::ReplyBytes(ret, len, bytes) => {
                assert_eq!((ret, len), (0, SIGACT_BYTES));
                assert_eq!(&bytes[..SIGACT_BYTES], &act[..],
                           "oldact returns the recorded bytes verbatim");
            }
            other => panic!("handler query: {:?}", other),
        }
        /* signal-number rules Linux itself owns: 0 and >64 are EINVAL,
         * and SIGKILL/SIGSTOP refuse any change however benign. */
        for s in [0u64, 65, 9, 20] {
            let a = answer(13, &[s, 0x4000, 0, 8, 0, 0], &fds(), &mut ledger(),
                           &mut sig, &act_payload(0));
            assert!(matches!(a, Answer::Reply(0, E_INVAL)), "sig {}: {:?}", s, a);
        }
    }

    #[test]
    fn sigprocmask_is_exact_posix_arithmetic() {
        let mut sig = fresh();
        let run = |sig: &mut SigState, how: u64, set: u64| {
            answer(14, &[how, 0x4000, 0, 8, 0, 0], &fds(), &mut ledger(),
                   sig, &set_payload(set))
        };
        assert!(matches!(run(&mut sig, 2, 0b101), Answer::Reply(0, STATUS_OK)));
        assert_eq!(sig.mask, 0b101, "SETMASK");
        assert!(matches!(run(&mut sig, 0, 0b010), Answer::Reply(0, STATUS_OK)));
        assert_eq!(sig.mask, 0b111, "BLOCK");
        assert!(matches!(run(&mut sig, 1, 0b001), Answer::Reply(0, STATUS_OK)));
        assert_eq!(sig.mask, 0b110, "UNBLOCK");
        /* twins of the kernel's first-trap refusals, and the mask must
         * not move on either */
        let before = sig.mask;
        let a2 = answer(14, &[2, 0x4000, 0, 16, 0, 0], &fds(), &mut ledger(),
                        &mut sig, &set_payload(!0));
        assert!(matches!(a2, Answer::Reply(0, E_INVAL)), "size twin: {:?}", a2);
        assert_eq!(sig.mask, before, "a refused call never half-changes the mask");
        /* the oldset OUT-POINTER (increment 12, the copy-IN gap's land):
         * this call SUCCEEDS and the OLD mask crosses back as the reply
         * payload — captured BEFORE the mask moves — and only then does
         * the SETMASK land. A refusal twin remains below (`how`). */
        let a3 = answer(14, &[2, 0x4000, 0x5000, 8, 0, 0], &fds(), &mut ledger(),
                        &mut sig, &set_payload(!0));
        match a3 {
            Answer::ReplyBytes(ret, len, bytes) => {
                assert_eq!((ret, len), (0, SIGSET_BYTES as usize),
                           "a successful rt_sigprocmask returns 0, with the\n        8-byte oldset as payload");
                assert_eq!(read_u64(&bytes, 0), before,
                           "oldset is the mask BEFORE this call");
            }
            other => panic!("oldset twin: {:?}", other),
        }
        assert_eq!(sig.mask, !0, "and the SETMASK itself landed");
        let before = sig.mask;
        /* a `how` Linux does not have */
        let a = answer(14, &[9, 0x4000, 0, 8, 0, 0], &fds(), &mut ledger(),
                       &mut sig, &set_payload(0));
        assert!(matches!(a, Answer::Reply(0, E_INVAL)), "how: {:?}", a);
        assert_eq!(sig.mask, before, "EINVAL moved no mask either");
        /* the QUERY shape: set NULL with oldset — the current mask back
         * as payload, no matter what `how` says (Linux ignores `how`
         * when the set pointer is NULL, and so does the arm — the query
         * runs before the how match), and nothing about the mask moves. */
        let a = answer(14, &[9, 0, 0x6000, 8, 0, 0], &fds(), &mut ledger(),
                       &mut sig, &[]);
        match a {
            Answer::ReplyBytes(ret, len, bytes) => {
                assert_eq!((ret, len), (0, SIGSET_BYTES as usize));
                assert_eq!(read_u64(&bytes, 0), before,
                           "the query returns the CURRENT mask");
            }
            other => panic!("oldset query: {:?}", other),
        }
        assert_eq!(sig.mask, before, "a query never moves the mask");
    }

    #[test]
    fn tkill_matches_the_recorded_tid_at_u32_width() {
        /* The sign-extension case musl creates: the echo's low 32 bits
         * have bit 31 set, pt->tid stores them as a negative int32, and
         * tkill hands back the sign-extended form. Only a u32 compare
         * can see the two as one number. */
        let wide: u64 = 0x0000_0001_8000_0000;
        let mut sig = SigState { tid: wide, ..SigState::new() };
        /* sig 17 (default ignore) isolates the tid decision from delivery */
        let a = answer(200, &[0xFFFF_FFFF_8000_0000, 17, 0, 0, 0, 0],
                       &fds(), &mut ledger(), &mut sig, &[]);
        assert!(matches!(a, Answer::Reply(0, STATUS_OK)), "u32 match: {:?}", a);
        /* a tid that matches nothing: ESRCH (CAP_ERR_TARGET), never a
         * re-target at the sender */
        let a = answer(200, &[0x1234, 17, 0, 0, 0, 0],
                       &fds(), &mut ledger(), &mut sig, &[]);
        assert!(matches!(a, Answer::Reply(0, E_TARGET)), "mismatch: {:?}", a);
        /* a task that never declared a tid has no self to deliver to */
        let mut naked = SigState::new();
        let a = answer(200, &[0, 17, 0, 0, 0, 0],
                       &fds(), &mut ledger(), &mut naked, &[]);
        assert!(matches!(a, Answer::Reply(0, E_TARGET)), "no tid: {:?}", a);
    }

    #[test]
    fn kill_and_tgkill_self_target_share_tkill_delivery() {
        let mut sig = fresh();
        let a = answer(LINUX_KILL, &[0, 6, 0, 0, 0, 0],
                       &fds(), &mut ledger(), &mut sig, &[]);
        assert!(matches!(a, Answer::SignalKill(6)), "kill(0, SIGABRT): {:?}", a);
        let a = answer(LINUX_KILL, &[TID, 0, 0, 0, 0, 0],
                       &fds(), &mut ledger(), &mut sig, &[]);
        assert!(matches!(a, Answer::Reply(0, STATUS_OK)), "kill probe: {:?}", a);
        let a = answer(LINUX_KILL, &[TID + 1, 6, 0, 0, 0, 0],
                       &fds(), &mut ledger(), &mut sig, &[]);
        assert!(matches!(a, Answer::Reply(0, E_TARGET)), "kill other: {:?}", a);
        let a = answer(LINUX_KILL, &[TID, 65, 0, 0, 0, 0],
                       &fds(), &mut ledger(), &mut sig, &[]);
        assert!(matches!(a, Answer::Reply(0, E_INVAL)), "kill range: {:?}", a);

        let mut sig = fresh();
        let a = answer(LINUX_TGKILL, &[TID, TID, 6, 0, 0, 0],
                       &fds(), &mut ledger(), &mut sig, &[]);
        assert!(matches!(a, Answer::SignalKill(6)), "tgkill self: {:?}", a);
        let a = answer(LINUX_TGKILL, &[TID, TID + 1, 6, 0, 0, 0],
                       &fds(), &mut ledger(), &mut sig, &[]);
        assert!(matches!(a, Answer::Reply(0, E_TARGET)), "tgkill other tid: {:?}", a);
        let a = answer(LINUX_TGKILL, &[TID + 1, TID, 6, 0, 0, 0],
                       &fds(), &mut ledger(), &mut sig, &[]);
        assert!(matches!(a, Answer::Reply(0, E_TARGET)), "tgkill other tgid: {:?}", a);
        let a = answer(LINUX_TGKILL, &[TID, TID, 65, 0, 0, 0],
                       &fds(), &mut ledger(), &mut sig, &[]);
        assert!(matches!(a, Answer::Reply(0, E_INVAL)), "tgkill range: {:?}", a);

        let mut sig = fresh();
        answer(13, &[10, 0x4000, 0, 8, 0, 0], &fds(), &mut ledger(),
               &mut sig, &act_payload(0x800abcd));
        let a = answer(LINUX_TGKILL, &[TID, TID, 10, 0, 0, 0],
                       &fds(), &mut ledger(), &mut sig, &[]);
        assert!(matches!(a, Answer::SignalFrame(_, 10)),
                "tgkill handler delivery: {:?}", a);
        assert!(sig.handler_active);
        assert_ne!(sig.mask & (1 << 9), 0);

        let mut sig = fresh();
        answer(14, &[2, 0x4000, 0, 8, 0, 0], &fds(), &mut ledger(),
               &mut sig, &set_payload(1 << 9));
        let a = answer(LINUX_KILL, &[0, 10, 0, 0, 0, 0],
                       &fds(), &mut ledger(), &mut sig, &[]);
        assert!(matches!(a, Answer::Reply(0, STATUS_OK)), "blocked kill: {:?}", a);
        assert_ne!(sig.pending & (1 << 9), 0);
    }

    #[test]
    fn kill_and_tgkill_target_child_and_sibling_rows() {
        let mut rows = [None; MAX_LINUX_TASKS];
        rows[0] = Some((100, 100, 100)); /* parent */
        rows[1] = Some((101, 101, 100)); /* child */
        rows[2] = Some((102, 102, 100)); /* sibling: another child of the parent */
        rows[3] = Some((103, 103, 103)); /* outside the parent's group */
        assert_eq!(match_kill_target(&rows, 101), Some(1));
        assert_eq!(match_kill_target(&rows, 102), Some(2));
        assert_eq!(match_kill_target(&rows, 999), None);
        assert_eq!(match_kill_target(&rows, 0), None);
        assert_eq!(match_tgkill_target(&rows, 101, 101), Some(1));
        assert_eq!(match_tgkill_target(&rows, 102, 102), Some(2));
        assert_eq!(match_tgkill_target(&rows, 101, 102), None);
        assert_eq!(match_tgkill_target(&rows, 102, 101), None);
        assert_eq!(match_tgkill_target(&rows, 0, 101), None);
        assert_eq!(match_tgkill_target(&rows, 101, 0), None);
        let mut group = [0usize; MAX_LINUX_TASKS];
        assert_eq!(match_pgid_targets(&rows, 100, &mut group), 3);
        assert_eq!(&group[..3], &[0, 1, 2],
                   "parent, child and sibling share the inherited pgid");
        assert_eq!(match_pgid_targets(&rows, 103, &mut group), 1);
        assert_eq!(group[0], 3);
        assert_eq!(match_pgid_targets(&rows, 999, &mut group), 0);
        assert_eq!(match_pgid_targets(&rows, 0, &mut group), 0);


        /* target child row: handler frame vs default-terminate */
        let mut child_sig = SigState { tid: 101, ..SigState::new() };
        answer(13, &[10, 0x4000, 0, 8, 0, 0], &fds(), &mut ledger(),
               &mut child_sig, &act_payload(0x800abcd));
        assert_eq!(sig_target_decide(&child_sig, 10), TargetDecision::Handler);
        assert_eq!(sig_target_decide(&child_sig, 6), TargetDecision::Kill(6));

        /* target sibling row: blocked signal pends only in the sibling */
        let mut sibling_sig = SigState { tid: 102, ..SigState::new() };
        answer(14, &[2, 0x4000, 0, 8, 0, 0], &fds(), &mut ledger(),
               &mut sibling_sig, &set_payload(1 << 9));
        assert_eq!(sig_target_decide(&sibling_sig, 10), TargetDecision::Pending);
        assert_eq!(child_sig.pending, 0);
        assert_eq!(child_sig.mask & (1 << 9), 0);
        assert_eq!(sibling_sig.pending, 0);
        assert_eq!(sig_target_decide(&sibling_sig, 0),
                   TargetDecision::Reply(STATUS_OK));
        assert_eq!(sig_target_decide(&sibling_sig, 65),
                   TargetDecision::Reply(E_INVAL));
    }

    #[test]
    fn tkill_delivery_decisions() {
        /* unblocked + default-terminate: the kill arm */
        let mut sig = fresh();
        let a = answer(200, &[TID, 6, 0, 0, 0, 0],
                       &fds(), &mut ledger(), &mut sig, &[]);
        assert!(matches!(a, Answer::SignalKill(6)), "SIGABRT: {:?}", a);
        /* existence probe: sig 0 validates the tid and delivers nothing */
        let a = answer(200, &[TID, 0, 0, 0, 0, 0],
                       &fds(), &mut ledger(), &mut sig, &[]);
        assert!(matches!(a, Answer::Reply(0, STATUS_OK)), "probe: {:?}", a);
        /* out of range */
        let a = answer(200, &[TID, 65, 0, 0, 0, 0],
                       &fds(), &mut ledger(), &mut sig, &[]);
        assert!(matches!(a, Answer::Reply(0, E_INVAL)), "range: {:?}", a);
        /* SIG_IGN disposition: 0 IS the delivery */
        answer(13, &[6, 0x4000, 0, 8, 0, 0], &fds(), &mut ledger(),
               &mut sig, &act_payload(1));
        let a = answer(200, &[TID, 6, 0, 0, 0, 0],
                       &fds(), &mut ledger(), &mut sig, &[]);
        assert!(matches!(a, Answer::Reply(0, STATUS_OK)), "ignored: {:?}", a);
        /* blocked: the signal PENDS and nothing dies here */
        let mut sig = fresh();
        answer(14, &[2, 0x4000, 0, 8, 0, 0], &fds(), &mut ledger(),
               &mut sig, &set_payload(1u64 << 5)); /* block SIGABRT */
        let a = answer(200, &[TID, 6, 0, 0, 0, 0],
                       &fds(), &mut ledger(), &mut sig, &[]);
        assert!(matches!(a, Answer::Reply(0, STATUS_OK)), "blocked: {:?}", a);
        assert_eq!(sig.pending & (1 << 5), 1 << 5, "the signal must pend");
        /* default-ignore signal, unblocked: answered, not killed */
        let a = answer(200, &[TID, 17, 0, 0, 0, 0],
                       &fds(), &mut ledger(), &mut sig, &[]);
        assert!(matches!(a, Answer::Reply(0, STATUS_OK)), "CHLD: {:?}", a);
        /* default-stop signal, unblocked: refused by name, never a kill */
        let a = answer(200, &[TID, 20, 0, 0, 0, 0],
                       &fds(), &mut ledger(), &mut sig, &[]);
        assert!(matches!(a, Answer::Reply(0, E_NOSYS)), "TSTP: {:?}", a);
    }

    #[test]
    fn real_time_signals_queue_instances_while_standard_signals_collapse() {
        const RT: u64 = 32;
        let rt_bit = 1u64 << (RT - 1);
        let mut sig = fresh();
        let block = answer(14, &[0, 0x4000, 0, 8, 0, 0], &fds(), &mut ledger(),
                           &mut sig, &set_payload(rt_bit));
        assert!(matches!(block, Answer::Reply(0, STATUS_OK)));
        for n in 1..=3u8 {
            let a = answer(200, &[TID, RT, 0, 0, 0, 0], &fds(), &mut ledger(),
                           &mut sig, &[]);
            assert!(matches!(a, Answer::Reply(0, STATUS_OK)), "RT send {}: {:?}", n, a);
            assert_eq!(sig.rt_count[RT as usize], n);
            assert_ne!(sig.pending & rt_bit, 0);
        }
        /* One handler frame consumes one queued instance; the bit stays set
         * until the third frame drains the queue. */
        sig.act[RT as usize] = [0x401000, SIG_SA_NODEFER, 0, 0x402000];
        sig.mask = 0;
        for remaining in (0..3u8).rev() {
            let frame = pending_handler_frame(&mut sig, RT)
                .expect("queued RT instance must build a frame");
            assert_eq!(read_u64(&frame, 0) & 0xffff_ffff, RT);
            assert_eq!(sig.rt_count[RT as usize], remaining);
            assert_eq!(sig.pending & rt_bit != 0, remaining > 0);
        }
        assert!(pending_handler_frame(&mut sig, RT).is_none());

        /* A standard signal collapses repeated sends to one pending bit. */
        const STD: u64 = 10;
        let std_bit = 1u64 << (STD - 1);
        let mut s = fresh();
        answer(14, &[0, 0x4000, 0, 8, 0, 0], &fds(), &mut ledger(),
               &mut s, &set_payload(std_bit));
        for _ in 0..3 {
            let a = answer(200, &[TID, STD, 0, 0, 0, 0], &fds(), &mut ledger(),
                           &mut s, &[]);
            assert!(matches!(a, Answer::Reply(0, STATUS_OK)));
        }
        assert_eq!(s.rt_count[STD as usize], 0);
        assert_ne!(s.pending & std_bit, 0);
        s.act[STD as usize] = [0x401000, SIG_SA_NODEFER, 0, 0x402000];
        s.mask = 0;
        assert!(pending_handler_frame(&mut s, STD).is_some());
        assert_eq!(s.pending & std_bit, 0);
        assert!(pending_handler_frame(&mut s, STD).is_none());

        /* Bounded RT queue: the next send answers EAGAIN and changes nothing;
         * dropping the pending mask clears the stored depth too. */
        let mut cap = fresh();
        answer(14, &[0, 0x4000, 0, 8, 0, 0], &fds(), &mut ledger(),
               &mut cap, &set_payload(rt_bit));
        for _ in 0..RT_QUEUE_MAX {
            let a = answer(200, &[TID, RT, 0, 0, 0, 0], &fds(), &mut ledger(),
                           &mut cap, &[]);
            assert!(matches!(a, Answer::Reply(0, STATUS_OK)));
        }
        let full = answer(200, &[TID, RT, 0, 0, 0, 0], &fds(), &mut ledger(),
                          &mut cap, &[]);
        assert!(matches!(full, Answer::Reply(0, E_AGAIN)), "full: {:?}", full);
        assert_eq!(cap.rt_count[RT as usize], RT_QUEUE_MAX);
        sig_keep_pending_mask(&mut cap, 0);
        assert_eq!(cap.pending & rt_bit, 0);
        assert_eq!(cap.rt_count[RT as usize], 0);
        assert_eq!(cap.rt_payload[sig_rt_index(RT)][0].value, 0,
                   "discarding the pending mask drops the queued payload");
    }

    #[test]
    fn real_time_payloads_queue_fifo_and_frame_carries_siginfo() {
        const RT: u64 = 32;
        let rt_bit = 1u64 << (RT - 1);
        let mut sig = fresh();
        sig.act[RT as usize] = [0x401000, SIG_SA_SIGINFO | SIG_SA_NODEFER, 0, 0x402000];
        sig.mask = rt_bit; /* queue three distinct payloads while blocked */
        let payloads = [
            SigPayload { code: -1, pid: 77, value: 0x1111_2222_3333_4444 },
            SigPayload { code: -1, pid: 77, value: 0x5555_6666_7777_8888 },
            SigPayload { code: -1, pid: 77, value: 0x9999_aaaa_bbbb_cccc },
        ];
        for p in payloads {
            assert!(sig_add_pending_with_payload(&mut sig, RT, p));
        }
        assert_eq!(sig.rt_count[RT as usize], 3);
        assert_eq!(sig_front_payload(&sig, RT).value, payloads[0].value);
        sig.mask = 0;
        for (i, p) in payloads.into_iter().enumerate() {
            let frame = pending_handler_frame(&mut sig, RT)
                .expect("queued payload must build a frame");
            assert_eq!(read_u64(&frame, 4) as u32 as i32, -1,
                       "si_code reaches the frame");
            assert_eq!(read_u64(&frame, 80) as u32, 77,
                       "si_pid reaches the frame");
            assert_eq!(read_u64(&frame, 84) as u32, 0,
                       "si_uid is the shim's root identity");
            assert_eq!(read_u64(&frame, 88), p.value,
                       "payload {} keeps FIFO order", i);
            assert_eq!(sig.rt_count[RT as usize], 3 - (i as u8) - 1);
        }
        assert!(pending_handler_frame(&mut sig, RT).is_none());
        assert_eq!(sig_front_payload(&sig, RT).value, 0);

        /* Decode the 128-byte user siginfo_t: si_code at 8, si_value at 24. */
        let mut info = [0u8; SIGINFO_BYTES];
        info[8..12].copy_from_slice(&(-1i32).to_le_bytes());
        info[24..32].copy_from_slice(&0xdead_beef_cafe_1234u64.to_le_bytes());
        let p = sigqueue_payload(&info).expect("SI_QUEUE siginfo decodes");
        assert_eq!(p.code, -1);
        assert_eq!(p.value, 0xdead_beef_cafe_1234);
        info[8..12].copy_from_slice(&0i32.to_le_bytes());
        assert_eq!(sigqueue_payload(&info), Err(E_PERM));
        info[8..12].copy_from_slice(&(-6i32).to_le_bytes());
        assert_eq!(sigqueue_payload(&info), Err(E_PERM));
        assert_eq!(sigqueue_payload(&info[..SIGINFO_BYTES - 1]), Err(E_INVAL));
    }

    #[test]
    fn standard_signal_retains_one_payload_while_pending() {
        const STD: u64 = 10;
        let std_bit = 1u64 << (STD - 1);
        let mut sig = fresh();
        sig.act[STD as usize] =
            [0x401000, SIG_SA_SIGINFO | SIG_SA_NODEFER, 0, 0x402000];
        sig.mask = std_bit;
        let first = SigPayload { code: -1, pid: 55, value: 0x1111_2222_3333_4444 };
        let second = SigPayload { code: -1, pid: 55, value: 0x5555_6666_7777_8888 };
        assert!(sig_add_pending_with_payload(&mut sig, STD, first));
        assert!(sig_add_pending_with_payload(&mut sig, STD, second));
        assert_eq!(sig.rt_count[STD as usize], 0,
                   "standard signals store no RT queue depth");
        assert_eq!(sig.pending & std_bit, std_bit,
                   "standard signals collapse to one pending bit");
        assert_eq!(sig.std_payload[STD as usize], first,
                   "the first pending payload survives the duplicate send");
        assert_eq!(sig_front_payload(&sig, STD), first);
        sig.mask = 0;
        let frame = pending_handler_frame(&mut sig, STD)
            .expect("retained standard payload must build a frame");
        assert_eq!(read_u64(&frame, 0) & 0xffff_ffff, STD);
        assert_eq!(read_u64(&frame, 4) as u32 as i32, -1,
                   "si_code reaches the standard handler frame");
        assert_eq!(read_u64(&frame, 80) as u32, 55,
                   "si_pid reaches the standard handler frame");
        assert_eq!(read_u64(&frame, 84) as u32, 0);
        assert_eq!(read_u64(&frame, 88), first.value,
                   "si_value reaches the standard handler frame");
        assert_eq!(sig.pending & std_bit, 0);
        assert_eq!(sig.std_payload[STD as usize], SigPayload::NONE);
        assert_eq!(sig_front_payload(&sig, STD), SigPayload::NONE);
        assert!(pending_handler_frame(&mut sig, STD).is_none());

        /* A plain blocked send stores no payload and clearing a dropped
         * pending bit drops the retained one too. */
        let mut plain = fresh();
        plain.mask = std_bit;
        assert!(sig_add_pending(&mut plain, STD));
        assert_eq!(plain.std_payload[STD as usize], SigPayload::NONE);
        sig_clear_pending(&mut plain);
        plain.mask = 0;
        assert!(sig_add_pending_with_payload(&mut plain, STD, first));
        plain.pending |= std_bit;
        assert_eq!(plain.std_payload[STD as usize], first);
        sig_keep_pending_mask(&mut plain, 0);
        assert_eq!(plain.pending & std_bit, 0);
        assert_eq!(plain.std_payload[STD as usize], SigPayload::NONE);

        /* Emptying the pending mask clears retained standard payloads. */
        let mut cleared = fresh();
        assert!(sig_add_pending_with_payload(&mut cleared, STD, first));
        assert_eq!(cleared.std_payload[STD as usize], first);
        sig_clear_pending(&mut cleared);
        assert_eq!(cleared.std_payload[STD as usize], SigPayload::NONE);

        /* Increment 44: the ordinary rt_sigprocmask unblock itself builds
         * the pending standard signal's handler frame from the retained
         * first payload, with new_mask as the frame's blocked set. */
        let mut via_unblock = fresh();
        via_unblock.act[STD as usize] =
            [0x401000, SIG_SA_SIGINFO | SIG_SA_NODEFER, 0, 0x402000];
        via_unblock.mask = std_bit;
        assert!(sig_add_pending_with_payload(&mut via_unblock, STD, first));
        assert!(sig_add_pending_with_payload(&mut via_unblock, STD, second));
        let a = answer(14, &[1, 0x4000, 0, 8, 0, 0], &fds(), &mut ledger(),
                       &mut via_unblock, &set_payload(std_bit));
        match a {
            Answer::SignalFrame(f, signo) => {
                assert_eq!(signo, STD);
                assert_eq!(read_u64(&f, 4) as u32 as i32, -1);
                assert_eq!(read_u64(&f, 88), first.value,
                           "unblock frame carries the first standard payload");
                assert_eq!(read_u64(&f, 48), 0,
                           "frame blocked set is the new mask");
            }
            other => panic!("unblock must deliver standard handler: {:?}", other),
        }
        assert_eq!(via_unblock.pending & std_bit, 0);
        assert_eq!(via_unblock.std_payload[STD as usize], SigPayload::NONE);
    }

    #[test]
    fn raise_flow_block_tkill_unblock_kills() {
        /* musl raise() end to end: __block_app_sigs (14 BLOCK) ->
         * tkill(tid, SIGABRT) (200) -> __restore_sigs (14 UNBLOCK) -> the
         * default action runs INSIDE the unblock — the flow whose end the
         * E3 boot must show as a kill with no [FAULT] line. */
        let mut sig = fresh();
        let block_abrt = answer(14, &[0, 0x4000, 0, 8, 0, 0], &fds(),
                                &mut ledger(), &mut sig, &set_payload(1 << 5));
        assert!(matches!(block_abrt, Answer::Reply(0, STATUS_OK)));
        let tkill = answer(200, &[TID, 6, 0, 0, 0, 0], &fds(),
                           &mut ledger(), &mut sig, &[]);
        assert!(matches!(tkill, Answer::Reply(0, STATUS_OK)),
                "blocked tkill answers 0, not a kill: {:?}", tkill);
        assert_ne!(sig.pending, 0, "and the signal is pending");
        let unblock = answer(14, &[1, 0x4000, 0, 8, 0, 0], &fds(),
                             &mut ledger(), &mut sig, &set_payload(1 << 5));
        assert!(matches!(unblock, Answer::SignalKill(6)),
                "the revealed pending SIGABRT must kill: {:?}", unblock);
    }

    #[test]
    fn unblock_refuses_a_pending_stop_before_anything_moves() {
        let mut sig = fresh();
        answer(14, &[2, 0x4000, 0, 8, 0, 0], &fds(), &mut ledger(),
               &mut sig, &set_payload(1 << 19)); /* block SIGSTOP */
        let tkill = answer(200, &[TID, 20, 0, 0, 0, 0], &fds(),
                           &mut ledger(), &mut sig, &[]);
        assert!(matches!(tkill, Answer::Reply(0, STATUS_OK)));
        assert_ne!(sig.pending, 0);
        let before = sig.mask;
        let unblock = answer(14, &[1, 0x4000, 0, 8, 0, 0], &fds(),
                             &mut ledger(), &mut sig, &set_payload(1 << 19));
        assert!(matches!(unblock, Answer::Reply(0, E_NOSYS)),
                "a pending stop-default is refused by name: {:?}", unblock);
        assert_eq!(sig.mask, before, "the mask did not move on the refusal");
    }

    #[test]
    fn a_handler_disposition_answers_with_the_delivery_request() {
        /* E7 increment 28: the old contract (a recorded handler is never
         * invoked, so its tkill is refused E_NOSYS) is RETIRED — the frame
         * exists, so the answer is the 80-byte request, with the act words
         * the kernel re-checks and the mask the handler will run under. */
        let mut sig = fresh();
        let a = answer(13, &[10, 0x4000, 0, 8, 0, 0], &fds(), &mut ledger(),
                       &mut sig, &act_payload(0x800abcd));
        assert!(matches!(a, Answer::Reply(0, STATUS_OK)), "install: {:?}", a);
        let a = answer(200, &[TID, 10, 0, 0, 0, 0], &fds(), &mut ledger(),
                       &mut sig, &[]);
        match a {
            Answer::SignalFrame(f, signo) => {
                assert_eq!(signo, 10);
                assert_eq!(u32::from_le_bytes([f[0], f[1], f[2], f[3]]), 10);
                assert_eq!(read_u64(&f, 16), 0x800abcd,
                           "the handler word the kernel will jump to");
                assert_eq!(read_u64(&f, 48), 0, "blocked was empty");
                assert_eq!(read_u64(&f, 40), 0, "sa_mask was empty");
                assert_eq!(u32::from_le_bytes([f[72], f[73], f[74], f[75]]),
                           SIG_SS_DISABLE, "v1 delivers on the user stack");
            }
            other => panic!("handler tkill must emit a delivery: {:?}", other),
        }
        assert_eq!(sig.pending, 0, "the delivery consumed any pending bit");
        assert_ne!(sig.mask & (1 << 9), 0,
                   "and the handler runs with its own signal blocked");

        /* Blocked: the signal PENDS (Linux's own answer). Increment 44:
         * the ordinary unblock delivers the revealed handler frame directly
         * with the new mask as its blocked set. */
        let mut sig = fresh();
        answer(13, &[10, 0x4000, 0, 8, 0, 0], &fds(), &mut ledger(),
               &mut sig, &act_payload(0x800abcd));
        answer(14, &[2, 0x4000, 0, 8, 0, 0], &fds(), &mut ledger(),
               &mut sig, &set_payload(1 << 9));
        let a = answer(200, &[TID, 10, 0, 0, 0, 0], &fds(), &mut ledger(),
                       &mut sig, &[]);
        assert!(matches!(a, Answer::Reply(0, STATUS_OK)), "blocked: {:?}", a);
        assert_ne!(sig.pending & (1 << 9), 0);
        let a = answer(14, &[1, 0x4000, 0, 8, 0, 0], &fds(), &mut ledger(),
                       &mut sig, &set_payload(1 << 9));
        match a {
            Answer::SignalFrame(f, signo) => {
                assert_eq!(signo, 10);
                assert_eq!(read_u64(&f, 16), 0x800abcd,
                           "unblock frame carries the handler address");
                assert_eq!(read_u64(&f, 48), 0,
                           "the frame's blocked set is new_mask");
            }
            other => panic!("unblock handler must emit a delivery: {:?}", other),
        }
        assert_eq!(sig.pending & (1 << 9), 0, "delivery consumed the bit");
        assert_ne!(sig.mask & (1 << 9), 0,
                   "the handler runs with its own signal blocked");
        assert_eq!(sig.saved_mask, 0, "saved mask is new_mask");
        assert!(sig.handler_active);

        /* The tagged fault-window probe still refuses a handler reveal: a
         * trap-delivered handler must not nest another frame. */
        let mut tag = fresh();
        answer(13, &[10, 0x4000, 0, 8, 0, 0], &fds(), &mut ledger(),
               &mut tag, &act_payload(0x800abcd));
        answer(14, &[2, 0x4000, 0, 8, 0, 0], &fds(), &mut ledger(),
               &mut tag, &set_payload(1 << 9));
        answer(200, &[TID, 10, 0, 0, 0, 0], &fds(), &mut ledger(),
               &mut tag, &[]);
        let before = tag.mask;
        let a = answer(14, &[1, 0x4000, 0, 8, 0, SIG_MASK_REVEAL_TAG],
                       &fds(), &mut ledger(), &mut tag, &set_payload(1 << 9));
        assert!(matches!(a, Answer::Reply(0, E_NOSYS)),
                "tagged handler reveal stays refused: {:?}", a);
        assert_eq!(tag.mask, before, "the refusal moved no mask");
        assert_ne!(tag.pending & (1 << 9), 0,
                   "and no pending bit vanished");
    }

    #[test]
    fn rt_sigreturn_restores_the_mask_a_delivery_changed() {
        /* E7 increment 29: the return trip's half of the mask rule. The
         * delivery saved `before`; 15 must put it back and clear the flag,
         * and 15 with no handler must not touch a bit. */
        let mut sig = fresh();
        assert!(matches!(answer(15, &[0; 6], &fds(), &mut ledger(), &mut sig,
                                 &[]),
                         Answer::Reply(0, E_INVAL)),
                "no handler entered: nothing to return from");
        assert_eq!(sig.mask, 0, "and the refusal moved no mask");

        answer(13, &[10, 0x4000, 0, 8, 0, 0], &fds(), &mut ledger(),
               &mut sig, &act_payload(0x800abcd));
        answer(14, &[2, 0x4000, 0, 8, 0, 0], &fds(), &mut ledger(),
               &mut sig, &set_payload(1 << 4));      /* block SIGILL  */
        let before = sig.mask;
        assert!(matches!(answer(200, &[TID, 10, 0, 0, 0, 0], &fds(),
                                 &mut ledger(), &mut sig, &[]),
                         Answer::SignalFrame(_, 10)));
        assert!(sig.handler_active, "the delivery entered a handler");
        assert_ne!(sig.mask, before, "and moved the mask it runs under");

        let a = answer(15, &[0; 6], &fds(), &mut ledger(), &mut sig, &[]);
        assert!(matches!(a, Answer::Reply(0, STATUS_OK)),
                "rt_sigreturn with a handler answers 0: {:?}", a);
        assert_eq!(sig.mask, before,
                   "and the PRE-handler mask is back — SIGILL still blocked, SIGUSR1 free again, which is what a second raise depends on");
        assert!(!sig.handler_active, "the handler is no longer entered");
    }

    #[test]
    fn a_handler_never_falls_back_to_its_default_action() {
        /* The retired test's other half, kept: a HANDLER disposition must
         * never become the default action's kill, whatever the default
         * for that number is (SIGUSR1's would be a terminate). */
        let mut sig = fresh();
        answer(13, &[10, 0x4000, 0, 8, 0, 0], &fds(), &mut ledger(),
               &mut sig, &act_payload(0x800abcd));
        let a = answer(200, &[TID, 10, 0, 0, 0, 0], &fds(), &mut ledger(),
                       &mut sig, &[]);
        assert!(!matches!(a, Answer::SignalKill(_)),
                "a handler disposition killed its task: {:?}", a);
    }

    #[test]
    fn unblock_discards_a_pending_default_ignore_signal() {
        let mut sig = fresh();
        answer(14, &[2, 0x4000, 0, 8, 0, 0], &fds(), &mut ledger(),
               &mut sig, &set_payload(1 << 16)); /* block SIGCHLD */
        let tkill = answer(200, &[TID, 17, 0, 0, 0, 0], &fds(),
                           &mut ledger(), &mut sig, &[]);
        assert!(matches!(tkill, Answer::Reply(0, STATUS_OK)));
        assert_ne!(sig.pending, 0, "a blocked signal pends whatever its default");
        let unblock = answer(14, &[1, 0x4000, 0, 8, 0, 0], &fds(),
                             &mut ledger(), &mut sig, &set_payload(1 << 16));
        assert!(matches!(unblock, Answer::Reply(0, STATUS_OK)),
                "discard, no kill: {:?}", unblock);
        assert_eq!(sig.pending, 0, "the discarded pending bit is gone");
        assert_eq!(sig.mask & (1 << 16), 0, "and the mask unblocked it");
    }

    #[test]
    fn set_tid_address_records_the_tid_through_its_own_arm() {
        let mut sig = SigState::new();
        let a = answer(218, &[TID, 0, 0, 0, 0, 0], &fds(), &mut ledger(),
                       &mut sig, &[]);
        assert!(matches!(a, Answer::Reply(TID, STATUS_OK)), "echo: {:?}", a);
        assert_eq!(sig.tid, TID, "the echo IS the recorded tid");
    }

    #[test]
    fn poll_parks_without_readiness_and_reports_it_when_input_arrives() {
        let console = CharNode::console();
        let f = console_fds();
        let mut payload = [0u8; LINUX_POLL_PAYLOAD_BYTES];
        payload[..8].copy_from_slice(&pollfd(0, POLLIN));
        let args = [0x1000u64, 1, 5000, 0, 0, 0];
        /* Nothing buffered, 5 s timeout: the request WAITS, and the
         * parked array is the caller's own bytes (revents untouched until
         * a readiness decision is real). */
        match poll_answer(&f, &mut None, &console, &payload[..8], &args, 100,
                          |_, _| None) {
            Answer::PollWait(arr, len, deadline) => {
                assert_eq!(len, 8);
                assert_eq!(deadline, 100 + 5_000 * 1_000_000,
                           "the deadline is now + the caller's ms");
                assert_eq!(&arr[..6], &payload[..6]);
            }
            other => panic!("waiting poll: {:?}", other),
        }
        /* The timeout's whole decision: at the deadline the wait expires
         * (and the reply carries zero revents — never invented input). */
        assert!(poll_expired(100 + 5_000 * 1_000_000,
                             100 + 5_000 * 1_000_000));
        assert!(!poll_expired(100 + 5_000 * 1_000_000, 100));
        /* A typed byte makes the same entry ready; the caller's events
         * mask is never rewritten, only revents. */
        console.console_io().push_input(b"x");
        match poll_answer(&f, &mut None, &console, &payload[..8], &args, 200,
                          |_, _| None) {
            Answer::ReplyBytes(ret, len, arr) => {
                assert_eq!((ret, len), (1, 8), "one ready fd, full array");
                assert_eq!(u16::from_le_bytes([arr[4], arr[5]]), POLLIN,
                           "events is the caller's mask");
                assert_eq!(u16::from_le_bytes([arr[6], arr[7]]), POLLIN,
                           "revents is the observed readiness");
            }
            other => panic!("ready poll: {:?}", other),
        }
    }

    #[test]
    fn poll_timeout_shapes_bad_descriptors_and_file_ready_are_posix() {
        let console = CharNode::console();
        let f = console_fds();
        let mut payload = [0u8; LINUX_POLL_PAYLOAD_BYTES];
        let zero = [0x1000u64, 1, 0, 0, 0, 0];
        payload[..8].copy_from_slice(&pollfd(0, POLLIN));
        /* Timeout 0 is the snapshot: 0 ready, but the full array still
         * crosses back (the kernel writes it into the caller's span). */
        match poll_answer(&f, &mut None, &console, &payload[..8], &zero, 0,
                          |_, _| None) {
            Answer::ReplyBytes(ret, len, arr) => {
                assert_eq!((ret, len), (0, 8));
                assert_eq!(arr[6..8], [0, 0]);
            }
            other => panic!("zero timeout: {:?}", other),
        }
        /* An fd with no slot is POLLNVAL and READY — a bad descriptor is
         * an error to report, not a wait. */
        payload[..8].copy_from_slice(&pollfd(9, POLLIN));
        let timed = [0x1000u64, 1, 50, 0, 0, 0];
        match poll_answer(&f, &mut None, &console, &payload[..8], &timed, 0,
                          |_, _| None) {
            Answer::ReplyBytes(ret, _, arr) => {
                assert_eq!(ret, 1);
                assert_eq!(u16::from_le_bytes([arr[6], arr[7]]), POLLNVAL);
            }
            other => panic!("POLLNVAL: {:?}", other),
        }
        /* A VFS-backed slot is answered by the VFS closure; the console
         * slots never consult it. */
        let mut file_fds = console_fds();
        file_fds[3] = FdSlot { used: true, kind: FD_KIND_FILE, vfs_fd: 7,
                               sum: 0xFFFF_FFFF, sum_len: 0,
                               flags: 0, members: 0, off: 0,
                               ev_count: 0, reg_events: [0; LINUX_MAX_FDS],
                               reg_data: [0; LINUX_MAX_FDS] };
        payload[..8].copy_from_slice(&pollfd(3, POLLIN));
        match poll_answer(&file_fds, &mut None, &console, &payload[..8], &timed, 0,
                          |vfd, ev| {
                              assert_eq!((vfd, ev), (7, POLLIN));
                              Some(POLLIN)
                          }) {
            Answer::ReplyBytes(ret, _, arr) => {
                assert_eq!(ret, 1);
                assert_eq!(u16::from_le_bytes([arr[6], arr[7]]), POLLIN);
            }
            other => panic!("file readiness: {:?}", other),
        }
        /* A negative fd is ignored: revents 0 and it cannot make a wait
         * ready (POSIX's own rule). */
        payload[..8].copy_from_slice(&pollfd(-1, POLLIN));
        match poll_answer(&f, &mut None, &console, &payload[..8], &timed, 0,
                          |_, _| None) {
            Answer::PollWait(arr, ..) => assert_eq!(arr[6..8], [0, 0]),
            other => panic!("negative fd: {:?}", other),
        }
        /* nfds 0 with timeout -1 is a pure sleep: parked with no array
         * and no deadline (0 is "forever", never "already expired"). */
        match poll_answer(&f, &mut None, &console, &[], &[0, 0, u64::MAX, 0, 0, 0],
                          0, |_, _| None) {
            Answer::PollWait(_, 0, 0) => {}
            other => panic!("infinite sleep: {:?}", other),
        }
        assert!(!poll_expired(0, u64::MAX));
        assert_eq!(poll_deadline(10, -1), 0);
        assert_eq!(poll_deadline(10, 2), 10 + 2_000_000);
    }

    #[test]
    fn eventfd_and_epoll_answer_the_go_netpoll_startup() {
        fn ev(num: u64, args: &[u64; 6], fds: &mut [FdSlot],
              payload: &[u8], now_ns: u64) -> Answer {
            let con = CharNode::console();
            answer_event(num, args, fds, payload, now_ns, &mut SigState::new(),
                         &mut None, &con, &mut |_| false, &mut |_, _| None)
        }
        let mut f = console_fds();
        let mut evp = [0u8; LINUX_EPOLL_EVENT_BYTES];
        evp[..4].copy_from_slice(&EPOLLIN.to_le_bytes());
        evp[4..12].copy_from_slice(&0x1122_3344_5566_7788u64.to_le_bytes());
        /* epoll_create1(EPOLL_CLOEXEC) — the census's first netpoll call:
         * minted at the lowest free fd with the cloexec bit recorded. */
        let a = ev(LINUX_EPOLL_CREATE1,
                             &[EPOLL_CLOEXEC, 0, 0, 0, 0, 0], &mut f, &[], 0);
        assert!(matches!(a, Answer::Reply(3, STATUS_OK)), "epoll: {:?}", a);
        assert_eq!(f[3].kind, FD_KIND_EPOLL);
        assert_eq!(f[3].flags & LO_CLOEXEC, LO_CLOEXEC);
        /* eventfd2(0, EFD_CLOEXEC|EFD_NONBLOCK), the measured pair. */
        let a = ev(LINUX_EVENTFD2,
                             &[0, EFD_CLOEXEC | EFD_NONBLOCK, 0, 0, 0, 0],
                             &mut f, &[], 0);
        assert!(matches!(a, Answer::Reply(4, STATUS_OK)), "eventfd: {:?}", a);
        assert_eq!(f[4].kind, FD_KIND_EVENTFD);
        assert_eq!(f[4].ev_count, 0);
        assert_eq!(f[4].flags & LO_CLOEXEC, LO_CLOEXEC,
                   "EFD_CLOEXEC is the bit F_GETFD reads");
        /* epoll_ctl(EPOLL_CTL_ADD) copies the 12-byte event in. */
        let a = ev(LINUX_EPOLL_CTL,
                             &[3, EPOLL_CTL_ADD, 4, 1, 0, 0], &mut f, &evp, 0);
        assert!(matches!(a, Answer::Reply(0, STATUS_OK)), "add: {:?}", a);
        assert_eq!(f[3].members & (1 << 4), 1 << 4);
        assert_eq!(f[3].reg_events[4], EPOLLIN);
        assert_eq!(f[3].reg_data[4], 0x1122_3344_5566_7788);
        let a = ev(LINUX_EPOLL_CTL,
                             &[3, EPOLL_CTL_ADD, 4, 1, 0, 0], &mut f, &evp, 0);
        assert!(matches!(a, Answer::Reply(0, x)
                         if x == cap_of(Errno::EExist)),
                "duplicate add: {:?}", a);
        /* the census's EPERM line: adding a regular file */
        f[5] = FdSlot { used: true, kind: FD_KIND_FILE, vfs_fd: 7,
                        sum: 0xFFFF_FFFF, sum_len: 0,
                        flags: 0, members: 0, off: 0,
                        ev_count: 0, reg_events: [0; LINUX_MAX_FDS],
                        reg_data: [0; LINUX_MAX_FDS] };
        let a = ev(LINUX_EPOLL_CTL,
                             &[3, EPOLL_CTL_ADD, 5, 1, 0, 0], &mut f, &evp, 0);
        assert!(matches!(a, Answer::Reply(0, E_PERM)), "file add: {:?}", a);
        /* epoll_pwait timeout 0 with an empty eventfd: zero ready events. */
        for _ in 0..2 {
            let a = ev(LINUX_EPOLL_PWAIT,
                                 &[3, 0x9000, 128, 0, 0, 0], &mut f, &[], 0);
            assert!(matches!(a, Answer::ReplyBytes(0, 0, _)), "pwait: {:?}", a);
        }
        /* A blocking wait parks with the clamped event cap and its deadline. */
        let a = ev(LINUX_EPOLL_PWAIT,
                             &[3, 0x9000, 128, u64::MAX, 0, 0], &mut f, &[], 0);
        assert!(matches!(a, Answer::EpollWait(3, 16, 0, None)), "blocking: {:?}", a);
        /* A sigmask: a foreign sigsetsize is EINVAL; a valid temporary mask
         * parks with the pre-call mask to restore; a ready wait restores it. */
        let mut sm = SigState::new();
        sm.mask = 0x1;
        let mask8 = (0x2u64).to_le_bytes();
        let a = answer_event(LINUX_EPOLL_PWAIT,
                             &[3, 0x9000, 128, 0, 0x5000, 7],
                             &mut f, &mask8, 0, &mut sm, &mut None,
                             &CharNode::console(), &mut |_| false,
                             &mut |_, _| None);
        assert!(matches!(a, Answer::Reply(0, E_INVAL)), "sigmask size: {:?}", a);
        let a = answer_event(LINUX_EPOLL_PWAIT,
                             &[3, 0x9000, 128, u64::MAX, 0x5000, 8],
                             &mut f, &mask8, 40, &mut sm, &mut None,
                             &CharNode::console(), &mut |_| false,
                             &mut |_, _| None);
        assert!(matches!(a, Answer::EpollWait(3, 16, 0, Some(0x1))),
                "sigmask wait: {:?}", a);
        assert_eq!(sm.mask, 0x2, "temporary mask installed while parked");
        let a = ev(LINUX_EPOLL_PWAIT,
                             &[3, 0x9000, 128, 0, 0, 0], &mut f, &[], 0);
        assert!(matches!(a, Answer::ReplyBytes(0, 0, _)), "empty: {:?}", a);
        /* eventfd write makes the member ready; epoll_pwait returns its
         * event+data and read drains the counter. */
        let a = eventfd_write_answer(&mut f, 4, 8, &5u64.to_le_bytes());
        assert!(matches!(a, Answer::Reply(8, STATUS_OK)), "efd write: {:?}", a);
        /* A ready wait with a temporary mask restores the pre-call mask. */
        let mask4 = (0x4u64).to_le_bytes();
        let a = answer_event(LINUX_EPOLL_PWAIT,
                             &[3, 0x9000, 128, 0, 0x5000, 8],
                             &mut f, &mask4, 0, &mut sm, &mut None,
                             &CharNode::console(), &mut |_| false,
                             &mut |_, _| None);
        assert!(matches!(a, Answer::ReplyBytes(1, 12, _)), "masked ready: {:?}", a);
        assert_eq!(sm.mask, 0x2, "ready wait restores the pre-call mask");
        let a = ev(LINUX_EPOLL_PWAIT,
                             &[3, 0x9000, 128, 0, 0, 0], &mut f, &[], 0);
        match a {
            Answer::ReplyBytes(1, 12, out) => {
                assert_eq!(u32::from_le_bytes([out[0], out[1], out[2], out[3]]), EPOLLIN);
                assert_eq!(read_u64(&out, 4), 0x1122_3344_5566_7788);
            }
            other => panic!("ready pwait: {:?}", other),
        }
        let a = eventfd_read_answer(&mut f, 4, 8);
        match a {
            Answer::ReplyBytes(8, 8, b) => assert_eq!(read_u64(&b, 0), 5),
            other => panic!("efd read: {:?}", other),
        }
        assert_eq!(f[4].ev_count, 0);
        assert!(matches!(eventfd_read_answer(&mut f, 4, 8),
                         Answer::Reply(0, E_AGAIN)));
        assert!(matches!(eventfd_write_answer(&mut f, 4, 8,
                                              &u64::MAX.to_le_bytes()),
                         Answer::Reply(0, E_INVAL)));
        /* A finite timeout parks with now_ns + ms as its absolute deadline. */
        let a = ev(LINUX_EPOLL_PWAIT,
                             &[3, 0x9000, 4, 20, 0, 0], &mut f, &[], 100);
        assert!(matches!(a, Answer::EpollWait(3, 4, d, None) if d == 100 + 20_000_000),
                "finite wait: {:?}", a);
        /* MOD replaces the mask/data; EPOLLOUT is ready on an eventfd. */
        evp[..4].copy_from_slice(&EPOLLOUT.to_le_bytes());
        evp[4..12].copy_from_slice(&0xdead_beef_u64.to_le_bytes());
        let a = ev(LINUX_EPOLL_CTL,
                             &[3, EPOLL_CTL_MOD, 4, 1, 0, 0], &mut f, &evp, 0);
        assert!(matches!(a, Answer::Reply(0, STATUS_OK)), "mod: {:?}", a);
        match ev(LINUX_EPOLL_PWAIT,
                           &[3, 0x9000, 128, 0, 0, 0], &mut f, &[], 0) {
            Answer::ReplyBytes(1, 12, out) => {
                assert_eq!(u32::from_le_bytes([out[0], out[1], out[2], out[3]]), EPOLLOUT);
                assert_eq!(read_u64(&out, 4), 0xdead_beef);
            }
            other => panic!("mod ready: {:?}", other),
        }
        /* ADD/MOD without the 12-byte payload is malformed. */
        assert!(matches!(ev(LINUX_EPOLL_CTL,
                                        &[3, EPOLL_CTL_ADD, 4, 1, 0, 0],
                                        &mut f, &[], 0),
                         Answer::Reply(0, E_INVAL)));
        /* DEL twice: 0 then ENOENT — membership, not a blind success. */
        let a = ev(LINUX_EPOLL_CTL,
                             &[3, EPOLL_CTL_DEL, 4, 0, 0, 0], &mut f, &[], 0);
        assert!(matches!(a, Answer::Reply(0, STATUS_OK)), "del: {:?}", a);
        let a = ev(LINUX_EPOLL_CTL,
                             &[3, EPOLL_CTL_DEL, 4, 0, 0, 0], &mut f, &[], 0);
        assert!(matches!(a, Answer::Reply(0, x)
                         if x == cap_of(Errno::ENoent)),
                "second del: {:?}", a);
        /* shape refusals: an unknown create flag, a non-epoll epfd, a
         * descriptor with no slot, an unknown op. */
        let a = ev(LINUX_EPOLL_CREATE1, &[0x2, 0, 0, 0, 0, 0],
                             &mut f, &[], 0);
        assert!(matches!(a, Answer::Reply(0, E_INVAL)), "create flag: {:?}", a);
        let a = ev(LINUX_EPOLL_CTL,
                             &[0, EPOLL_CTL_ADD, 4, 1, 0, 0], &mut f, &evp, 0);
        assert!(matches!(a, Answer::Reply(0, E_INVAL)), "console epfd: {:?}", a);
        let a = ev(LINUX_EPOLL_PWAIT, &[15, 0x9000, 128, 0, 0, 0],
                             &mut f, &[], 0);
        assert!(matches!(a, Answer::Reply(0, E_BADF)), "no slot: {:?}", a);
        let a = ev(LINUX_EPOLL_CTL, &[3, 9, 4, 0, 0, 0], &mut f, &[], 0);
        assert!(matches!(a, Answer::Reply(0, E_INVAL)), "op: {:?}", a);
    }

    #[test]
    fn epoll_widens_to_vfs_sockets_console_and_nested_instances() {
        fn ev(events: u32, data: u64) -> [u8; LINUX_EPOLL_EVENT_BYTES] {
            let mut b = [0u8; LINUX_EPOLL_EVENT_BYTES];
            b[..4].copy_from_slice(&events.to_le_bytes());
            b[4..12].copy_from_slice(&data.to_le_bytes());
            b
        }
        fn slot(kind: u8, vfs_fd: u32) -> FdSlot {
            FdSlot { used: true, kind, vfs_fd, sum: 0xFFFF_FFFF, sum_len: 0,
                     flags: 0, members: 0, off: 0, ev_count: 0,
                     reg_events: [0; LINUX_MAX_FDS],
                     reg_data: [0; LINUX_MAX_FDS] }
        }
        let con = CharNode::console();
        let mut f = console_fds();
        let ep1 = match answer_event(LINUX_EPOLL_CREATE1, &[0, 0, 0, 0, 0, 0],
                                     &mut f, &[], 0, &mut SigState::new(), &mut None, &con,
                                     &mut |_| false, &mut |_, _| None) {
            Answer::Reply(fd, STATUS_OK) => fd,
            other => panic!("ep1: {:?}", other),
        };
        assert_eq!(ep1, 3);
        f[4] = slot(FD_KIND_FILE, 7);
        f[5] = slot(FD_KIND_SOCKET, 9);
        let mut boxed: Box<dyn SocketOps> = Box::new(FakeNet);
        let mut net = Some(&mut boxed);
        let add4 = ev(EPOLLIN, 0xA1A2_A3A4_A5A6_A7A8);
        assert!(matches!(answer_event(LINUX_EPOLL_CTL,
                                      &[ep1, EPOLL_CTL_ADD, 4, 1, 0, 0],
                                      &mut f, &add4, 0, &mut SigState::new(), &mut net, &con,
                                      &mut |_| false, &mut |_, _| None),
                         Answer::Reply(0, E_PERM)), "regular file stays EPERM");
        let a = answer_event(LINUX_EPOLL_CTL,
                             &[ep1, EPOLL_CTL_ADD, 4, 1, 0, 0],
                             &mut f, &add4, 0, &mut SigState::new(), &mut net, &con,
                             &mut |vfd| vfd == 7,
                             &mut |vfd, want| if vfd == 7 && want & 1 != 0 {
                                 Some(POLLIN)
                             } else { None });
        assert!(matches!(a, Answer::Reply(0, STATUS_OK)), "vfs add: {:?}", a);
        let add5 = ev(EPOLLIN, 0x5151_5151_5151_5151);
        let a = answer_event(LINUX_EPOLL_CTL,
                             &[ep1, EPOLL_CTL_ADD, 5, 1, 0, 0],
                             &mut f, &add5, 0, &mut SigState::new(), &mut net, &con,
                             &mut |_| true, &mut |_, _| None);
        assert!(matches!(a, Answer::Reply(0, STATUS_OK)), "sock add: {:?}", a);
        let a = answer_event(LINUX_EPOLL_PWAIT,
                             &[ep1, 0x9000, 4, 0, 0, 0], &mut f, &[], 0, &mut SigState::new(),
                             &mut net, &con, &mut |_| true,
                             &mut |vfd, want| if vfd == 7 && want & 1 != 0 {
                                 Some(POLLIN)
                             } else { None });
        match a {
            Answer::ReplyBytes(2, 24, out) => {
                assert_eq!(read_u64(&out, 4), 0xA1A2_A3A4_A5A6_A7A8);
                assert_eq!(read_u64(&out, 16), 0x5151_5151_5151_5151);
            }
            other => panic!("widened pwait: {:?}", other),
        }
        let ep2 = match answer_event(LINUX_EPOLL_CREATE1, &[0, 0, 0, 0, 0, 0],
                                     &mut f, &[], 0, &mut SigState::new(), &mut None, &con,
                                     &mut |_| false, &mut |_, _| None) {
            Answer::Reply(fd, STATUS_OK) => fd,
            other => panic!("ep2: {:?}", other),
        };
        let nest = ev(EPOLLIN, 0xB1B2_B3B4_B5B6_B7B8);
        let a = answer_event(LINUX_EPOLL_CTL,
                             &[ep2, EPOLL_CTL_ADD, ep1, 1, 0, 0],
                             &mut f, &nest, 0, &mut SigState::new(), &mut net, &con,
                             &mut |_| true, &mut |_, _| None);
        assert!(matches!(a, Answer::Reply(0, STATUS_OK)), "nest add: {:?}", a);
        let a = answer_event(LINUX_EPOLL_PWAIT,
                             &[ep2, 0x9000, 4, 0, 0, 0], &mut f, &[], 0, &mut SigState::new(),
                             &mut net, &con, &mut |_| true,
                             &mut |vfd, want| if vfd == 7 && want & 1 != 0 {
                                 Some(POLLIN)
                             } else { None });
        match a {
            Answer::ReplyBytes(1, 12, out) => {
                assert_eq!(u32::from_le_bytes([out[0], out[1], out[2], out[3]]),
                           EPOLLIN);
                assert_eq!(read_u64(&out, 4), 0xB1B2_B3B4_B5B6_B7B8);
            }
            other => panic!("nested pwait: {:?}", other),
        }
        f[7] = slot(FD_KIND_CONSOLE, 0);
        let conev = ev(EPOLLIN, 0xC1C2_C3C4_C5C6_C7C8);
        let a = answer_event(LINUX_EPOLL_CTL,
                             &[ep1, EPOLL_CTL_ADD, 7, 1, 0, 0],
                             &mut f, &conev, 0, &mut SigState::new(), &mut net, &con,
                             &mut |_| true, &mut |_, _| None);
        assert!(matches!(a, Answer::Reply(0, STATUS_OK)), "con add: {:?}", a);
        let fr = &mut |vfd: u32, want: u16| if vfd == 7 && want & 1 != 0 {
            Some(POLLIN)
        } else { None };
        let a = answer_event(LINUX_EPOLL_PWAIT,
                              &[ep1, 0x9000, 4, 0, 0, 0], &mut f,
                              &[], 0, &mut SigState::new(), &mut net, &con, &mut |_| true, fr);
        assert!(matches!(a, Answer::ReplyBytes(2, 24, _)),
                "console not ready: {:?}", a);
        con.console_io().push_input(b"x");
        let a = answer_event(LINUX_EPOLL_PWAIT,
                              &[ep1, 0x9000, 4, 0, 0, 0], &mut f,
                              &[], 0, &mut SigState::new(), &mut net, &con, &mut |_| true,
                              &mut |vfd: u32, want: u16| if vfd == 7 && want & 1 != 0 {
                                  Some(POLLIN)
                              } else { None });
        assert!(matches!(a, Answer::ReplyBytes(3, 36, _)),
                "console ready: {:?}", a);
        let cyc = ev(EPOLLIN, 0xD1D2_D3D4_D5D6_D7D8);
        let a = answer_event(LINUX_EPOLL_CTL,
                             &[ep1, EPOLL_CTL_ADD, ep2, 1, 0, 0],
                             &mut f, &cyc, 0, &mut SigState::new(), &mut net, &con,
                             &mut |_| true, &mut |_, _| None);
        assert!(matches!(a, Answer::Reply(0, STATUS_OK)), "cycle add: {:?}", a);
        let a = answer_event(LINUX_EPOLL_PWAIT,
                             &[ep2, 0x9000, 4, 0, 0, 0], &mut f, &[], 0, &mut SigState::new(),
                             &mut net, &con, &mut |_| true,
                             &mut |vfd, want| if vfd == 7 && want & 1 != 0 {
                                 Some(POLLIN)
                             } else { None });
        assert!(matches!(a, Answer::ReplyBytes(1, 12, _)),
                "cycle scan terminates with the ready ep1 member: {:?}", a);
    }

    #[test]
    fn mmap_grants_anonymous_private_arenas_from_the_cursor() {
        /* The firstuser's arena shape, measured: mmap(NULL, 4096, RW,
         * ANON|PRIVATE). The cursor hands out the span's TOP page and
         * descends past it; brk's break is untouched. */
        let mut b = span();
        let a = answer(9, &[0, 0x1000, 3, 0x22, 0, 0],
                       &fds(), &mut b, &mut fresh(), &[]);
        match a {
            Answer::Reply(ret, STATUS_OK) =>
                assert_eq!(ret, SPAN_LIMIT - 0x1000,
                           "the arena lands at the span's top"),
            other => panic!("arena: {:?}", other),
        }
        assert_eq!(b.mtop, SPAN_LIMIT - 0x1000,
                   "the cursor descends past the grant");
        assert_eq!(b.cur, SPAN_BASE, "brk's break is untouched");
        /* A second arena: the next page down, never re-handed */
        let a = answer(9, &[0, 0x1000, 3, 0x22, 0, 0],
                       &fds(), &mut b, &mut fresh(), &[]);
        match a {
            Answer::Reply(ret, STATUS_OK) =>
                assert_eq!(ret, SPAN_LIMIT - 0x2000),
            other => panic!("arena 2: {:?}", other),
        }
        assert_eq!(b.mtop, SPAN_LIMIT - 0x2000);
        /* PROT_NONE (the guard shape) backs no frames but consumes the
         * same span: the cursor descends, the answer is the page. */
        let a = answer(9, &[0, 0x1000, 0, 0x22, 0, 0],
                       &fds(), &mut b, &mut fresh(), &[]);
        match a {
            Answer::Reply(ret, STATUS_OK) =>
                assert_eq!(ret, SPAN_LIMIT - 0x3000,
                           "a PROT_NONE reservation consumes the span"),
            other => panic!("guard: {:?}", other),
        }
        assert_eq!(b.mtop, SPAN_LIMIT - 0x3000);
        /* MAP_STACK and MAP_NORESERVE are accepted and ignored — the
         * documented no-op hints on x86-64 (Linux's own behavior). */
        let a = answer(9, &[0, 0x1000, 3, 0x20022, 0, 0],
                       &fds(), &mut b, &mut fresh(), &[]);
        assert!(matches!(a, Answer::Reply(_, STATUS_OK)),
                "STACK hint: {:?}", a);
        let a = answer(9, &[0, 0x1000, 3, 0x1022, 0, 0],
                       &fds(), &mut b, &mut fresh(), &[]);
        assert!(matches!(a, Answer::Reply(_, STATUS_OK)),
                "NORESERVE hint: {:?}", a);
    }

    #[test]
    fn console_read_serves_buffered_input_and_never_invents_readiness() {
        let console = CharNode::console();
        console.console_io().push_input(b"ls\n");

        let a = console_read_answer(&console, 8);
        match a {
            Answer::ReplyBytes(ret, len, bytes) => {
                assert_eq!((ret, len), (3, 3), "the count is the payload length");
                assert_eq!(&bytes[..3], b"ls\n", "the typed bytes came back whole");
            }
            other => panic!("buffered console read: {:?}", other),
        }
        assert!(matches!(console_read_answer(&console, 8),
                         Answer::ReadWait(8)),
                "a second read finds the buffer empty and PARKS — never a fabricated zero-byte EOF, and never EAGAIN on a blocking descriptor");
        console.console_io().push_input(b"x");
        assert!(matches!(console_read_answer(&console, 8),
                         Answer::ReplyBytes(1, 1, _)),
                "the parked read is served by the next typed byte");
        assert!(matches!(console_read_answer(&console, 0),
                         Answer::ReplyBytes(0, 0, _)),
                "read(fd, buf, 0) succeeds without consuming or claiming data");

        console.console_io().close();
        assert!(matches!(console_read_answer(&console, 8),
                         Answer::ReplyBytes(0, 0, _)),
                "a closed console is EOF after its buffered input is drained");
    }

    #[test]
    fn mmap_fixed_echoes_the_address_inside_the_span_and_moves_no_cursor() {
        /* The firstuser's guard page, measured: FIXED|ANON|PRIVATE at
         * the heap base — the echo is the whole answer, and the cursor
         * does not move (last map wins, as Linux itself resolves it). */
        let mut b = span();
        let a = answer(9, &[SPAN_BASE, 0x1000, 0, 0x32, 0, 0],
                       &fds(), &mut b, &mut fresh(), &[]);
        match a {
            Answer::Reply(ret, STATUS_OK) =>
                assert_eq!(ret, SPAN_BASE, "FIXED echoes the ask exactly"),
            other => panic!("fixed guard: {:?}", other),
        }
        assert_eq!(b.mtop, SPAN_LIMIT, "a FIXED grant moves no cursor");
        assert_eq!(b.cur, SPAN_BASE, "nor the break");
        /* inside the span but NOT at its base: still an echo */
        let a = answer(9, &[SPAN_BASE + 0x4000, 0x1000, 3, 0x32, 0, 0],
                       &fds(), &mut b, &mut fresh(), &[]);
        assert!(matches!(a, Answer::Reply(r, STATUS_OK)
                         if r == SPAN_BASE + 0x4000),
                "fixed mid-span: {:?}", a);
    }

    #[test]
    fn mmap_refuses_the_word_shapes_by_name_at_this_end_too() {
        /* The kernel first-trap ladder's TWIN (guard V6): each shape
         * below was refused by the kernel before any post — this arm
         * answers the same way so neither end is load-bearing alone. */
        let mut b = span();
        /* W|X: EPERM — mprotect's §5.4 rule over a prot word */
        let a = answer(9, &[0, 0x1000, 6, 0x22, 0, 0],
                       &fds(), &mut b, &mut fresh(), &[]);
        assert!(matches!(a, Answer::Reply(0, E_PERM)), "wx: {:?}", a);
        /* PROT_EXEC alone: ENOSYS by name (no executable anonymous map) */
        let a = answer(9, &[0, 0x1000, 5, 0x22, 0, 0],
                       &fds(), &mut b, &mut fresh(), &[]);
        assert!(matches!(a, Answer::Reply(0, E_NOSYS)), "exec: {:?}", a);
        /* an unknown prot bit: EINVAL */
        let a = answer(9, &[0, 0x1000, 8, 0x22, 0, 0],
                       &fds(), &mut b, &mut fresh(), &[]);
        assert!(matches!(a, Answer::Reply(0, E_INVAL)), "prot: {:?}", a);
        /* zero length: EINVAL (Linux's own number) */
        let a = answer(9, &[0, 0, 3, 0x22, 0, 0],
                       &fds(), &mut b, &mut fresh(), &[]);
        assert!(matches!(a, Answer::Reply(0, E_INVAL)), "len0: {:?}", a);
        /* a length that overflows the page-round: EINVAL — the twin
         * answers the same rather than trusting the kernel's ladder */
        let a = answer(9, &[0, u64::MAX, 3, 0x22, 0, 0],
                       &fds(), &mut b, &mut fresh(), &[]);
        assert!(matches!(a, Answer::Reply(0, E_INVAL)), "overflow: {:?}", a);
        /* file-backed private is the loader's path: it needs a FILE fd
         * and a page-aligned offset; shared and unknown flags stay ENOSYS. */
        let a = answer(9, &[0, 0x1000, 3, 0x02, 3, 0],
                       &fds(), &mut b, &mut fresh(), &[]);
        assert!(matches!(a, Answer::Reply(0, E_BADF)), "file no fd: {:?}", a);
        let cf = console_fds();
        let a = answer(9, &[0, 0x1000, 3, 0x02, 1, 0],
                       &cf, &mut b, &mut fresh(), &[]);
        assert!(matches!(a, Answer::Reply(0, E_BADF)), "file console: {:?}", a);
        let mut ff = fds();
        ff[3] = FdSlot { used: true, kind: FD_KIND_FILE, vfs_fd: 7,
                         flags: 0, members: 0, sum: 0, sum_len: 0, off: 0,
                         ev_count: 0, reg_events: [0; LINUX_MAX_FDS],
                         reg_data: [0; LINUX_MAX_FDS] };
        let a = answer(9, &[0, 0x1000, 3, 0x02, 3, 0x123],
                       &ff, &mut b, &mut fresh(), &[]);
        assert!(matches!(a, Answer::Reply(0, E_INVAL)), "file offset: {:?}", a);
        let a = answer(9, &[0, LINUX_MMAP_FILE_CAP as u64 + 1, 3, 0x02, 3, 0],
                       &ff, &mut b, &mut fresh(), &[]);
        assert!(matches!(a, Answer::Reply(0, E_NOMEM)), "file too big: {:?}", a);
        let mut b2 = span();
        let a = answer(9, &[0, 0x1000, 5, 0x02, 3, 0],
                       &ff, &mut b2, &mut fresh(), &[]);
        assert!(matches!(a, Answer::Reply(ret, STATUS_OK)
                         if ret == SPAN_LIMIT - 0x1000),
                "file rx grant: {:?}", a);
        assert_eq!(b2.mtop, SPAN_LIMIT - 0x1000, "file grant moves cursor");
        let a = answer(9, &[0, 0x1000, 3, 0x23, 0, 0],
                       &fds(), &mut b, &mut fresh(), &[]);
        assert!(matches!(a, Answer::Reply(0, E_NOSYS)), "shared: {:?}", a);
        let a = answer(9, &[0, 0x1000, 3, 0x62, 0, 0],
                       &fds(), &mut b, &mut fresh(), &[]);
        assert!(matches!(a, Answer::Reply(0, E_NOSYS)), "unknown: {:?}", a);
        /* a FIXED ask outside the span — below the base, past the
         * limit, straddling it — is ENOMEM: the budget shape */
        let a = answer(9, &[SPAN_BASE - 0x1000, 0x1000, 0, 0x32, 0, 0],
                       &fds(), &mut b, &mut fresh(), &[]);
        assert!(matches!(a, Answer::Reply(0, E_NOMEM)), "below: {:?}", a);
        let a = answer(9, &[SPAN_LIMIT, 0x1000, 0, 0x32, 0, 0],
                       &fds(), &mut b, &mut fresh(), &[]);
        assert!(matches!(a, Answer::Reply(0, E_NOMEM)), "past: {:?}", a);
        let a = answer(9, &[SPAN_LIMIT - 0x1000, 0x2000, 3, 0x32, 0, 0],
                       &fds(), &mut b, &mut fresh(), &[]);
        assert!(matches!(a, Answer::Reply(0, E_NOMEM)), "straddle: {:?}", a);
        /* a FIXED ask that is not page-aligned: EINVAL */
        let a = answer(9, &[SPAN_BASE + 1, 0x1000, 0, 0x32, 0, 0],
                       &fds(), &mut b, &mut fresh(), &[]);
        assert!(matches!(a, Answer::Reply(0, E_INVAL)), "align: {:?}", a);
    }

    #[test]
    fn mmap_cannot_land_under_the_break_and_brk_cannot_map_an_arena() {
        /* The two cursors, both ends (increment 16): a brk growth to
         * the span's limit is legal while the cursor is at the limit… */
        let mut b = span();
        let a = answer(12, &[SPAN_LIMIT, 0, 0, 0, 0, 0],
                       &fds(), &mut b, &mut fresh(), &[]);
        assert!(matches!(a, Answer::Reply(r, STATUS_OK)
                         if r == SPAN_LIMIT), "brk to limit: {:?}", a);
        assert_eq!(b.cur, SPAN_LIMIT);
        /* …and refused (the denial echo, the unchanged break) once an
         * arena owns the top page — a re-map would leak the frame and
         * zero the arena's bytes. The kernel's verdict caps by its OWN
         * linux_mmap_top for the same reason. */
        let mut b = span();
        let a = answer(9, &[0, 0x1000, 3, 0x22, 0, 0],
                       &fds(), &mut b, &mut fresh(), &[]);
        assert!(matches!(a, Answer::Reply(_, STATUS_OK)), "arena: {:?}", a);
        let a = answer(12, &[SPAN_LIMIT, 0, 0, 0, 0, 0],
                       &fds(), &mut b, &mut fresh(), &[]);
        assert!(matches!(a, Answer::Reply(r, STATUS_OK)
                         if r == SPAN_BASE),
                "brk past the cursor answers the denial echo: {:?}", a);
        assert_eq!(b.cur, SPAN_BASE, "the break did not move");
        /* brk to exactly the cursor is still legal (the span is
         * inclusive; the arena's first page is at the cursor) */
        let a = answer(12, &[SPAN_LIMIT - 0x1000, 0, 0, 0, 0, 0],
                       &fds(), &mut b, &mut fresh(), &[]);
        assert!(matches!(a, Answer::Reply(r, STATUS_OK)
                         if r == SPAN_LIMIT - 0x1000),
                "brk to the cursor: {:?}", a);
        /* and a non-FIXED mmap may not land under the break: the gap
         * between the break and the cursor is one page, the ask is
         * two — ENOMEM, and the refusal moves nothing. */
        let mut b = span();
        b.cur = SPAN_LIMIT - 0x1000;  /* one page of gap left */
        let a = answer(9, &[0, 0x2000, 3, 0x22, 0, 0],
                       &fds(), &mut b, &mut fresh(), &[]);
        assert!(matches!(a, Answer::Reply(0, E_NOMEM)),
                "an arena larger than the gap: {:?}", a);
        assert_eq!(b.mtop, SPAN_LIMIT, "a refusal moves nothing");
        /* the same one-page gap fits a one-page ask — the last page
         * is the arena's, exactly at the break's ceiling */
        let a = answer(9, &[0, 0x1000, 3, 0x22, 0, 0],
                       &fds(), &mut b, &mut fresh(), &[]);
        assert!(matches!(a, Answer::Reply(r, STATUS_OK)
                         if r == SPAN_LIMIT - 0x1000),
                "the last page is the arena's: {:?}", a);
    }

    #[test]
    fn mprotect_validates_shape_and_refuses_wx_without_moving_cursors() {
        let mut b = span();
        b.cur = SPAN_BASE + 0x2000;
        let before = (b.cur, b.mtop);
        /* shape ladder: unaligned, zero, overflow, unknown prot */
        for args in [
            [SPAN_BASE + 1, 0x1000, 0, 0, 0, 0],
            [SPAN_BASE, 0, 0, 0, 0, 0],
            [SPAN_BASE, u64::MAX, 0, 0, 0, 0],
            [SPAN_BASE, 0x1000, 8, 0, 0, 0],
        ] {
            let a = answer(10, &args, &fds(), &mut b, &mut fresh(), &[]);
            assert!(matches!(a, Answer::Reply(0, E_INVAL)),
                    "malformed mprotect {:?}: {:?}", args, a);
        }
        /* W|X is the policy half this side owns; the kernel's first trap
         * answers the same number before the request can be posted. */
        for prot in [6u64, 7] {
            let a = answer(10, &[SPAN_BASE, 0x1000, prot, 0, 0, 0],
                           &fds(), &mut b, &mut fresh(), &[]);
            assert!(matches!(a, Answer::Reply(0, E_PERM)),
                    "W|X prot {}: {:?}", prot, a);
        }
        /* every legal protection word is a grant here; the kernel then
         * decides whether the pages exist and applies the soft leaf. */
        for prot in [0u64, 1, 2, 3, 4, 5] {
            let a = answer(10, &[SPAN_BASE, 0x1000, prot, 0, 0, 0],
                           &fds(), &mut b, &mut fresh(), &[]);
            assert!(matches!(a, Answer::Reply(0, STATUS_OK)),
                    "legal prot {}: {:?}", prot, a);
        }
        assert_eq!((b.cur, b.mtop), before,
                   "mprotect moves neither the break nor the map cursor");
    }

    #[test]
    fn munmap_frees_only_the_span_above_the_break_without_rewinding_the_cursor() {
        let mut b = span();
        b.cur = SPAN_BASE + 0x2000;
        let mtop = b.mtop;
        let a = answer(11, &[SPAN_BASE + 0x2000, 0x1000, 0, 0, 0, 0],
                       &fds(), &mut b, &mut fresh(), &[]);
        assert!(matches!(a, Answer::Reply(0, STATUS_OK)),
                "the arena above the break unmaps: {:?}", a);
        assert_eq!((b.cur, b.mtop), (SPAN_BASE + 0x2000, mtop),
                   "munmap moves neither the break nor the map cursor");
        /* POSIX: a second unmap of the same range is success — the
         * kernel's page tables, not a sidecar ledger, are the truth */
        let a = answer(11, &[SPAN_BASE + 0x2000, 0x1000, 0, 0, 0, 0],
                       &fds(), &mut b, &mut fresh(), &[]);
        assert!(matches!(a, Answer::Reply(0, STATUS_OK)),
                "a double unmap is success: {:?}", a);
        /* the page-round is the caller's byte length: the last page of
         * the span, one byte long, still frees one page */
        let a = answer(11, &[SPAN_LIMIT - 0x1000, 1, 0, 0, 0, 0],
                       &fds(), &mut b, &mut fresh(), &[]);
        assert!(matches!(a, Answer::Reply(0, STATUS_OK)),
                "a one-byte tail still names its page: {:?}", a);
        /* below the break: EINVAL — v1 keeps the break's pages with brk */
        let a = answer(11, &[SPAN_BASE, 0x1000, 0, 0, 0, 0],
                       &fds(), &mut b, &mut fresh(), &[]);
        assert!(matches!(a, Answer::Reply(0, E_INVAL)),
                "the break's pages are not munmap's: {:?}", a);
        /* every malformed span is EINVAL, and a refusal moves nothing */
        for args in [
            [SPAN_BASE + 0x2001, 0x1000, 0, 0, 0, 0], /* unaligned      */
            [SPAN_BASE + 0x2000, 0, 0, 0, 0, 0],      /* zero length    */
            [SPAN_BASE + 0x2000, u64::MAX, 0, 0, 0, 0], /* overflow     */
            [SPAN_BASE - 0x1000, 0x1000, 0, 0, 0, 0], /* below the span */
            [SPAN_LIMIT, 0x1000, 0, 0, 0, 0],         /* at the limit   */
            [SPAN_LIMIT - 0x1000, 0x2000, 0, 0, 0, 0], /* over the end  */
        ] {
            let before = (b.cur, b.mtop);
            let a = answer(11, &args, &fds(), &mut b, &mut fresh(), &[]);
            assert!(matches!(a, Answer::Reply(0, E_INVAL)),
                    "refused munmap shape {:?}: {:?}", args, a);
            assert_eq!((b.cur, b.mtop), before,
                       "a refused munmap moves no cursor");
        }
    }

    #[test]
    fn hex_into_writes_fixed_width_lowercase() {
        let mut buf = [0u8; 20];
        let n = hex_into(&mut buf, 0, 0x807f000);
        assert_eq!(&buf[..n], b"000000000807f000",
                   "16 digits, zero-padded, lowercase");
        let mut buf = [0u8; 4];
        let n = hex_into(&mut buf, 0, 0xdeadbeefcafe);
        assert_eq!(n, 4, "clamped to the buffer like dec_into");
    }

    #[test]
    fn mmap_grant_line_pins_len_and_prot() {
        let mut buf = [0u8; 96];
        let n = fmt_mmap_grant_line(&mut buf, 0x0000_4000_000e_8000, 12288, 3);
        assert_eq!(&buf[..n],
                   b" ok mmap -> 0x00004000000e8000 len=12288 prot=3\n",
                   "the guard line carries the three-page RW request shape");

        let mut buf = [0u8; 96];
        let n = fmt_mmap_grant_line(&mut buf, 0x1234, 0x2000, 1);
        assert_eq!(&buf[..n],
                   b" ok mmap -> 0x0000000000001234 len=8192 prot=1\n",
                   "len and prot are the request's words, not constants");
    }

    #[test]
    fn openat_refusal_line_names_the_request_that_was_refused() {
        /* TG-1's one required ENOSYS: the line must carry the four facts
         * that decide which refusal fired — the dirfd (signed: AT_FDCWD
         * is -100), the raw flag word, the unmeasured bits by name, and
         * the pathname. */
        let mut buf = [0u8; 160];
        let n = fmt_openat_refusal_line(&mut buf, LINUX_AT_FDCWD, 0x88000,
                                        b"/boot/sidecars.cpio\0");
        assert_eq!(&buf[..n],
                   b" -> ENOSYS openat dirfd=-100 flags=0x88000 path=\"/boot/sidecars.cpio\"\n",
                   "an AT_FDCWD open with measured flags reads as itself");

        let mut buf = [0u8; 160];
        let n = fmt_openat_refusal_line(&mut buf, 5, 0x82000, b"/x\0");
        assert_eq!(&buf[..n],
                   b" -> ENOSYS openat dirfd=5 flags=0x82000 unmeasured=0x2000 path=\"/x\"\n",
                   "a non-AT_FDCWD dirfd and an unmeasured bit each read as themselves");

        let mut buf = [0u8; 160];
        let n = fmt_openat_refusal_line(&mut buf, LINUX_AT_FDCWD, 0, b"/no-nul");
        assert_eq!(&buf[..n],
                   b" -> ENOSYS openat dirfd=-100 flags=0x0 path=\"<unreadable>\"\n",
                   "a pathname the NUL rule cannot read is named, not guessed");
    }

    #[test]
    fn mmap_refusal_line_pins_len_prot_and_flags() {
        let mut buf = [0u8; 56];
        let n = fmt_mmap_refusal_line(&mut buf, E_INVAL, 8192, 6, 0x22);
        assert_eq!(&buf[..n],
                   b" -> EINVAL mmap(len=8192, prot=6, flags=34)",
                   "the refusal line carries the request's len, prot and flags");

        let mut buf = [0u8; 56];
        let n = fmt_mmap_refusal_line(&mut buf, E_NOSYS, 4096, 5, 0x62);
        assert_eq!(&buf[..n],
                   b" -> ENOSYS mmap(len=4096, prot=5, flags=98)",
                   "the ENOSYS refusal carries the same request words");
    }

    /* ─── E7 step 4 (the file class): the pure half, measured ──────────
     * The flag contract, the errno map, the reply-payload bound, the
     * request range and the two payload builders — decisions over words
     * and bytes, driven here without a VFS, a table or a boot. The VFS
     * arms themselves are the vfs crate's tests plus the on-target
     * probe; these are the twins the kernel's halves pin against. */

    #[test]
    fn flag_contract_matches_the_measured_opens() {
        /* The three opens qemu -strace measured, one for one: the
         * storage read, the .partial write, the opendir. */
        let (vf, ce, dir) = translate_open_flags(0x88000)  /* O_RDONLY|
                                 * O_LARGEFILE|O_CLOEXEC          */
            .expect("open 1 is refused by its own flag word");
        assert_eq!((vf, ce, dir), (0, true, false));
        let (vf, ce, dir) = translate_open_flags(0x88241)  /* O_WRONLY|
                                 * O_CREAT|O_TRUNC|O_LARGEFILE|O_CLOEXEC */
            .expect("open 2 is refused by its own flag word");
        assert_eq!(vf, aerosls_vfs::O_WRONLY | aerosls_vfs::O_CREAT
                       | aerosls_vfs::O_TRUNC);
        assert!((ce, dir) == (true, false));
        let (vf, ce, dir) = translate_open_flags(0x98000)  /* O_RDONLY|
                                 * O_DIRECTORY|O_LARGEFILE|O_CLOEXEC */
            .expect("the opendir is refused by its own flag word");
        assert_eq!((vf, ce, dir), (0, true, true));
        /* musl ORs O_LARGEFILE into every open — accepted as a no-op */
        let (..) = translate_open_flags(0x88000).expect("LARGEFILE no-op");
        /* An accmode of 3: EINVAL — Linux's own number, not ENOSYS. */
        assert_eq!(translate_open_flags(0x80803), Err(E_INVAL));
        /* An unmeasured bit (O_NOFOLLOW): ENOSYS BY NAME — refused,
         * never silently dropped. */
        assert_eq!(translate_open_flags(0x82000), Err(E_NOSYS));
        /* O_DIRECTORY with a write mode is still translatable: the VFS
         * decides the node's type (ENOTDIR), this fn decides words. */
        assert_eq!(translate_open_flags(0x10001).map(|t| t.2), Ok(true));
    }

    #[test]
    fn cap_of_pins_every_vfs_errno_to_its_cap_code() {
        /* The values kernel/cap.h defines and linux_errno_from_cap maps
         * FORWARD to these errnos' own Linux numbers — pinned here so a
         * drift on either side is a red test before it is a wrong errno
         * in a tenant binary's error path. Divergences are pinned as
         * their honest selves: quota/EFBIG read as ENOSPC, EMFILE as
         * ENFILE (cap.h's fixed-table note), ENOTTY-class as EINVAL. */
        assert_eq!(cap_of(Errno::ENoent), 1);      /* CAP_ERR_NOTFOUND */
        assert_eq!(cap_of(Errno::EIo), 2);         /* CAP_ERR_REVOKED -> EIO */
        assert_eq!(cap_of(Errno::EBadf), -2);
        assert_eq!(cap_of(Errno::EInval), -1);
        assert_eq!(cap_of(Errno::EAgain), -3);
        assert_eq!(cap_of(Errno::EMfile), -4);     /* -> ENFILE        */
        assert_eq!(cap_of(Errno::ENomem), -7);
        assert_eq!(cap_of(Errno::ENospc), -8);
        assert_eq!(cap_of(Errno::ENosys), -10);
        assert_eq!(cap_of(Errno::EBusy), -11);     /* -> EBUSY         */
        assert_eq!(cap_of(Errno::EExist), -13);
        assert_eq!(cap_of(Errno::ENotdir), -14);
        assert_eq!(cap_of(Errno::EIsdir), -15);
        assert_eq!(cap_of(Errno::EAcces), -16);    /* EACCES, NOT EPERM */
        assert_eq!(cap_of(Errno::ERofs), -17);
        assert_eq!(cap_of(Errno::ESPipe), -18);
        assert_eq!(cap_of(Errno::ENotempty), -19);
        assert_eq!(cap_of(Errno::ENametoolong), -20);
        assert_eq!(cap_of(Errno::EDquot), -8);     /* named divergence  */
        assert_eq!(cap_of(Errno::EFbig), -8);      /* named divergence  */
        assert_eq!(cap_of(Errno::ESRCH), 7);       /* CAP_ERR_TARGET    */
        assert_eq!(cap_of(Errno::ENoexec), E_NOEXEC); /* P1-E execve */
        assert_eq!(cap_of(Errno::ENotsock), E_NOTSOCK);
    }

    #[test]
    fn exec_pack_keeps_header_and_compacts_loads() {
        let file = include_bytes!("../fixtures/app_hello.elf");
        let mut out = vec![0u8; LINUX_EXEC_IMAGE_CAP];
        let n = exec_pack_elf(file, &mut out).expect("pack app_hello");
        assert!(n >= 64 && n <= LINUX_EXEC_IMAGE_CAP, "packed len {}", n);
        assert_eq!(&out[0..4], b"\x7fELF");
        assert_eq!(ex_rd64(&out, 32), 64);
        assert_eq!(ex_rd16(&out, 56), 2);
        let mut small = [0u8; 64];
        assert!(exec_pack_elf(b"not an elf", &mut small).is_err());
        let stage = include_bytes!("../fixtures/e7_exec_stage.elf");
        let n = exec_pack_elf(stage, &mut out).expect("pack e7_exec_stage");
        assert!(n >= 64 && n <= LINUX_EXEC_IMAGE_CAP, "stage packed len {}", n);
        assert_eq!(ex_rd64(&out, 24), 0x400000);
        assert_eq!(LINUX_EXEC_IMAGE_CAP, 1024 * 1024);
        assert_eq!(LINUX_EXEC_FILE_MAX, 1024 * 1024);
        assert_eq!(LINUX_STAGE_ARENA_BYTES, 1024 * 1024);
        let d = stage_desc(0x1122_3344_5566_7788, 0x1234);
        assert_eq!(&d[0..8], &0x1122_3344_5566_7788u64.to_le_bytes());
        assert_eq!(&d[8..12], &0x1234u32.to_le_bytes());
        assert_eq!(&d[12..16], &LINUX_STAGE_DESC_MAGIC.to_le_bytes());
        set_stage_arena(0, 0);
        assert!(!stage_busy());
    }

    #[test]
    fn exec_pack_accepts_et_dyn_and_reads_pt_interp() {
        let main = include_bytes!("../fixtures/e7_dyn_main.elf");
        let ldso = include_bytes!("../fixtures/e7_dyn_ldso.elf");
        let lib = include_bytes!("../fixtures/e7_dyn_lib.elf");
        let libgnu = include_bytes!("../fixtures/e7_dyn_libgnu.elf");
        let std_main = include_bytes!("../fixtures/e7_std_main.elf");
        assert_eq!(ex_rd16(main, 16), 3, "main is ET_DYN");
        assert_eq!(ex_rd16(std_main, 16), 3, "std main is ET_DYN");
        assert_eq!(ex_rd16(ldso, 16), 3, "ld.so is ET_DYN");
        assert_eq!(ex_rd16(lib, 16), 3, "lib.so is ET_DYN");
        assert_eq!(ex_rd16(libgnu, 16), 3, "libgnu.so is ET_DYN");
        assert_eq!(exec_interp_path(main).unwrap(), Some(&b"/tmp/e7-dyn/ld.so"[..]));
        assert_eq!(exec_interp_path(std_main).unwrap(),
                   Some(&b"/lib/ld-musl-x86_64.so.1"[..]));
        assert_eq!(exec_interp_path(ldso).unwrap(), None);
        assert_eq!(exec_interp_path(lib).unwrap(), None);
        let mut out = vec![0u8; LINUX_EXEC_IMAGE_CAP];
        let m = exec_pack_elf(main, &mut out[EXEC_IMAGE_HDR..]).expect("pack main");
        let mut out2 = vec![0u8; LINUX_EXEC_IMAGE_CAP];
        let l = exec_pack_elf(ldso, &mut out2).expect("pack ld.so");
        assert!(EXEC_IMAGE_HDR + m + l <= LINUX_EXEC_IMAGE_CAP,
                "exec container {} > {}", EXEC_IMAGE_HDR + m + l,
                LINUX_EXEC_IMAGE_CAP);
        let mut libout = vec![0u8; LINUX_EXEC_IMAGE_CAP];
        assert!(exec_pack_elf(lib, &mut libout).is_ok());
        assert!(exec_pack_elf(libgnu, &mut libout).is_ok());
        assert!(exec_pack_elf(std_main, &mut libout).is_ok());
        let mut bad = vec![0u8; LINUX_EXEC_IMAGE_CAP];
        assert_eq!(exec_pack_elf(b"not an elf", &mut bad), Err(E_NOEXEC));
    }

    #[test]
    fn m2_syscalls_answer_the_ldso_probe_shapes() {
        let fds = console_fds();
        let mut brk = ledger();
        let mut sig = fresh();
        match answer(LINUX_SCHED_GETAFFINITY, &[0, 8, 0x7000, 0, 0, 0],
                     &fds, &mut brk, &mut sig, &[]) {
            Answer::ReplyBytes(ret, len, b) => {
                assert_eq!((ret, len), (8, 8));
                assert_eq!(b[0] & 1, 1);
            }
            other => panic!("sched_getaffinity: {:?}", other),
        }
        let a = answer(LINUX_SCHED_GETAFFINITY, &[0, 4, 0x7000, 0, 0, 0],
                       &fds, &mut brk, &mut sig, &[]);
        assert!(matches!(a, Answer::Reply(0, x) if x == E_INVAL));
        match answer(LINUX_PRLIMIT64, &[0, 3, 0, 0x7000, 0, 0],
                     &fds, &mut brk, &mut sig, &[]) {
            Answer::ReplyBytes(ret, len, b) => {
                assert_eq!((ret, len), (0, RLIMIT_BYTES));
                assert!(b[..16].iter().any(|&x| x != 0));
            }
            other => panic!("prlimit64: {:?}", other),
        }
        assert!(matches!(
            answer(LINUX_PRLIMIT64, &[0, 3, 0, 0, 0, 0], &fds, &mut brk, &mut sig, &[]),
            Answer::Reply(0, STATUS_OK)));
        let a = answer(LINUX_PRLIMIT64, &[0, 3, 0x7000, 0x8000, 0, 0],
                       &fds, &mut brk, &mut sig, &[]);
        assert!(matches!(a, Answer::Reply(0, x) if x == E_NOSYS));
        assert!(matches!(
            answer(LINUX_RSEQ, &[0x7000, 32, 0, 0, 0, 0], &fds, &mut brk, &mut sig, &[]),
            Answer::Reply(0, STATUS_OK)));
        let a = answer(LINUX_RSEQ, &[0x7000, 16, 0, 0, 0, 0],
                       &fds, &mut brk, &mut sig, &[]);
        assert!(matches!(a, Answer::Reply(0, x) if x == E_INVAL));
    }

    #[test]
    fn exec_cloexec_plan_closes_only_cloexec_and_clears_epoll_members() {
        let mut f = fds();
        f[3] = FdSlot { used: true, kind: FD_KIND_FILE, vfs_fd: 7,
                        flags: LO_CLOEXEC, members: 0, sum: 0, sum_len: 0, off: 0,
                        ev_count: 0, reg_events: [0; LINUX_MAX_FDS],
                        reg_data: [0; LINUX_MAX_FDS] };
        f[4] = FdSlot { used: true, kind: FD_KIND_FILE, vfs_fd: 8,
                        flags: 0, members: 0, sum: 0, sum_len: 0, off: 0,
                        ev_count: 0, reg_events: [0; LINUX_MAX_FDS],
                        reg_data: [0; LINUX_MAX_FDS] };
        f[5] = FdSlot { used: true, kind: FD_KIND_EPOLL, vfs_fd: 0,
                        flags: 0, members: (1u16 << 3) | (1u16 << 4),
                        sum: 0, sum_len: 0, off: 0,
                        ev_count: 0, reg_events: [0; LINUX_MAX_FDS],
                        reg_data: [0; LINUX_MAX_FDS] };
        let mut closed = [0u32; LINUX_MAX_FDS];
        let n = exec_cloexec_plan(&mut f, &mut closed);
        assert_eq!(n, 1);
        assert_eq!(closed[0], 3);
        assert!(!f[3].used, "CLOEXEC file descriptor is closed");
        assert!(f[4].used, "descriptor without FD_CLOEXEC stays open");
        assert_eq!(f[5].members & (1u16 << 3), 0,
                   "epoll membership of the closed descriptor is removed");
        assert_ne!(f[5].members & (1u16 << 4), 0,
                   "membership of an open descriptor stays");
    }

    #[test]
    fn exec_signal_reset_keeps_ign_mask_pending_and_clears_caught() {
        let mut s = SigState::new();
        s.tid = 77;
        s.mask = 1u64 << 1;
        s.saved_mask = 1u64 << 6;
        s.handler_active = true;
        s.pending = 1u64 << 9;
        s.act[2][0] = 0x401000;            /* caught handler */
        s.act[2][1] = SIG_SA_RESTART;
        s.act[2][2] = 1u64 << 5;
        s.act[2][3] = 0x401100;
        s.act[12][0] = 1;                  /* SIG_IGN on SIGUSR2 */
        exec_signal_reset(&mut s);
        assert_eq!(s.tid, 77, "the task id survives exec");
        assert_eq!(s.mask, 1u64 << 1, "the signal mask is kept across exec");
        assert_eq!(s.pending, 1u64 << 9,
                   "pending signals are kept across exec");
        assert_eq!(s.saved_mask, 0, "the saved handler mask clears on exec");
        assert!(!s.handler_active, "no handler is active in the new image");
        assert_eq!(s.act[2], [0u64; SIGACT_WORDS],
                   "a caught handler resets to SIG_DFL");
        assert_eq!(s.act[12], [1, 0, 0, 0],
                   "an ignored disposition is kept across exec");
        assert_eq!(s.act[6], [0u64; SIGACT_WORDS],
                   "a default disposition stays SIG_DFL");
    }

    #[test]
    fn sigaltstack_query_reports_disabled_and_install_is_a_noop() {
        let mut b = span();
        /* Query: SS_DISABLE at stack_t + 8, so Rust std's make_handler
         * proceeds into its guard-page mmap+mprotect instead of returning
         * on an empty/zero old stack. */
        let a = answer(LINUX_SIGALTSTACK, &[0, 0x5000, 0, 0, 0, 0],
                       &fds(), &mut b, &mut fresh(), &[]);
        match a {
            Answer::ReplyBytes(0, len, bytes) => {
                assert_eq!(len, STACK_T_BYTES);
                assert_eq!(u16::from_le_bytes([bytes[8], bytes[9]]),
                           SS_DISABLE);
                assert_eq!(&bytes[..8], &[0u8; 8]);
                assert_eq!(&bytes[10..STACK_T_BYTES], &[0u8; 14]);
            }
            other => panic!("sigaltstack query: {:?}", other),
        }
        /* Install: accepted as a no-op (no signal frames exist), which is
         * the answer that lets the caller continue. */
        let a = answer(LINUX_SIGALTSTACK, &[0x7000, 0, 0, 0, 0, 0],
                       &fds(), &mut b, &mut fresh(), &[]);
        assert!(matches!(a, Answer::Reply(0, STATUS_OK)),
                "sigaltstack install: {:?}", a);
    }

    #[test]
    fn payload_bound_derives_each_numbers_own_clamp() {
        /* The sig class: exactly its struct, and only when an
         * out-pointer was passed (the kernel's plan staged only then). */
        assert!(payload_bound(13, &[0, 0x4000, 0x5000, 8, 0, 0], 32));
        assert!(!payload_bound(13, &[0, 0x4000, 0x5000, 8, 0, 0], 31));
        assert!(!payload_bound(13, &[0, 0x4000, 0, 8, 0, 0], 32));
        assert!(payload_bound(14, &[2, 0x4000, 0x5000, 8, 0, 0], 8));
        /* stat: exactly the compact Stat, at the statbuf pointer. */
        assert!(payload_bound(LINUX_STAT, &[0, 0x6000, 0, 0, 0, 0],
                              STAT_PAYLOAD_BYTES));
        assert!(!payload_bound(LINUX_STAT, &[0, 0x6000, 0, 0, 0, 0],
                               STAT_PAYLOAD_BYTES - 1));
        assert!(!payload_bound(LINUX_STAT, &[0, 0, 0, 0, 0, 0],
                               STAT_PAYLOAD_BYTES));
        /* read: count-truth — at most the count the first trap clamped
         * (which rides IN the description), at most the chunk. */
        assert!(payload_bound(LINUX_READ, &[3, 0x7000, 64, 0, 0, 0], 64));
        assert!(payload_bound(LINUX_READ, &[3, 0x7000, 4096, 0, 0, 0],
                              FD_PAYLOAD_CAP));
        assert!(!payload_bound(LINUX_READ, &[3, 0x7000, 64, 0, 0, 0], 65));
        /* getdents64: at most the name-list cap. */
        assert!(payload_bound(LINUX_GETDENTS64,
                              &[3, 0x7000, 2048, 0, 0, 0],
                              DENTS_PAYLOAD_CAP));
        assert!(!payload_bound(LINUX_GETDENTS64,
                               &[3, 0x7000, 2048, 0, 0, 0],
                               DENTS_PAYLOAD_CAP + 1));
        /* poll: the full array (nfds * 8), and only when there is one. */
        let pa = [0u64, 3, 5000, 0, 0, 0];
        assert!(payload_bound(LINUX_POLL, &pa, 24));
        assert!(!payload_bound(LINUX_POLL, &pa, 23));
        assert!(!payload_bound(LINUX_POLL, &[0, 0, 5000, 0, 0, 0], 0));
        /* sigaltstack's query owes exactly one stack_t. */
        assert!(payload_bound(LINUX_SIGALTSTACK,
                              &[0, 0x5000, 0, 0, 0, 0], STACK_T_BYTES));
        assert!(!payload_bound(LINUX_SIGALTSTACK,
                               &[0, 0x5000, 0, 0, 0, 0], STACK_T_BYTES - 1));
        assert!(payload_bound(LINUX_SIGALTSTACK,
                              &[0, 0, 0, 0, 0, 0], 0));
        assert!(!payload_bound(LINUX_SIGALTSTACK,
                               &[0, 0, 0, 0, 0, 0], 1));
        assert!(!payload_bound(LINUX_SIGALTSTACK,
                               &[0, 0, 0, 0, 0, 0], STACK_T_BYTES));
        /* a number that owes no payload is total-false. */
        assert!(!payload_bound(231, &[0, 0, 0, 0, 0, 0], 0));
    }

    #[test]
    fn expected_req_range_bounds_the_path_attaches() {
        /* One string behind the header: an empty path's NUL up to the
         * cap + 1 — the twin of the kernel's path plan. */
        let (lo, hi) = expected_req_range(LINUX_OPEN, &[0, 0x4000, 0, 0, 0, 0]);
        assert_eq!((lo, hi), (LINUX_SYSCALL_REQ_BYTES + 1,
                              LINUX_SYSCALL_REQ_BYTES + LINUX_PATH_CAP + 1));
        /* rename: two strings, both bounded. */
        let (lo, hi) = expected_req_range(LINUX_RENAME,
                                          &[0x1000, 0x2000, 0, 0, 0, 0]);
        assert_eq!((lo, hi), (LINUX_SYSCALL_REQ_BYTES + 2,
                              LINUX_SYSCALL_REQ_BYTES + RECV_ATTACH_CAP));
        /* every other number keeps its exact length. */
        let mut a = [0u64; 6];
        assert_eq!(expected_req_range(LINUX_WRITE, &a), (72, 72));
        a[2] = 512;
        assert_eq!(expected_req_range(LINUX_WRITE, &a), (584, 584));
        a = [0; 6];
        a[1] = 0x1000;
        assert_eq!(expected_req_range(13, &a), (72 + 32, 72 + 32));
        assert_eq!(expected_req_range(LINUX_GETDENTS64, &a), (72, 72));
        /* M2: newfstatat and readlinkat carry one path string like openat. */
        for n in [LINUX_NEWFSTATAT, LINUX_READLINKAT] {
            assert_eq!(expected_req_range(n, &a),
                       (LINUX_SYSCALL_REQ_BYTES + 1,
                        LINUX_SYSCALL_REQ_BYTES + LINUX_PATH_CAP + 1));
        }
        /* The console directory-removal rows carry one path string each
         * (access shares the one-string payload). */
        for n in [LINUX_RMDIR, LINUX_UNLINKAT, LINUX_ACCESS] {
            assert_eq!(expected_req_range(n, &a),
                       (LINUX_SYSCALL_REQ_BYTES + 1,
                        LINUX_SYSCALL_REQ_BYTES + LINUX_PATH_CAP + 1));
        }
        assert_eq!(LINUX_ACCESS, 21, "access's Linux number");
        assert_eq!(LINUX_RMDIR, 84, "rmdir's Linux number");
        assert_eq!(LINUX_UNLINKAT, 263, "unlinkat's Linux number");
        assert_eq!(LINUX_AT_REMOVEDIR, 0x200, "AT_REMOVEDIR's Linux value");
    }

    #[test]
    fn stat_payload_is_the_compact_24_the_kernel_reads_back() {
        use aerosls_vfs::aerofs::FileType as FT;
        let st = Stat { mode: 0o100644, uid: 1000, gid: 1000,
                        size: 67_108_864, mtime: 1_792_715_282,
                        ty: FT::File };
        let b = stat_payload(&st);
        assert_eq!(&b[0..2], &0o100644u16.to_le_bytes(), "mode @0");
        assert_eq!(&b[2..4], &1000u16.to_le_bytes(), "uid  @2");
        assert_eq!(&b[4..6], &1000u16.to_le_bytes(), "gid  @4");
        assert_eq!(&b[8..16], &67_108_864u64.to_le_bytes(), "size @8");
        assert_eq!(&b[16..20], &1_792_715_282u32.to_le_bytes(),
                   "mtime @16 — the offsets kernel/linux_abi.c's
        linux_stat_bytes reads");
        assert_eq!(b.len(), STAT_PAYLOAD_BYTES);
    }

    #[test]
    fn dents_payload_packs_names_inodes_and_types_for_the_kernel() {
        /* The measured listing's shape: dot entries first (the VFS's
         * read_dir includes them), then files — u32 count, then per
         * entry ino/ty/name_len/name, which linux_dirent_pack parses. */
        let mk = |name: &str, ino: u64, ty: FileType| DirEnt {
            name: alloc::string::String::from(name), ino, ty,
        };
        let ents = [mk(".", 1, FileType::Dir), mk("..", 1, FileType::Dir),
                    mk("sls_storage-20260101-000000.img", 5, FileType::File),
                    mk("ptmx", 9, FileType::Char)];
        let mut buf = [0u8; FD_PAYLOAD_CAP];
        let n = dents_payload(&ents, &mut buf);
        assert_eq!(u32::from_le_bytes([buf[0], buf[1], buf[2], buf[3]]), 4,
                   "count");
        assert_eq!(&buf[4..12], &1u64.to_le_bytes(), "first ino");
        assert_eq!(buf[12], 4, "DT_DIR for \".\"");
        assert_eq!(&buf[13..15], &1u16.to_le_bytes(), "name_len=1");
        assert_eq!(buf[15], b'.');
        /* the file's DT_REG and its exact name land where the kernel's
         * parser expects them. The sidecar's format is UNPADDED (the
         * kernel's packer owns d_reclen): record N+1 starts where
         * record N's name ends — "." ends at 4+11+1 = 16, ".." (a
         * 2-byte name) at 16+11+2 = 29, the 32-byte file at 29+11+32
         * = 72. */
        let off2 = 4 + 11 + 1;                  /* "." record ends   */
        assert_eq!(buf[off2 + 8], 4, ".. is DT_DIR");
        assert_eq!(&buf[off2 + 9..off2 + 11], &2u16.to_le_bytes(),
                   ".. has a 2-byte name");
        let off3 = off2 + 11 + 2;               /* ".." record ends  */
        let file_off = off3;                    /* the file record   */
        const FNAME: &[u8] = b"sls_storage-20260101-000000.img"; /* 31 bytes */
        assert_eq!(buf[file_off + 8], 8, "a file is DT_REG");
        assert_eq!(&buf[file_off + 9..file_off + 11],
                   &(FNAME.len() as u16).to_le_bytes());
        assert_eq!(&buf[file_off + 11..file_off + 11 + FNAME.len()],
                   FNAME);
        /* and the fourth record — ptmx as DT_CHR — then the payload
         * ends: exactly four records plus the count word, no padding
         * (the kernel's packer owns d_reclen). */
        let chr_off = file_off + 11 + FNAME.len();
        assert_eq!(buf[chr_off + 8], 2, "ptmx is DT_CHR");
        assert_eq!(&buf[chr_off + 11..chr_off + 11 + 4], b"ptmx");
        assert_eq!(chr_off + 11 + 4, n, "the payload is exactly four
        records plus the count word — no padding crosses this side");
        assert!(n <= DENTS_PAYLOAD_CAP);
        /* The cap: a listing that cannot fit stops before the record
         * that would break it — the tail continues next call (a short
         * getdents is POSIX-legal; the kernel advances its cursor only
         * by what it packed). */
        let long = alloc::vec::Vec::from_iter(
            (0..64).map(|i| mk(&alloc::format!("some-directory-name-{:04}", i),
                               i as u64 + 2, FileType::File)));
        let n = dents_payload(&long, &mut buf);
        assert!(n <= DENTS_PAYLOAD_CAP, "bounded: {}", n);
        let count = u32::from_le_bytes([buf[0], buf[1], buf[2], buf[3]])
            as usize;
        assert!(count < 64, "not every entry fit: {}", count);
        /* end-of-directory: an empty listing still carries count=0. */
        let n = dents_payload(&[], &mut buf);
        assert_eq!((n, buf[0]), (4, 0));
    }

    #[test]
    fn path_args_validate_the_nul_rules_by_name() {
        assert_eq!(path_arg(b"/tmp/e7/x.img\0rest", 0), Some("/tmp/e7/x.img"));
        assert_eq!(path_arg(b"/tmp/a\0/two\0", 1), Some("/two"));
        /* no NUL — the kernel's plan always attaches one; a payload
         * without it is malformed, never read past. */
        assert_eq!(path_arg(b"/tmp/no-nul", 0), None);
        /* over the cap: refused by name (the twin of the kernel's
         * first-trap -ENAMETOOLONG). */
        let mut over = alloc::vec::Vec::new();
        over.extend_from_slice(b"/");
        over.extend_from_slice(&[b'a'; LINUX_PATH_CAP]);
        over.push(0);
        assert_eq!(path_arg(&over, 0), None);
        /* a second string whose index does not exist. */
        assert_eq!(path_arg(b"only-one\0", 1), None);
        /* non-UTF-8 is refused, not lossily coerced. */
        assert_eq!(path_arg(&[0x2f, 0xff, 0xfe, 0], 0), None);
        let p = path_pair(b"/old.partial\0/new.img\0").expect("pair");
        assert_eq!(p, ("/old.partial", "/new.img"));
        assert!(path_pair(b"/old.partial\0/no-second-nul").is_none());
    }

    /* ═══ The ten Python-census rows (the probe's arms) ═════════════════
     * Each case is a way an arm could go quiet: an identity that stops
     * being the root one, a cwd that loses its NUL or its count, a
     * getrandom that ignores its flags or its length, an fstat whose mode
     * drifts off S_IFCHR, or a termios whose offsets no longer match musl's
     * struct. The boot probe shows each answer once; these pin the branches
     * a boot cannot reach (refusals, zero length, the second call). */
    #[test]
    fn the_identities_answer_the_root_user() {
        let fds = console_fds();
        let mut brk = ledger();
        let mut sig = fresh();
        for n in [LINUX_GETUID, LINUX_GETGID, LINUX_GETEUID, LINUX_GETEGID] {
            let a = answer(n, &[0u64; 6], &fds, &mut brk, &mut sig, &[]);
            assert!(matches!(a, Answer::Reply(0, STATUS_OK)),
                    "syscall {} must answer 0 (the root identity)", n);
        }
    }

    #[test]
    fn getcwd_answers_the_root_with_its_nul_and_its_count() {
        let fds = console_fds();
        let mut brk = ledger();
        let mut sig = fresh();
        match answer(LINUX_GETCWD, &[0x7000, 128, 0, 0, 0, 0],
                     &fds, &mut brk, &mut sig, &[]) {
            Answer::ReplyBytes(ret, len, b) => {
                assert_eq!(ret, 2, "the count includes the NUL, as Linux counts it");
                assert_eq!(len, 2);
                assert_eq!(&b[..2], b"/\0");
            }
            other => panic!("getcwd: {:?}", other),
        }
        /* size 1 cannot hold "/" plus its NUL: the named divergence, not
         * a truncated path and not a payload the bound would refuse. */
        let a = answer(LINUX_GETCWD, &[0x7000, 1, 0, 0, 0, 0],
                       &fds, &mut brk, &mut sig, &[]);
        assert!(matches!(a, Answer::Reply(0, x) if x == E_INVAL),
                "getcwd(size 1): {:?}", a);
    }

    #[test]
    fn getrandom_fills_its_count_and_checks_its_flags() {
        let fds = console_fds();
        let mut brk = ledger();
        let mut sig = fresh();
        let first;
        match answer(LINUX_GETRANDOM, &[0x7000, 16, 0, 0, 0, 0],
                     &fds, &mut brk, &mut sig, &[]) {
            Answer::ReplyBytes(ret, len, b) => {
                assert_eq!((ret, len), (16, 16), "the count IS the payload");
                assert!(b[..16].iter().any(|&x| x != 0),
                        "a PRNG that returns zeroes is not an answer");
                assert_eq!(b[16], 0, "the payload stops at the caller's count");
                first = b;
            }
            other => panic!("getrandom: {:?}", other),
        }
        /* The state advances: two calls must not return the same bytes. */
        match answer(LINUX_GETRANDOM, &[0x7000, 16, 0, 0, 0, 0],
                     &fds, &mut brk, &mut sig, &[]) {
            Answer::ReplyBytes(_, _, b) => assert_ne!(b[..16], first[..16]),
            other => panic!("getrandom: {:?}", other),
        }
        /* GRND_NONBLOCK and GRND_RANDOM are Linux's own flags and change
         * nothing here (nothing to block on, one pool). */
        for flags in [1u64, 2, 3] {
            let a = answer(LINUX_GETRANDOM, &[0x7000, 16, flags, 0, 0, 0],
                           &fds, &mut brk, &mut sig, &[]);
            assert!(matches!(a, Answer::ReplyBytes(16, 16, _)),
                    "getrandom(flags {}): {:?}", flags, a);
        }
        /* An unknown flag bit is EINVAL, and a zero length is a legal
         * 0-byte success (Linux never touches the buffer). */
        let a = answer(LINUX_GETRANDOM, &[0x7000, 16, 4, 0, 0, 0],
                       &fds, &mut brk, &mut sig, &[]);
        assert!(matches!(a, Answer::Reply(0, x) if x == E_INVAL),
                "getrandom(flags 4): {:?}", a);
        let a = answer(LINUX_GETRANDOM, &[0x7000, 0, 0, 0, 0, 0],
                       &fds, &mut brk, &mut sig, &[]);
        assert!(matches!(a, Answer::Reply(0, STATUS_OK)),
                "getrandom(0 bytes): {:?}", a);
    }

    #[test]
    fn fstat_answers_a_character_device_for_the_console() {
        let console = FdSlot { used: true, kind: FD_KIND_CONSOLE, vfs_fd: 0,
                               flags: 0, members: 0, sum: 0, sum_len: 0,
                               off: 0, ev_count: 0,
                               reg_events: [0; LINUX_MAX_FDS],
                               reg_data: [0; LINUX_MAX_FDS] };
        match fstat_answer(console, |_| panic!("the console has no VFS fd")) {
            Answer::ReplyBytes(ret, len, b) => {
                assert_eq!((ret, len), (0, STAT_PAYLOAD_BYTES));
                assert_eq!(u16::from_le_bytes([b[0], b[1]]), 0o020600,
                           "S_IFCHR | rw------- : Linux's mode for a tty");
                assert_eq!(u16::from_le_bytes([b[2], b[3]]), 0, "uid 0");
                assert_eq!(u16::from_le_bytes([b[4], b[5]]), 0, "gid 0");
                assert_eq!(u64::from_le_bytes(
                    [b[8], b[9], b[10], b[11], b[12], b[13], b[14], b[15]]), 0,
                    "the console's size is 0");
                assert_eq!(&b[16..20], &[0, 0, 0, 0], "and it has no mtime");
            }
            other => panic!("fstat(console): {:?}", other),
        }
        /* A file slot is the VFS's answer, byte for byte through
         * stat_payload — including a size the console can never have. */
        let file = FdSlot { used: true, kind: FD_KIND_FILE, vfs_fd: 7,
                            flags: 0, members: 0, sum: 0, sum_len: 0, off: 0,
                            ev_count: 0, reg_events: [0; LINUX_MAX_FDS],
                            reg_data: [0; LINUX_MAX_FDS] };
        let st = Stat { mode: 0o100644, uid: 0, gid: 0, size: 1234,
                        mtime: 77, ty: FileType::File };
        match fstat_answer(file, |fd| {
            assert_eq!(fd, 7, "the slot's VFS fd is what the lookup names");
            Ok(st)
        }) {
            Answer::ReplyBytes(0, len, b) => {
                assert_eq!(len, STAT_PAYLOAD_BYTES);
                assert_eq!(u16::from_le_bytes([b[0], b[1]]), 0o100644);
                assert_eq!(u64::from_le_bytes(
                    [b[8], b[9], b[10], b[11], b[12], b[13], b[14], b[15]]), 1234);
            }
            other => panic!("fstat(file): {:?}", other),
        }
        /* A socket is not a file and has no mode this seam may invent. */
        let sock = FdSlot { used: true, kind: FD_KIND_SOCKET, vfs_fd: 3,
                            flags: 0, members: 0, sum: 0, sum_len: 0, off: 0,
                            ev_count: 0, reg_events: [0; LINUX_MAX_FDS],
                            reg_data: [0; LINUX_MAX_FDS] };
        let a = fstat_answer(sock, |_| panic!("a socket must not reach the VFS"));
        assert!(matches!(a, Answer::Reply(0, x) if x == E_INVAL),
                "fstat(socket): {:?}", a);
        /* And a VFS refusal crosses as its own CAP code (EBADF here). */
        let a = fstat_answer(file, |_| Err(Errno::EBadf));
        assert!(matches!(a, Answer::Reply(0, x) if x == E_BADF),
                "fstat(EBADF): {:?}", a);
    }

    #[test]
    fn the_termios_reply_is_the_raw_console_shape() {
        let b = termios_payload();
        assert_eq!(LINUX_TERMIOS_BYTES, 60,
                   "musl's struct termios: 16 flags + c_line + c_cc[32], \
                    padded, + two speed words");
        assert_eq!(u32::from_le_bytes([b[8], b[9], b[10], b[11]]), 0xBF,
                   "c_cflag = B38400|CS8|CREAD");
        assert_eq!(b[17 + 6], 1, "c_cc[VMIN] = 1 (c_cc starts at 17)");
        for &i in &[0usize, 1, 2, 3, 4, 5, 6, 7, 12, 13, 14, 15, 16,
                    18, 19, 20, 21, 22, 24, 48, 59] {
            assert_eq!(b[i], 0, "byte {} is not part of the raw shape", i);
        }
        assert_eq!(LINUX_TIOCGWINSZ, 0x5413, "TIOCGWINSZ number");
        assert_eq!(LINUX_WINSIZE_BYTES, 8, "struct winsize is four u16");
        let w = winsize_payload();
        assert!(w[..LINUX_WINSIZE_BYTES].iter().all(|&x| x == 0),
                "the console reports the zeroed winsize");
    }

    #[test]
    fn the_new_rows_bounds_match_their_call_shapes() {
        /* fstat: exactly the compact Stat, and only when a buffer was
         * passed. */
        assert!(payload_bound(LINUX_FSTAT, &[1, 0x7000, 0, 0, 0, 0],
                              STAT_PAYLOAD_BYTES));
        assert!(!payload_bound(LINUX_FSTAT, &[1, 0, 0, 0, 0, 0],
                               STAT_PAYLOAD_BYTES));
        assert!(!payload_bound(LINUX_FSTAT, &[1, 0x7000, 0, 0, 0, 0],
                               STAT_PAYLOAD_BYTES - 1));
        /* ioctl: one termios for TCGETS, one winsize for TIOCGWINSZ, both
         * with a non-NULL argp; an unserved request matches neither. */
        assert!(payload_bound(LINUX_IOCTL, &[1, LINUX_TCGETS, 0x7000, 0, 0, 0],
                              LINUX_TERMIOS_BYTES));
        assert!(payload_bound(LINUX_IOCTL, &[1, LINUX_TIOCGWINSZ, 0x7000, 0, 0, 0],
                              LINUX_WINSIZE_BYTES));
        assert!(!payload_bound(LINUX_IOCTL, &[1, LINUX_TIOCGWINSZ, 0x7000, 0, 0, 0],
                               LINUX_TERMIOS_BYTES));
        assert!(!payload_bound(LINUX_IOCTL, &[1, 0x5402, 0x7000, 0, 0, 0],
                               LINUX_TERMIOS_BYTES));
        assert!(!payload_bound(LINUX_IOCTL, &[1, LINUX_TCGETS, 0, 0, 0, 0],
                               LINUX_TERMIOS_BYTES));
        assert!(!payload_bound(LINUX_IOCTL, &[1, LINUX_TIOCGWINSZ, 0, 0, 0, 0],
                               LINUX_WINSIZE_BYTES));
        /* readv: the count rides args[3] (the kernel's clamp). */
        assert!(payload_bound(LINUX_READV, &[0, 0x7000, 1, 32, 0, 0], 32));
        assert!(!payload_bound(LINUX_READV, &[0, 0x7000, 1, 32, 0, 0], 33));
        /* getcwd and getrandom: the bytes never exceed the caller's size
         * or the shared string cap. */
        assert!(payload_bound(LINUX_GETCWD, &[0x7000, 128, 0, 0, 0, 0], 2));
        assert!(!payload_bound(LINUX_GETCWD, &[0x7000, 1, 0, 0, 0, 0], 2));
        assert!(!payload_bound(LINUX_GETCWD, &[0, 128, 0, 0, 0, 0], 2));
        assert!(payload_bound(LINUX_GETRANDOM, &[0x7000, 16, 0, 0, 0, 0], 16));
        assert!(!payload_bound(LINUX_GETRANDOM, &[0x7000, 16, 0, 0, 0, 0], 17));
        assert!(payload_bound(LINUX_READLINK, &[0, 0x7000, 64, 0, 0, 0], 64));
        assert!(!payload_bound(LINUX_READLINK, &[0, 0x7000, 64, 0, 0, 0], 65));
        /* M2: newfstatat's statbuf is args[2], readlinkat's buf is args[2],
         * affinity is exactly 8 bytes, prlimit64 owes 16 only with a
         * non-NULL old-limit pointer. */
        assert!(payload_bound(LINUX_NEWFSTATAT, &[0, 0x4000, 0x6000, 0, 0, 0],
                              STAT_PAYLOAD_BYTES));
        assert!(!payload_bound(LINUX_NEWFSTATAT, &[0, 0x4000, 0, 0, 0, 0],
                               STAT_PAYLOAD_BYTES));
        assert!(payload_bound(LINUX_READLINKAT, &[0, 0x4000, 0x7000, 64, 0, 0], 64));
        assert!(!payload_bound(LINUX_READLINKAT, &[0, 0x4000, 0x7000, 64, 0, 0], 65));
        assert!(payload_bound(LINUX_SCHED_GETAFFINITY, &[0, 8, 0x7000, 0, 0, 0], 8));
        assert!(!payload_bound(LINUX_SCHED_GETAFFINITY, &[0, 8, 0x7000, 0, 0, 0], 9));
        assert!(payload_bound(LINUX_PRLIMIT64, &[0, 3, 0, 0x7000, 0, 0],
                              RLIMIT_BYTES));
        assert!(payload_bound(LINUX_PRLIMIT64, &[0, 3, 0, 0, 0, 0], 0));
        assert!(!payload_bound(LINUX_PRLIMIT64, &[0, 3, 0, 0x7000, 0, 0], 0));
    }

    /// P1-E wait4/waitid: pin wait status, reaping, matching and option
    /// handling directly in the host test. One test owns the static task
    /// row so no two test threads race on it.
    #[test]
    fn wait4_and_waitid_pin_wait_status_and_options() {
        fn parent(children: &[(u32, bool, u32)]) {
            let t = &mut tasks()[0];
            t.used = true;
            t.pid = 100;
            t.children = [ChildState::EMPTY; CHILD_MAX];
            for (idx, &(pid, exited, status)) in children.iter().enumerate() {
                t.children[idx] = ChildState { used: true, pid, exited, status };
            }
        }

        /* wait4: WNOHANG with no child returns 0 without writing status,
         * even when a status pointer was supplied; blocking wait with no
         * child is ECHILD; pid below -1 is ECHILD. */
        parent(&[]);
        assert!(matches!(wait_answer(0, LINUX_WAIT4, 0, -1,
                                     LINUX_WNOHANG, false),
                         Answer::Reply(0, 0)),
                "wait4(WNOHANG) with no children returns 0");
        assert!(matches!(wait_answer(0, LINUX_WAIT4, 0, -1,
                                     LINUX_WNOHANG, true),
                         Answer::Reply(0, 0)),
                "wait4(WNOHANG) with a status pointer returns 0 without writing status");
        assert!(matches!(wait_answer(0, LINUX_WAIT4, 0, -1, 0, false),
                         Answer::Reply(0, E_CHILD)),
                "blocking wait4 with no children returns ECHILD");
        assert!(matches!(wait_answer(0, LINUX_WAIT4, 0, -2, 0, false),
                         Answer::Reply(0, E_CHILD)),
                "wait4 with pid below -1 returns ECHILD");

        /* wait4: a matching zombie returns its pid and wait status
         * (exit code in bits 8..15), and the child slot is reaped. */
        parent(&[(201, true, 7)]);
        match wait_answer(0, LINUX_WAIT4, 1, 201, 0, true) {
            Answer::ReplyBytes(ret, len, b) => {
                assert_eq!((ret, len), (201, 4),
                           "wait4(pid) returns the reaped child pid and status length");
                assert_eq!(u32::from_le_bytes([b[0], b[1], b[2], b[3]]),
                           7u32 << 8,
                           "wait4 encodes exit status 7 in bits 8..15");
            }
            _ => panic!("wait4(pid) did not return the child's status"),
        }
        assert!(!tasks()[0].children[0].used,
                "wait4 reaps the zombie child slot");
        assert!(matches!(wait_answer(0, LINUX_WAIT4, 1, 201, 0, true),
                         Answer::Reply(0, E_CHILD)),
                "a second wait4 for the reaped pid returns ECHILD");

        /* wait4: any-child matching, low-byte status mask, and no status
         * pointer returns only the pid with status 0. */
        parent(&[(203, true, 0x123)]);
        match wait_answer(0, LINUX_WAIT4, 0, -1, 0, true) {
            Answer::ReplyBytes(ret, len, b) => {
                assert_eq!((ret, len), (203, 4),
                           "wait4(any) reaps the matching zombie");
                assert_eq!(u32::from_le_bytes([b[0], b[1], b[2], b[3]]),
                           0x23u32 << 8,
                           "wait4 keeps only the low 8 status bits");
            }
            _ => panic!("wait4(any) did not return the child status"),
        }
        parent(&[(205, true, 11)]);
        assert!(matches!(wait_answer(0, LINUX_WAIT4, 0, -1, 0, false),
                         Answer::Reply(205, 0)),
                "wait4 without a status pointer returns the cited child pid");

        /* wait4: a live matching child either parks with its match and
         * options, or answers 0 under WNOHANG without reaping it. */
        parent(&[(204, false, 0)]);
        match wait_answer(0, LINUX_WAIT4, 1, 204, 0, false) {
            Answer::WaitBlock(which, pid_word, opts) => {
                assert_eq!((which, pid_word, opts), (1, 204, 0),
                           "wait4 parks on a live matching child with pid and options");
            }
            _ => panic!("wait4 on a live child did not park"),
        }
        assert!(tasks()[0].children[0].used && !tasks()[0].children[0].exited,
                "parking leaves the live child slot intact");
        assert!(matches!(wait_answer(0, LINUX_WAIT4, 1, 204,
                                     LINUX_WNOHANG, false),
                         Answer::Reply(0, 0)),
                "wait4(WNOHANG) on a live child returns 0");
        assert!(tasks()[0].children[0].used && !tasks()[0].children[0].exited,
                "wait4(WNOHANG) does not reap a live child");
        assert!(matches!(wait_answer(0, LINUX_WAIT4, 1, 999, 0, false),
                         Answer::Reply(0, E_CHILD)),
                "wait4 for an unknown pid returns ECHILD");

        /* waitid: a matching zombie returns siginfo_t (SIGCHLD, CLD_EXITED,
         * pid, exit status) and reaps the slot. which 1 is P_PID, 0 is
         * P_ALL. */
        parent(&[(301, true, 9)]);
        match wait_answer(0, LINUX_WAITID, 1, 301, 0, false) {
            Answer::ReplyBytes(ret, len, b) => {
                assert_eq!((ret, len), (0, LINUX_SIGINFO_BYTES),
                           "waitid returns 0 and a 32-byte siginfo payload");
                assert_eq!(u32::from_le_bytes([b[0], b[1], b[2], b[3]]),
                           LINUX_SIGCHLD as u32,
                           "waitid sets si_signo to SIGCHLD");
                assert_eq!(u32::from_le_bytes([b[8], b[9], b[10], b[11]]),
                           1,
                           "waitid sets si_code to CLD_EXITED");
                assert_eq!(u32::from_le_bytes([b[16], b[17], b[18], b[19]]),
                           301,
                           "waitid sets si_pid to the reaped child");
                assert_eq!(u32::from_le_bytes([b[24], b[25], b[26], b[27]]),
                           9,
                           "waitid sets si_status to the exit status");
                for &i in &[4usize, 5, 6, 7, 12, 13, 14, 15,
                            20, 21, 22, 23, 28, 29, 30, 31] {
                    assert_eq!(b[i], 0, "waitid siginfo pad byte {} is zero", i);
                }
            }
            _ => panic!("waitid did not return a siginfo payload"),
        }
        assert!(!tasks()[0].children[0].used,
                "waitid reaps the zombie child slot");

        /* waitid: WNOHANG still reaps an already-exited child; it only
         * changes the answer when no child is ready. */
        parent(&[(303, true, 4)]);
        match wait_answer(0, LINUX_WAITID, 0, 303, LINUX_WNOHANG, false) {
            Answer::ReplyBytes(ret, len, b) => {
                assert_eq!((ret, len), (0, LINUX_SIGINFO_BYTES),
                           "waitid(WNOHANG) still returns siginfo for a ready zombie");
                assert_eq!(u32::from_le_bytes([b[16], b[17], b[18], b[19]]),
                           303,
                           "waitid(WNOHANG) reports the ready child pid");
            }
            _ => panic!("waitid(WNOHANG) did not reap the ready zombie"),
        }
        assert!(!tasks()[0].children[0].used,
                "waitid(WNOHANG) reaps a ready zombie");

        /* waitid: unsupported which is EINVAL, no match is ECHILD, and a
         * live match parks or reports no state under WNOHANG. */
        parent(&[]);
        assert!(matches!(wait_answer(0, LINUX_WAITID, 2, 0, 0, false),
                         Answer::Reply(0, E_INVAL)),
                "waitid with an unsupported which value returns EINVAL");
        assert!(matches!(wait_answer(0, LINUX_WAITID, 1, 999, 0, false),
                         Answer::Reply(0, E_CHILD)),
                "waitid for an unknown pid returns ECHILD");
        parent(&[(302, false, 0)]);
        match wait_answer(0, LINUX_WAITID, 0, 302, 0, false) {
            Answer::WaitBlock(which, pid_word, opts) => {
                assert_eq!((which, pid_word, opts), (0, 302, 0),
                           "waitid parks on a live matching child with its options");
            }
            _ => panic!("waitid on a live child did not park"),
        }
        match wait_answer(0, LINUX_WAITID, 0, 302, LINUX_WNOHANG, false) {
            Answer::ReplyBytes(ret, len, b) => {
                assert_eq!((ret, len), (0, LINUX_SIGINFO_BYTES),
                           "waitid(WNOHANG) on a live child returns a zero siginfo payload");
                assert!(b[..LINUX_SIGINFO_BYTES].iter().all(|&x| x == 0),
                        "waitid(WNOHANG) with no ready child returns all-zero siginfo");
            }
            _ => panic!("waitid(WNOHANG) on a live child did not return siginfo"),
        }
        assert!(tasks()[0].children[0].used && !tasks()[0].children[0].exited,
                "waitid(WNOHANG) leaves the live child intact");

        /* Leave the shared static task table as the test found it. */
        let t = &mut tasks()[0];
        t.used = false;
        t.pid = 0;
        t.pgid = 0;
        t.parent_idx = -1;
        t.children = [ChildState::EMPTY; CHILD_MAX];
    }

}
