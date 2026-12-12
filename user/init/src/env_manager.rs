//! POSIX-Environments E4: the environment manager.
//!
//! Creates one tenant POSIX environment **in a target partition** — its own
//! ramdisk driver and POSIX sidecar, each placed in that partition via
//! `SYS_SLS_CREATE_SIDECAR`'s `target_partition` (E4 part 1) over private
//! frame-pool regions. This generalises E3's system-partition tenant spawn
//! (`entry::spawn_e3_tenant_envs`) to an arbitrary partition; the ENV_CREATE
//! request path — init's dispatch loop and the control plane — drives it in
//! later E4 parts. Keeping manifest construction here, in Rust, avoids a
//! second manifest builder in kernel C (roadmap §7).

use aerosls_proto::env_proto::{
    self, EnvFrame, RegisterRegion, RegisterReply, ENV_CREATE, ENV_DESTROY, ENV_ERR_CAPACITY,
    ENV_ERR_FULL, ENV_ERR_INVAL, ENV_ERR_NOENT, ENV_ERR_NOMEM, ENV_ERR_PART, ENV_ERR_QUOTA,
    ENV_OK, ENV_REGISTER, LINUX_TASK_NAME,
    REGION_POSIX_HEAP, REGION_RD_HEAP, REGION_RD_STORAGE, TASK_LINUX,
    TASK_POSIX_SIDECAR, TASK_RAMDISK_SIDECAR,
};
use aerosls_proto::kabi::{
    Kernel, ERR_BUDGET, ERR_BUFSZ, ERR_NOMEM, ERR_NOTFOUND, ERR_PROTO, ERR_RANGE,
    ERR_REVOKED, ERR_RIGHTS, ERR_SPACE, ERR_STATE, ERR_TARGET, ERR_TIMEOUT, ERR_TYPE,
    ENV_STORAGE_ERR_IO, ENV_STORAGE_ERR_NOSLOT, ENV_STORAGE_ERR_QUOTA,
};
use alloc::vec::Vec;
use core::fmt::Write;

use crate::serial::serial_log;

use crate::{posix_manifest, ramdisk_manifest};

/// Per-environment frame budgets (must match the manifest builders' heap
/// sizes). A POSIX environment draws POSIX_HEAP_FRAMES + RD_HEAP_FRAMES +
/// RD_STORAGE_FRAMES frames up front, plus the two sidecars' image/stack
/// frames the kernel charges to the partition on create. ALL of it is charged
/// to the environment's partition: the regions by `alloc_region_in` below
/// (E4 follow-on — before it, these 1344 frames were billed to init's
/// PARTITION_SYSTEM quota), the sidecar frames by `cap_create_sidecar_in`.
pub const POSIX_HEAP_FRAMES: u64 = 1024; // 4 MiB — build_posix_manifest_tenant heap
pub const RD_HEAP_FRAMES: u64 = 64; //     256 KiB — build_ramdisk_manifest_named heap
pub const RD_STORAGE_FRAMES: u64 = 256; // 1 MiB — the private block device
pub const RD_STORAGE_BYTES: u64 = RD_STORAGE_FRAMES * 4096;

/// The shared, read-only sidecar images an environment instantiates (the boot
/// image's `ramdisk.image` / `posix.image` MEM caps — each sidecar gets its
/// own copy of the code; only heap and storage are per-instance, principle 2).
#[derive(Clone, Copy)]
pub struct EnvImages {
    pub ramdisk_kaddr: u64,
    pub ramdisk_size: u32,
    pub posix_kaddr: u64,
    pub posix_size: u32,
}

/// A created environment: the partition it lives in, its `index` (identity),
/// the private regions it owns, and init's messenger endpoints to its ramdisk
/// and POSIX sidecars.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Environment {
    pub partition: u32,
    pub index: u32,
    /// E7 increment 20: this environment carries the gate profile (the
    /// `e7_gate` build's designated index). It selects the manifest's
    /// FLAG_GATE bit AND the record's third task — the Linux tenant the
    /// sidecar spawns under `LINUX_TASK_NAME`. Kept on the environment
    /// because the registration reply is answered long after the create's
    /// local `gate` decision, and a restore must name the same task list.
    pub gate: bool,
    /// The three private regions this environment owns, kept per-environment
    /// from E5: a destroy has to hand each of them back individually (E4 only
    /// ever needed the ramdisk heap's base at create time), so all three bases
    /// are part of the environment's identity now.
    pub rd_heap: u64,
    pub rd_storage: u64,
    pub px_heap: u64,
    pub ramdisk_r: u32,
    pub ramdisk_w: u32,
    pub posix_r: u32,
    pub posix_w: u32,
}

/// Format a sidecar name (`<prefix>.<index>`) — or a short log line — into a
/// stack buffer. A name is a short prefix plus a decimal index, which fitted in
/// 32 bytes; the create-refusal line below (partition, index, kernel code and
/// its name) is the longest thing written through here, hence 192. No heap: a
/// name must not need the bump allocator.
struct NameBuf {
    buf: [u8; 192],
    len: usize,
}

impl NameBuf {
    fn new() -> NameBuf {
        NameBuf { buf: [0; 192], len: 0 }
    }
    fn as_str(&self) -> &str {
        core::str::from_utf8(&self.buf[..self.len]).unwrap_or("")
    }
}

impl Write for NameBuf {
    fn write_str(&mut self, s: &str) -> core::fmt::Result {
        let b = s.as_bytes();
        if self.len + b.len() > self.buf.len() {
            return Err(core::fmt::Error);
        }
        self.buf[self.len..self.len + b.len()].copy_from_slice(b);
        self.len += b.len();
        Ok(())
    }
}

/* The kernel's errno-style refusals (kernel/cap.h, `CAP_E*`). The CREATE path
 * returns THESE — negative — not the positive `ERR_*`/`CAP_ERR_*` family, which
 * is why the generic arm below reported a refused create as "unrecognised"
 * until the negative family was named here too. Declared locally the way
 * user/aerosls/src/req.rs and user/sidecar/src/linux.rs already declare the
 * ones they need; kabi exports only the positive family. */
const CAP_EINVAL: i32 = -1;
const CAP_EBADF: i32 = -2;
const CAP_EAGAIN: i32 = -3;
const CAP_ETABLEFULL: i32 = -4;
const CAP_ECAPREVOKED: i32 = -5;
const CAP_EALREADY: i32 = -6;
const CAP_ENOMEM: i32 = -7;
const CAP_ENOSPC: i32 = -8;
const CAP_ERANGE: i32 = -9;
const CAP_ENOSYS: i32 = -10;
const CAP_ECONFLICT: i32 = -11;
const CAP_EPERM: i32 = -12;

/// Name one kernel refusal. `create_sidecar_in` hands back the kernel's own
/// code, and the ENV_CREATE reply below folds every unrecognised one into
/// ENV_ERR_PART — "partition absent, paused, or placement refused" — which
/// says a create was refused without saying why. The reply keeps that
/// documented shape; this is what a reader (and a guard's log dump) can tell
/// the reasons apart by.
fn err_name(rc: i32) -> &'static str {
    match rc {
        CAP_EINVAL => "CAP_EINVAL: malformed request or manifest",
        CAP_EBADF => "CAP_EBADF: no such channel or cap",
        CAP_EAGAIN => "CAP_EAGAIN: would block",
        CAP_ETABLEFULL => {
            "CAP_ETABLEFULL: a table is full — cap slots, process slots or a \
             registry that a destroy did not give back"
        }
        CAP_ECAPREVOKED => "CAP_ECAPREVOKED: the cap was revoked",
        CAP_EALREADY => "CAP_EALREADY: already done",
        CAP_ENOMEM => "CAP_ENOMEM: no memory for the image, stack or page tables",
        CAP_ENOSPC => "CAP_ENOSPC: no space",
        CAP_ERANGE => "CAP_ERANGE: a count or index is out of range",
        CAP_ENOSYS => "CAP_ENOSYS: not supported",
        CAP_ECONFLICT => "CAP_ECONFLICT: the name or identity already exists",
        CAP_EPERM => "CAP_EPERM: the caller lacks sidecar authority (E2 gate)",
        ERR_NOTFOUND => "not found: no such image, target, or name",
        ERR_REVOKED => "revoked capability",
        ERR_RIGHTS => "missing right",
        ERR_RANGE => "out of range",
        ERR_BUDGET => "over budget",
        ERR_SPACE => "no space: the table or the frame pool is full",
        ERR_TARGET => "bad target: partition absent, paused, or not the caller's",
        ERR_STATE => "wrong state",
        ERR_TYPE => "wrong cap type",
        ERR_PROTO => "protocol",
        ERR_NOMEM => "no memory",
        ERR_BUFSZ => "buffer too small",
        ERR_TIMEOUT => "timeout",
        _ => "unrecognised kernel error",
    }
}

/// Log a refused create with the kernel's own code, on the drop-proof serial
/// wire. E5's recycle guard was reporting the generic reply without this, so
/// the reason a cycle stopped was only recoverable by reading the kernel.
fn log_create_refused(partition: u32, index: u32, rc: i32) {
    use core::fmt::Write as _;
    let mut w = NameBuf::new();
    let _ = core::write!(
        &mut w,
        "[ENV] create refused: partition={} index={} kernel rc={} ({})\n",
        partition,
        index,
        rc,
        err_name(rc)
    );
    serial_log(w.as_str());
}

/// Create one POSIX environment identified by `index` **in `partition`**:
/// allocate its private ramdisk heap + storage and POSIX heap from the frame
/// pool, then create its ramdisk driver (`drv.ramdisk.<index>`) and POSIX
/// sidecar (`aerosls.posix.<index>`, wired to that ramdisk) in `partition`.
/// The names are partition-scoped (E2), so environments in different
/// partitions may share an index. Returns the environment's handles, `ERR_NOMEM`
/// if the frame pool cannot back the regions, or the kernel's error if a create
/// is refused (e.g. the partition is absent/paused, or the caller is not
/// PARTITION_SYSTEM — enforced by cap_create_sidecar_in).
pub fn create_environment<K: Kernel>(
    k: &K,
    partition: u32,
    index: u32,
    images: &EnvImages,
) -> Result<Environment, i32> {
    create_environment_mode(k, partition, index, images, true)
}

/// App-Bundles A2: the SAME create as `create_environment`, minus the store
/// attach — for an environment a WARM bundle is about to occupy.
///
/// The import claims the environment's store itself (`app_bundle_install`
/// attaches it, because the extent it names is the import's to give), and it
/// refuses an environment that ALREADY owns one: a rollback over a store with
/// data in it cannot tell "an extent this call made" from "an extent that was
/// already there". So this create must not attach one. Everything else — the
/// placement pre-flight, the three regions charged to the TARGET partition,
/// both sidecars and their rollbacks — is the ordinary path, because the
/// environment the install names must be a real one.
///
/// The caller passes the region bases and channel handles back to the install;
/// the store region is `env.rd_storage` and `RD_STORAGE_BYTES`, and the install
/// attaches it on success. A refused install ends the environment
/// (`EnvManager::install_warm`).
pub fn create_environment_warm<K: Kernel>(
    k: &K,
    partition: u32,
    index: u32,
    images: &EnvImages,
) -> Result<Environment, i32> {
    create_environment_mode(k, partition, index, images, false)
}

