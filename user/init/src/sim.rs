//! Host-side fake kernel for testing the init sidecar.
//!
//! Follows the pattern in `user/kernel-sim/`: implements the `Kernel` trait
//! with in-memory channels, so the init sidecar's bootstrap sequence can be
//! tested on the host without a real kernel.

use aerosls_proto::kabi::{AppWarmInstallReq, CapInfo, GrantedCap, Kernel, SendCap, CAP_CHAN};
use aerosls_proto::{CH_KIND_CLOSE, CH_KIND_NONE};
use alloc::collections::VecDeque;
use alloc::rc::Rc;
use alloc::vec::Vec;
use core::cell::UnsafeCell;

/// Maximum number of channels in the simulation.
const SIM_CHANNELS: usize = 32;

/// E5: the first pid the sim hands a spawned sidecar. A non-zero start keeps
/// 0 meaning "no such sidecar" — the ABI's own convention for `sidecar_pid`.
const SIM_FIRST_PID: u32 = 100;

/// A simulated channel endpoint (interior mutability for queue access).
struct SimEndpoint {
    queue: UnsafeCell<VecDeque<(u32, Vec<u8>, Vec<GrantedCap>)>>,
    /// The cap backing this endpoint (interior mutability so
    /// `Kernel::create_sidecar(&self)` can mint a spawn's endpoint).
    cap: UnsafeCell<CapInfo>,
    /// Pending CLOSE event (reason, detail) — set by `inject_close` to
    /// model the kernel's close_evt state.
    closed: UnsafeCell<Option<(u16, u32)>>,
}

// SAFETY: the sim kernel is only used in single-threaded test code.
unsafe impl Sync for SimEndpoint {}

impl SimEndpoint {
    fn new() -> Self {
        SimEndpoint {
            queue: UnsafeCell::new(VecDeque::new()),
            cap: UnsafeCell::new(CapInfo {
                ty: 0,
                rights: 0,
                flags: 0,
                base: 0,
                len: 0,
            }),
            closed: UnsafeCell::new(None),
        }
    }

    fn set_cap(&self, cap: CapInfo) {
        // SAFETY: single-threaded test harness only.
        unsafe { *self.cap.get() = cap }
    }

    fn cap(&self) -> CapInfo {
        // SAFETY: single-threaded test harness only.
        unsafe { *self.cap.get() }
    }

    fn push(&self, tag: u32, payload: Vec<u8>, caps: Vec<GrantedCap>) {
        // SAFETY: single-threaded test harness only.
        unsafe { (*self.queue.get()).push_back((tag, payload, caps)) }
    }

    fn pop(&self) -> Option<(u32, Vec<u8>, Vec<GrantedCap>)> {
        // SAFETY: single-threaded test harness only.
        unsafe { (*self.queue.get()).pop_front() }
    }

    fn is_empty(&self) -> bool {
        // SAFETY: single-threaded test harness only.
        unsafe { (*self.queue.get()).is_empty() }
    }

    fn queue_len(&self) -> usize {
        // SAFETY: single-threaded test harness only.
        unsafe { (*self.queue.get()).len() }
    }

    fn head_tag(&self) -> Option<u32> {
        // SAFETY: single-threaded test harness only.
        unsafe { (*self.queue.get()).front().map(|(t, _, _)| *t) }
    }

    fn mark_closed(&self, reason: u16, detail: u32) {
        // SAFETY: single-threaded test harness only.
        unsafe { *self.closed.get() = Some((reason, detail)); }
    }

    fn mark_closed_cleared(&self) {
        // SAFETY: single-threaded test harness only.
        unsafe { *self.closed.get() = None; }
    }

    fn close_info(&self) -> Option<(u16, u32)> {
        // SAFETY: single-threaded test harness only.
        unsafe { *self.closed.get() }
    }

    /// E5: put a handle back into a reusable state, the way the kernel's
    /// cap_table_teardown leaves the slot it frees — nothing of the previous
    /// owner survives into the next one.
    fn reset(&self) {
        // SAFETY: single-threaded test harness only.
        unsafe {
            (*self.queue.get()).clear();
            *self.closed.get() = None;
            *self.cap.get() = CapInfo { ty: 0, rights: 0, flags: 0, base: 0, len: 0 };
        }
    }
}

