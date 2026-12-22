//! The kernel ABI for sidecars, expressed as a trait.
//!
//! Sidecar cores (the ramdisk driver, the POSIX sidecar's block cache, ...)
//! are written against `Kernel` (static dispatch), which makes them
//! host-testable: `aerosls-kernel-sim` implements the same semantics as a
//! fake, and the real ABI (`RealKernel`, below, behind the `target`
//! feature) links against the kernel proper.
//!
//! The kernel side of the contract lives in `kernel/chan.c` and
//! `kernel/cap.c` per `docs/AeroSLS-Kernel-Capability-Layer-Spec-v0.1.md`
//! and `docs/AeroSLS-Sidecar-Channels-Transport-Spec-v0.1.md`. Behind the
//! `target` feature, this module defines the `k_chan_*`/`k_cap_info`
//! extern "C" symbols as real syscall shims (311-315) plus the driver-SDK
//! port I/O shims `k_io_in`/`k_io_out` (307/308, ABI doc v0.1 §4.2), so a
//! sidecar image links them; the kernel dispatches those syscalls to its
//! own implementations in `kernel/chan.c`. The host build omits the shims
//! so the crate links cleanly into the test harness.

/// Capability types (capability-layer spec §1.1, respawn decision §2).
/// `CAP_CHAN` aliases the BIB's CHAN_R entry type (2); `CAP_CHAN_W` is
/// the CHAN_W entry type (3) — a wired channel appears in the BIB as TWO
/// named entries (CHAN_R then CHAN_W), so a sidecar that SENDS on a
/// channel (e.g. the console) must resolve the W end, not the first match.
pub const CAP_MEM: u16 = 1;
pub const CAP_CHAN: u16 = 2;
pub const CAP_CHAN_W: u16 = 3;
/// `CAP_TYPE_IRQ` — Driver SDK ABI v0.1 s4.3: a single-use bind cap
/// for a device vector (OBJ = vector, PERM = CAP_PERM_BIND).
/// Matches `CAP_TYPE_IRQ 7` in kernel/cap.h.
pub const CAP_TYPE_IRQ: u16 = 7;
/// `CAP_TYPE_DEV` — Driver SDK ABI v0.1 s4.1: an object-backed device-MMIO
/// region cap (OBJ = CapObject region id, OFF = byte offset, LEN = 4 KiB
/// pages). Matches `CAP_TYPE_DEV 5` in kernel/cap.h. `k_dev_mmap` maps it;
/// a BIB entry of this type names the region (e.g. `nic0.bar0`).
pub const CAP_TYPE_DEV: u16 = 5;
/// The one right an IRQ cap carries: bind (kernel/cap.h CAP_PERM_BIND).
pub const CAP_PERM_BIND: u16 = 0x01;

/// `CAP_NONE` — an absent cap slot (the kernel's CAP_NONE).
pub const CAP_NONE: u16 = 0xFFFF;

/// Kernel error codes (capability-layer spec §7 + transport spec §7).
pub const ERR_OK: i32 = 0;
pub const ERR_NOTFOUND: i32 = 1;
pub const ERR_REVOKED: i32 = 2;
pub const ERR_RIGHTS: i32 = 3;
pub const ERR_RANGE: i32 = 4;
pub const ERR_BUDGET: i32 = 5;
pub const ERR_SPACE: i32 = 6;
pub const ERR_TARGET: i32 = 7;
pub const ERR_STATE: i32 = 8;
pub const ERR_TYPE: i32 = 9;

/// kernel/env_storage.h's status codes — the error value the P1b durable-
/// storage syscalls (323-326) return, carried verbatim so a caller can name
/// WHY a store was refused instead of inferring it. QUOTA is its own code:
/// the roadmap's verification plan insists a quota refusal be told apart
/// from a frame-pool exhaustion (v0.2 §5).
pub const ENV_STORAGE_OK: i32 = 0;
pub const ENV_STORAGE_ERR_QUOTA: i32 = 1;
pub const ENV_STORAGE_ERR_NOSLOT: i32 = 2;
pub const ENV_STORAGE_ERR_NOENT: i32 = 3;
pub const ENV_STORAGE_ERR_ID: i32 = 4;
pub const ENV_STORAGE_ERR_INVAL: i32 = 5;
pub const ENV_STORAGE_ERR_IO: i32 = 6;
pub const ERR_PROTO: i32 = 10;
pub const ERR_NOMEM: i32 = 11;
pub const ERR_BUFSZ: i32 = 12;
pub const ERR_TIMEOUT: i32 = 13;
/// Fake-kernel only: the sidecar was torn down (driver "death").
pub const ERR_SHUTDOWN: i32 = 14;

/// Block forever (real kernel) / wait without a deadline.
pub const TIMEOUT_NONE: u64 = u64::MAX;

/// A capability a sidecar received on a message, already minted in its own
/// table by the kernel (capability-layer spec §4.1).
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct GrantedCap {
    /// Handle in the receiver's table.
    pub handle: u32,
    /// Rights the kernel actually minted (`min(held, requested)`).
    pub rights: u8,
    /// Base of the sub-region (sender base + offset).
    pub base: u64,
    /// Length of the sub-region.
    pub len: u64,
}

/// A capability argument to attach to a message a sidecar sends.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct SendCap {
    /// Handle in the *sender's* table.
    pub slot: u32,
    pub offset: u32,
    pub len: u32,
    pub rights: u8,
    /// `CAP_PERSIST | CAP_MOVE | CAP_MAP` from `aerosls_proto`.
    pub flags: u8,
}

/// Result of a receive: a message, a close event, or a NEW_CHANNEL event.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct RecvResult {
    /// `CH_KIND_MSG | CH_KIND_CLOSE | CH_KIND_NEW_CHANNEL`.
    pub kind: u16,
    /// Envelope flags (`F_REPLY | F_NO_REPLY`).
    pub flags: u16,
    /// The request id (echoed in replies).
    pub tag: u32,
    /// Payload bytes written into the buffer.
    pub len: usize,
    /// Granted caps written into the slots array.
    pub n_caps: usize,
}

/// `cap_info` result (capability-layer spec §3.5).
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct CapInfo {
    pub ty: u16,
    pub rights: u16,
    pub flags: u16,
    pub base: u64,
    pub len: u64,
}

/// `k_app_warm_install`: syscall 331 — install a warm bundle into an
/// environment the caller created (App-Bundles A2). The layout is
/// kernel/app_bundle_entry.h's SLSAppWarmInstallRequest, field for field:
/// the create's facts in, the claimed slot and the stored sequence out.
/// tests/app_bundle_warm_pin_check.sh holds the two layouts together.
#[repr(C)]
#[derive(Clone, Copy, PartialEq, Eq)]
pub struct AppWarmInstallReq {
    pub partition_id: u32,
    pub index: u32,
    pub env_id: u32,
    pub console_id: u32,
    pub n_regions: u32,
    pub region_base: [u64; 3],
    pub region_frames: [u32; 3],
    pub n_chans: u32,
    pub chans: [u32; 4],
    pub store_region_base: u64,
    pub store_region_bytes: u64,
    pub out_slot: u64,
    pub out_sequence: u64,
}

/// The kernel operations a sidecar can perform. All blocking calls honor
/// either a timeout or a close event; a wedged peer can never wedge the
/// caller (transport spec §4 guarantee 7).
pub trait Kernel {
    /// Block until a message or control event is queued on any of `chans`,
    /// or `timeout_ns` elapses. Returns the index into `chans` and the kind
    /// of the head entry. `TIMEOUT_NONE` blocks forever.
    fn wait(&self, chans: &[u32], timeout_ns: u64) -> Result<(usize, u16), i32>;

    /// Receive one message/event from `chan`, filling `buf` (payload) and
    /// `slots` (granted caps). A failed recv (undersize, `ERR_BUFSZ`) does
    /// **not** consume the message (transport spec §3.4).
    fn recv(
        &self,
        chan: u32,
        buf: &mut [u8],
        slots: &mut [GrantedCap],
    ) -> Result<RecvResult, i32>;

    /// Send one message. `caps` are validated against the sender's table and
    /// minted (derived) in the receiver's table — never amplified.
    fn send(
        &self,
        chan: u32,
        tag: u32,
        flags: u16,
        payload: &[u8],
        caps: &[SendCap],
        timeout_ns: u64,
    ) -> Result<(), i32>;

    /// Close an endpoint with a reason; idempotent (transport spec §6.1).
    fn close(&self, chan: u32, reason: u16, detail: u32) -> Result<(), i32>;

    /// Drop one of the caller's own caps (SYS_SLS_CAP_REVOKE, 294). The object
    /// is invalidated for every holder, peer included, and freed at refcount
    /// 0 — so for a channel this is what actually ENDS it: the peer's endpoint
    /// closes and the channel's slot becomes reusable. `close()` only marks an
    /// endpoint closed and leaves the cap held, which is why an end that must
    /// not leak is revoked rather than closed (POSIX-Environments E5).
    ///
    /// `Err` means the cap was already gone, which is not an error for a
    /// teardown: the peer may have revoked the object first.
    fn cap_revoke(&self, handle: u32) -> Result<(), i32> {
        let _ = handle;
        Err(-1)   // only the real kernel and the sim hold caps to revoke
    }

    /// Voluntarily give up the CPU (SYS_SLS_YIELD). The process parks,
    /// the scheduler picks the next runnable process, and the timer ISR
    /// resumes us — the yield looks like a syscall that took a while.
    /// Returns immediately if no other process is runnable.
    fn sched_yield(&self) {
        // Default no-op; real kernel overrides.
    }