/// The one create, with the store decision made explicit: `attach_store` is
/// false only for the warm-bundle path above.
fn create_environment_mode<K: Kernel>(
    k: &K,
    partition: u32,
    index: u32,
    images: &EnvImages,
    attach_store: bool,
) -> Result<Environment, i32> {
    // P3 increment 1: the placement pre-flight — ask the kernel the
    // CAPACITY question BEFORE the first frame is taken (kernel/cap.h's
    // SYS_SLS_PLACEMENT_CAN_HOLD, 327): "can this partition hold the whole
    // environment's private memory on this node?", answered from the two
    // counters only the kernel owns (the partition's frame quota/usage, the
    // node's free-frame count). A NO is refused BY NAME — ENV_ERR_CAPACITY,
    // never a mid-create NOMEM — with nothing allocated anywhere: E4's
    // "a refused placement allocates nothing", extended from the kernel's
    // gate to the numbers. The question covers the three regions exactly;
    // the sidecar image/stack frames the kernel charges at create ride the
    // allocator's own quota check, whose rollback is complete below.
    let env_frames = RD_HEAP_FRAMES + RD_STORAGE_FRAMES + POSIX_HEAP_FRAMES;
    if !k.placement_can_hold(partition, env_frames) {
        return Err(ENV_ERR_CAPACITY as i32);
    }

    // Private regions from the frame pool, charged to the TARGET partition
    // (E4 follow-on): the environment's heap and storage must count against
    // the tenant's frame quota, not the environment manager's — otherwise a
    // tenant is not quota-bounded for its own storage and a refused placement
    // leaves the regions on the creator. alloc_region_in returns 0 on
    // exhaustion/denial; allocate all three before creating anything so a
    // shortfall fails cleanly, with nothing half-built.
    let rd_heap = k.alloc_region_in(RD_HEAP_FRAMES, 1, partition);
    let rd_storage = k.alloc_region_in(RD_STORAGE_FRAMES, 1, partition);
    let px_heap = k.alloc_region_in(POSIX_HEAP_FRAMES, 1, partition);
    if rd_heap == 0 || rd_storage == 0 || px_heap == 0 {
        // P3 inc. 1: a shortfall mid-way leaves the earlier regions TAKEN
        // (the pre-flight shrinks the window but cannot close it — another
        // create can land between question and answer). Hand back every one
        // that succeeded: free_region_in refuses a zero base (the failure
        // value) without touching the pool, so one call per region is
        // unconditional and the failed create leaks nothing.
        k.free_region_in(rd_heap, RD_HEAP_FRAMES, partition);
        k.free_region_in(rd_storage, RD_STORAGE_FRAMES, partition);
        k.free_region_in(px_heap, POSIX_HEAP_FRAMES, partition);
        return Err(ERR_NOMEM);
    }

    // P1b: the tenant's block device stops being RAM-only here. Attach the
    // storage region under this environment's identity BEFORE anything is
    // spawned: the kernel allocates and zeroes the store's NVMe extent,
    // charges its occupancy to the TENANT's storage quota (a quota that
    // cannot cover it refuses the create — before a sidecar exists, before a
    // byte is placed), and stamps the extent into the descriptor at
    // ENV_REGISTER so a restore reattaches to this same store. The ramdisk
    // server restores from it at its handshake and write-throughs every
    // RD_WRITE from there on.
    // A2: the warm-bundle create skips this — the install claims the store,
    // and it refuses an environment that already owns one.
    if attach_store {
        if let Err(status) =
            k.env_storage_attach(partition, index, rd_storage, RD_STORAGE_BYTES)
        {
            // Refusal over partial application (v0.2 §4): nothing has been
            // spawned yet, so the three regions go straight back and this create
            // leaves no trace — a refused placement allocates nothing (E4).
            k.free_region_in(rd_heap, RD_HEAP_FRAMES, partition);
            k.free_region_in(rd_storage, RD_STORAGE_FRAMES, partition);
            k.free_region_in(px_heap, POSIX_HEAP_FRAMES, partition);
            return Err(if status == ENV_STORAGE_ERR_QUOTA {
                // The quota's own error, carried as its own code all the way to
                // the ENV_CREATE reply (v0.2 §5's demand, at the create end).
                ENV_ERR_QUOTA as i32
            } else if status == ENV_STORAGE_ERR_IO || status == ENV_STORAGE_ERR_NOSLOT {
                ERR_NOMEM
            } else {
                ENV_ERR_INVAL as i32
            });
        }
    }

    let rd_name = ramdisk_name(index);
    let px_name = posix_name(index);

    // Tenant ramdisk: its own name + private R|W storage (0x3, so the POSIX
    // sidecar can format the empty region on first mount — E3), placed in the
    // target partition.
    let rd_manifest = ramdisk_manifest::build_ramdisk_manifest_named(
        rd_name.as_str(),
        images.ramdisk_kaddr,
        images.ramdisk_size,
        rd_heap,
        rd_storage,
        RD_STORAGE_BYTES,
        0x3,
    );
    let (ramdisk_r, ramdisk_w) = k.create_sidecar_in(&rd_manifest, partition).map_err(|e| {
        // P3 inc. 1: the store is attached and the regions are taken — give
        // them back, so a create refused HERE leaves nothing held anywhere
        // (the counterpart of the attach-refusal arm above; the attach
        // happened, so the store is released before its region is freed).
        if attach_store {
            let _ = k.env_storage_release(rd_storage);
        }
        k.free_region_in(rd_heap, RD_HEAP_FRAMES, partition);
        k.free_region_in(rd_storage, RD_STORAGE_FRAMES, partition);
        k.free_region_in(px_heap, POSIX_HEAP_FRAMES, partition);
        e
    })?;

    // Tenant POSIX: tenant profile (no hardware/network — E2), wired to THIS
    // environment's ramdisk, placed in the same partition.
    //
    // E7 increment 20: on an `e7_gate` build, environment index 1 is the gate
    // profile — the SAME designation the E3 boot makes for its env 1
    // (`entry::spawn_e3_tenant_envs`), so a control-plane create of the
    // designated index produces the environment the gate harness can
    // checkpoint. Every other index (and every other build) gets the plain
    // tenant manifest, byte for byte.
    let gate = cfg!(feature = "e7_gate") && index == 1;
    let px_manifest = if gate {
        posix_manifest::build_posix_manifest_tenant_gate(
            px_name.as_str(),
            rd_name.as_str(),
            images.posix_kaddr,
            images.posix_size,
            px_heap,
        )
    } else {
        posix_manifest::build_posix_manifest_tenant(
            px_name.as_str(),
            rd_name.as_str(),
            images.posix_kaddr,
            images.posix_size,
            px_heap,
        )
    };
    let (posix_r, posix_w) = k.create_sidecar_in(&px_manifest, partition).map_err(|e| {
        // P3 inc. 1: the ramdisk already exists under its name — END it
        // first and confirm the kernel finished the job (kernel/process.c
        // DEFERS a kill whose target is RUNNING, and freeing the heap a
        // live sidecar can still execute in would be a use-after-free). Only
        // once the name no longer resolves is everything given back: the
        // store release, then the three regions. On a deferred kill the
        // regions stay HELD — a bounded leak is the right side of that
        // trade, and the deferred teardown still returns the sidecar's own
        // image/stack frames.
        let rd_pid = k.sidecar_pid(rd_name.as_str(), partition);
        if rd_pid != 0 {
            k.proc_kill(rd_pid);
        }
        if k.sidecar_pid(rd_name.as_str(), partition) == 0 {
            if attach_store {
                let _ = k.env_storage_release(rd_storage);
            }
            k.free_region_in(rd_heap, RD_HEAP_FRAMES, partition);
            k.free_region_in(rd_storage, RD_STORAGE_FRAMES, partition);
            k.free_region_in(px_heap, POSIX_HEAP_FRAMES, partition);
        }
        e
    })?;

    // App-Bundles A2: the warm install is refused at any placement other than
    // the capture's, so the placement this create landed on is a fact a boot
    // gate has to read from the CREATE (never from a constant). One line,
    // before the environment is handed back.
    let mut w = NameBuf::new();
    let _ = write!(
        w,
        "[ENV] regions partition={} index={} px_heap=0x{:x} rd_heap=0x{:x} rd_storage=0x{:x} frames={}/{}/{}\n",
        partition,
        index,
        px_heap,
        rd_heap,
        rd_storage,
        POSIX_HEAP_FRAMES,
        RD_HEAP_FRAMES,
        RD_STORAGE_FRAMES
    );
    serial_log(w.as_str());

    Ok(Environment {
        partition,
        index,
        gate,
        rd_heap,
        rd_storage,
        px_heap,
        ramdisk_r,
        ramdisk_w,
        posix_r,
        posix_w,
    })
}

/// POSIX-Environments v0.2 P1a: this environment's half of its checkpoint
/// record — the `ENV_REGISTER` reply body the kernel's env_ckpt_register_from()
/// completes with its own half (the format stamps, the console binding, and
/// where the kernel loaded each sidecar).
///
/// `env_id` is a parameter rather than a field because it is the MANAGER that
/// assigns it (`EnvManager::next_id`) and holds it beside the environment; the
/// environment itself is identified by (partition, index).
///
/// The regions are emitted kind-labelled, in the record's order (POSIX heap,
/// ramdisk heap, ramdisk storage) — NOT in `struct Environment`'s declaration
/// order, which is (rd_heap, rd_storage, px_heap). That reordering is the whole
/// reason the kind travels with the base: the kernel refuses a body whose
/// kinds are not the three distinct ones, so a reordering that forgets to move
/// the kinds is a refusal rather than a heap silently recorded as storage.
/// tests/env_register_pin_check.sh checks this function's mapping, and
/// tests/env_register_host_test.c drives the kernel's half against the same.
pub fn environment_register_reply(env_id: u32, env: &Environment) -> RegisterReply {
    let mut r = RegisterReply::empty(env.partition, env.index, env_id);

    r.n_regions = 3;
    r.regions[0] = RegisterRegion {
        base: env.px_heap,
        frames: POSIX_HEAP_FRAMES as u32,
        kind: REGION_POSIX_HEAP,
    };
    r.regions[1] = RegisterRegion {
        base: env.rd_heap,
        frames: RD_HEAP_FRAMES as u32,
        kind: REGION_RD_HEAP,
    };
    r.regions[2] = RegisterRegion {
        base: env.rd_storage,
        frames: RD_STORAGE_FRAMES as u32,
        kind: REGION_RD_STORAGE,
    };

    // init's four messenger endpoints, in the same order the create path
    // created them (ramdisk R|W, then POSIX R|W) so a reader of the record can
    // tell which end is which without a second field.
    r.n_chans = 4;
    r.chans = [env.ramdisk_r, env.ramdisk_w, env.posix_r, env.posix_w];

    // The two sidecars, by the very names `create_environment` registered them
    // under — the same one-source-of-truth helpers `kill_environment` resolves
    // them with, so a restore that re-registers these names lands on the same
    // sidecars the teardown would have.
    let rd = ramdisk_name(env.index);
    let px = posix_name(env.index);
    r.set_task(0, rd.as_str(), TASK_RAMDISK_SIDECAR);
    r.set_task(1, px.as_str(), TASK_POSIX_SIDECAR);
    // E7 increment 20: the gate profile's third task. The NAME is identity
    // (the sidecar spawns exactly this tenant, and the kernel's stamp at that
    // spawn requires the name to match); the ENTRY/STACK are not init's to
    // state — the task does not exist yet — so the kernel fills them
    // (env_ckpt_linux_task_stamp) before any checkpoint can write the record.
    // Naming it HERE, from the same `gate` bit that selected the manifest, is
    // what makes a replay's create name the same task list: both boots derive
    // it from the profile, never from whatever happened to be spawned.
    if env.gate {
        r.set_task(2, LINUX_TASK_NAME, TASK_LINUX);
    }
    r
}