/// A simulated kernel that provides in-memory channels.
pub struct SimKernel {
    endpoints: Vec<SimEndpoint>,
    /// Next handle to hand out (interior mutability so `create_sidecar`
    /// can mint a spawn's channel through `&self`).
    next_handle: UnsafeCell<u32>,
    /// Handles minted by `create_sidecar` (the sim's spawn log — tests
    /// assert a spawn happened and how often).
    spawns: UnsafeCell<Vec<u32>>,
    /// POSIX-Environments E4: region allocations as `(nframes, align,
    /// charged_partition)`, and the next fake region base to hand out. When
    /// `regions_exhausted` is set, an allocation returns 0 (the frame pool
    /// cannot back the request). The partition is recorded so a test can prove
    /// an environment's heap and storage are charged to the TENANT: with the
    /// caller-charged `alloc_region` the third field is 0 ("the caller's"),
    /// with the E4 follow-on `alloc_region_in` it is the environment's own.
    regions: UnsafeCell<Vec<(u64, u64, u32)>>,
    next_region_base: UnsafeCell<u64>,
    regions_exhausted: UnsafeCell<bool>,
    /// POSIX-Environments P3 increment 1: the placement gate asked as a
    /// QUESTION. Every `placement_can_hold` is recorded as
    /// `(target_partition, frames)` — the pre-flight's evidence — and the
    /// answer is computed the way kernel/cap.c computes it: the partition's
    /// frame quota/usage first (exact, O(1)), then the node's free count.
    /// `placement_free` is the node's answer basis; `u64::MAX` is "no node
    /// limit", the pre-P3 posture (a fake that models no frame pool must not
    /// refuse placements it cannot evaluate). A quota entry makes that
    /// partition's arithmetic exact; quota 0 is unlimited, as in the
    /// kernel's BSS-zero default.
    placement_queries: UnsafeCell<Vec<(u32, u64)>>,
    placement_free: UnsafeCell<u64>,
    placement_quotas: UnsafeCell<Vec<(u32, u64, u64)>>,
    /// P3 inc. 1: fail `alloc_region_in` once this many regions have been
    /// ATTEMPTED (-1 = never), so a test can drive the mid-way shortfall
    /// (first region taken, later ones refused) whose partial state the
    /// create path's rollback must undo.
    region_fail_after: UnsafeCell<i64>,
    /// P3 inc. 1: fail `create_sidecar_in` once this many creations have
    /// been ATTEMPTED (-1 = never) — the second-sidecar failure whose
    /// rollback must end the first sidecar and give everything back.
    sidecar_fail_after: UnsafeCell<i64>,
    /// P3 inc. 1: region bases handed back through `env_storage_release`, so
    /// a test can prove a create that failed after its attach released the
    /// store instead of stranding its NVMe extent.
    released_storage: UnsafeCell<Vec<u64>>,
    /// App-Bundles A2: every `env_storage_attach` attempt as
    /// `(partition, index, region_base, region_bytes)`. The ordinary create
    /// attaches a store and the warm create must not, so a test has to be able
    /// to count the attempts rather than infer them.
    storage_attaches: UnsafeCell<Vec<(u32, u32, u64, u64)>>,
    /// POSIX-Environments E4: each `create_sidecar_in` as `(manifest bytes,
    /// target_partition)`, so tests see which partition a spawn targeted and
    /// what manifest it carried.
    created: UnsafeCell<Vec<(Vec<u8>, u32)>>,
    /// POSIX-Environments E5: the sim's sidecar registry as
    /// `(name, partition, pid, handle)`. The real kernel keeps one
    /// (`sidecar_registry_*`, name-scoped by partition since E2), and
    /// `sidecar_pid` is only meaningful against it, so the sim has to model it
    /// rather than invent pids: a name is registered when the sidecar is
    /// created from its manifest, and dropped when its teardown runs — which
    /// is what makes the destroy path's liveness test testable.
    sidecars: UnsafeCell<Vec<(Vec<u8>, u32, u32, u32)>>,
    /// E5: channel handles a torn-down sidecar gave back. The kernel closes a
    /// dead sidecar's channels (and reuses the slots), so the sim hands its
    /// handle back rather than burning SIM_CHANNELS on every destroy — which
    /// is what lets a recycle loop run past the channel budget at all.
    free_handles: UnsafeCell<Vec<u32>>,
    next_sim_pid: UnsafeCell<u32>,
    /// Pids `proc_kill` was called with, in order.
    killed: UnsafeCell<Vec<u32>>,
    /// When set, `proc_kill` records the pid but leaves the registry entry —
    /// the kernel's DEFERRED kill of a RUNNING target (kernel/process.c),
    /// which finishes at the next schedule. The destroy path must not reclaim
    /// an environment's frames in that window, so this is the sim's negative
    /// control for the ordering rule.
    kill_deferred: UnsafeCell<bool>,
    /// POSIX-Environments E5: regions released through `free_region_in`, as
    /// `(base, nframes, charged_partition)` — the environment's storage given
    /// back to its tenant partition, and the evidence the leak tests count.
    freed_regions: UnsafeCell<Vec<(u64, u64, u32)>>,
    /// POSIX-Environments E5: partitions a `partition destroy` has deactivated.
    /// `partition_destroy()` leaves the slot inactive, and
    /// `sys_sls_free_region()` refuses a release into a partition that is not
    /// active BEFORE it touches the frame bitmap — which is the whole reason
    /// the environment manager may attempt a release after a partition
    /// teardown ended an environment instead of leaking a double-decrement.
    dead_partitions: UnsafeCell<Vec<u32>>,
    /// POSIX-Environments E5: handles `cap_revoke` was called with, in order —
    /// the environment manager's own channel ends coming back. A destroy that
    /// stopped revoking them would stop growing this, and the kernel's channel
    /// space would drift back to being exhausted by the loop (which is how the
    /// real boot failed: `chan_create failed (-7)` at the twelfth environment).
    revoked: UnsafeCell<Vec<u32>>,
    /// App-Bundles A2: every `app_warm_install` request, in order — the proof
    /// that the caller sent the CREATE's own facts and nothing of its own.
    warm_installs: UnsafeCell<Vec<AppWarmInstallReq>>,
    /// A2: the answer `app_warm_install` gives. 0 accepts and fills the OUT
    /// fields; anything else is the named AB_INSTALL_* refusal.
    warm_install_result: UnsafeCell<i32>,
}