    /// Introspect one of the caller's own caps (capability-layer spec §3.5).
    fn cap_info(&self, handle: u32) -> Result<CapInfo, i32>;

    /// Monotonic nanoseconds since boot (`SYS_SLS_NOW_NS`). The sidecar's
    /// timed console poll uses this for its deadline; fakes default to 0
    /// and simply never expire a wait.
    fn now_ns(&self) -> u64 {
        0
    }

    /// Wall-clock Unix seconds from the kernel's RTC (`SYS_SLS_WALL_SECS`).
    /// 0 means the kernel has no trusted clock — rtc.h's refuse-never-guess
    /// rule; 0 is below the RTC build-epoch floor so it cannot be a real
    /// reading. Fakes default to 0 and may supply a value.
    fn wall_secs(&self) -> u64 {
        0
    }

    /// Non-blocking peek: is a message or control event already queued on
    /// `chan`? Returns the head's kind (`CH_KIND_*`, or `CH_KIND_NONE`).
    /// Peeks only — the event is consumed by the next `recv`. This is how
    /// a sidecar learns a peer died *without* an outstanding request
    /// (respawn decision §5 steps 1–3: the kernel queues the close and the
    /// block cache polls before serving a cache hit — a cache hit must
    /// never come from a dead device). Default: nothing queued, for
    /// implementations that never poll.
    fn poll(&self, chan: u32) -> Result<u16, i32> {
        let _ = chan;
        Ok(crate::CH_KIND_NONE)
    }

    /// Spawn a sidecar from a packed manifest blob (`SYS_SLS_CREATE_SIDECAR`,
    /// kernel/cap.c). Returns the parent's messenger channel handles:
    /// `(CHAN_R, CHAN_W)` — the R end receives the child's replies, the W
    /// end sends to the child. The blob must carry the 8-byte image_kaddr
    /// footer (the image the kernel maps lives at that physical address).
    /// Default: unsupported (`ERR_NOTFOUND`), for fakes that never spawn.
    fn create_sidecar(&self, manifest: &[u8]) -> Result<(u32, u32), i32> {
        let _ = manifest;
        Err(ERR_NOTFOUND)
    }

    /// Like `create_sidecar`, but place the child in `target_partition`
    /// (0 = inherit the caller's — POSIX-Environments E4). The kernel honours a
    /// nonzero partition only for a PARTITION_SYSTEM caller. Default: ignore the
    /// partition and inherit, so fakes that do not model partitions still work.
    fn create_sidecar_in(&self, manifest: &[u8], target_partition: u32) -> Result<(u32, u32), i32> {
        let _ = target_partition;
        self.create_sidecar(manifest)
    }

    /// Spawn a LINUX-personality child (`SYS_SLS_LINUX_SPAWN`, 328 — E7): the
    /// same manifest path and request struct as `create_sidecar`, stamped
    /// PROC_PERSONALITY_LINUX inside the kernel's create — and therefore
    /// behind the SAME E2 `sidecar_authority` gate, which lives in the create
    /// both share (Linux ABI Shim Design §3.3, §10.6). Returns the CALLER's
    /// messenger handles `(CHAN_R, CHAN_W)`; the child holds the complementary
    /// pair, and the child's traps then DESCRIBE and forward onto that
    /// channel (the kernel branch) instead of reaching the number chains.
    /// Callers register the handles with `aerosls-sidecar`'s
    /// `linux::track` so `linux::service` answers the child's forwards.
    /// Default: unsupported (`ERR_NOTFOUND`), for fakes that never spawn.
    fn linux_spawn(&self, manifest: &[u8], target_partition: u32) -> Result<(u32, u32), i32> {
        let _ = (manifest, target_partition);
        Err(ERR_NOTFOUND)
    }

    /// Verify the initrd's cold app bundle, stage its three parts and attach
    /// the store (`SYS_SLS_APP_IMPORT`, 330 — App-Bundles A1b/A1c). The packed
    /// 310 manifest is copied into `manifest`; the app image into the region
    /// at `image_dst`; the app's files (the bundle's extent) into the head of
    /// the storage region at `extent_dst`, which is attached under
    /// (`extent_partition`, `extent_index`) BEFORE the first copy — so a store
    /// the partition cannot pay for refuses the import with AB_REFUSE_QUOTA
    /// and no buffer is touched. Returns `(manifest_len, image_len,
    /// extent_len)`, or the named AB_REFUSE_* code (positive, as everywhere in
    /// this ABI) — the kernel logs the name. Gated to the sidecar creator
    /// tree.
    /// Default: unsupported (`ERR_NOTFOUND`), for fakes with no initrd.
    fn app_import(&self, manifest: &mut [u8], image_dst: u64, image_cap: u32,
                  extent_dst: u64, extent_cap: u32, extent_index: u32)
        -> Result<(u32, u32, u32), i32> {
        self.app_import_at(manifest.as_mut_ptr() as u64, manifest.len() as u32,
                           image_dst, image_cap, extent_dst, extent_cap,
                           extent_index)
    }

    /// The same import asked by ADDRESS, for a caller that wants a destination
    /// no slice can name — init's boot teeth ask for 0x1000, which no cap
    /// covers, and for a range that starts inside its image cap and ends past
    /// it; the kernel must refuse both (AB_REFUSE_CAP). A real import passes a
    /// buffer and a region its own MEM caps cover.
    /// Default: unsupported (`ERR_NOTFOUND`).
    fn app_import_at(&self, manifest_dst: u64, manifest_cap: u32,
                     image_dst: u64, image_cap: u32, extent_dst: u64,
                     extent_cap: u32, extent_index: u32)
        -> Result<(u32, u32, u32), i32> {
        let _ = (manifest_dst, manifest_cap, image_dst, image_cap,
                 extent_dst, extent_cap, extent_index);
        Err(ERR_NOTFOUND)
    }

    /// Install a WARM bundle into an environment the caller already CREATED
    /// (`SYS_SLS_APP_WARM_INSTALL`, 331 — App-Bundles A2,
    /// `kernel/app_bundle_entry.h`). `req` carries the create's own facts —
    /// the partition and index it made, the env handle and console it bound,
    /// where its three regions landed, the channels it minted and the store
    /// region it allocated — and NOTHING else: the kernel reads the record
    /// from the bundle it bound at boot and this boot's sequence from its own
    /// checkpoint layer. On success the kernel fills `out_slot` and
    /// `out_sequence` and the call returns them; on a refusal it returns the
    /// named `AB_INSTALL_*` code (positive, as everywhere in this ABI) and
    /// leaves the record table, the extent band and the slot claims as they
    /// were. Default: unsupported (`ERR_NOTFOUND`), for fakes that never
    /// install a bundle.
    fn app_warm_install(&self, req: &mut AppWarmInstallReq)
        -> Result<(u64, u64), i32> {
        let _ = req;
        Err(ERR_NOTFOUND)
    }

    /// Mint a MEM cap over a physical region the caller already owns
    /// (`SYS_SLS_CAP_CREATE_MEM`, 289 — kernel/cap.h). Returns the caller's
    /// new slot index, or a negative CAP_E* code. The import verb (330)
    /// refuses a destination that none of the caller's own MEM caps covers,
    /// so init mints a cap over a region it allocated before handing that
    /// address to the verb. Default: unsupported (`ERR_NOTFOUND`).
    fn create_mem(&self, phys_base: u64, npages: u32, perm: u32)
        -> Result<u16, i32> {
        let _ = (phys_base, npages, perm);
        Err(ERR_NOTFOUND)
    }

    /// Map one of the caller's own MEM caps into its address space
    /// (`SYS_SLS_CAP_MAP`, 295 — kernel/cap.c). The cap must carry
    /// `CAP_PERM_MAP` (0x08) and `flags` must be a subset of its rights; the
    /// whole cap view (its LEN pages) is mapped at `vaddr`, page-aligned.
    /// Default: unsupported (`ERR_NOTFOUND`).
    fn cap_map(&self, cap_idx: u16, vaddr: u64, flags: u32) -> Result<(), i32> {
        let _ = (cap_idx, vaddr, flags);
        Err(ERR_NOTFOUND)
    }

    /// Tear down a mapping `cap_map` made (`SYS_SLS_CAP_UNMAP`, 296).
    /// Default: unsupported (`ERR_NOTFOUND`).
    fn cap_unmap(&self, cap_idx: u16, vaddr: u64) -> Result<(), i32> {
        let _ = (cap_idx, vaddr);
        Err(ERR_NOTFOUND)
    }

    /// Allocate a contiguous physical region of `nframes` frames, aligned to
    /// `align_frames` frames (a power of two; 1 = any boundary), charged to
    /// the caller's partition (`SYS_SLS_ALLOC_REGION`). Returns the base
    /// physical address, or 0 on failure/denial. POSIX-Environments E3.
    /// Default: 0 (unsupported), for fakes that never allocate.
    fn alloc_region(&self, nframes: u64, align_frames: u64) -> u64 {
        let _ = (nframes, align_frames);
        0
    }

    /// Like `alloc_region`, but charge `target_partition` instead of the
    /// caller's partition (0 = the caller's — POSIX-Environments E4
    /// follow-on, so a tenant environment's heap and storage count against
    /// the TENANT's frame quota rather than the environment manager's). The
    /// kernel honours a nonzero target only for a PARTITION_SYSTEM caller into
    /// a live, unpaused partition. Default: ignore the partition and charge
    /// the caller, so fakes that do not model partitions still work.
    fn alloc_region_in(&self, nframes: u64, align_frames: u64,
                       target_partition: u32) -> u64 {
        let _ = target_partition;
        self.alloc_region(nframes, align_frames)
    }