/// The ramdisk sidecar's registry name for environment `index`. Built in one
/// place so the name registered at create and the name resolved at destroy
/// cannot drift apart — the destroy path finds a sidecar by exactly the name
/// create gave it. Names are partition-scoped (E2), so `index` alone
/// identifies the environment within its own partition.
fn ramdisk_name(index: u32) -> NameBuf {
    let mut n = NameBuf::new();
    let _ = write!(n, "drv.ramdisk.{}", index);
    n
}

/// The POSIX sidecar's registry name for environment `index` (see
/// `ramdisk_name`).
fn posix_name(index: u32) -> NameBuf {
    let mut n = NameBuf::new();
    let _ = write!(n, "aerosls.posix.{}", index);
    n
}

/// End an environment: kill its two sidecars by the names it registered, and
/// report the pids that were live (0 for one that was not).
///
/// Killing and releasing are separate steps on purpose. The kernel DEFERS a
/// kill whose target is RUNNING at the time (kernel/process.c marks it
/// `pending_teardown` and finishes at the next schedule, so it never frees
/// page tables the running CPU is using). Releasing an environment's heap
/// while a sidecar can still execute in it would be a use-after-free, so the
/// caller must confirm the sidecars are gone — `sidecar_pid` is that test —
/// before calling `reclaim_environment`.
///
/// The pids are resolved BEFORE the kill, because a kill of a parked sidecar
/// drops its registry entry inside the syscall: afterwards the name resolves
/// to nothing and the pid would be lost. They are kept in `Reclaim` so a
/// deferred teardown can tell "my sidecar is still running" from "my sidecar
/// died and a newer environment registered the same name".
pub fn kill_environment<K: Kernel>(k: &K, env: &Environment) -> (u32, u32) {
    let rd = ramdisk_name(env.index);
    let px = posix_name(env.index);
    let rd_pid = k.sidecar_pid(rd.as_str(), env.partition);
    let px_pid = k.sidecar_pid(px.as_str(), env.partition);
    if rd_pid != 0 {
        k.proc_kill(rd_pid);
    }
    if px_pid != 0 {
        k.proc_kill(px_pid);
    }
    (rd_pid, px_pid)
}

/// Release an environment's three private regions back to its OWN partition —
/// the same partition `alloc_region_in` charged, so the tenant's frame usage
/// returns exactly to where the create left it. Only call this once both
/// sidecars are provably gone (see `kill_environment`). Returns true when all
/// three releases succeeded; a region whose frames were already free is not an
/// error (the frame pool skips them), so a retry after a partial failure is
/// safe.
pub fn reclaim_environment<K: Kernel>(k: &K, env: &Environment) -> bool {
    let mut ok = true;
    // P1b: the durable store goes FIRST, while its region's base is still a
    // name the directory can be looked up by — release hands the extent back
    // to the band and the charged pages back to the tenant's quota. A store
    // that never attached (the system ramdisk's shape) answers NOENT, which
    // is not a failure here.
    let _ = k.env_storage_release(env.rd_storage);
    ok &= k.free_region_in(env.rd_heap, RD_HEAP_FRAMES, env.partition);
    ok &= k.free_region_in(env.rd_storage, RD_STORAGE_FRAMES, env.partition);
    ok &= k.free_region_in(env.px_heap, POSIX_HEAP_FRAMES, env.partition);
    ok
}

/// Release init's own channel ends to an environment's two sidecars.
///
/// The roadmap's §8 bullet is explicit — "`env destroy`: `init` kills the
/// environment's sidecars; the registry drops their names; **channels
/// close**" — and this is the half that does not happen by itself. A sidecar's
/// death drops the SIDECAR's ends (cap_table_teardown), but init's four
/// messenger handles (`ramdisk_r`/`ramdisk_w`/`posix_r`/`posix_w`) live in
/// init's own cap table and would otherwise be held for the rest of the boot.
/// The kernel keeps a channel object alive while any holder exists and only
/// recycles its slot when the object dies, so a leaked pair is a leaked
/// channel — forever. Measured, not argued: with the ends held,
/// `tests/env_recycle_boot_check.sh`'s loop died at the twelfth environment
/// with `[SIDECAR] create: chan_create failed (-7)` (CAP_ENOMEM: the kernel's
/// 64-channel space), while nothing else was leaking at all.
///
/// `cap_revoke` rather than `close`: `close` only marks an endpoint closed and
/// leaves the cap held (so the object — and the slot — survives), which is why
/// the kernel's console service uses `cap_revoke` to release ITS end of a
/// dead sidecar's console channel. Revoking the object also invalidates the
/// peer's end, which is correct here: the environment is ending. A failure is
/// ignored — the cap may already be gone (the peer revoked first), and a
/// teardown is not the place to insist.
pub fn close_environment_ends<K: Kernel>(k: &K, env: &Environment) {
    for h in [env.ramdisk_r, env.ramdisk_w, env.posix_r, env.posix_w] {
        let _ = k.cap_revoke(h);
    }
}

/// An environment whose sidecars were killed, together with the pids that were
/// live when they were. `pending` is non-zero only for the window between a
/// deferred kill and the schedule tick that finishes it.
pub struct Reclaim {
    pub env: Environment,
    pub ramdisk_pid: u32,
    pub posix_pid: u32,
}

/// Is the sidecar we killed under `pid` gone? True when it was never live
/// (pid 0 — nothing to wait for), when the name no longer resolves at all, or
/// when it resolves to a DIFFERENT pid, which means our sidecar's entry was
/// dropped and the name now belongs to a newer environment. That last case is
/// why the pid is remembered: reclamation must never wait on — or worse, act
/// on — a process that merely inherited the name.
fn sidecar_gone<K: Kernel>(k: &K, name: &str, partition: u32, pid: u32) -> bool {
    if pid == 0 {
        return true;
    }
    let now = k.sidecar_pid(name, partition);
    now == 0 || now != pid
}

/// Are BOTH of an environment's sidecars gone from the partition's registry?
/// This is the liveness question `sidecar_gone` cannot ask: there, pid 0 means
/// "there was nothing live to kill", which is not the same as "the sidecar is
/// gone now".
fn sidecars_absent<K: Kernel>(k: &K, env: &Environment) -> bool {
    let rd = ramdisk_name(env.index);
    let px = posix_name(env.index);
    k.sidecar_pid(rd.as_str(), env.partition) == 0
        && k.sidecar_pid(px.as_str(), env.partition) == 0
}

/// What one attempt to finish a deferred teardown achieved.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ReclaimStep {
    /// Both sidecars are gone and every region went back to the partition.
    Released,
    /// A sidecar is still live (the kernel had to DEFER the kill because its
    /// target was RUNNING) — nothing may be released yet; retry later.
    Waiting,
    /// Both sidecars are gone but the regions could not be handed back. The
    /// only way that happens is that the environment's partition no longer
    /// exists — the kernel refuses a release into a partition that is not
    /// active before it touches the bitmap, and by then
    /// `partition_reclaim_all_frames()` has already returned every frame. The
    /// frames are therefore not ours to return and no retry can succeed, so
    /// the teardown is finished (nothing is left to do) rather than pending.
    Abandoned,
}

/// Finish one environment's teardown: release its regions if both sidecars are
/// really gone, otherwise leave everything alone and report that it is not
/// done. Never partially releases, and never re-kills — the kill has already
/// been issued; this only waits for the kernel to finish it.
pub fn try_reclaim<K: Kernel>(k: &K, r: &Reclaim) -> ReclaimStep {
    let rd = ramdisk_name(r.env.index);
    let px = posix_name(r.env.index);
    if !sidecar_gone(k, rd.as_str(), r.env.partition, r.ramdisk_pid)
        || !sidecar_gone(k, px.as_str(), r.env.partition, r.posix_pid)
    {
        return ReclaimStep::Waiting;
    }
    // Both sidecars are gone, so the messenger channels are dead ends:
    // release init's ends too (E5's "channels close"). This is the same
    // gate as the region release on purpose — nothing about an environment
    // whose sidecar can still RUN is torn down, channels included.
    close_environment_ends(k, &r.env);
    if reclaim_environment(k, &r.env) {
        ReclaimStep::Released
    } else {
        ReclaimStep::Abandoned
    }
}

/// The environment manager's state: the images every environment instantiates,
/// the environments created so far (each with its assigned id, kept for
/// `ENV_DESTROY` — E5), the ones whose teardown the kernel has not finished
/// yet, and a bound on how many may coexist. init owns one of these and drives
/// it from the ENV request channel (E4 part 3).
pub struct EnvManager {
    images: EnvImages,
    envs: Vec<(u32, Environment)>,
    /// Environments killed but not yet reclaimed. Drained by `reap`, which
    /// every request runs first, so a deferred teardown lands within a tick of
    /// the kill. Empty at rest.
    reclaiming: Vec<Reclaim>,
    next_id: u32,
    max_envs: usize,
    /// Environments dropped by `forget_dead_environments` because a partition
    /// teardown ended them without an ENV_DESTROY — counted so init can say so
    /// once per request instead of losing the event.
    ended_without_destroy: u32,
}

impl EnvManager {
    pub fn new(images: EnvImages, max_envs: usize) -> EnvManager {
        EnvManager {
            images,
            envs: Vec::new(),
            reclaiming: Vec::new(),
            next_id: 1,
            max_envs,
            ended_without_destroy: 0,
        }
    }

    /// The environments created so far, as `(env_id, environment)`.
    pub fn environments(&self) -> &[(u32, Environment)] {
        &self.envs
    }

    /// App-Bundles A2: create an environment with the ordinary create, then
    /// install the boot's WARM bundle into it through 331
    /// (`crate::app_warm`).
    ///
    /// This is the ring-3 caller. The request's placement, channels and store
    /// come from the create's OWN return value (`create_environment_warm`),
    /// never from a constant this function supplies, and the `env_id` is the
    /// one the manager will keep beside the environment. A refused install
    /// ends the environment — the create already made two sidecars and three
    /// regions, and a refusal must not leave them behind — and returns the
    /// kernel's named code. `console_id` is the environment's E6 binding, which
    /// the kernel stamps as the index (`env_service.c`).
    pub fn install_warm<K: Kernel>(
        &mut self,
        k: &K,
        partition: u32,
        index: u32,
        console_id: u32,
    ) -> Result<u32, i32> {
        if self.envs.len() >= self.max_envs {
            return Err(ENV_ERR_FULL as i32);
        }
        if self
            .envs
            .iter()
            .any(|(_, e)| e.partition == partition && e.index == index)
        {
            return Err(ENV_ERR_INVAL as i32);
        }
        let env = create_environment_warm(k, partition, index, &self.images)?;
        let id = self.next_id;
        match crate::app_warm::install(k, &env, id, console_id) {
            Ok(done) => {
                self.next_id = self.next_id.wrapping_add(1);
                self.envs.push((id, env));
                let mut w = NameBuf::new();
                let _ = write!(
                    w,
                    "[BUNDLE] warm install: env {} in partition {} slot {} sequence {}",
                    id, partition, done.0, done.1
                );
                serial_log(w.as_str());
                Ok(id)
            }
            Err(e) => {
                // The install refused the bundle after the create succeeded.
                // End what the create made: both sidecars are killed and its
                // three regions go back, exactly as a failed create unwinds.
                let (ramdisk_pid, posix_pid) = kill_environment(k, &env);
                let pending = Reclaim { env, ramdisk_pid, posix_pid };
                if try_reclaim(k, &pending) == ReclaimStep::Waiting {
                    self.reclaiming.push(pending);
                }
                let mut w = NameBuf::new();
                let _ = write!(
                    w,
                    "[BUNDLE] warm install refused in partition {} index {}: code {}",
                    partition, index, e
                );
                serial_log(w.as_str());
                Err(e)
            }
        }
    }