impl SimKernel {
    pub fn new() -> Self {
        let mut endpoints = Vec::with_capacity(SIM_CHANNELS);
        for _ in 0..SIM_CHANNELS {
            endpoints.push(SimEndpoint::new());
        }
        SimKernel {
            endpoints,
            next_handle: UnsafeCell::new(1),
            spawns: UnsafeCell::new(Vec::new()),
            regions: UnsafeCell::new(Vec::new()),
            next_region_base: UnsafeCell::new(0x1000_0000),
            regions_exhausted: UnsafeCell::new(false),
            placement_queries: UnsafeCell::new(Vec::new()),
            placement_free: UnsafeCell::new(u64::MAX),
            placement_quotas: UnsafeCell::new(Vec::new()),
            region_fail_after: UnsafeCell::new(-1),
            sidecar_fail_after: UnsafeCell::new(-1),
            released_storage: UnsafeCell::new(Vec::new()),
            storage_attaches: UnsafeCell::new(Vec::new()),
            created: UnsafeCell::new(Vec::new()),
            sidecars: UnsafeCell::new(Vec::new()),
            free_handles: UnsafeCell::new(Vec::new()),
            next_sim_pid: UnsafeCell::new(SIM_FIRST_PID),
            killed: UnsafeCell::new(Vec::new()),
            kill_deferred: UnsafeCell::new(false),
            freed_regions: UnsafeCell::new(Vec::new()),
            dead_partitions: UnsafeCell::new(Vec::new()),
            revoked: UnsafeCell::new(Vec::new()),
            warm_installs: UnsafeCell::new(Vec::new()),
            warm_install_result: UnsafeCell::new(0),
        }
    }

    /// App-Bundles A2: every warm-install request the caller sent, in order.
    pub fn warm_installs(&self) -> Vec<AppWarmInstallReq> {
        // SAFETY: single-threaded test harness only.
        unsafe { (*self.warm_installs.get()).clone() }
    }

    /// App-Bundles A2: the answer `app_warm_install` gives (0 accepts).
    pub fn set_warm_install_result(&self, code: i32) {
        // SAFETY: single-threaded test harness only.
        unsafe { *self.warm_install_result.get() = code }
    }

    /// POSIX-Environments E4: the `(nframes, align, charged_partition)` of each
    /// region allocation.
    pub fn regions(&self) -> Vec<(u64, u64, u32)> {
        // SAFETY: single-threaded test harness only.
        unsafe { (*self.regions.get()).clone() }
    }

    /// POSIX-Environments E4: each `create_sidecar_in` as `(manifest, partition)`.
    pub fn created(&self) -> Vec<(Vec<u8>, u32)> {
        // SAFETY: single-threaded test harness only.
        unsafe { (*self.created.get()).clone() }
    }

    /// POSIX-Environments E5: the live registry as
    /// `(name, partition, pid, handle)`.
    pub fn sidecars(&self) -> Vec<(Vec<u8>, u32, u32, u32)> {
        // SAFETY: single-threaded test harness only.
        unsafe { (*self.sidecars.get()).clone() }
    }

    /// E5: drop a sidecar's registry entry and hand its channel back, the way
    /// cap_table_teardown() does ("a dying sidecar stops resolving" — its entry
    /// goes first, and its channels close with the rest of its capabilities).
    /// Returns true when there was such a sidecar.
    fn teardown_sidecar(&self, pid: u32) -> bool {
        let mut found = false;
        // SAFETY: single-threaded test harness only.
        unsafe {
            let reg = &mut *self.sidecars.get();
            let mut i = 0;
            while i < reg.len() {
                if reg[i].2 == pid {
                    let handle = reg[i].3;
                    reg.remove(i);
                    (*self.free_handles.get()).push(handle);
                    found = true;
                } else {
                    i += 1;
                }
            }
        }
        found
    }

    /// POSIX-Environments E5: the live registry's entry count — the number the
    /// leak tests hold stable across a recycle loop.
    pub fn sidecar_count(&self) -> usize {
        // SAFETY: single-threaded test harness only.
        unsafe { (*self.sidecars.get()).len() }
    }