    /// Release a contiguous region `alloc_region`/`alloc_region_in` handed out,
    /// decrementing `target_partition`'s frame usage (0 = the caller's) —
    /// POSIX-Environments E5. Gated to the sidecar creator tree exactly like
    /// the allocator, and a nonzero target is honoured only for a
    /// PARTITION_SYSTEM caller; unlike the allocator, a PAUSED target is
    /// legal, because releasing a paused partition's frames is precisely how
    /// a paused environment is torn down. Returns true when the region was
    /// released. Default: false (unsupported), for fakes that never allocate.
    fn free_region_in(&self, base: u64, nframes: u64, target_partition: u32) -> bool {
        let _ = (base, nframes, target_partition);
        false
    }

    /// ─── P3 increment 1: the placement gate as a question (syscall 327) ──
    /// "Can `target_partition` (0 = the caller's) hold `frames` more frames
    /// on this node?" — answered from the partition's frame quota/usage and
    /// the node's free-frame count, mutating nothing. The environment
    /// manager asks it before the first allocation so a create that cannot
    /// fit is refused ENV_ERR_CAPACITY BY NAME with nothing allocated —
    /// E4's "a refused placement allocates nothing", extended from the
    /// kernel's gate to the numbers. It answers the CAPACITY question
    /// ONLY: an absent or paused partition is still refused, by its own
    /// named gate, at the first alloc/create — the kernel's query DEFERS
    /// on those (answers true), so the state gate's own name reaches the
    /// caller instead of "insufficient frame capacity" naming the wrong
    /// gate (the live boot caught the pre-deferral behaviour).
    /// Default: true (unlimited) —
    /// a fake that models no frame pool must not refuse placements it
    /// cannot evaluate, which is exactly the pre-P3 posture every existing
    /// fake had.
    fn placement_can_hold(&self, target_partition: u32, frames: u64) -> bool {
        let _ = (target_partition, frames);
        true
    }

    /// ─── P1b: the environment's durable store (POSIX-Environments v0.2) ──
    /// Four syscalls (323-326) over kernel/env_storage.h's table. The error
    /// value is the kernel's own ENV_STORAGE_* status (see the constants in
    /// this module), so a caller can name the refusal — QUOTA in particular
    /// is its own code, never a generic failure.
    ///
    /// Attach records a region under (partition, index), allocates and
    /// zeroes its 1 MiB NVMe extent, and (re)charges the store's persisted
    /// occupancy to the partition's storage quota — refused before anything
    /// is wired when the quota no longer covers it. init calls it at create,
    /// before the ramdisk server exists. Default: unsupported — a fake that
    /// models no durable storage must not claim an attach happened.
    fn env_storage_attach(&self, partition_id: u32, index: u32,
                          region_base: u64, region_bytes: u64) -> Result<(), i32> {
        let _ = (partition_id, index, region_base, region_bytes);
        Err(ERR_NOTFOUND)
    }

    /// Read the extent back into the region at the ramdisk server's RD_INFO
    /// handshake — the post-reboot half of durability. An unattached or
    /// RAM-backed region answers Ok with nothing loaded (no extent exists to
    /// load); only a real device failure is Err. Default: nothing to load.
    fn env_storage_restore(&self, region_base: u64) -> Result<(), i32> {
        let _ = region_base;
        Ok(())
    }

    /// Write-through: charge first-touch pages to the store's partition and
    /// persist the touched pages to the extent. `Err(ENV_STORAGE_ERR_QUOTA)`
    /// is the quota's own refusal (the kernel reverts the frame pages from
    /// their persisted image itself). Default Ok = an unattached region's
    /// write, which the real kernel also answers with a success that means
    /// "nothing durable happened here".
    fn env_storage_write(&self, region_base: u64, lba: u32, bytes: u32) -> Result<(), i32> {
        let _ = (region_base, lba, bytes);
        Ok(())
    }

    /// Destroy-side release: extent back to the band, charged pages back to
    /// the quota, directory entry cleared. Default: Ok (nothing durable to
    /// give back).
    fn env_storage_release(&self, region_base: u64) -> Result<(), i32> {
        let _ = region_base;
        Ok(())
    }

    /// Resolve a sidecar NAME to its pid within `partition` (0 = not live) —
    /// POSIX-Environments E5. `create_sidecar` hands back only the CALLER's
    /// messenger handles and never the child's pid, so this is the only way
    /// back from an environment's identity to the process implementing it.
    ///
    /// It is also the liveness test the destroy path depends on: the kernel
    /// drops a sidecar's registry entry as the first step of its teardown, so
    /// a name that no longer resolves is a sidecar that is really gone — which
    /// is what makes it safe to reclaim the environment's frames.
    ///
    /// `partition` 0 means THE CALLER'S OWN — the same reading every other
    /// request partition has (`create_sidecar_in`'s target, `alloc_region_in`,
    /// `free_region_in`). It is what a sidecar passes to reap its own Linux
    /// child: those are spawned with target 0, so they live in the sidecar's
    /// partition, and 0 must therefore resolve there rather than in
    /// PARTITION_SYSTEM (which made a tenant's reap refuse by name).
    /// Default: 0 (nothing resolves), for fakes.
    fn sidecar_pid(&self, name: &str, partition: u32) -> u32 {
        let _ = (name, partition);
        0
    }

    /// Kill a process by pid (`SYS_SLS_PROC_KILL`). No return value on
    /// purpose: the kernel DEFERS a target that is RUNNING at the moment of
    /// the kill (kernel/process.c finishes the teardown at the next schedule,
    /// so it never frees page tables the running CPU is still using), so
    /// "the kill was issued" is not "the process is gone". Confirm with
    /// `sidecar_pid` before reclaiming anything the process owned.
    /// Default: no-op, for fakes.
    fn proc_kill(&self, pid: u32) {
        let _ = pid;
    }

    /// P1-E async SIGCHLD: ask the kernel to wake a parent blocked in futex
    /// and enter it at the handler frame (`SYS_SLS_LINUX_SIG_FUTEX`, 333).
    /// Returns true only when the kernel accepted the frame and woke the
    /// task. Default false, for fakes.
    fn linux_sig_futex_deliver(&self, pid: u32, frame: &[u8; 96]) -> bool {
        let _ = (pid, frame);
        false
    }
}

// ── Real kernel ABI (feature `target`) ───────────────────────────────────────

#[cfg(feature = "target")]
mod abi {
    use super::*;
    use crate::CapDescriptor;

    #[repr(C)]
    pub struct WaitOut {
        idx: u32,
        kind: u16,
        pad: u16,
    }

    #[repr(C)]
    struct LinuxSigFutexReq {
        pid: u32,
        pad: u32,
        frame: [u8; 96],
    }

    #[repr(C)]
    #[derive(Clone, Copy)]
    pub struct CapRefOut {
        handle: u32,
        rights: u8,
        flags: u8,
        pad: u16,
        base: u64,
        len: u64,
    }

    #[repr(C)]
    pub struct RecvOut {
        kind: u16,
        flags: u16,
        tag: u32,
        len: u32,
        n_caps: u32,
        needed: u32,
    }

    #[repr(C)]
    pub struct CapInfoOut {
        ty: u16,
        rights: u16,
        flags: u16,
        base: u64,
        len: u64,
    }

    // ── Syscall shims (the real kernel side is kernel/chan.c) ─────────────
    // The extern "C" symbols RealKernel links against: each builds the
    // request struct the kernel's syscall wrapper unpacks (syscalls
    // 307/308 + 311-315, layouts mirror kernel/cap.h exactly) and issues
    // the raw syscall instruction. The kernel returns the transport's positive
    // CAP_ERR_* codes (0 = CAP_ERR_OK), so `r != ERR_OK` below is exactly
    // right — but note the kernel's codes are the spec's numbers (1..13),
    // which this module's ERR_* constants already are.

    const SYS_CREATE_SIDECAR: u64 = 310;
    const SYS_CHAN_WAIT: u64 = 311;
    const SYS_CHAN_RECV: u64 = 312;
    const SYS_CHAN_SEND: u64 = 313;
    const SYS_CHAN_CLOSE: u64 = 314;
    const SYS_CAP_INFO: u64 = 315;
    const SYS_IO_IN: u64 = 307;
    const SYS_IO_OUT: u64 = 308;
    const SYS_DEV_MMAP: u64 = 309;
    const SYS_CAP_LIST: u64 = 297;
    const SYS_IRQ_BIND: u64 = 316;
    const SYS_IRQ_UNBIND: u64 = 317;
    const SYS_IRQ_MASK: u64 = 318;
    const SYS_BOOT_GEN: u64 = 319;
    const SYS_CAP_REVOKE: u64 = 294;
    const SYS_CAP_CREATE_MEM: u64 = 289;
    const SYS_CAP_MAP: u64 = 295;
    const SYS_CAP_UNMAP: u64 = 296;
    const SYS_ALLOC_REGION: u64 = 320;
    const SYS_FREE_REGION: u64 = 321;
    // POSIX-Environments P3 increment 1: the placement gate (kernel/cap.h).
    const SYS_PLACEMENT_CAN_HOLD: u64 = 327;
    // E7 (Linux ABI Shim Design §3.3): the LINUX-personality create.
    const SYS_LINUX_SPAWN: u64 = 328;
    const SYS_NOW_NS: u64 = 329;
    /// Wall-clock Unix seconds from the kernel's RTC (`SYS_SLS_WALL_SECS`).
    /// 332 keeps the number clear of the two App-Bundles calls (330/331).
    const SYS_WALL_SECS: u64 = 332;
    /// App-Bundles A1b: verify the cold bundle in the initrd and stage its
    /// manifest + image into memory the caller owns (kernel/cap.h).
    const SYS_APP_IMPORT: u64 = 330;
    /// App-Bundles A2: install a WARM bundle into an environment the caller
    /// already created (`kernel/app_bundle_entry.h`).
    const SYS_APP_WARM_INSTALL: u64 = 331;
    const SYS_SIDECAR_PID: u64 = 322;
    const SYS_ENV_STORAGE_ATTACH: u64 = 323;
    const SYS_ENV_STORAGE_RESTORE: u64 = 324;
    const SYS_ENV_STORAGE_WRITE: u64 = 325;
    const SYS_ENV_STORAGE_RELEASE: u64 = 326;
    const SYS_PROC_KILL: u64 = 161;
    const SYS_YIELD: u64 = 300;
    /// P1-E async SIGCHLD delivery for a parent blocked in futex.
    const SYS_LINUX_SIG_FUTEX: u64 = 333;