    /// Environments whose teardown is still outstanding — zero except in the
    /// window between a kill of a RUNNING sidecar and the schedule tick that
    /// finishes its teardown.
    pub fn pending_reclaims(&self) -> usize {
        self.reclaiming.len()
    }

    /// Finish any teardown the kernel deferred, and return how many are still
    /// outstanding. Idempotent and free when nothing is pending, so every
    /// request runs it first: the environments that need it were killed on an
    /// earlier request, and this is the tick that releases their frames.
    ///
    /// An `Abandoned` step is NOT pushed back: retrying it would be an endless
    /// loop on an environment whose partition no longer exists (see
    /// `ReclaimStep::Abandoned`).
    pub fn reap<K: Kernel>(&mut self, k: &K) -> usize {
        if self.reclaiming.is_empty() {
            return 0;
        }
        let pending = core::mem::take(&mut self.reclaiming);
        for r in pending {
            if try_reclaim(k, &r) == ReclaimStep::Waiting {
                self.reclaiming.push(r);
            }
        }
        self.reclaiming.len()
    }

    /// How many environments a partition teardown has ended from under the
    /// manager (they are already out of the table; this is the running count,
    /// for init's log).
    pub fn ended_without_destroy(&self) -> u32 {
        self.ended_without_destroy
    }

    /// Drop every environment whose sidecars are both gone without an
    /// ENV_DESTROY having been asked for, and return how many were dropped.
    ///
    /// The event this handles is the roadmap §8 bullet: `partition destroy`
    /// kills every process in the partition, so the environment's two sidecars
    /// simply CEASE — their registry entries go (cap_table_teardown drops a
    /// sidecar's entry as its first action) and their channels to init report
    /// the peer's death. Read through the name lookup rather than a channel
    /// close, because that lookup is the same liveness test the destroy path
    /// already depends on, and a non-blocking close peek is not in the ABI.
    ///
    /// Two things must hold and both are asserted in this module's tests:
    ///
    ///   1. **The regions are released only if they are still ours.** The
    ///      teardown that killed the sidecars may have been a partition
    ///      destroy, which already returned every frame
    ///      (`partition_reclaim_all_frames`); the kernel refuses a release into
    ///      a partition that is not active *before* it touches the frame
    ///      bitmap, so the attempt is safe and its refusal is the signal that
    ///      there is nothing left to return. When the sidecars died in a LIVE
    ///      partition (something else killed them), the release succeeds and
    ///      the frames do not leak.
    ///   2. **Nothing is restarted.** Tenant environments have no respawn path
    ///      at all — the Device Manager watchdog respawns the DM and the
    ///      supervisor loop respawns the SYSTEM POSIX sidecar, but an
    ///      environment's sidecars come into existence only through
    ///      `create_environment`, which only an ENV_CREATE request calls. An
    ///      environment that ends is ended (roadmap §8).
    pub fn forget_dead_environments<K: Kernel>(&mut self, k: &K) -> usize {
        let before = self.envs.len();
        self.envs.retain(|(_, env)| {
            if !sidecars_absent(k, env) {
                return true;
            }
            // Refused (and therefore a no-op) when the partition is gone;
            // the release that matters when it is not. Either way the entry
            // goes: the environment is over.
            let _ = reclaim_environment(k, env);
            // ...and so do init's channel ends to it, for the same reason the
            // destroy path does it: the channels are dead, and a held end
            // keeps the kernel's channel slot for the life of the boot.
            close_environment_ends(k, env);
            false
        });
        let forgotten = before - self.envs.len();
        self.ended_without_destroy = self.ended_without_destroy.wrapping_add(forgotten as u32);
        forgotten
    }

    /// Handle one ENV request (`env_proto`): parse the frame + body, act, and
    /// write the reply — an `EnvFrame` echoing the request type plus a uniform
    /// `{status, env_id, partition}` body — into `reply`, returning its length
    /// (0 if `reply` is too small). A malformed request is answered
    /// `ENV_ERR_INVAL`; a create is placed in the requested partition via
    /// `create_environment` (so the kernel's E4 gate authorises the placement).
    pub fn handle_request<K: Kernel>(&mut self, k: &K, req: &[u8], reply: &mut [u8]) -> usize {
        // Finish any teardown the kernel deferred on an earlier request before
        // serving this one, so a destroyed environment's frames come back
        // within a tick of the kill. Idempotent and free when nothing is
        // pending.
        self.reap(k);
        // And clear out anything a partition teardown ended from under us (a
        // `partition destroy` kills an environment's sidecars without an
        // ENV_DESTROY ever being asked for). Same reason for running it here:
        // every request is a tick, and this is free when nothing is dead.
        self.forget_dead_environments(k);
        let frame = match EnvFrame::parse(req) {
            Some(f) => f,
            None => return self.reply(reply, ENV_CREATE, ENV_ERR_INVAL, 0, 0),
        };
        let body = &req[EnvFrame::SIZE..];
        match frame.ty {
            ENV_CREATE => {
                let (partition, index) = match env_proto::parse_create_body(body) {
                    Some(v) => v,
                    None => return self.reply(reply, ENV_CREATE, ENV_ERR_INVAL, 0, 0),
                };
                // Idempotent by identity: an environment at (partition, index)
                // that already stands IS the answer to this create.
                //
                // The caller cannot tell "created" from "created, but my reply
                // missed the deadline": env_service_create() returns -1 either
                // way (kernel/env_service.c drains the stale reply and retries on
                // the next sweep), and the migrate restore's REFUSE_CREATE arm
                // then retried ENV_CREATE on the following period — under load on
                // the 3-node TCG cluster that first reply did arrive late, so the
                // retry reached here with the environment already built. Without
                // this arm it built a SECOND one at the same identity: two
                // sidecars both named aerosls.posix.<index> (the later one
                // shadowing the first in cap's name registry), ~1700 frames
                // charged twice, and — because placement on this OS is a
                // deterministic function of the ascending frame watermark — the
                // retry's regions landed one environment past the staged bases,
                // where the restore's placement gate refused every remaining
                // attempt ("fresh environment landed off the staged bases",
                // guard env_migrate_confirm_live, 2026-10-26). Answering with the
                // environment that already exists makes the retry converge on the
                // same frames instead of allocating past them.
                //
                // Nothing stale can be handed back: `forget_dead_environments`
                // ran above, so an entry here has live sidecars. Placed before
                // the capacity check because an identity that already exists
                // needs no new room.
                if let Some(pos) = self
                    .envs
                    .iter()
                    .position(|(_, e)| e.partition == partition && e.index == index)
                {
                    let id = self.envs[pos].0;
                    return self.reply(reply, ENV_CREATE, ENV_OK, id, partition);
                }
                if self.envs.len() >= self.max_envs {
                    return self.reply(reply, ENV_CREATE, ENV_ERR_FULL, 0, partition);
                }
                match create_environment(k, partition, index, &self.images) {
                    Ok(env) => {
                        let id = self.next_id;
                        self.next_id = self.next_id.wrapping_add(1);
                        self.envs.push((id, env));
                        self.reply(reply, ENV_CREATE, ENV_OK, id, partition)
                    }
                    Err(ERR_NOMEM) => self.reply(reply, ENV_CREATE, ENV_ERR_NOMEM, 0, partition),
                    // P3 inc. 1: the placement pre-flight refused BEFORE the
                    // first frame — its own code, so a caller can tell "this
                    // node/partition cannot hold another environment" from a
                    // mid-create NOMEM (whose partial allocations have been
                    // rolled back).
                    Err(e) if e == ENV_ERR_CAPACITY as i32 => {
                        self.reply(reply, ENV_CREATE, ENV_ERR_CAPACITY, 0, partition)
                    }
                    // P1b: the create's durable store does not fit the
                    // tenant's storage quota — named as the quota's own
                    // refusal, ahead of the generic arms, because "the disk
                    // is over quota" and "the frame pool said no" are
                    // different answers to an operator (v0.2 §5).
                    Err(e) if e == ENV_ERR_QUOTA as i32 =>
                        self.reply(reply, ENV_CREATE, ENV_ERR_QUOTA, 0, partition),
                    // The arms above match this module's OWN positive markers
                    // (ERR_NOMEM 11, ENV_ERR_CAPACITY 8, ENV_ERR_QUOTA 7), which
                    // create_environment() returns for its own refusals. A
                    // refusal that comes from the KERNEL arrives instead as the
                    // errno-style NEGATIVE CAP_E* family (kernel/cap.h), which
                    // none of them matched — so a create that genuinely could
                    // not be backed was answered "partition absent, paused, or
                    // placement refused". These say what the kernel said: the
                    // page tables, image or stack could not be backed
                    // (CAP_ENOMEM, e.g. cap.c's `!new_cr3`), or a helper's frame
                    // charge found no space (CAP_ENOSPC). Both keep the reply
                    // codes' own words ("frame pool exhausted", "insufficient
                    // frame capacity"), so nothing a guard reads changes meaning.
                    Err(CAP_ENOMEM) => {
                        self.reply(reply, ENV_CREATE, ENV_ERR_NOMEM, 0, partition)
                    }
                    Err(CAP_ENOSPC) => {
                        self.reply(reply, ENV_CREATE, ENV_ERR_CAPACITY, 0, partition)
                    }
                    // Any other kernel error is a refused placement: an absent or
                    // paused partition, a caller the E4 gate denied, or a table
                    // the kernel could not extend (CAP_ETABLEFULL — the process
                    // table, which is not this manager's environment table, so it
                    // keeps ENV_ERR_PART rather than the misleading ENV_ERR_FULL).
                    // Name the kernel's own code on the serial wire before
                    // answering, so the reason is not lost.
                    Err(e) => {
                        log_create_refused(partition, index, e);
                        self.reply(reply, ENV_CREATE, ENV_ERR_PART, 0, partition)
                    }
                }
            }
            ENV_DESTROY => {
                let (env_id, partition) = match env_proto::parse_destroy_body(body) {
                    Some(v) => v,
                    None => return self.reply(reply, ENV_DESTROY, ENV_ERR_INVAL, 0, 0),
                };
                // An unknown id is reported as such rather than silently
                // succeeding: "destroyed" and "there was nothing there" are
                // different answers to a caller, and this is the only way it
                // can tell them apart.
                let pos = match self.envs.iter().position(|(id, _)| *id == env_id) {
                    Some(p) => p,
                    None => return self.reply(reply, ENV_DESTROY, ENV_ERR_NOENT, env_id, partition),
                };
                // The request names the partition the environment must be in
                // (`POST /api/partition/{id}/env/destroy`), so a mismatch is a
                // malformed request, not a destroy: refuse it with the
                // environment left exactly as it was. Without this the env id
                // alone would identify the target and the route's {id} would
                // be decoration — a caller could end partition B's
                // environment through a path naming partition A.
                if self.envs[pos].1.partition != partition {
                    return self.reply(reply, ENV_DESTROY, ENV_ERR_INVAL, env_id, partition);
                }
                let (_, env) = self.envs.remove(pos);
                let partition = env.partition;
                let (ramdisk_pid, posix_pid) = kill_environment(k, &env);
                let pending = Reclaim { env, ramdisk_pid, posix_pid };
                // Usually the environment's sidecars are parked (an idle
                // environment is a blocked process), so the kill tears them
                // down inside the syscall and this releases the frames right
                // now. When they are not — a sidecar RUNNING at the moment of
                // the kill — the kernel defers the teardown, the regions stay
                // taken, and `reap` releases them on a later request. Both
                // answers are ENV_OK: the environment IS being ended; only its
                // memory accounting is a tick behind.
                if try_reclaim(k, &pending) == ReclaimStep::Waiting {
                    self.reclaiming.push(pending);
                }
                self.reply(reply, ENV_DESTROY, ENV_OK, env_id, partition)
            }
            // P1a: hand the kernel this environment's half of its checkpoint
            // record. The reply is NOT the uniform status body -- it is the
            // registration itself (env_proto::RegisterReply), so it is written
            // here rather than through reply().
            ENV_REGISTER => {
                let (env_id, partition) = match env_proto::parse_register_body(body) {
                    Some(v) => v,
                    None => return self.reply(reply, ENV_REGISTER, ENV_ERR_INVAL, 0, 0),
                };
                // Same identity rules as ENV_DESTROY: an unknown id is NOENT,
                // and a request naming the wrong partition is malformed — the
                // registration must describe the environment the caller named,
                // never one behind a different partition's route.
                let pos = match self.envs.iter().position(|(id, _)| *id == env_id) {
                    Some(p) => p,
                    None => return self.reply(reply, ENV_REGISTER, ENV_ERR_NOENT, env_id, partition),
                };
                if self.envs[pos].1.partition != partition {
                    return self.reply(reply, ENV_REGISTER, ENV_ERR_INVAL, env_id, partition);
                }
                let reg = environment_register_reply(env_id, &self.envs[pos].1);
                let hdr = EnvFrame::new(ENV_REGISTER, false).encode();
                let reg_body = reg.encode();
                let n = hdr.len() + reg_body.len();
                if reply.len() < n {
                    // A reply buffer too small is a caller bug, not an answer
                    // to send short: a TRUNCATED registration is exactly the
                    // half-applied record the kernel refuses, so send nothing
                    // and let its round trip time out.
                    return 0;
                }
                reply[..hdr.len()].copy_from_slice(&hdr);
                reply[hdr.len()..n].copy_from_slice(&reg_body);
                n
            }
            other => self.reply(reply, other, ENV_ERR_INVAL, 0, 0),
        }
    }