    /// POSIX-Environments E5: handles `cap_revoke` was called with.
    pub fn revoked_handles(&self) -> Vec<u32> {
        // SAFETY: single-threaded test harness only.
        unsafe { (*self.revoked.get()).clone() }
    }

    /// POSIX-Environments E5: pids `proc_kill` was called with, in order.
    pub fn killed_pids(&self) -> Vec<u32> {
        // SAFETY: single-threaded test harness only.
        unsafe { (*self.killed.get()).clone() }
    }

    /// POSIX-Environments E5: regions released through `free_region_in`.
    pub fn freed_regions(&self) -> Vec<(u64, u64, u32)> {
        // SAFETY: single-threaded test harness only.
        unsafe { (*self.freed_regions.get()).clone() }
    }

    /// POSIX-Environments E5: model the kernel's deferred kill of a RUNNING
    /// target — every subsequent `proc_kill` records the pid but leaves the
    /// sidecar registered, so `sidecar_pid` keeps resolving it.
    pub fn set_kill_deferred(&self, deferred: bool) {
        // SAFETY: single-threaded test harness only.
        unsafe { *self.kill_deferred.get() = deferred };
    }

    /// POSIX-Environments E5: the schedule tick that finishes a deferred
    /// teardown — every killed pid's registry entry goes away now.
    pub fn complete_deferred_kill(&self) {
        // SAFETY: single-threaded test harness only.
        unsafe { *self.kill_deferred.get() = false };
        for pid in self.killed_pids() {
            self.teardown_sidecar(pid);
        }
    }

    /// POSIX-Environments E5: model a `partition destroy`. The kernel kills
    /// every process in the partition (`process_kill_partition`, which drops
    /// each sidecar's registry entry) and deactivates the slot, after which
    /// `sys_sls_free_region()` refuses a release into it because
    /// `partition_reclaim_all_frames()` has already returned every frame that
    /// partition owned. Both halves are modelled, because both are what the
    /// environment manager's partition-teardown handling depends on.
    pub fn destroy_partition(&self, partition: u32) {
        // SAFETY: single-threaded test harness only.
        unsafe {
            let reg = &mut *self.sidecars.get();
            let mut i = 0;
            while i < reg.len() {
                if reg[i].1 == partition {
                    let handle = reg[i].3;
                    reg.remove(i);
                    (*self.free_handles.get()).push(handle);
                } else {
                    i += 1;
                }
            }
            (*self.dead_partitions.get()).push(partition);
        }
    }

    /// POSIX-Environments E4: make `alloc_region` return 0 (frame pool cannot
    /// back the request), so tests can drive the region-exhaustion path.
    pub fn set_regions_exhausted(&self, exhausted: bool) {
        // SAFETY: single-threaded test harness only.
        unsafe { *self.regions_exhausted.get() = exhausted };
    }

    /// P3 inc. 1: every `placement_can_hold` the create path asked, as
    /// `(target_partition, frames)`, in order — the refusal test asserts the
    /// pre-flight asked about the RIGHT partition with the WHOLE demand.
    pub fn placement_queries(&self) -> Vec<(u32, u64)> {
        // SAFETY: single-threaded test harness only.
        unsafe { (*self.placement_queries.get()).clone() }
    }

    /// P3 inc. 1: the node's free-frame answer basis (`u64::MAX` = no
    /// limit), so a test can refuse a placement on node capacity alone.
    pub fn set_placement_free(&self, frames: u64) {
        // SAFETY: single-threaded test harness only.
        unsafe { *self.placement_free.get() = frames };
    }

    /// P3 inc. 1: give partition `p` a frame quota against `usage`, the way
    /// LPAR Phase 13's frame_pool.c stores them (quota 0 = unlimited), so a
    /// test can drive the quota-refusal arithmetic exactly.
    pub fn set_partition_frame_quota(&self, p: u32, quota: u64, usage: u64) {
        // SAFETY: single-threaded test harness only.
        unsafe {
            let qs = &mut *self.placement_quotas.get();
            if let Some(e) = qs.iter_mut().find(|e| e.0 == p) {
                *e = (p, quota, usage);
            } else {
                qs.push((p, quota, usage));
            }
        }
    }

    /// P3 inc. 1: fail `alloc_region_in` once `n` regions have been attempted
    /// (-1 restores the always-succeed posture).
    pub fn set_region_fail_after(&self, n: i64) {
        // SAFETY: single-threaded test harness only.
        unsafe { *self.region_fail_after.get() = n };
    }

    /// P3 inc. 1: fail `create_sidecar_in` once `n` creations have been
    /// attempted (-1 restores the always-succeed posture).
    pub fn set_sidecar_fail_after(&self, n: i64) {
        // SAFETY: single-threaded test harness only.
        unsafe { *self.sidecar_fail_after.get() = n };
    }