    /// The raw syscall instruction (same convention as
    /// `aerosls::syscall::sls_syscall`): number in rax, one arg pointer in
    /// rdi.
    unsafe fn sls_syscall(num: u64, arg: u64) -> u64 {
        let ret: u64;
        core::arch::asm!(
            "syscall",
            inlateout("rax") num => ret,
            // The kernel's syscall path uses rdi for arg[0] and never
            // restores it (caller-saved by ABI) — declare it clobbered so
            // the compiler cannot reuse the pre-syscall value afterward.
            // Caught live: the POSIX sidecar's klog passed its buffer via
            // `in("rdi")`, the compiler reused rdi after the syscall for
            // the buffer tail-zeroing, and the epilogue wrote through the
            // kernel-left garbage pointer (0x3d4) → #PF at 0x430.
            inlateout("rdi") arg => _,
            lateout("rcx") _,
            lateout("r11") _,
            lateout("rsi") _,
            lateout("rdx") _,
            lateout("r8") _,
            lateout("r9") _,
            lateout("r10") _,
            options(nostack),
        );
        // Full compiler fence: the syscall wrote through an opaque u64
        // pointer; the compiler cannot prove it aliases the request struct,
        // so without a fence it may reuse stale cached field values.
        core::sync::atomic::compiler_fence(core::sync::atomic::Ordering::SeqCst);
        ret
    }

    // Request structs — mirror kernel/cap.h's SLSChan*Request layouts
    // (repr(C), explicit padding) so the kernel reads exactly what the
    // shim wrote.

    #[repr(C)]
    #[derive(Clone, Copy)]
    struct ChanWaitReq {
        chans: [u16; 8],
        n_chans: u16,
        _pad: [u8; 4],
        timeout_ns: u64,
        out_idx: u32,
        out_kind: u16,
        _pad2: [u8; 2],
    }

    /// SLSAllocRegionRequest (kernel/cap.h) — layout mirrors it exactly:
    /// two u64s, then the E4 target partition and its pad (the request is
    /// still 8-byte aligned; `k_alloc_region` sends 0 there, which the kernel
    /// reads as "charge the caller", the pre-E4 behaviour).
    #[repr(C)]
    #[derive(Clone, Copy)]
    struct AllocRegionReq {
        nframes: u64,
        align_frames: u64,
        target_partition: u32,
        _pad: u32,
    }

    /// SLSCapCreateMemRequest (kernel/cap.h) — the region's physical base,
    /// its length in frames, and the rights to mint.
    #[repr(C)]
    #[derive(Clone, Copy)]
    struct CapCreateMemReq {
        phys_base: u64,
        npages: u32,
        perm: u32,
    }

    /// SLSCapMapRequest (kernel/cap.h) — the cap to map, the user address,
    /// and the rights to apply to the mapping (a subset of the cap's own).
    #[repr(C)]
    #[derive(Clone, Copy)]
    struct CapMapReq {
        cap_idx: u16,
        _pad: [u8; 6],
        vaddr: u64,
        flags: u32,
        _pad2: [u8; 4],
    }

    /// SLSCapUnmapRequest (kernel/cap.h) — the cap and the address it was
    /// mapped at.
    #[repr(C)]
    #[derive(Clone, Copy)]
    struct CapUnmapReq {
        cap_idx: u16,
        _pad: [u8; 6],
        vaddr: u64,
    }

    /// SLSFreeRegionRequest (kernel/cap.h) — the same shape as
    /// AllocRegionReq's two u64s plus a target partition, so the release can
    /// be charged to the same partition the allocation was (a tenant's), not
    /// to whoever is doing the destroying.
    #[repr(C)]
    #[derive(Clone, Copy)]
    struct FreeRegionReq {
        base: u64,
        nframes: u64,
        target_partition: u32,
        _pad: u32,
    }

    /// SLSCapRevokeRequest (kernel/cap.h) — the cap's slot index plus six
    /// bytes of padding.
    #[repr(C)]
    #[derive(Clone, Copy)]
    struct CapRevokeReq {
        cap_idx: u16,
        _pad: [u8; 6],
    }

    /// SLSSidecarPidRequest (kernel/cap.h) — a name pointer, the byte count to
    /// compare (0 = read to the NUL) and the partition the name is scoped to
    /// (E2), where 0 = the caller's own partition. The kernel copies the name
    /// into its own bounded buffer before resolving it, so the pointer only has
    /// to be valid for the call.
    #[repr(C)]
    #[derive(Clone, Copy)]
    struct SidecarPidReq {
        name: *const u8,
        name_len: u32,
        partition: u32,
    }

    /// Kernel SLSCapDesc (slot u16 + pad; proto's CapDescriptor is slot
    /// u32 — byte-compatible for offset/len/rights/flags, converted here).
    #[repr(C)]
    #[derive(Clone, Copy, Default)]
    struct KernCapDesc {
        slot: u16,
        _pad: u16,
        offset: u32,
        len: u32,
        rights: u8,
        flags: u8,
    }

    #[repr(C)]
    #[derive(Clone, Copy, Default)]
    struct ChanCapRef {
        handle: u32,
        rights: u8,
        flags: u8,
        pad: u16,
        base: u64,
        len: u64,
    }

    #[repr(C)]
    #[derive(Clone, Copy, Default)]
    struct ChanRecvOut {
        kind: u16,
        flags: u16,
        tag: u32,
        len: u32,
        n_caps: u32,
        needed: u32,
    }

    #[repr(C)]
    struct ChanRecvReq {
        chan: u16,
        _pad: [u8; 6],
        buf: *mut u8,
        buf_len: u32,
        n_slots: u32,
        slots: [ChanCapRef; 8],
        out: ChanRecvOut,
    }

    #[repr(C)]
    struct ChanSendReq {
        chan: u16,
        _pad: [u8; 2],
        tag: u32,
        flags: u16,
        _pad2: [u8; 2],
        payload_len: u32,
        _pad3: [u8; 4],
        payload: *const u8,
        caps: [KernCapDesc; 4],
        n_caps: u16,
        _pad4: [u8; 6],
        timeout_ns: u64,
    }

    #[repr(C)]
    struct ChanCloseReq {
        chan: u16,
        _pad: [u8; 2],
        reason: u16,
        _pad2: [u8; 2],
        detail: u32,
    }

    #[repr(C)]
    #[derive(Clone, Copy, Default)]
    struct CapInfoOutReq {
        ty: u16,
        rights: u16,
        flags: u16,
        pad: u16,
        base: u64,
        len: u64,
    }

    #[repr(C)]
    struct CapInfoReq {
        handle: u16,
        _pad: [u8; 6],
        out: CapInfoOutReq,
    }

    /// Driver SDK ABI v0.1 §4.2 — port I/O requests (kernel/cap.h
    /// SLSIoInRequest/SLSIoOutRequest). `index` is relative to the cap's
    /// port base; `size` is 1|2|4.
    #[repr(C)]
    struct IoInReq {
        slot: u16,
        index: u16,
        size: u8,
        _pad: [u8; 3],
        value: u32,
    }

    #[repr(C)]
    struct IoOutReq {
        slot: u16,
        index: u16,
        size: u8,
        _pad: [u8; 3],
        value: u32,
    }

    /// Driver SDK ABI v0.1 §4.1 — map a CAP_TYPE_DEV cap (kernel/cap.h
    /// SLSDevMmapRequest). vaddr_hint 0 = kernel picks; flags bit0 WC,
    /// bit1 uncached.
    #[repr(C)]
    struct DevMmapReq {
        slot: u16,
        _pad: [u8; 2],
        flags: u32,
        vaddr_hint: u64,
        out_vaddr: u64,
    }

    /// Driver SDK ABI v0.1 §4.3 — bind a CAP_TYPE_IRQ cap (kernel/cap.h
    /// SLSIrqBindRequest). budget 0 = default queue depth. The IRQ cap is
    /// single-use: the kernel stamps it REVOKED on a successful bind.
    #[repr(C)]
    struct IrqBindReq {
        slot: u16,
        _pad: [u8; 2],
        budget: u32,
        out_chan_r: u16,
        _pad2: [u8; 6],
    }

    /// Driver SDK ABI v0.1 §4.4 — release a bound vector (kernel/cap.h
    /// SLSIrqUnbindRequest): the CHAN_R slot from a prior k_irq_bind.
    #[repr(C)]
    struct IrqUnbindReq {
        chan_r: u16,
        _pad: [u8; 6],
    }

