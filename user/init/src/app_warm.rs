//! App-Bundles A2: install a WARM bundle into an environment init CREATED
//! (`SYS_SLS_APP_WARM_INSTALL`, 331).
//!
//! ─── What this module is ─────────────────────────────────────────────────
//! The cold bundle's import (A1, `app_import.rs`) has no environment to pour
//! into: it stages an image and hands it to the POSIX sidecar. A warm bundle
//! does: it carries a captured environment's record and payload, and the
//! install pours them into an environment the manager created for it. This is
//! the ring-3 CALLER of the kernel's verb — the twin of
//! `kernel/app_bundle_entry.c`, and the only place init builds that request.
//!
//! ─── What the caller supplies, and what it does not ──────────────────────
//! The request carries the CREATE's facts, taken from the `Environment` the
//! create returned: where its three regions landed, the env handle and console
//! the manager assigned, the four channels it minted, and the store region it
//! allocated. It carries nothing else. The record comes from the bundle the
//! kernel bound at boot, this boot's sequence comes from the kernel's own
//! checkpoint layer, and the payload slot and extent are the kernel's to
//! choose — a caller that could name them could talk the import into re-using
//! one.
//!
//! ─── Region order is the RECORD's, not the struct's ───────────────────────
//! `Environment` declares `(rd_heap, rd_storage, px_heap)`; the record's order
//! is `(POSIX heap, ramdisk heap, ramdisk storage)` — the same order
//! `environment_register_reply` writes, and the order the admission gate checks
//! the placement in. Building this list from the struct's field order would
//! hand the gate a placement that is not the record's and refuse every import.
//!
//! ─── Why the store is the create's and the install's ─────────────────────
//! The environment is created by `create_environment_warm`, which does NOT
//! attach the store: the install attaches the extent the imported record will
//! name, and it refuses an environment that already owns one. So
//! `env.rd_storage` travels here as the region to attach, not as an attached
//! store — and a refused install is the manager's to unwind
//! (`EnvManager::install_warm`).
//!
//! A refusal is the kernel's named `AB_INSTALL_*` code, returned as a negative
//! syscall reply and split into `Err(code)` by the ABI twin. This module adds
//! no names of its own and logs nothing: the manager reports the same code it
//! got.

use aerosls_proto::kabi::{AppWarmInstallReq, Kernel};

use crate::env_manager::{
    Environment, POSIX_HEAP_FRAMES, RD_HEAP_FRAMES, RD_STORAGE_BYTES, RD_STORAGE_FRAMES,
};

/// Install the boot's warm bundle into `env`, which `env_id` and `console_id`
/// identify in this boot. Returns `(slot, sequence)` on success, or the named
/// `AB_INSTALL_*` refusal code — the same code the kernel logged.
pub fn install<K: Kernel>(
    k: &K,
    env: &Environment,
    env_id: u32,
    console_id: u32,
) -> Result<(u64, u64), i32> {
    let mut req = AppWarmInstallReq {
        partition_id: env.partition,
        index: env.index,
        env_id,
        console_id,
        n_regions: 3,
        region_base: [env.px_heap, env.rd_heap, env.rd_storage],
        region_frames: [
            POSIX_HEAP_FRAMES as u32,
            RD_HEAP_FRAMES as u32,
            RD_STORAGE_FRAMES as u32,
        ],
        n_chans: 4,
        chans: [env.ramdisk_r, env.ramdisk_w, env.posix_r, env.posix_w],
        store_region_base: env.rd_storage,
        store_region_bytes: RD_STORAGE_BYTES,
        out_slot: 0,
        out_sequence: 0,
    };
    k.app_warm_install(&mut req)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::env_manager::{create_environment_warm, EnvImages};
    use crate::sim::SimKernel;

    fn images() -> EnvImages {
        EnvImages {
            ramdisk_kaddr: 0x4000_0000,
            ramdisk_size: 0x10_000,
            posix_kaddr: 0x5000_0000,
            posix_size: 0x20_000,
        }
    }

    /// The request is built from the create's own values, and every field the
    /// kernel reads has the create's fact in it — including the store the
    /// create left unattached for the install to claim.
    #[test]
    fn the_request_is_the_created_environment_field_for_field() {
        let k = SimKernel::new();
        let env = create_environment_warm(&k, 6, 4, &images()).expect("the create lands");
        assert!(k.storage_attaches().is_empty(),
                "the warm create does not attach a store");

        let done = install(&k, &env, 12, 4).expect("the sim accepts the install");
        assert_eq!(done, (0, 41));

        let reqs = k.warm_installs();
        assert_eq!(reqs.len(), 1);
        let r = reqs[0];
        assert_eq!((r.partition_id, r.index, r.env_id, r.console_id), (6, 4, 12, 4));
        assert_eq!(r.region_base, [env.px_heap, env.rd_heap, env.rd_storage]);
        assert_eq!(r.region_frames,
                   [POSIX_HEAP_FRAMES as u32, RD_HEAP_FRAMES as u32,
                    RD_STORAGE_FRAMES as u32]);
        assert_eq!(r.chans, [env.ramdisk_r, env.ramdisk_w, env.posix_r, env.posix_w]);
        assert_eq!((r.store_region_base, r.store_region_bytes),
                   (env.rd_storage, RD_STORAGE_BYTES));
    }

    /// A refusal travels as `Err(code)` and nothing else: the sim's OUT fields
    /// stay zero, so a caller can never read a slot out of a refusal.
    #[test]
    fn a_refusal_is_the_kernel_code_and_no_slot() {
        let k = SimKernel::new();
        k.set_warm_install_result(5); // AB_INSTALL_EXTENT
        let env = create_environment_warm(&k, 6, 4, &images()).expect("the create lands");
        assert_eq!(install(&k, &env, 1, 4), Err(5));
    }
}