    /// P3 inc. 1: region bases released through `env_storage_release`.
    pub fn released_storage(&self) -> Vec<u64> {
        // SAFETY: single-threaded test harness only.
        unsafe { (*self.released_storage.get()).clone() }
    }

    /// App-Bundles A2: every `env_storage_attach` attempt, in order.
    pub fn storage_attaches(&self) -> Vec<(u32, u32, u64, u64)> {
        // SAFETY: single-threaded test harness only.
        unsafe { (*self.storage_attaches.get()).clone() }
    }

    /// Register a capability on a handle (used by tests to set up initial state).
    pub fn register_cap(&mut self, handle: u32, cap: CapInfo) {
        if (handle as usize) < self.endpoints.len() {
            self.endpoints[handle as usize].set_cap(cap);
        }
    }

    /// Handles minted by `create_sidecar` since construction, in order.
    pub fn spawn_handles(&self) -> Vec<u32> {
        // SAFETY: single-threaded test harness only.
        unsafe { (*self.spawns.get()).clone() }
    }

    /// Enqueue a message onto a channel (simulate kernel-to-sidecar delivery).
    pub fn inject_msg(&self, handle: u32, tag: u32, payload: &[u8]) {
        if (handle as usize) < self.endpoints.len() {
            self.endpoints[handle as usize].push(tag, payload.to_vec(), Vec::new());
        }
    }

    /// Simulate the peer closing: a CLOSE event becomes pending on the
    /// endpoint (the real kernel sets close_evt on explicit close / death).
    pub fn inject_close(&self, handle: u32, reason: u16, detail: u32) {
        if (handle as usize) < self.endpoints.len() {
            self.endpoints[handle as usize].mark_closed(reason, detail);
        }
    }

    /// Queued-message count on a handle (tests verify blocking sends
    /// landed on the console endpoint).
    pub fn queue_len(&self, handle: u32) -> usize {
        if (handle as usize) < self.endpoints.len() {
            self.endpoints[handle as usize].queue_len()
        } else {
            0
        }
    }

    /// Tag of the head queued message on a handle, if any.
    pub fn peek_tag(&self, handle: u32) -> Option<u32> {
        if (handle as usize) < self.endpoints.len() {
            self.endpoints[handle as usize].head_tag()
        } else {
            None
        }
    }

    /// Allocate the next channel handle.
    pub fn alloc_handle(&mut self) -> u32 {
        let h = unsafe { *self.next_handle.get() };
        unsafe { *self.next_handle.get() = h + 1 };
        h
    }
}

impl Default for SimKernel {
    fn default() -> Self {
        Self::new()
    }
}

impl Kernel for SimKernel {
    fn wait(&self, chans: &[u32], timeout_ns: u64) -> Result<(usize, u16), i32> {
        for (i, &handle) in chans.iter().enumerate() {
            if (handle as usize) >= self.endpoints.len() {
                continue;
            }
            let ep = &self.endpoints[handle as usize];
            if !ep.is_empty() {
                return Ok((i, aerosls_proto::CH_KIND_MSG));
            }
            if ep.close_info().is_some() {
                return Ok((i, CH_KIND_CLOSE));
            }
        }
        // The real kernel parks a TIMEOUT_NONE wait until an event and wakes
        // a finite-deadline wait at its deadline with ERR_TIMEOUT (kernel/
        // chan.c + process.c's cap_park_deadline_tick). The host fake cannot
        // block, so it models the two observable outcomes: a finite deadline
        // with nothing ready means the deadline has passed (ERR_TIMEOUT);
        // TIMEOUT_NONE with nothing ready means the wait has not yet been
        // woken (CH_KIND_NONE — a single-iteration test sees "no event").
        if timeout_ns != aerosls_proto::kabi::TIMEOUT_NONE {
            return Err(aerosls_proto::kabi::ERR_TIMEOUT);
        }
        Ok((0, CH_KIND_NONE))
    }

    fn recv(
        &self,
        chan: u32,
        buf: &mut [u8],
        slots: &mut [GrantedCap],
    ) -> Result<aerosls_proto::kabi::RecvResult, i32> {
        if (chan as usize) >= self.endpoints.len() {
            return Err(-1);
        }
        let ep = &self.endpoints[chan as usize];
        if let Some((tag, payload, caps)) = ep.pop() {
            let len = payload.len().min(buf.len());
            buf[..len].copy_from_slice(&payload[..len]);

            let n_caps = caps.len().min(slots.len());
            for i in 0..n_caps {
                slots[i] = caps[i];
            }

            return Ok(aerosls_proto::kabi::RecvResult {
                kind: aerosls_proto::CH_KIND_MSG,
                flags: 0,
                tag,
                len,
                n_caps,
            });
        }
        if let Some((reason, detail)) = ep.close_info() {
            // Close body, the kernel's wire format (kernel/chan.c): reason
            // u16 LE, detail u32 LE, pad 2.
            let body = [
                (reason & 0xFF) as u8,
                (reason >> 8) as u8,
                (detail & 0xFF) as u8,
                ((detail >> 8) & 0xFF) as u8,
                ((detail >> 16) & 0xFF) as u8,
                ((detail >> 24) & 0xFF) as u8,
                0,
                0,
            ];
            // Delivered exactly once, matching the kernel's close_evt
            // contract (kernel/chan.c): a second recv sees an empty
            // endpoint and fails instead of re-delivering the CLOSE.
            ep.mark_closed_cleared();
            let len = body.len().min(buf.len());
            buf[..len].copy_from_slice(&body[..len]);
            return Ok(aerosls_proto::kabi::RecvResult {
                kind: CH_KIND_CLOSE,
                flags: 0,
                tag: 0,
                len,
                n_caps: 0,
            });
        }
        Err(-1)
    }