    /// Driver SDK ABI v0.1 §4.5 — arm/disarm a bound vector
    /// (kernel/cap.h SLSIrqMaskRequest): the CHAN_R slot from a prior
    /// k_irq_bind plus the mask flag (0 = re-arm, 1 = disarm).
    #[repr(C)]
    struct IrqMaskReq {
        chan_r: u16,
        mask: u8,
        _pad: [u8; 5],
    }

    /// Kernel SLSCreateSidecarRequest (kernel/cap.h): the kernel fills
    /// out_ch_r / out_ch_w (the parent's messenger ends) on success.
    #[repr(C)]
    struct CreateSidecarReq {
        manifest: *const u8,
        manifest_len: u32,
        /// POSIX-Environments E4 (was a 4-byte pad): 0 = inherit the caller's
        /// partition. `k_create_sidecar` always sends 0; the env manager uses
        /// `k_create_sidecar_in` to target a partition.
        target_partition: u32,
        ch_w_idx: u16,
        console_w_idx: u16,
        out_ch_r: u16,
        out_ch_w: u16,
    }

    /// Shared body for `k_create_sidecar` / `k_create_sidecar_in`: syscall 310
    /// with `target_partition` (0 = inherit the caller's; a nonzero value is a
    /// POSIX-Environments E4 partition-targeted create, honoured by the kernel
    /// only for a PARTITION_SYSTEM caller). The kernel fills
    /// `out_ch_r`/`out_ch_w` in the request; the shim reads both ends from
    /// there and returns 0 on success (a negative syscall value is an error).
    fn do_create_sidecar(
        sysno: u64,   /* 310 = create_sidecar, 328 = linux_spawn (E7): the two
                       * syscalls share ONE request struct and ONE create path —
                       * they differ in the personality the kernel stamps */
        manifest: *const u8,
        manifest_len: u32,
        target_partition: u32,
        out_r: *mut u32,
        out_w: *mut u32,
    ) -> i32 {
        let mut req = CreateSidecarReq {
            manifest,
            manifest_len,
            target_partition,
            ch_w_idx: CAP_NONE,
            console_w_idx: CAP_NONE,
            out_ch_r: CAP_NONE,
            out_ch_w: CAP_NONE,
        };
        let rc = unsafe {
            sls_syscall(sysno, &mut req as *mut CreateSidecarReq as u64)
        } as i64;
        if rc < 0 {
            return rc as i32;
        }
        if !out_r.is_null() {
            // SAFETY: read_volatile forces a re-read from memory after the
            // syscall; the opaque u64 pointer hides the alias from the
            // optimizer, so without volatile it may reuse the default.
            unsafe { *out_r = core::ptr::read_volatile(&req.out_ch_r) as u32 };
        }
        if !out_w.is_null() {
            unsafe { *out_w = core::ptr::read_volatile(&req.out_ch_w) as u32 };
        }
        0
    }

    /// `k_create_sidecar`: syscall 310, inheriting the caller's partition.
    #[no_mangle]
    pub extern "C" fn k_create_sidecar(
        manifest: *const u8,
        manifest_len: u32,
        out_r: *mut u32,
        out_w: *mut u32,
    ) -> i32 {
        do_create_sidecar(SYS_CREATE_SIDECAR, manifest, manifest_len, 0, out_r, out_w)
    }

    /// `k_create_sidecar_in`: syscall 310, placing the child in
    /// `target_partition` (POSIX-Environments E4). The kernel honours a
    /// nonzero partition only for a PARTITION_SYSTEM caller (the env manager
    /// in init) into a live, unpaused partition; otherwise it is refused.
    #[no_mangle]
    pub extern "C" fn k_create_sidecar_in(
        manifest: *const u8,
        manifest_len: u32,
        target_partition: u32,
        out_r: *mut u32,
        out_w: *mut u32,
    ) -> i32 {
        do_create_sidecar(SYS_CREATE_SIDECAR, manifest, manifest_len, target_partition, out_r, out_w)
    }

    /// `k_linux_spawn`: syscall 328 — the same create as `k_create_sidecar_in`
    /// with the LINUX personality stamped inside the kernel's own create
    /// (E7 increments 2/3). Returns the CALLER's messenger handles; the child
    /// holds the complementary pair, and its traps forward onto that channel
    /// (kernel/syscall_dispatch.c's Linux branch; served by
    /// `aerosls-sidecar`'s `linux::service`).
    #[no_mangle]
    pub extern "C" fn k_linux_spawn(
        manifest: *const u8,
        manifest_len: u32,
        target_partition: u32,
        out_r: *mut u32,
        out_w: *mut u32,
    ) -> i32 {
        do_create_sidecar(SYS_LINUX_SPAWN, manifest, manifest_len, target_partition, out_r, out_w)
    }

    #[no_mangle]
    pub extern "C" fn k_chan_wait(
        chans: *const u32,
        n: u32,
        timeout_ns: u64,
        out: *mut WaitOut,
    ) -> i32 {
        let mut req = ChanWaitReq {
            chans: [0; 8],
            n_chans: 0,
            _pad: [0; 4],
            timeout_ns,
            out_idx: 0,
            out_kind: 0,
            _pad2: [0; 2],
        };
        let nc = (n as usize).min(8);
        if !chans.is_null() {
            for i in 0..nc {
                req.chans[i] = unsafe { *chans.add(i) } as u16;
            }
        }
        req.n_chans = nc as u16;
        let rc = unsafe { sls_syscall(SYS_CHAN_WAIT, &req as *const ChanWaitReq as u64) };
        if rc == 0 && !out.is_null() {
            unsafe {
                // SAFETY: read_volatile forces a re-read from memory after the
                // syscall; the opaque u64 pointer hides the alias from the
                // optimizer, so without volatile it may reuse defaults.
                (*out).idx = core::ptr::read_volatile(&req.out_idx);
                (*out).kind = core::ptr::read_volatile(&req.out_kind);
            }
        }
        rc as i32
    }

    #[no_mangle]
    pub extern "C" fn k_chan_recv(
        chan: u32,
        buf: *mut u8,
        buf_len: u32,
        slots: *mut CapRefOut,
        n_slots: u32,
        out: *mut RecvOut,
    ) -> i32 {
        let mut req = ChanRecvReq {
            chan: chan as u16,
            _pad: [0; 6],
            buf,
            buf_len,
            n_slots: n_slots.min(8),
            slots: [ChanCapRef::default(); 8],
            out: ChanRecvOut::default(),
        };
        let rc = unsafe { sls_syscall(SYS_CHAN_RECV, &mut req as *mut ChanRecvReq as u64) };
        if rc == 0 {
            if !out.is_null() {
                // SAFETY: read_volatile forces a re-read from memory after the
                // syscall; the opaque u64 pointer hides the alias from the
                // optimizer, so without volatile it may reuse defaults.
                unsafe {
                    (*out).kind = core::ptr::read_volatile(&req.out.kind);
                    (*out).flags = core::ptr::read_volatile(&req.out.flags);
                    (*out).tag = core::ptr::read_volatile(&req.out.tag);
                    (*out).len = core::ptr::read_volatile(&req.out.len);
                    (*out).n_caps = core::ptr::read_volatile(&req.out.n_caps);
                    (*out).needed = core::ptr::read_volatile(&req.out.needed);
                }
            }
            if !slots.is_null() {
                let nc = (unsafe { core::ptr::read_volatile(&req.out.n_caps) } as usize)
                    .min(req.n_slots as usize);
                for i in 0..nc {
                    unsafe {
                        (*slots.add(i)) = CapRefOut {
                            handle: core::ptr::read_volatile(&req.slots[i].handle),
                            rights: core::ptr::read_volatile(&req.slots[i].rights),
                            flags: core::ptr::read_volatile(&req.slots[i].flags),
                            pad: 0,
                            base: core::ptr::read_volatile(&req.slots[i].base),
                            len: core::ptr::read_volatile(&req.slots[i].len),
                        };
                    }
                }
            }
        }
        rc as i32
    }

    #[no_mangle]
    pub extern "C" fn k_chan_send(
        chan: u32,
        tag: u32,
        flags: u16,
        payload: *const u8,
        payload_len: u32,
        caps: *const CapDescriptor,
        n_caps: u32,
        timeout_ns: u64,
    ) -> i32 {
        let mut req = ChanSendReq {
            chan: chan as u16,
            _pad: [0; 2],
            tag,
            flags,
            _pad2: [0; 2],
            payload_len,
            _pad3: [0; 4],
            payload,
            caps: [KernCapDesc::default(); 4],
            n_caps: 0,
            _pad4: [0; 6],
            timeout_ns,
        };
        let nc = (n_caps as usize).min(4);
        if !caps.is_null() {
            for i in 0..nc {
                let c = unsafe { *caps.add(i) };
                req.caps[i] = KernCapDesc {
                    slot: c.slot as u16,
                    _pad: 0,
                    offset: c.offset,
                    len: c.len,
                    rights: c.rights,
                    flags: c.flags,
                };
            }
        }
        req.n_caps = nc as u16;
        unsafe { sls_syscall(SYS_CHAN_SEND, &req as *const ChanSendReq as u64) as i32 }
    }

    #[no_mangle]
    pub extern "C" fn k_chan_close(chan: u32, reason: u16, detail: u32) -> i32 {
        let req = ChanCloseReq {
            chan: chan as u16,
            _pad: [0; 2],
            reason,
            _pad2: [0; 2],
            detail,
        };
        unsafe { sls_syscall(SYS_CHAN_CLOSE, &req as *const ChanCloseReq as u64) as i32 }
    }