    fn reply(&self, reply: &mut [u8], ty: u16, status: u16, env_id: u32, partition: u32) -> usize {
        let hdr = EnvFrame::new(ty, status != ENV_OK).encode();
        let body = env_proto::encode_reply_body(status, env_id, partition);
        let n = hdr.len() + body.len();
        if reply.len() < n {
            return 0;
        }
        reply[..hdr.len()].copy_from_slice(&hdr);
        reply[hdr.len()..n].copy_from_slice(&body);
        n
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::sim::SimKernel;
    use aerosls_proto::manifest::{parse_manifest, CapKind};

    fn images() -> EnvImages {
        EnvImages {
            ramdisk_kaddr: 0x3000_0000,
            ramdisk_size: 0x8000,
            posix_kaddr: 0x3100_0000,
            posix_size: 0x40000,
        }
    }

    #[test]
    fn creates_ramdisk_and_posix_in_the_target_partition() {
        let k = SimKernel::new();
        let env = create_environment(&k, 5, 3, &images()).expect("environment created");

        assert_eq!(env.partition, 5);
        assert_eq!(env.index, 3);

        // Three private regions were allocated with the environment budgets —
        // and each of them charged to the TARGET partition. This is the
        // assertion that bites when the charging reverts to the caller: an
        // `alloc_region(...)` call here would record partition 0 ("the
        // caller's") for all three while the region sizes stayed identical.
        let regions = k.regions();
        assert_eq!(regions.len(), 3);
        assert_eq!(regions[0], (RD_HEAP_FRAMES, 1, 5));
        assert_eq!(regions[1], (RD_STORAGE_FRAMES, 1, 5));
        assert_eq!(regions[2], (POSIX_HEAP_FRAMES, 1, 5));
        assert!(regions.iter().all(|r| r.2 == env.partition),
                "every environment region is charged to the environment's partition");

        // Two sidecars were created, BOTH targeting partition 5.
        let created = k.created();
        assert_eq!(created.len(), 2);
        assert_eq!(created[0].1, 5, "ramdisk targets the requested partition");
        assert_eq!(created[1].1, 5, "POSIX targets the requested partition");

        // The ramdisk manifest carries this environment's name and its own
        // private, writable storage region.
        let rd = parse_manifest(&created[0].0).unwrap();
        assert_eq!(rd.name, Some("drv.ramdisk.3"));
        let storage = rd.find_cap("storage").expect("storage cap");
        assert_eq!(storage.rights, 0x3);
        assert!(matches!(storage.kind,
            CapKind::Mem { base, .. } if base == env.rd_storage));

        // The POSIX manifest carries this environment's name, its heap, and a
        // ramdisk channel wired to THIS environment's ramdisk (partition-scoped
        // resolution by E2 lets the index repeat across partitions).
        let px = parse_manifest(&created[1].0).unwrap();
        assert_eq!(px.name, Some("aerosls.posix.3"));
        assert_eq!(px.find_cap("ramdisk").unwrap().kind,
                   CapKind::Chan { peer: Some("drv.ramdisk.3"), flags: 0 });
        // The tenant profile carries no hardware caps. Its network cap —
        // P2's first increment — peers at the kernel-owned service, and the
        // system partition's sidecar is never named (the system-peer tooth).
        for absent in ["uart", "irq.timer.0", "nic0.bar0"] {
            assert!(px.find_cap(absent).is_none());
        }
        assert_eq!(px.find_cap("network").unwrap().kind,
                   CapKind::Chan { peer: Some("kernel.net.socket"), flags: 0 });
    }

    #[test]
    fn two_environments_get_distinct_names_and_storage() {
        let k = SimKernel::new();
        let a = create_environment(&k, 5, 1, &images()).unwrap();
        let b = create_environment(&k, 7, 1, &images()).unwrap();

        // Same index (1) in different partitions — distinct storage regions,
        // and each sidecar targets its own partition.
        assert_ne!(a.rd_storage, b.rd_storage);
        let created = k.created();
        assert_eq!(created.len(), 4);
        assert_eq!(created[0].1, 5);
        assert_eq!(created[2].1, 7);
        // Both name their ramdisk "drv.ramdisk.1" — the collision is resolved
        // by the partition, not the name (E2 scoped registry).
        assert_eq!(parse_manifest(&created[0].0).unwrap().name, Some("drv.ramdisk.1"));
        assert_eq!(parse_manifest(&created[2].0).unwrap().name, Some("drv.ramdisk.1"));
    }

    #[test]
    fn region_exhaustion_fails_before_creating_anything() {
        // A sim that hands out no regions (alloc_region == 0) makes the create
        // fail with ERR_NOMEM and spawn nothing.
        let k = SimKernel::new();
        k.set_regions_exhausted(true);
        assert_eq!(create_environment(&k, 5, 1, &images()), Err(ERR_NOMEM));
        assert_eq!(k.created().len(), 0);
        // P3 inc. 1: even this arm now hands back whatever DID succeed
        // (here: nothing, since every attempt failed).
        assert!(k.freed_regions().is_empty());
    }

    // ── P3 increment 1: the placement gate — refused before the first frame ──
    /// The whole environment's private memory: the three regions the create
    /// takes up front (1344 frames — E4's own count, the number the pre-flight
    /// asks the kernel about).
    const ENV_FRAMES: u64 = RD_HEAP_FRAMES + RD_STORAGE_FRAMES + POSIX_HEAP_FRAMES;

    #[test]
    fn placement_pre_flight_runs_before_anything_is_taken() {
        // The allow side: with quota headroom the create succeeds — and the
        // evidence the gate actually RAN is the question itself, asked
        // exactly once, about the target partition, with the whole demand.
        // This is the tooth that bites when the pre-flight is deleted: a
        // create that never asked has no query to show.
        let k = SimKernel::new();
        k.set_partition_frame_quota(5, 2 * ENV_FRAMES, 0);
        let env = create_environment(&k, 5, 1, &images()).expect("create succeeds under quota");
        assert_eq!(k.placement_queries(), alloc::vec![(5, ENV_FRAMES)]);
        assert_eq!(env.partition, 5);
        assert_eq!(k.regions().len(), 3, "the three regions were taken under quota");
        assert_eq!(k.created().len(), 2);
    }

    #[test]
    fn refused_placement_allocates_nothing() {
        // Quota refusal: usage + demand exceeds partition 5's frame quota.
        // Refused BY NAME — and not one frame, sidecar, or store attach is
        // taken anywhere: a refused placement allocates nothing (E4's rule,
        // extended from the kernel's gate to the numbers).
        let k = SimKernel::new();
        k.set_partition_frame_quota(5, ENV_FRAMES, 1); // 1 + ENV_FRAMES > ENV_FRAMES
        assert_eq!(
            create_environment(&k, 5, 1, &images()),
            Err(ENV_ERR_CAPACITY as i32)
        );
        // The question named the RIGHT partition with the WHOLE demand.
        assert_eq!(k.placement_queries(), alloc::vec![(5, ENV_FRAMES)]);
        assert!(k.regions().is_empty(), "not one region was even attempted");
        assert!(k.created().is_empty(), "no sidecar was created");
        assert!(k.sidecars().is_empty(), "no sidecar was registered");
    }

    #[test]
    fn node_capacity_refusal_is_the_same_named_refusal() {
        // The other half of the arithmetic: quota unlimited, but the NODE
        // cannot back the demand — one frame short refuses, exactly enough
        // holds. Both refusals are the pre-flight's own ENV_ERR_CAPACITY,
        // never the generic ENV_ERR_PART.
        let k = SimKernel::new();
        k.set_placement_free(ENV_FRAMES - 1);
        assert_eq!(
            create_environment(&k, 7, 1, &images()),
            Err(ENV_ERR_CAPACITY as i32)
        );
        assert!(k.regions().is_empty() && k.created().is_empty());
        k.set_placement_free(ENV_FRAMES);
        assert!(create_environment(&k, 7, 1, &images()).is_ok());
    }

    #[test]
    fn capacity_refusal_is_named_through_the_request_path() {
        // The reply a caller sees over the ENV channel: ENV_ERR_CAPACITY by
        // name (never a generic ENV_ERR_PART), env_id 0, and nothing in the
        // manager's table.
        let k = SimKernel::new();
        k.set_partition_frame_quota(5, 16, 0);
        let mut mgr = EnvManager::new(images(), 8);
        let mut reply = [0u8; 64];
        let n = mgr.handle_request(&k, &create_req(5, 1), &mut reply);
        let (status, env_id, partition) = reply_status(&reply, n);
        assert_eq!(status, ENV_ERR_CAPACITY);
        assert_eq!((env_id, partition), (0, 5));
        assert!(mgr.environments().is_empty());
        assert!(k.regions().is_empty(), "the refusal allocated nothing");
        assert_eq!(k.placement_queries(), alloc::vec![(5, ENV_FRAMES)]);
    }

    #[test]
    fn shortfall_mid_way_rolls_back_what_succeeded() {
        // The frame pool refuses from the SECOND region on: the first is
        // taken, the rest are not — and the create hands the taken one back,
        // so a failed create leaks nothing. (Before P3 inc. 1 this arm
        // returned NOMEM with the earlier regions still charged to the
        // tenant — the leak the pre-flight alone cannot close, because
        // another create can land between question and answer.)
        let k = SimKernel::new();
        k.set_region_fail_after(1);
        assert_eq!(create_environment(&k, 5, 1, &images()), Err(ERR_NOMEM));
        let freed = k.freed_regions();
        assert_eq!(freed, alloc::vec![(0x1000_0000, RD_HEAP_FRAMES, 5)],
                   "the one region that succeeded went back to the tenant partition");
        assert!(k.created().is_empty());
    }

    #[test]
    fn second_sidecar_failure_ends_the_first_and_releases_everything() {
        // The ramdisk is created; the POSIX sidecar's create is refused. The
        // rollback ends the half-created ramdisk (confirming the kill landed
        // — a live sidecar's heap must never be freed under it), releases
        // the store attach, and gives the three regions back.
        let k = SimKernel::new();
        k.set_sidecar_fail_after(1);
        assert!(create_environment(&k, 5, 1, &images()).is_err());
        assert!(k.sidecars().is_empty(), "the half-created ramdisk was ended");
        let freed = k.freed_regions();
        assert_eq!(
            freed,
            alloc::vec![
                (0x1000_0000, RD_HEAP_FRAMES, 5),
                (0x1000_0000 + RD_HEAP_FRAMES * 4096, RD_STORAGE_FRAMES, 5),
                (0x1000_0000 + (RD_HEAP_FRAMES + RD_STORAGE_FRAMES) * 4096,
                 POSIX_HEAP_FRAMES, 5),
            ],
            "all three regions went back to the tenant partition"
        );
        assert_eq!(k.released_storage(), alloc::vec![freed[1].0],
                   "the store's attach was released before its region was freed");
    }

    #[test]
    fn deferred_kill_stops_the_rollback_from_freeing_live_memory() {
        // The negative control for the rollback's ORDER: when the kernel
        // DEFERS the kill (the ramdisk was RUNNING at the moment of the
        // create failure) its heap can still be executed in, so the rollback
        // releases NOTHING rather than freeing live memory. A bounded leak
        // is the right side of that trade — a use-after-free is not.
        let k = SimKernel::new();
        k.set_sidecar_fail_after(1);
        k.set_kill_deferred(true);
        assert!(create_environment(&k, 5, 1, &images()).is_err());
        assert_eq!(k.sidecars().len(), 1,
                   "the deferred kill left the ramdisk registered");
        assert!(k.freed_regions().is_empty(),
                "nothing was freed under a sidecar that can still run");
        assert!(k.released_storage().is_empty());
    }

    // ── App-Bundles A2: the warm install from a real create ────────────────
    #[test]
    fn warm_install_creates_then_installs_and_keeps_the_environment() {
        let k = SimKernel::new();
        let mut mgr = EnvManager::new(images(), 8);
        let id = mgr.install_warm(&k, 6, 2, 2).expect("the install is accepted");
        assert_eq!(id, 1);
        // The environment is real: two sidecars were created in partition 6...
        assert_eq!(k.created().len(), 2);
        assert!(k.created().iter().all(|(_, p)| *p == 6));
        // ...and, unlike an ordinary create, it did NOT attach a store: the
        // install claims that itself, and refuses one that already exists.
        assert!(k.storage_attaches().is_empty(),
                "the warm create must not attach a store the install is to claim");
        // The request is the create's own facts, in the RECORD's region order
        // (POSIX heap, ramdisk heap, ramdisk storage) — not the struct's.
        let reqs = k.warm_installs();
        assert_eq!(reqs.len(), 1);
        let req = reqs[0];
        let env = mgr.environments()[0].1;
        assert_eq!((req.partition_id, req.index, req.env_id, req.console_id),
                   (6, 2, id, 2));
        assert_eq!(req.n_regions, 3);
        assert_eq!(req.region_base, [env.px_heap, env.rd_heap, env.rd_storage]);
        assert_eq!(req.region_frames,
                   [POSIX_HEAP_FRAMES as u32, RD_HEAP_FRAMES as u32,
                    RD_STORAGE_FRAMES as u32]);
        assert_eq!(req.n_chans, 4);
        assert_eq!(req.chans, [env.ramdisk_r, env.ramdisk_w, env.posix_r, env.posix_w]);
        assert_eq!((req.store_region_base, req.store_region_bytes),
                   (env.rd_storage, RD_STORAGE_BYTES));
        // The manager keeps its id sequence across installs.
        let second = mgr.install_warm(&k, 6, 3, 3).expect("a second install");
        assert_eq!(second, 2);
    }

    #[test]
    fn warm_install_refusal_ends_the_environment_it_created() {
        let k = SimKernel::new();
        k.set_warm_install_result(7); // AB_INSTALL_BUNDLE: no warm bundle bound
        let mut mgr = EnvManager::new(images(), 8);
        assert_eq!(mgr.install_warm(&k, 6, 2, 2), Err(7));
        assert!(mgr.environments().is_empty(),
                "a refused install keeps no environment");
        assert!(k.sidecars().is_empty(), "both sidecars were ended");
        assert_eq!(k.freed_regions().len(), 3, "all three regions went back");
        // Vacuity control: the same call succeeds once the kernel accepts.
        k.set_warm_install_result(0);
        assert!(mgr.install_warm(&k, 6, 2, 2).is_ok());
    }

    // ── EnvManager dispatch: the ENV_* request path ─────────────────────────
    fn create_req(partition: u32, index: u32) -> alloc::vec::Vec<u8> {
        let mut r = EnvFrame::new(ENV_CREATE, false).encode().to_vec();
        r.extend_from_slice(&env_proto::encode_create_body(partition, index));
        r
    }

    fn reply_status(reply: &[u8], n: usize) -> (u16, u32, u32) {
        env_proto::parse_reply_body(&reply[EnvFrame::SIZE..n]).expect("reply body parses")
    }

    #[test]
    fn env_manager_creates_on_env_create_and_tracks_it() {
        let k = SimKernel::new();
        let mut mgr = EnvManager::new(images(), 8);
        let mut reply = [0u8; 64];
        let n = mgr.handle_request(&k, &create_req(6, 2), &mut reply);
        let (status, env_id, partition) = reply_status(&reply, n);
        assert_eq!(status, ENV_OK);
        assert_eq!(env_id, 1); // the first environment
        assert_eq!(partition, 6);
        // The manager tracks it, and BOTH sidecars were placed in partition 6.
        assert_eq!(mgr.environments().len(), 1);
        assert_eq!(mgr.environments()[0].0, 1);
        assert_eq!(mgr.environments()[0].1.partition, 6);
        let created = k.created();
        assert_eq!(created.len(), 2);
        assert!(created.iter().all(|(_, p)| *p == 6));
    }

    #[test]
    fn env_manager_assigns_increasing_ids() {
        let k = SimKernel::new();
        let mut mgr = EnvManager::new(images(), 8);
        let mut reply = [0u8; 64];
        let n1 = mgr.handle_request(&k, &create_req(6, 1), &mut reply);
        assert_eq!(reply_status(&reply, n1).1, 1);
        let n2 = mgr.handle_request(&k, &create_req(7, 1), &mut reply);
        assert_eq!(reply_status(&reply, n2).1, 2);
        assert_eq!(mgr.environments().len(), 2);
    }

    /// The lost-reply retry: a create for an identity that already stands
    /// answers with THAT environment instead of building a second one at the
    /// same (partition, index).
    ///
    /// The caller this protects cannot distinguish "nothing was created" from
    /// "created, but my reply missed the deadline" (env_service_create returns
    /// -1 for both), and the migrate restore's sweep retries the round trip on
    /// its next period. Built twice, the identity would grow two pairs of
    /// sidecars under one name — the second shadowing the first — and, because
    /// regions are placed at the ascending frame watermark, the retry's
    /// environment would land a whole environment past the staged bases the
    /// restore's placement gate requires (the live refusal, 2026-10-26).
    #[test]
    fn a_second_create_for_an_identity_that_exists_answers_with_it_and_builds_nothing() {
        let k = SimKernel::new();
        let mut mgr = EnvManager::new(images(), 8);
        let mut reply = [0u8; 64];
        let n1 = mgr.handle_request(&k, &create_req(6, 1), &mut reply);
        let first = reply_status(&reply, n1).1;

        let n2 = mgr.handle_request(&k, &create_req(6, 1), &mut reply);
        assert_eq!(reply_status(&reply, n2), (ENV_OK, first, 6),
                   "the retry is answered with the environment that already stands");
        assert_eq!(mgr.environments().len(), 1,
                   "one identity, one environment — the retry did not duplicate it");
        assert_eq!(k.created().len(), 2,
                   "still just the first create's two sidecars");
        assert_eq!(k.regions().len(), 3,
                   "the retry took no frames — the watermark must not move");

        // A different index is a different environment, and a full manager that
        // already holds THIS identity still answers it (the identity check sits
        // ahead of the capacity check).
        let mut full = EnvManager::new(images(), 1);
        let mut r2 = [0u8; 64];
        let m1 = full.handle_request(&k, &create_req(7, 1), &mut r2);
        let held = reply_status(&r2, m1).1;
        let m2 = full.handle_request(&k, &create_req(7, 1), &mut r2);
        assert_eq!(reply_status(&r2, m2), (ENV_OK, held, 7),
                   "an identity that exists is not refused for lack of room");
        let m3 = full.handle_request(&k, &create_req(7, 2), &mut r2);
        assert_eq!(reply_status(&r2, m3).0, ENV_ERR_FULL,
                   "a NEW identity at capacity is still refused");
    }

    #[test]
    fn env_manager_refuses_when_full() {
        let k = SimKernel::new();
        let mut mgr = EnvManager::new(images(), 1); // room for one
        let mut reply = [0u8; 64];
        mgr.handle_request(&k, &create_req(6, 1), &mut reply);
        let n = mgr.handle_request(&k, &create_req(7, 1), &mut reply);
        assert_eq!(reply_status(&reply, n).0, ENV_ERR_FULL);
        assert_eq!(mgr.environments().len(), 1);
    }

    #[test]
    fn env_manager_reports_region_exhaustion() {
        let k = SimKernel::new();
        k.set_regions_exhausted(true);
        let mut mgr = EnvManager::new(images(), 8);
        let mut reply = [0u8; 64];
        let n = mgr.handle_request(&k, &create_req(6, 1), &mut reply);
        assert_eq!(reply_status(&reply, n).0, ENV_ERR_NOMEM);
        assert_eq!(mgr.environments().len(), 0);
    }

    fn destroy_req(env_id: u32, partition: u32) -> alloc::vec::Vec<u8> {
        let mut r = EnvFrame::new(ENV_DESTROY, false).encode().to_vec();
        r.extend_from_slice(&env_proto::encode_destroy_body(env_id, partition));
        r
    }

    #[test]
    fn env_manager_rejects_malformed_requests() {
        let k = SimKernel::new();
        let mut mgr = EnvManager::new(images(), 8);
        let mut reply = [0u8; 64];
        // A too-short / foreign frame is refused, and nothing is created.
        let n = mgr.handle_request(&k, &[0u8; 4], &mut reply);
        assert_eq!(reply_status(&reply, n).0, ENV_ERR_INVAL);
        // A destroy carrying no env_id is refused too, and touches nothing.
        let dn = mgr.handle_request(&k, &EnvFrame::new(ENV_DESTROY, false).encode(), &mut reply);
        assert_eq!(reply_status(&reply, dn).0, ENV_ERR_INVAL);
        assert_eq!(k.created().len(), 0);
        assert_eq!(k.killed_pids().len(), 0);
    }

    /// E5: destroying an environment kills both sidecars, drops both registry
    /// names, and hands all three regions back to the TENANT partition.
    #[test]
    fn destroy_kills_both_sidecars_and_releases_every_region() {
        let k = SimKernel::new();
        let mut mgr = EnvManager::new(images(), 8);
        let mut reply = [0u8; 64];
        let n = mgr.handle_request(&k, &create_req(6, 2), &mut reply);
        let (status, env_id, _) = reply_status(&reply, n);
        assert_eq!(status, ENV_OK);
        assert_eq!(k.sidecar_count(), 2, "both sidecars registered on create");
        let env = mgr.environments()[0].1;

        let dn = mgr.handle_request(&k, &destroy_req(env_id, 6), &mut reply);
        let (dstatus, denv, dpart) = reply_status(&reply, dn);
        assert_eq!(dstatus, ENV_OK);
        assert_eq!(denv, env_id);
        assert_eq!(dpart, 6, "the reply names the environment's own partition");
        assert!(mgr.environments().is_empty(), "the table entry is gone");
        assert_eq!(mgr.pending_reclaims(), 0, "an idle environment reclaims inline");

        // Both sidecars were killed, and both names left the registry — the
        // kernel drops a sidecar's entry as the first step of its teardown.
        assert_eq!(k.killed_pids().len(), 2);
        assert_eq!(k.sidecar_count(), 0);
        assert_eq!(k.sidecar_pid("aerosls.posix.2", 6), 0);
        assert_eq!(k.sidecar_pid("drv.ramdisk.2", 6), 0);

        // All three regions came back, each charged to the tenant partition.
        // This is the assertion that bites if the release reverts to the
        // caller's partition (the E4 charging bug, at destroy time).
        let freed = k.freed_regions();
        assert_eq!(freed.len(), 3);
        assert_eq!(freed[0], (env.rd_heap, RD_HEAP_FRAMES, 6));
        assert_eq!(freed[1], (env.rd_storage, RD_STORAGE_FRAMES, 6));
        assert_eq!(freed[2], (env.px_heap, POSIX_HEAP_FRAMES, 6));
        assert!(freed.iter().all(|(_, _, p)| *p == env.partition));

        // E5's "channels close": init's own four messenger ends are released
        // rather than held for the rest of the boot. The kernel keeps a
        // channel object alive while ANY holder exists and recycles its slot
        // only when the object dies, so a held pair is a permanently consumed
        // channel — measured on the real boot as `chan_create failed (-7)`
        // at the twelfth environment, with nothing else leaking.
        let rev = k.revoked_handles();
        assert_eq!(rev, [env.ramdisk_r, env.ramdisk_w, env.posix_r, env.posix_w].to_vec(),
                   "init's four messenger ends are released on destroy");
    }

    /// E5: an unknown env_id is reported as such, not silently "succeeded".
    #[test]
    fn destroy_unknown_environment_reports_noent() {
        let k = SimKernel::new();
        let mut mgr = EnvManager::new(images(), 8);
        let mut reply = [0u8; 64];
        let dn = mgr.handle_request(&k, &destroy_req(7, 6), &mut reply);
        assert_eq!(reply_status(&reply, dn).0, ENV_ERR_NOENT);
        assert_eq!(k.killed_pids().len(), 0, "nothing was killed");
        assert!(k.freed_regions().is_empty(), "and nothing was released");
    }

    /// E5's ordering rule, as a negative control: when the kernel DEFERS the
    /// kill (the target was RUNNING, so its teardown runs at the next
    /// schedule), the environment's frames must NOT be released. Releasing
    /// them while a sidecar can still execute in that heap is the
    /// use-after-free the deferral exists to avoid.
    #[test]
    fn destroy_defers_reclamation_while_a_sidecar_is_still_alive() {
        let k = SimKernel::new();
        let mut mgr = EnvManager::new(images(), 8);
        let mut reply = [0u8; 64];
        let n = mgr.handle_request(&k, &create_req(6, 2), &mut reply);
        let env_id = reply_status(&reply, n).1;
        let env = mgr.environments()[0].1;

        // Both sidecars are RUNNING at the moment of the kill.
        k.set_kill_deferred(true);
        let dn = mgr.handle_request(&k, &destroy_req(env_id, 6), &mut reply);
        assert_eq!(reply_status(&reply, dn).0, ENV_OK,
                   "the environment is still ended, and the caller is told so");
        assert!(mgr.environments().is_empty(), "its table entry is released");
        assert_eq!(mgr.pending_reclaims(), 1, "but its memory is not");
        assert!(k.freed_regions().is_empty(),
                "NOTHING may be released while a sidecar can still run");
        assert!(k.revoked_handles().is_empty(),
                "and no channel end is revoked either — the same gate as the frames");
        assert_eq!(k.sidecar_count(), 2, "the deferred kill leaves them registered");

        // The next schedule finishes the teardown; the next request reaps.
        k.complete_deferred_kill();
        let n2 = mgr.handle_request(&k, &create_req(6, 3), &mut reply);
        assert_eq!(reply_status(&reply, n2).0, ENV_OK);
        assert_eq!(mgr.pending_reclaims(), 0, "the deferred reclaim completed");
        let freed = k.freed_regions();
        assert_eq!(freed.len(), 3, "the released regions are the destroyed one's");
        assert_eq!(freed[0], (env.rd_heap, RD_HEAP_FRAMES, 6));
        assert_eq!(freed[1], (env.rd_storage, RD_STORAGE_FRAMES, 6));
        assert_eq!(freed[2], (env.px_heap, POSIX_HEAP_FRAMES, 6));
        assert_eq!(k.revoked_handles().len(), 4,
                   "and the channel ends are released with the frames, not before");
    }

    /// E5's leak test, the shape the roadmap's verification plan calls for: N
    /// create → destroy cycles where N exceeds both PROC_MAX (16) and
    /// SIDECAR_REGISTRY_MAX (16). The table holds exactly ONE environment at a
    /// time, so every cycle after the first can only succeed if the previous
    /// destroy really released its slot — and the registry, the table and the
    /// released-frame ledger all advance by exactly the per-cycle amount, with
    /// nothing left live behind them.
    #[test]
    fn recycle_cycles_leak_no_slots_registry_entries_or_frames() {
        let k = SimKernel::new();
        let mut mgr = EnvManager::new(images(), 1);
        let mut reply = [0u8; 64];
        const CYCLES: u32 = 24; // > PROC_MAX 16 and > SIDECAR_REGISTRY_MAX 16
        for cycle in 0..CYCLES {
            let n = mgr.handle_request(&k, &create_req(6, cycle + 1), &mut reply);
            let (status, env_id, _) = reply_status(&reply, n);
            assert_eq!(status, ENV_OK, "cycle {}: create fits the single slot", cycle);
            assert_eq!(k.sidecar_count(), 2, "cycle {}: two sidecars live", cycle);

            let dn = mgr.handle_request(&k, &destroy_req(env_id, 6), &mut reply);
            assert_eq!(reply_status(&reply, dn).0, ENV_OK, "cycle {}: destroy", cycle);
            assert_eq!(mgr.pending_reclaims(), 0, "cycle {}: reclaimed inline", cycle);
            assert_eq!(k.sidecar_count(), 0, "cycle {}: registry back to empty", cycle);
            assert!(mgr.environments().is_empty(), "cycle {}: slot released", cycle);
            // Exactly two kills and three releases per cycle — the ledger
            // grows by the cycle's own work and nothing else.
            assert_eq!(k.killed_pids().len() as u32, 2 * (cycle + 1));
            assert_eq!(k.freed_regions().len() as u32, 3 * (cycle + 1));
            // ...and exactly four channel ends per cycle. Without the matching
            // release the sim's channel budget is consumed by the loop — the
            // real kernel's is what actually failed at the twelfth round.
            assert_eq!(k.revoked_handles().len() as u32, 4 * (cycle + 1));
        }
        assert_eq!(k.sidecar_count(), 0, "no registry entry survives the loop");
        assert_eq!(mgr.pending_reclaims(), 0, "and nothing is left half-torn-down");
    }

    /// E5's route rule: the destroy request carries the partition the
    /// environment must be in, so a destroy aimed at the wrong partition is
    /// refused — and refused with the environment left exactly as it was.
    /// Without it the env id alone identifies the target and
    /// `POST /api/partition/{id}/env/destroy`'s `{id}` would be decoration:
    /// partition B's environment could be ended through a path naming A.
    #[test]
    fn destroy_from_the_wrong_partition_is_refused_and_ends_nothing() {
        let k = SimKernel::new();
        let mut mgr = EnvManager::new(images(), 8);
        let mut reply = [0u8; 64];
        let n = mgr.handle_request(&k, &create_req(6, 2), &mut reply);
        let env_id = reply_status(&reply, n).1;
        assert_eq!(env_id, 1);

        // Partition 7 is not where environment 1 lives.
        let dn = mgr.handle_request(&k, &destroy_req(env_id, 7), &mut reply);
        assert_eq!(reply_status(&reply, dn).0, ENV_ERR_INVAL,
                   "a destroy naming the wrong partition is malformed, not a destroy");
        assert_eq!(mgr.environments().len(), 1, "the environment is untouched");
        assert_eq!(mgr.environments()[0].1.partition, 6);
        assert_eq!(k.killed_pids().len(), 0, "nothing was killed");
        assert!(k.freed_regions().is_empty(), "and nothing was released");
        assert_eq!(k.sidecar_count(), 2, "its sidecars are still live");

        // The right partition still works, so the refusal above was the check
        // and not a broken destroy path.
        let mn = mgr.handle_request(&k, &destroy_req(env_id, 6), &mut reply);
        assert_eq!(reply_status(&reply, mn).0, ENV_OK);
        assert!(mgr.environments().is_empty());
        assert_eq!(k.freed_regions().len(), 3);
    }

    /// E5's roadmap §8 bullet: a `partition destroy` kills the environment's
    /// sidecars without any ENV_DESTROY, and init must treat that as the
    /// environment ending — clear the table, reclaim only what is still init's
    /// to reclaim, and never restart it.
    #[test]
    fn partition_teardown_ends_an_environment_and_never_restarts_it() {
        let k = SimKernel::new();
        let mut mgr = EnvManager::new(images(), 8);
        let mut reply = [0u8; 64];
        let n = mgr.handle_request(&k, &create_req(6, 2), &mut reply);
        let env_id = reply_status(&reply, n).1;
        let created_before = k.created().len();
        assert_eq!(mgr.environments().len(), 1);
        assert_eq!(k.sidecar_count(), 2);

        // The partition is destroyed out from under the environment: its two
        // sidecars stop resolving, and the partition is no longer active — so
        // every frame it owned was already reclaimed by the partition teardown
        // (partition_reclaim_all_frames) and a release into it is refused.
        k.destroy_partition(6);
        assert_eq!(k.sidecar_pid("aerosls.posix.2", 6), 0);
        assert_eq!(k.sidecar_pid("drv.ramdisk.2", 6), 0);

        // The next request is a new ENV request, and it notices.
        let n2 = mgr.handle_request(&k, &create_req(9, 0), &mut reply);
        assert_eq!(reply_status(&reply, n2).0, ENV_OK);
        assert_eq!(mgr.ended_without_destroy(), 1,
                   "the environment's ending was recorded, not lost");
        // The ended environment is gone from the table — and NOT re-created:
        // the only two sidecars since the first create are the new
        // environment's. Nothing respawns a tenant environment (roadmap §8).
        assert!(mgr.environments().iter().all(|(id, e)| *id != env_id && e.partition == 9));
        assert_eq!(k.created().len(), created_before + 2,
                   "the ended environment was not restarted");
        assert_eq!(k.killed_pids().len(), 0,
                   "and it was not killed a second time either");
        // Its frames were NOT released: the partition teardown already returned
        // them, and the kernel refused the release (sim's dead-partition rule).
        // Nothing was released by the sweep, and the new environment's regions
        // are still allocated.
        assert!(k.freed_regions().is_empty(),
                "a partition teardown's frames are not released a second time");
        assert_eq!(mgr.pending_reclaims(), 0);
        // The channels are a different matter: init still HOLDS its four
        // messenger ends, and the kernel keeps a channel alive while any
        // holder exists, so the sweep must release them even though the
        // frames were already reclaimed.
        assert_eq!(k.revoked_handles().len(), 4,
                   "the sweep releases init's channel ends too");

        // Destroying it now answers truthfully: init no longer holds it, so
        // there is nothing to destroy (rather than an ENV_OK for a release
        // against a partition that no longer exists).
        let dn = mgr.handle_request(&k, &destroy_req(env_id, 6), &mut reply);
        assert_eq!(reply_status(&reply, dn).0, ENV_ERR_NOENT);
    }

    /// The sweep's other half, and its control: an environment whose sidecars
    /// die in a LIVE partition leaves frames behind, so the sweep must release
    /// them. Only a dead partition makes the release impossible.
    #[test]
    fn a_sidecar_death_in_a_live_partition_still_releases_the_frames() {
        let k = SimKernel::new();
        let mut mgr = EnvManager::new(images(), 8);
        let mut reply = [0u8; 64];
        let n = mgr.handle_request(&k, &create_req(6, 2), &mut reply);
        let env = mgr.environments()[0].1;
        let _ = n;

        // Both sidecars are killed by something other than ENV_DESTROY — the
        // partition stays alive.
        for (_, _, pid, _) in k.sidecars() {
            k.proc_kill(pid);
        }
        assert_eq!(k.sidecar_count(), 0);

        // The next request releases them: the environment is over, but its
        // memory is init's to hand back because the partition is still there.
        let n2 = mgr.handle_request(&k, &create_req(6, 3), &mut reply);
        assert_eq!(reply_status(&reply, n2).0, ENV_OK);
        assert_eq!(mgr.ended_without_destroy(), 1);
        let freed = k.freed_regions();
        assert_eq!(freed.len(), 3, "all three regions came back");
        assert_eq!(freed[0], (env.rd_heap, RD_HEAP_FRAMES, 6));
        assert_eq!(freed[1], (env.rd_storage, RD_STORAGE_FRAMES, 6));
        assert_eq!(freed[2], (env.px_heap, POSIX_HEAP_FRAMES, 6));
        assert_eq!(k.revoked_handles().len(), 4, "and so did its channel ends");
    }

    // ── P1a: ENV_REGISTER — the reply the kernel turns into a checkpoint record ──
    const REGISTER_REPLY_LEN: usize = EnvFrame::SIZE
        + aerosls_proto::env_proto::REGISTER_REPLY_BODY_SIZE;

    fn register_req(env_id: u32, partition: u32) -> alloc::vec::Vec<u8> {
        let mut r = EnvFrame::new(ENV_REGISTER, false).encode().to_vec();
        r.extend_from_slice(&env_proto::encode_register_body(env_id, partition));
        r
    }

    /// `read_u32` is crate-private in aerosls-proto, so the test reads the wire
    /// body the way an outside reader would — byte by byte, little-endian.
    fn le32(b: &[u8], i: usize) -> u32 {
        u32::from_le_bytes([b[i], b[i + 1], b[i + 2], b[i + 3]])
    }

    /// The registration the kernel receives is the environment's OWN facts, in
    /// the RECORD's order — not `struct Environment`'s declaration order, and
    /// with the kind of each region travelling beside its base.
    #[test]
    fn register_reply_carries_regions_chans_and_names_in_the_record_order() {
        let k = SimKernel::new();
        let env = create_environment(&k, 5, 3, &images()).unwrap();
        let reg = environment_register_reply(77, &env);

        assert_eq!(reg.partition, 5);
        assert_eq!(reg.index, 3);
        assert_eq!(reg.env_id, 77);
        assert_eq!(reg.n_regions, 3);
        // The record's order — POSIX heap first — while `Environment` declares
        // (rd_heap, rd_storage, px_heap). This clause is what fails if the
        // mapping is rewritten to walk the struct's fields in order.
        assert_eq!(reg.regions[0],
                   RegisterRegion { base: env.px_heap, frames: POSIX_HEAP_FRAMES as u32,
                                    kind: REGION_POSIX_HEAP });
        assert_eq!(reg.regions[1],
                   RegisterRegion { base: env.rd_heap, frames: RD_HEAP_FRAMES as u32,
                                    kind: REGION_RD_HEAP });
        assert_eq!(reg.regions[2],
                   RegisterRegion { base: env.rd_storage, frames: RD_STORAGE_FRAMES as u32,
                                    kind: REGION_RD_STORAGE });
        // The three kinds are exactly the three the kernel accepts, once each:
        // the record layer refuses a repeated kind, so a swap that moved a base
        // without moving its kind would be a refusal, not a silent mis-record.
        let kinds = [reg.regions[0].kind, reg.regions[1].kind, reg.regions[2].kind];
        assert_ne!(kinds[0], kinds[1]);
        assert_ne!(kinds[1], kinds[2]);
        assert_ne!(kinds[0], kinds[2]);
        assert!(reg.regions.iter().all(|r| r.base != 0 && r.frames != 0));

        // The four messenger endpoints init holds, in create order.
        assert_eq!(reg.n_chans, 4);
        assert_eq!(reg.chans, [env.ramdisk_r, env.ramdisk_w, env.posix_r, env.posix_w]);

        // The two sidecars, by the very names create registered them under.
        assert_eq!(reg.n_tasks, 2);
        assert_eq!(&reg.task_names[0][..13], b"drv.ramdisk.3");
        assert_eq!(reg.task_names[0][13], 0);
        assert_eq!(reg.task_kinds[0], TASK_RAMDISK_SIDECAR);
        assert_eq!(&reg.task_names[1][..15], b"aerosls.posix.3");
        assert_eq!(reg.task_names[1][15], 0);
        assert_eq!(reg.task_kinds[1], TASK_POSIX_SIDECAR);
    }

    /// The request path: an ENV_REGISTER for a live environment is answered with
    /// the full registration body (frame + 200 bytes), naming that environment.
    #[test]
    fn env_manager_answers_register_with_the_full_registration_body() {
        let k = SimKernel::new();
        let mut mgr = EnvManager::new(images(), 8);
        let mut reply = [0u8; aerosls_proto::env_proto::REPLY_MAX];
        let n = mgr.handle_request(&k, &create_req(6, 2), &mut reply);
        let env_id = reply_status(&reply, n).1;

        let rn = mgr.handle_request(&k, &register_req(env_id, 6), &mut reply);
        assert_eq!(rn, REGISTER_REPLY_LEN,
                   "the register reply is the frame plus the whole registration");
        let f = EnvFrame::parse(&reply[..rn]).expect("the register reply is an ENV frame");
        assert_eq!(f.ty, ENV_REGISTER);
        assert!(!f.is_error());
        let b = &reply[EnvFrame::SIZE..rn];
        assert_eq!(le32(b, env_proto::REG_OFF_ENV_ID), env_id);
        assert_eq!(le32(b, env_proto::REG_OFF_PARTITION), 6);
        assert_eq!(le32(b, env_proto::REG_OFF_INDEX), 2);
        assert_eq!(le32(b, env_proto::REG_OFF_N_REGIONS), 3);
        assert_eq!(le32(b, env_proto::REG_OFF_N_CHANS), 4);
        assert_eq!(le32(b, env_proto::REG_OFF_N_TASKS), 2);
    }

    /// The identity rules are the destroy path's: a registration for an unknown
    /// environment is NOENT, and one naming the wrong partition is malformed.
    /// Neither may answer with a registration — the kernel stores what the
    /// reply says, so an answer about the wrong environment is worse than none.
    #[test]
    fn env_manager_register_refuses_unknown_env_and_wrong_partition() {
        let k = SimKernel::new();
        let mut mgr = EnvManager::new(images(), 8);
        let mut reply = [0u8; aerosls_proto::env_proto::REPLY_MAX];
        let n = mgr.handle_request(&k, &create_req(6, 2), &mut reply);
        let env_id = reply_status(&reply, n).1;

        // Unknown id.
        let un = mgr.handle_request(&k, &register_req(env_id + 5, 6), &mut reply);
        assert_eq!(reply_status(&reply, un).0, ENV_ERR_NOENT);
        // Known id, wrong partition.
        let wn = mgr.handle_request(&k, &register_req(env_id, 7), &mut reply);
        assert_eq!(reply_status(&reply, wn).0, ENV_ERR_INVAL);
        // ...and the right pair still answers, so the refusals above were the
        // checks and not a broken register path.
        let rn = mgr.handle_request(&k, &register_req(env_id, 6), &mut reply);
        assert_eq!(rn, REGISTER_REPLY_LEN);
        assert_eq!(le32(&reply[EnvFrame::SIZE..], env_proto::REG_OFF_ENV_ID), env_id);
    }

    /// E5's reap must terminate: a deferred teardown whose env was killed and
    /// whose partition was then destroyed can never release its regions, and
    /// retrying it forever would keep the entry (and the retry) alive for the
    /// life of the boot. It is abandoned instead — the frames are already
    /// reclaimed, so there is nothing left to do.
    #[test]
    fn a_deferred_reclaim_whose_partition_dies_is_abandoned_not_retried() {
        let k = SimKernel::new();
        let mut mgr = EnvManager::new(images(), 8);
        let mut reply = [0u8; 64];
        let n = mgr.handle_request(&k, &create_req(6, 2), &mut reply);
        let env_id = reply_status(&reply, n).1;

        // Destroyed while its sidecars are RUNNING: the kernel defers the kill,
        // so nothing is released and the teardown is pending.
        k.set_kill_deferred(true);
        let dn = mgr.handle_request(&k, &destroy_req(env_id, 6), &mut reply);
        assert_eq!(reply_status(&reply, dn).0, ENV_OK);
        assert_eq!(mgr.pending_reclaims(), 1);

        // The partition dies before the deferred teardown lands.
        k.complete_deferred_kill();
        k.destroy_partition(6);

        let n2 = mgr.handle_request(&k, &create_req(9, 0), &mut reply);
        assert_eq!(reply_status(&reply, n2).0, ENV_OK);
        assert_eq!(mgr.pending_reclaims(), 0, "the pending reclaim did not accumulate");
        assert!(k.freed_regions().is_empty(),
                "nothing was released against a partition that no longer exists");
        assert_eq!(mgr.ended_without_destroy(), 0,
                   "this one was destroyed properly; the sweep had nothing to forget");
    }
}