    fn send(
        &self,
        chan: u32,
        tag: u32,
        _flags: u16,
        payload: &[u8],
        _caps: &[SendCap],
        _timeout_ns: u64,
    ) -> Result<(), i32> {
        if (chan as usize) >= self.endpoints.len() {
            return Err(-1);
        }
        self.endpoints[chan as usize].push(tag, payload.to_vec(), Vec::new());
        Ok(())
    }

    fn close(&self, _chan: u32, _reason: u16, _detail: u32) -> Result<(), i32> {
        Ok(())
    }

    /// E5: give a sidecar's channel handle back to the sim's reuse pool — the
    /// kernel's cap_revoke drops the holder (the slot returns) and frees the
    /// channel at refcount 0 (the channel id returns), so a create/destroy
    /// loop must be able to reuse both. Handing the handle back is what makes
    /// the sim's channel budget exercised the way the kernel's is.
    fn cap_revoke(&self, handle: u32) -> Result<(), i32> {
        if (handle as usize) >= self.endpoints.len() {
            return Err(-1);
        }
        // SAFETY: single-threaded test harness only.
        unsafe {
            (*self.revoked.get()).push(handle);
            let free = &mut *self.free_handles.get();
            if !free.contains(&handle) {
                self.endpoints[handle as usize].reset();
                free.push(handle);
            }
        }
        Ok(())
    }

    fn cap_info(&self, handle: u32) -> Result<CapInfo, i32> {
        if (handle as usize) >= self.endpoints.len() {
            return Err(-1);
        }
        Ok(self.endpoints[handle as usize].cap())
    }

    fn create_sidecar(&self, manifest: &[u8]) -> Result<(u32, u32), i32> {
        // Mint a fresh channel endpoint for the spawned sidecar (the real
        // kernel creates a process and returns the parent's messenger
        // ends; the sim has no process model, so the new handle IS the
        // messenger — both ends, per the sim's single-handle channel).
        // E5: prefer a channel a torn-down sidecar gave back. The kernel frees
        // a dead sidecar's channels and reuses the slots, so a recycle loop
        // past the channel budget is only possible if the sim does the same.
        // A reused endpoint is reset first, so nothing of its previous owner
        // (a queued message, a pending close) survives into the next sidecar.
        let h = match unsafe { (*self.free_handles.get()).pop() } {
            Some(h) => {
                self.endpoints[h as usize].reset();
                h
            }
            None => {
                let h = unsafe { *self.next_handle.get() };
                unsafe { *self.next_handle.get() = h + 1 };
                h
            }
        };
        if (h as usize) >= self.endpoints.len() {
            return Err(-1);
        }
        self.endpoints[h as usize].set_cap(CapInfo {
            ty: CAP_CHAN,
            rights: 0x0003,
            flags: 0,
            base: 0,
            len: 0,
        });
        // SAFETY: single-threaded test harness only.
        unsafe { (*self.spawns.get()).push(h) };
        let _ = manifest.len(); // the sim trusts the blob (kernel validates it)
        Ok((h, h))
    }

    /// P3 inc. 1: the placement gate asked as a QUESTION (kabi's trait
    /// method; kernel/cap.h's SYS_SLS_PLACEMENT_CAN_HOLD contract, answered
    /// from this sim's own knobs). Every question is recorded, so a refusal
    /// test can prove the pre-flight asked about the TARGET partition with
    /// the WHOLE environment's frames — and that it asked at all, which is
    /// the tooth that bites when the pre-flight is deleted.
    fn app_warm_install(&self, req: &mut AppWarmInstallReq)
        -> Result<(u64, u64), i32> {
        // The request is recorded BEFORE the answer, the way the kernel's
        // counters see a refused call's request and register nothing.
        // SAFETY: single-threaded test harness only.
        unsafe { (*self.warm_installs.get()).push(*req) };
        let code = unsafe { *self.warm_install_result.get() };
        if code != 0 {
            return Err(code);
        }
        // The OUT fields are written only on an accepted install.
        req.out_slot = 0;
        req.out_sequence = 41;
        Ok((req.out_slot, req.out_sequence))
    }