    #[no_mangle]
    pub extern "C" fn k_now_ns() -> u64 {
        unsafe { sls_syscall(SYS_NOW_NS, 0) }
    }

    /// `k_wall_secs`: syscall 330 — trusted Unix seconds, or 0 when the
    /// kernel has no trusted clock.
    #[no_mangle]
    pub extern "C" fn k_wall_secs() -> u64 {
        unsafe { sls_syscall(SYS_WALL_SECS, 0) }
    }

    #[no_mangle]
    pub extern "C" fn k_yield() {
        unsafe {
            sls_syscall(SYS_YIELD, 0);
        }
    }

    #[no_mangle]
    pub extern "C" fn k_cap_info(handle: u32, out: *mut CapInfoOut) -> i32 {
        let mut req = CapInfoReq {
            handle: handle as u16,
            _pad: [0; 6],
            out: CapInfoOutReq::default(),
        };
        let rc = unsafe { sls_syscall(SYS_CAP_INFO, &mut req as *mut CapInfoReq as u64) };
        if rc == 0 && !out.is_null() {
            unsafe {
                // SAFETY: read_volatile forces a re-read from memory after the
                // syscall; the opaque u64 pointer hides the alias from the
                // optimizer, so without volatile it may reuse defaults.
                (*out).ty = core::ptr::read_volatile(&req.out.ty);
                (*out).rights = core::ptr::read_volatile(&req.out.rights);
                (*out).flags = core::ptr::read_volatile(&req.out.flags);
                (*out).base = core::ptr::read_volatile(&req.out.base);
                (*out).len = core::ptr::read_volatile(&req.out.len);
            }
        }
        rc as i32
    }

    /// Driver SDK ABI v0.1 §4.2 — mediated port read. Returns the CAP_ERR_*
    /// code; on CAP_ERR_OK, `out` receives the value read.
    #[no_mangle]
    pub extern "C" fn k_io_in(handle: u32, index: u16, size: u8, out: *mut u32) -> i32 {
        let mut req = IoInReq {
            slot: handle as u16,
            index,
            size,
            _pad: [0; 3],
            value: 0,
        };
        let rc = unsafe { sls_syscall(SYS_IO_IN, &mut req as *mut IoInReq as u64) };
        if rc == 0 && !out.is_null() {
            unsafe {
                *out = core::ptr::read_volatile(&req.value);
            }
        }
        rc as i32
    }

    /// Driver SDK ABI v0.1 §4.2 — mediated port write. Returns the CAP_ERR_*
    /// code (0 = CAP_ERR_OK).
    #[no_mangle]
    pub extern "C" fn k_io_out(handle: u32, index: u16, size: u8, val: u32) -> i32 {
        let mut req = IoOutReq {
            slot: handle as u16,
            index,
            size,
            _pad: [0; 3],
            value: val,
        };
        unsafe { sls_syscall(SYS_IO_OUT, &mut req as *mut IoOutReq as u64) as i32 }
    }

    /// Driver SDK ABI v0.1 §4.1 — map a CAP_TYPE_DEV cap. Returns the
    /// CAP_ERR_* code; on CAP_ERR_OK, `out_vaddr` receives the window
    /// (a second call with the same cap returns the same address).
    #[no_mangle]
    pub extern "C" fn k_dev_mmap(
        handle: u32,
        vaddr_hint: u64,
        flags: u32,
        out_vaddr: *mut u64,
    ) -> i32 {
        let mut req = DevMmapReq {
            slot: handle as u16,
            _pad: [0; 2],
            flags,
            vaddr_hint,
            out_vaddr: CAP_NONE as u64,
        };
        let rc = unsafe { sls_syscall(SYS_DEV_MMAP, &mut req as *mut DevMmapReq as u64) };
        if rc == 0 && !out_vaddr.is_null() {
            unsafe {
                *out_vaddr = core::ptr::read_volatile(&req.out_vaddr);
            }
        }
        rc as i32
    }

    /// Driver SDK ABI v0.1 §4.3 — bind a single-use IRQ cap to a
    /// notification channel. Returns the CAP_ERR_* code; on CAP_ERR_OK,
    /// `out_chan_r` receives the CHAN_R slot to park/recv on. The IRQ cap
    /// is stamped REVOKED, so a second bind of the same cap fails.
    #[no_mangle]
    pub extern "C" fn k_irq_bind(handle: u32, budget: u32, out_chan_r: *mut u16) -> i32 {
        let mut req = IrqBindReq {
            slot: handle as u16,
            _pad: [0; 2],
            budget,
            out_chan_r: CAP_NONE,
            _pad2: [0; 6],
        };
        let rc = unsafe { sls_syscall(SYS_IRQ_BIND, &mut req as *mut IrqBindReq as u64) };
        if rc == 0 && !out_chan_r.is_null() {
            unsafe {
                *out_chan_r = core::ptr::read_volatile(&req.out_chan_r);
            }
        }
        rc as i32
    }

    /// Driver SDK ABI v0.1 §4.4 — release a bound vector: disarms the
    /// ISR path, closes the notification channel, and frees the vector
    /// for rebind. Returns the CAP_ERR_* code (0 = CAP_ERR_OK).
    #[no_mangle]
    pub extern "C" fn k_irq_unbind(chan_r: u16) -> i32 {
        let mut req = IrqUnbindReq {
            chan_r,
            _pad: [0; 6],
        };
        unsafe { sls_syscall(SYS_IRQ_UNBIND, &mut req as *mut IrqUnbindReq as u64) as i32 }
    }

    /// Driver SDK ABI v0.1 §4.5 — arm (mask=1) or re-arm (mask=0) a bound
    /// vector from the driver side. The ISR self-masks on every delivery;
    /// call with mask=0 after servicing the device to receive more edges.
    /// Returns the CAP_ERR_* code (0 = CAP_ERR_OK).
    #[no_mangle]
    pub extern "C" fn k_irq_mask(chan_r: u16, mask: u8) -> i32 {
        let mut req = IrqMaskReq {
            chan_r,
            mask,
            _pad: [0; 5],
        };
        unsafe { sls_syscall(SYS_IRQ_MASK, &mut req as *mut IrqMaskReq as u64) as i32 }
    }

    /// `k_alloc_region`: syscall 320, charged to the caller's partition.
    /// Allocate a contiguous physical region of `nframes` frames, aligned to
    /// `align_frames` frames (a power of two; 1 = any boundary). Returns the
    /// base physical address, or 0 on failure/denial. POSIX-Environments E3.
    #[no_mangle]
    pub extern "C" fn k_alloc_region(nframes: u64, align_frames: u64) -> u64 {
        k_alloc_region_in(nframes, align_frames, 0)
    }

    /// `k_alloc_region_in`: syscall 320 with a `target_partition` (0 = the
    /// caller's). POSIX-Environments E4 follow-on — the environment manager
    /// uses it so an environment's heap and storage are charged to the
    /// tenant partition, not to init's. The kernel refuses a nonzero target
    /// from a non-PARTITION_SYSTEM caller, a partition that does not exist and
    /// a paused one (all as 0, this ABI's only failure value).
    #[no_mangle]
    pub extern "C" fn k_alloc_region_in(nframes: u64, align_frames: u64,
                                       target_partition: u32) -> u64 {
        let req = AllocRegionReq {
            nframes,
            align_frames,
            target_partition,
            _pad: 0,
        };
        unsafe { sls_syscall(SYS_ALLOC_REGION, &req as *const AllocRegionReq as u64) }
    }

    /// `k_cap_create_mem`: syscall 289 — mint a MEM cap over a region the
    /// caller owns. Returns the new slot index, or a negative CAP_E* code.
    #[no_mangle]
    pub extern "C" fn k_cap_create_mem(phys_base: u64, npages: u32, perm: u32) -> u64 {
        let req = CapCreateMemReq {
            phys_base,
            npages,
            perm,
        };
        unsafe { sls_syscall(SYS_CAP_CREATE_MEM, &req as *const CapCreateMemReq as u64) }
    }

    /// `k_cap_map`: syscall 295 — map the caller's own MEM cap at `vaddr`.
    /// Returns 0, or a negative CAP_E* code.
    #[no_mangle]
    pub extern "C" fn k_cap_map(cap_idx: u16, vaddr: u64, flags: u32) -> u64 {
        let req = CapMapReq { cap_idx, _pad: [0; 6], vaddr, flags, _pad2: [0; 4] };
        unsafe { sls_syscall(SYS_CAP_MAP, &req as *const CapMapReq as u64) }
    }

    /// `k_cap_unmap`: syscall 296 — tear down the mapping at `vaddr`.
    #[no_mangle]
    pub extern "C" fn k_cap_unmap(cap_idx: u16, vaddr: u64) -> u64 {
        let req = CapUnmapReq { cap_idx, _pad: [0; 6], vaddr };
        unsafe { sls_syscall(SYS_CAP_UNMAP, &req as *const CapUnmapReq as u64) }
    }

    /// `k_free_region_in`: syscall 321 — release a region the allocator handed
    /// out (POSIX-Environments E5). Returns 0 when the kernel released it and 1
    /// on any refusal, which never touches the frame bitmap.
    #[no_mangle]
    pub extern "C" fn k_free_region_in(base: u64, nframes: u64,
                                       target_partition: u32) -> i32 {
        let req = FreeRegionReq {
            base,
            nframes,
            target_partition,
            _pad: 0,
        };
        unsafe { sls_syscall(SYS_FREE_REGION, &req as *const FreeRegionReq as u64) as i32 }
    }