    fn placement_can_hold(&self, target_partition: u32, frames: u64) -> bool {
        // SAFETY: single-threaded test harness only.
        unsafe {
            (*self.placement_queries.get()).push((target_partition, frames));
            if frames == 0 {
                return true;
            }
            // Quota first, exactly as cap.c does it (exact, O(1)); quota 0
            // is unlimited, the kernel's BSS-zero default.
            if let Some(&(_, quota, usage)) = (*self.placement_quotas.get())
                .iter()
                .find(|e| e.0 == target_partition)
            {
                if quota != 0 && usage + frames > quota {
                    return false;
                }
            }
            frames <= *self.placement_free.get()
        }
    }

    fn alloc_region(&self, nframes: u64, align_frames: u64) -> u64 {
        // 0 in the partition slot is the ABI's "charge the caller" — the sim
        // does not model a caller's partition, so the two are distinguished by
        // value, exactly as the kernel sees them.
        self.alloc_region_in(nframes, align_frames, 0)
    }

    fn alloc_region_in(&self, nframes: u64, align_frames: u64,
                       target_partition: u32) -> u64 {
        // SAFETY: single-threaded test harness only.
        unsafe { (*self.regions.get()).push((nframes, align_frames, target_partition)) };
        if unsafe { *self.regions_exhausted.get() } {
            return 0;
        }
        // P3 inc. 1: a set mid-way shortfall — every attempt past the limit
        // is refused while the earlier ones still succeeded, which is the
        // partial state the create path's rollback must undo.
        let fail_after = unsafe { *self.region_fail_after.get() };
        if fail_after >= 0
            && unsafe { (*self.regions.get()).len() } as i64 > fail_after
        {
            return 0;
        }
        let base = unsafe { *self.next_region_base.get() };
        // Advance by the request size so successive regions are distinct and
        // non-overlapping — the env manager relies on distinct storage bases.
        unsafe { *self.next_region_base.get() = base + nframes * 4096 };
        base
    }

    fn env_storage_attach(&self, _partition_id: u32, _index: u32,
                          _region_base: u64, _region_bytes: u64) -> Result<(), i32> {
        // The host sim has no NVMe, so attach is an accounting no-op that
        // says yes — create_environment runs, the regions and names behave
        // as they will on the real kernel. Durability itself is proven by
        // tests/env_storage_host_test.c (the REAL kernel module) and the
        // live boot guard, never by a fake asserting itself.
        // The ATTEMPT is recorded, because A2's warm create must NOT attach:
        // the install claims the store, and it refuses one that exists.
        // SAFETY: single-threaded test harness only.
        unsafe {
            (*self.storage_attaches.get()).push((
                _partition_id, _index, _region_base, _region_bytes,
            ))
        };
        Ok(())
    }

    fn env_storage_release(&self, region_base: u64) -> Result<(), i32> {
        // P3 inc. 1: attach is an accounting no-op here, so release is one
        // too — but RECORDED, because "the failed create released its
        // store" is a claim a test must be able to check rather than take
        // on faith.
        // SAFETY: single-threaded test harness only.
        unsafe { (*self.released_storage.get()).push(region_base) };
        Ok(())
    }

    fn create_sidecar_in(&self, manifest: &[u8], target_partition: u32) -> Result<(u32, u32), i32> {
        // SAFETY: single-threaded test harness only.
        unsafe { (*self.created.get()).push((manifest.to_vec(), target_partition)) };
        // P3 inc. 1: a set failure point — the SECOND create of a two-create
        // path fails after the first succeeded, which is the state the
        // rollback has to unwind. The attempt is recorded before the
        // refusal, the way the real kernel's counters see a refused create's
        // request while registering no sidecar.
        let fail_after = unsafe { *self.sidecar_fail_after.get() };
        if fail_after >= 0
            && unsafe { (*self.created.get()).len() } as i64 > fail_after
        {
            return Err(-1);
        }
        let ends = self.create_sidecar(manifest)?;
        // E5: register the new sidecar under its manifest NAME in its target
        // partition, the way the real kernel's create path does, so
        // `sidecar_pid` can resolve it and the destroy path has something real
        // to look up. A manifest without a name record is skipped rather than
        // given a synthetic one: an unnamed sidecar cannot be resolved by the
        // real registry either, and inventing a name here would hide that.
        let name = aerosls_proto::manifest::parse_manifest(manifest)
            .ok()
            .and_then(|m| m.name.map(|n| n.as_bytes().to_vec()));
        if let Some(name) = name {
            let pid = unsafe { *self.next_sim_pid.get() };
            unsafe { *self.next_sim_pid.get() = pid + 1 };
            // SAFETY: single-threaded test harness only.
            unsafe { (*self.sidecars.get()).push((name, target_partition, pid, ends.0)) };
        }
        Ok(ends)
    }