    /// `k_placement_can_hold`: syscall 327 — the placement gate as a
    /// question (POSIX-Environments P3 increment 1; kernel/cap.h carries the
    /// contract). Returns 1 when the partition can hold the frames on this
    /// node, 0 when it cannot — and also 0 when the caller may not place,
    /// because for that caller every placement cannot hold. The request
    /// layout is kernel/cap.h's SLSPlacementCanHoldRequest, field for field.
    #[repr(C)]
    struct PlacementCanHoldReq {
        frames: u64,
        target_partition: u32,
        _pad: u32,
    }

    /// `k_app_import`: syscall 330 — verify `boot/app.bundle` from the initrd
    /// with the kernel's A1a reader and copy the packed 310 manifest into
    /// `manifest` and the app image into the region at `image_dst`. Reply:
    /// `(manifest_len << 32) | image_len` on success, or the two's complement
    /// of the named AB_REFUSE_* code — so a caller tests the sign, and the
    /// kernel logs the name. The request layout is kernel/cap.h's
    /// SLSAppImportRequest, field for field.
    #[repr(C)]
    struct AppImportReq {
        manifest_dst: u64,
        manifest_cap: u32,
        _pad0: u32,
        image_dst: u64,
        image_cap: u32,
        _pad1: u32,
        extent_dst: u64,
        extent_cap: u32,
        extent_index: u32,
        extent_partition: u32,
        out_extent_len: u32,
        _pad2: u32,
        _pad3: u32,
    }

    /// `k_app_warm_install`: syscall 331 — reply 0 on success, or the two's
    /// complement of the named AB_INSTALL_* code. `AppWarmInstallReq` is the
    /// top-level twin of kernel/app_bundle_entry.h's struct.
    #[no_mangle]
    pub extern "C" fn k_app_warm_install(req: *mut AppWarmInstallReq) -> u64 {
        unsafe { sls_syscall(SYS_APP_WARM_INSTALL, req as u64) }
    }

    #[no_mangle]
    pub extern "C" fn k_app_import(manifest_dst: *mut u8, manifest_cap: u32,
                                   image_dst: u64, image_cap: u32,
                                   extent_dst: u64, extent_cap: u32,
                                   extent_index: u32,
                                   out_extent_len: *mut u32) -> u64 {
        let mut req = AppImportReq {
            manifest_dst: manifest_dst as u64,
            manifest_cap,
            _pad0: 0,
            image_dst,
            image_cap,
            _pad1: 0,
            extent_dst,
            extent_cap,
            extent_index,
            extent_partition: 0,   /* the caller's own partition */
            out_extent_len: 0,
            _pad2: 0,
            _pad3: 0,
        };
        let ret = unsafe {
            sls_syscall(SYS_APP_IMPORT, &mut req as *mut AppImportReq as u64)
        };
        if (ret as i64) >= 0 && !out_extent_len.is_null() {
            unsafe { *out_extent_len = req.out_extent_len };
        }
        ret
    }

    #[no_mangle]
    pub extern "C" fn k_placement_can_hold(target_partition: u32,
                                          frames: u64) -> u64 {
        let req = PlacementCanHoldReq {
            frames,
            target_partition,
            _pad: 0,
        };
        unsafe { sls_syscall(SYS_PLACEMENT_CAN_HOLD,
                             &req as *const PlacementCanHoldReq as u64) }
    }

    /* ─── P1b: durable environment storage (syscalls 323-326) ─────────────
     * The request structs are the kernel headers' layouts, field for field
     * (kernel/env_storage.h): attach carries the identity and the region,
     * the region calls carry the base, the write call carries the sectors
     * the ramdisk server just copied. */
    #[repr(C)]
    struct EnvStorageAttachReq {
        partition_id: u32,
        index: u32,
        region_base: u64,
        region_bytes: u64,
    }

    #[repr(C)]
    struct EnvStorageRegionReq {
        region_base: u64,
    }

    #[repr(C)]
    struct EnvStorageWriteReq {
        region_base: u64,
        lba: u32,
        bytes: u32,
    }

    #[no_mangle]
    pub extern "C" fn k_env_storage_attach(partition_id: u32, index: u32,
                                           region_base: u64,
                                           region_bytes: u64) -> u64 {
        let req = EnvStorageAttachReq {
            partition_id,
            index,
            region_base,
            region_bytes,
        };
        unsafe { sls_syscall(SYS_ENV_STORAGE_ATTACH,
                             &req as *const EnvStorageAttachReq as u64) }
    }

    #[no_mangle]
    pub extern "C" fn k_env_storage_restore(region_base: u64) -> u64 {
        let req = EnvStorageRegionReq { region_base };
        unsafe { sls_syscall(SYS_ENV_STORAGE_RESTORE,
                             &req as *const EnvStorageRegionReq as u64) }
    }

    #[no_mangle]
    pub extern "C" fn k_env_storage_write(region_base: u64, lba: u32,
                                          bytes: u32) -> u64 {
        let req = EnvStorageWriteReq { region_base, lba, bytes };
        unsafe { sls_syscall(SYS_ENV_STORAGE_WRITE,
                             &req as *const EnvStorageWriteReq as u64) }
    }

    #[no_mangle]
    pub extern "C" fn k_env_storage_release(region_base: u64) -> u64 {
        let req = EnvStorageRegionReq { region_base };
        unsafe { sls_syscall(SYS_ENV_STORAGE_RELEASE,
                             &req as *const EnvStorageRegionReq as u64) }
    }

    /// `k_sidecar_pid`: syscall 322 — a sidecar name to its pid within
    /// `partition`, or 0 when no sidecar of that name is live
    /// (POSIX-Environments E5). `name_len` excludes any NUL; 0 means "read to
    /// the NUL". An empty name resolves to nothing.
    #[no_mangle]
    pub extern "C" fn k_sidecar_pid(name: *const u8, name_len: u32,
                                    partition: u32) -> u32 {
        let req = SidecarPidReq {
            name,
            name_len,
            partition,
        };
        unsafe { sls_syscall(SYS_SIDECAR_PID, &req as *const SidecarPidReq as u64) as u32 }
    }

    /// `k_proc_kill`: syscall 161 — end a process by pid. The kernel defers a
    /// target that is RUNNING, so this returning does not mean the process is
    /// gone; `k_sidecar_pid` is the liveness test.
    #[no_mangle]
    pub extern "C" fn k_proc_kill(pid: u32) {
        unsafe { sls_syscall(SYS_PROC_KILL, pid as u64) };
    }

    /// `k_linux_sig_futex_deliver`: SLS syscall 333 — hand the kernel a
    /// pending SIGCHLD handler frame for a parent blocked in futex. Returns
    /// 0 when the kernel accepted and woke that task; nonzero otherwise.
    #[no_mangle]
    pub extern "C" fn k_linux_sig_futex_deliver(pid: u32, frame: *const u8) -> u32 {
        if frame.is_null() {
            return 1;
        }
        let mut req = LinuxSigFutexReq { pid, pad: 0, frame: [0u8; 96] };
        unsafe {
            core::ptr::copy_nonoverlapping(frame, req.frame.as_mut_ptr(), 96);
            sls_syscall(SYS_LINUX_SIG_FUTEX,
                        &req as *const LinuxSigFutexReq as u64) as u32
        }
    }

    /// Watchdog-respawn introspection (SYS_SLS_BOOT_GEN = 319): the
    /// current process's per-name boot generation — 0 on its first boot,
    /// 1+ after a watchdog respawn (a fresh process created from the same
    /// manifest NAME after a teardown). The value comes straight back in
    /// rax; no request struct.
    #[no_mangle]
    pub extern "C" fn k_boot_gen() -> u64 {
        unsafe { sls_syscall(SYS_BOOT_GEN, 0) }
    }

    /// Kernel cap-table introspection (SYS_SLS_CAP_LIST = 297): ask the
    /// kernel to print the live cap tables to serial (the `caps` applet's
    /// backend). No request struct, no return value.
    #[no_mangle]
    pub extern "C" fn k_cap_list() {
        unsafe { sls_syscall(SYS_CAP_LIST, 0) };
    }

    /// `k_cap_revoke`: syscall 294 — drop one of the caller's own caps. The
    /// kernel invalidates the OBJECT for every holder (peer included) and
    /// frees it at refcount 0; for a channel that is what ends it, and its
    /// slot in `cap_channels[]` becomes reusable (POSIX-Environments E5).
    /// Returns 0, or a CAP_E* code — notably CAP_EALREADY when the object was
    /// already being revoked, which a teardown treats as success.
    #[no_mangle]
    pub extern "C" fn k_cap_revoke(handle: u32) -> i32 {
        let req = CapRevokeReq {
            cap_idx: handle as u16,
            _pad: [0u8; 6],
        };
        unsafe { sls_syscall(SYS_CAP_REVOKE, &req as *const CapRevokeReq as u64) as i32 }
    }

    /// The real kernel ABI. Only constructible/usable on the sidecar target.
    pub struct RealKernel;

    impl Kernel for RealKernel {
        fn now_ns(&self) -> u64 {
            k_now_ns()
        }

        fn wall_secs(&self) -> u64 {
            k_wall_secs()
        }