    fn free_region_in(&self, base: u64, nframes: u64, target_partition: u32) -> bool {
        // A zero base is the allocator's own failure value, so there is nothing
        // to release; a zero-length region is refused the way the kernel's
        // free_contiguous_frames_for_partition refuses it.
        if base == 0 || nframes == 0 {
            return false;
        }
        // SAFETY: single-threaded test harness only.
        unsafe {
            // E5: refused — before the bitmap is touched — when the charged
            // partition is not active (sys_sls_free_region).
            if (*self.dead_partitions.get()).contains(&target_partition) {
                return false;
            }
            (*self.freed_regions.get()).push((base, nframes, target_partition));
        }
        true
    }

    fn sidecar_pid(&self, name: &str, partition: u32) -> u32 {
        let want = name.as_bytes();
        // SAFETY: single-threaded test harness only.
        unsafe {
            (*self.sidecars.get())
                .iter()
                .find(|(n, p, _, _)| n.as_slice() == want && *p == partition)
                .map(|(_, _, pid, _)| *pid)
                .unwrap_or(0)
        }
    }

    fn proc_kill(&self, pid: u32) {
        // SAFETY: single-threaded test harness only.
        unsafe { (*self.killed.get()).push(pid) };
        if unsafe { *self.kill_deferred.get() } {
            return; // the kernel defers a RUNNING target; see the field comment
        }
        self.teardown_sidecar(pid);
    }
}

/* Shared-kernel form: the demo runs ONE sidecar holding several channels
 * (console + Device Manager) over the same kernel instance, so tests share
 * one SimKernel between the channels. A bare `impl Kernel for Rc<SimKernel>`
 * would violate the orphan rule (Kernel and Rc are both foreign), so the
 * local newtype `SharedKernel` wraps the Rc. The real kernel (RealKernel)
 * is a Copy unit struct, so the entry path needs no wrapper. */
#[derive(Clone)]
pub struct SharedKernel(pub Rc<SimKernel>);

impl SharedKernel {
    pub fn new() -> Self {
        SharedKernel(Rc::new(SimKernel::new()))
    }

    /// Wrap an already-configured sim (tests register initial caps on the
    /// plain `SimKernel` before sharing it between channels — an `Rc`
    /// cannot be borrowed mutably).
    pub fn from_sim(sim: SimKernel) -> Self {
        SharedKernel(Rc::new(sim))
    }

    /// Borrow the underlying sim (tests inspect queues / inject events).
    pub fn sim(&self) -> &SimKernel {
        &self.0
    }
}

impl Default for SharedKernel {
    fn default() -> Self {
        Self::new()
    }
}

impl Kernel for SharedKernel {
    fn wait(&self, chans: &[u32], timeout_ns: u64) -> Result<(usize, u16), i32> {
        self.0.wait(chans, timeout_ns)
    }

    fn recv(
        &self,
        chan: u32,
        buf: &mut [u8],
        slots: &mut [GrantedCap],
    ) -> Result<aerosls_proto::kabi::RecvResult, i32> {
        self.0.recv(chan, buf, slots)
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
        self.0.send(chan, tag, flags, payload, caps, timeout_ns)
    }

    fn close(&self, chan: u32, reason: u16, detail: u32) -> Result<(), i32> {
        self.0.close(chan, reason, detail)
    }

    fn cap_revoke(&self, handle: u32) -> Result<(), i32> {
        self.0.cap_revoke(handle)
    }

    fn cap_info(&self, handle: u32) -> Result<CapInfo, i32> {
        self.0.cap_info(handle)
    }

    fn create_sidecar(&self, manifest: &[u8]) -> Result<(u32, u32), i32> {
        self.0.create_sidecar(manifest)
    }

    fn create_sidecar_in(&self, manifest: &[u8], target_partition: u32) -> Result<(u32, u32), i32> {
        self.0.create_sidecar_in(manifest, target_partition)
    }

    fn alloc_region(&self, nframes: u64, align_frames: u64) -> u64 {
        self.0.alloc_region(nframes, align_frames)
    }

    fn alloc_region_in(&self, nframes: u64, align_frames: u64,
                       target_partition: u32) -> u64 {
        self.0.alloc_region_in(nframes, align_frames, target_partition)
    }

    fn free_region_in(&self, base: u64, nframes: u64, target_partition: u32) -> bool {
        self.0.free_region_in(base, nframes, target_partition)
    }

    fn env_storage_attach(&self, partition_id: u32, index: u32,
                          region_base: u64, region_bytes: u64) -> Result<(), i32> {
        self.0.env_storage_attach(partition_id, index, region_base, region_bytes)
    }

    fn env_storage_release(&self, region_base: u64) -> Result<(), i32> {
        self.0.env_storage_release(region_base)
    }

    fn placement_can_hold(&self, target_partition: u32, frames: u64) -> bool {
        self.0.placement_can_hold(target_partition, frames)
    }

    fn sidecar_pid(&self, name: &str, partition: u32) -> u32 {
        self.0.sidecar_pid(name, partition)
    }

    fn proc_kill(&self, pid: u32) {
        self.0.proc_kill(pid)
    }
}