        fn wait(&self, chans: &[u32], timeout_ns: u64) -> Result<(usize, u16), i32> {
            let mut out = WaitOut {
                idx: 0,
                kind: 0,
                pad: 0,
            };
            let r = k_chan_wait(chans.as_ptr(), chans.len() as u32, timeout_ns, &mut out);
            if r != ERR_OK {
                Err(r)
            } else {
                Ok((out.idx as usize, out.kind))
            }
        }

        fn recv(
            &self,
            chan: u32,
            buf: &mut [u8],
            slots: &mut [GrantedCap],
        ) -> Result<RecvResult, i32> {
            let mut refs = [CapRefOut {
                handle: 0,
                rights: 0,
                flags: 0,
                pad: 0,
                base: 0,
                len: 0,
            }; 8];
            let n_refs = slots.len().min(refs.len()) as u32;
            let mut out = RecvOut {
                kind: 0,
                flags: 0,
                tag: 0,
                len: 0,
                n_caps: 0,
                needed: 0,
            };
            let r = k_chan_recv(
                chan,
                buf.as_mut_ptr(),
                buf.len() as u32,
                refs.as_mut_ptr(),
                n_refs,
                &mut out,
            );
            if r != ERR_OK {
                return Err(r);
            }
            let n = out.n_caps.min(refs.len() as u32) as usize;
            for (i, slot) in slots.iter_mut().enumerate().take(n) {
                *slot = GrantedCap {
                    handle: refs[i].handle,
                    rights: refs[i].rights,
                    base: refs[i].base,
                    len: refs[i].len,
                };
            }
            Ok(RecvResult {
                kind: out.kind,
                flags: out.flags,
                tag: out.tag,
                len: out.len as usize,
                n_caps: out.n_caps as usize,
            })
        }

        fn send(
            &self,
            chan: u32,
            tag: u32,
            flags: u16,
            payload: &[u8],
            caps: &[SendCap],
            timeout_ns: u64,
        ) -> Result<(), i32> {
            let mut descs = [CapDescriptor {
                slot: 0,
                offset: 0,
                len: 0,
                rights: 0,
                flags: 0,
                pad: 0,
            }; 8];
            let n = caps.len().min(descs.len());
            for (i, c) in caps.iter().take(n).enumerate() {
                descs[i] = CapDescriptor {
                    slot: c.slot,
                    offset: c.offset,
                    len: c.len,
                    rights: c.rights,
                    flags: c.flags,
                    pad: 0,
                };
            }
            let r = k_chan_send(
                chan,
                tag,
                flags,
                payload.as_ptr(),
                payload.len() as u32,
                descs.as_ptr(),
                n as u32,
                timeout_ns,
            );
            if r != ERR_OK {
                Err(r)
            } else {
                Ok(())
            }
        }

        fn close(&self, chan: u32, reason: u16, detail: u32) -> Result<(), i32> {
            let r = k_chan_close(chan, reason, detail);
            if r != ERR_OK {
                Err(r)
            } else {
                Ok(())
            }
        }

        fn cap_revoke(&self, handle: u32) -> Result<(), i32> {
            let r = k_cap_revoke(handle);
            if r != ERR_OK {
                Err(r)
            } else {
                Ok(())
            }
        }

        fn cap_info(&self, handle: u32) -> Result<CapInfo, i32> {
            let mut out = CapInfoOut {
                ty: 0,
                rights: 0,
                flags: 0,
                base: 0,
                len: 0,
            };
            let r = k_cap_info(handle, &mut out);
            if r != ERR_OK {
                Err(r)
            } else {
                Ok(CapInfo {
                    ty: out.ty,
                    rights: out.rights,
                    flags: out.flags,
                    base: out.base,
                    len: out.len,
                })
            }
        }

        fn sched_yield(&self) {
            k_yield();
        }

        fn create_sidecar(&self, manifest: &[u8]) -> Result<(u32, u32), i32> {
            let mut r: u32 = 0;
            let mut w: u32 = 0;
            let rc = k_create_sidecar(manifest.as_ptr(), manifest.len() as u32, &mut r, &mut w);
            if rc != ERR_OK {
                Err(rc)
            } else {
                Ok((r, w))
            }
        }

        fn create_sidecar_in(&self, manifest: &[u8], target_partition: u32) -> Result<(u32, u32), i32> {
            let mut r: u32 = 0;
            let mut w: u32 = 0;
            let rc = k_create_sidecar_in(manifest.as_ptr(), manifest.len() as u32,
                                         target_partition, &mut r, &mut w);
            if rc != ERR_OK {
                Err(rc)
            } else {
                Ok((r, w))
            }
        }

        fn alloc_region(&self, nframes: u64, align_frames: u64) -> u64 {
            k_alloc_region(nframes, align_frames)
        }

        fn alloc_region_in(&self, nframes: u64, align_frames: u64,
                           target_partition: u32) -> u64 {
            k_alloc_region_in(nframes, align_frames, target_partition)
        }

        fn linux_spawn(&self, manifest: &[u8], target_partition: u32) -> Result<(u32, u32), i32> {
            let mut r: u32 = 0;
            let mut w: u32 = 0;
            let rc = unsafe {
                k_linux_spawn(manifest.as_ptr(), manifest.len() as u32,
                              target_partition, &mut r, &mut w)
            };
            if rc != ERR_OK {
                Err(rc)
            } else {
                Ok((r, w))
            }
        }

        fn free_region_in(&self, base: u64, nframes: u64, target_partition: u32) -> bool {
            k_free_region_in(base, nframes, target_partition) == 0
        }

        fn placement_can_hold(&self, target_partition: u32, frames: u64) -> bool {
            k_placement_can_hold(target_partition, frames) != 0
        }

        /// A1b: the reply is `(manifest_len << 32) | image_len`, or the two's
        /// complement of a named AB_REFUSE_* code. Splitting it here keeps
        /// the sign test in one place instead of at every caller.
        fn app_import_at(&self, manifest_dst: u64, manifest_cap: u32,
                         image_dst: u64, image_cap: u32, extent_dst: u64,
                         extent_cap: u32, extent_index: u32)
            -> Result<(u32, u32, u32), i32> {
            let mut extent_len: u32 = 0;
            let rc = k_app_import(manifest_dst as *mut u8, manifest_cap,
                                  image_dst, image_cap, extent_dst, extent_cap,
                                  extent_index, &mut extent_len);
            let signed = rc as i64;
            if signed < 0 {
                return Err((-signed) as i32);
            }
            Ok(((rc >> 32) as u32, (rc & 0xFFFF_FFFF) as u32, extent_len))
        }

        /// A2: the reply is 0 or the two's complement of a named
        /// AB_INSTALL_* code. The OUT fields are read back only after the
        /// sign test, so a refusal is never mistaken for a slot or a
        /// sequence.
        fn app_warm_install(&self, req: &mut AppWarmInstallReq)
            -> Result<(u64, u64), i32> {
            let rc = k_app_warm_install(req as *mut AppWarmInstallReq);
            let signed = rc as i64;
            if signed < 0 {
                return Err((-signed) as i32);
            }
            Ok((req.out_slot, req.out_sequence))
        }

        fn create_mem(&self, phys_base: u64, npages: u32, perm: u32)
            -> Result<u16, i32> {
            let rc = k_cap_create_mem(phys_base, npages, perm);
            let signed = rc as i64;
            if signed < 0 {
                Err((-signed) as i32)
            } else {
                Ok(rc as u16)
            }
        }

        fn cap_map(&self, cap_idx: u16, vaddr: u64, flags: u32)
            -> Result<(), i32> {
            let rc = k_cap_map(cap_idx, vaddr, flags);
            let signed = rc as i64;
            if signed < 0 { Err((-signed) as i32) } else { Ok(()) }
        }

        fn cap_unmap(&self, cap_idx: u16, vaddr: u64) -> Result<(), i32> {
            let rc = k_cap_unmap(cap_idx, vaddr);
            let signed = rc as i64;
            if signed < 0 { Err((-signed) as i32) } else { Ok(()) }
        }

        fn env_storage_attach(&self, partition_id: u32, index: u32,
                              region_base: u64,
                              region_bytes: u64) -> Result<(), i32> {
            let rc = k_env_storage_attach(partition_id, index, region_base, region_bytes);
            if rc == ENV_STORAGE_OK as u64 { Ok(()) } else { Err(rc as i32) }
        }

        fn env_storage_restore(&self, region_base: u64) -> Result<(), i32> {
            let rc = k_env_storage_restore(region_base);
            if rc == ENV_STORAGE_OK as u64 { Ok(()) } else { Err(rc as i32) }
        }

        fn env_storage_write(&self, region_base: u64, lba: u32,
                             bytes: u32) -> Result<(), i32> {
            let rc = k_env_storage_write(region_base, lba, bytes);
            if rc == ENV_STORAGE_OK as u64 { Ok(()) } else { Err(rc as i32) }
        }

        fn env_storage_release(&self, region_base: u64) -> Result<(), i32> {
            let rc = k_env_storage_release(region_base);
            if rc == ENV_STORAGE_OK as u64 { Ok(()) } else { Err(rc as i32) }
        }

        fn sidecar_pid(&self, name: &str, partition: u32) -> u32 {
            k_sidecar_pid(name.as_ptr(), name.len() as u32, partition)
        }

        fn proc_kill(&self, pid: u32) {
            k_proc_kill(pid)
        }

        fn linux_sig_futex_deliver(&self, pid: u32, frame: &[u8; 96]) -> bool {
            k_linux_sig_futex_deliver(pid, frame.as_ptr()) == 0
        }
    }
}

/// The real kernel ABI implementation (feature `target` only).
#[cfg(feature = "target")]
pub use abi::RealKernel;
