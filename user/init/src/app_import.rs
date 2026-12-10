//! App-Bundles A1b/A1c: import the cold bundle from the initrd, attach its
//! store, and run its app.
//!
//! The kernel verifies `boot/app.bundle` and stages its three parts
//! (`SYS_SLS_APP_IMPORT`, 330). This module owns the things the kernel could
//! not do:
//!
//!   1. it ALLOCATES the placement the app will live in — a 256 KiB image
//!      region (the staged image bytes), a 64 KiB budget heap, and a 1 MiB
//!      storage region (the app's files) — from the frame pool, charged to
//!      init's partition,
//!   2. it PATCHES the bundle's packed 310 manifest: the budget cap's base
//!      becomes the heap it just allocated, and the `image_kaddr` footer
//!      becomes the image region's base, with `total_len` and the body CRC
//!      recomputed exactly the way the builders in this crate do it, and
//!   3. it calls `create_sidecar_in` with the patched blob, which is the same
//!      310 path every boot sidecar takes.
//!
//! ─── The extent (A1c) ──────────────────────────────────────────────────
//! The bundle carries the app's files as its extent. The kernel attaches the
//! storage region under (`partition`, index) BEFORE it copies a byte, so an
//! over-quota attach refuses the whole import by name and no frame is taken.
//! After the import returns, this module writes the staged bytes through
//! (`env_storage_write`), which charges the partition and persists them. The
//! index is the last of the eight stores, well clear of the boot environments'
//! own stores.
//!
//! This module does NOT touch the storage region's bytes directly: the region
//! is a cap it holds, not memory mapped into init's own page table (writing
//! there faults, and the boot proved it). The kernel stages and re-reads
//! through physical addresses, so the bytes only ever move kernel-side.
//! Durability itself is not claimed here: init runs before the NVMe queue is
//! up, so this boot's store is RAM-backed by design (env_storage.h), and the
//! serial line says so. tests/env_storage_host_test.c owns the device half.
//!
//! ─── The verb's cap gate ────────────────────────────────────────────────
//! SYS_SLS_APP_IMPORT writes into the three addresses the request names, so
//! the kernel refuses a destination no MEM cap of the caller covers (it used
//! to accept any kernel address). All three destinations here are therefore
//! cap-backed before the call:
//!   * the manifest buffer comes from the bump heap, which lives inside the
//!     `budget` MEM cap from init's own BIB, and
//!   * the image and extent regions get a MEM cap (R|W) minted over them right
//!     after `alloc_region_in` returns them.
//! Three probes ask the verb for a destination it must refuse, so a real boot
//! shows the AB_REFUSE_CAP refusal three ways: an uncovered manifest buffer,
//! an uncovered image region, and an image range that starts inside the image
//! cap and ends past it. Their failures are expected and ignored.
//!
//! The bundle's own identity digest is NOT recomputed: it was taken over the
//! canonical form, which zeroes the placement facts (kernel/app_bundle.h,
//! §4 re-keying). So a bundle digest that verified before the patch still
//! verifies after, and no byte the digest covers was touched.
//!
//! Every failure is a named refusal where the kernel has a name for it, and
//! releases what it allocated — a refused import leaves no frames held and no
//! store behind.

use aerosls_proto::kabi::{Kernel, RealKernel, ERR_NOMEM};
use aerosls_proto::manifest::{
    build_manifest, crc32, parse_manifest, CapKind, Manifest, ManifestCap, HEADER_LEN,
};
use core::fmt::Write as _;

use crate::serial::serial_log;

/// Staging region for the app's image (64 frames = 256 KiB). SIZED for the
/// fixture (a 856-byte program) with a wide margin; the kernel refuses by
/// name if the bundle's image does not fit, before it copies a byte.
pub const APP_IMAGE_FRAMES: u64 = 64;
/// The app's budget heap — must match APP_HEAP_BYTES in
/// user/bootimage/src/layout.rs and the bundle manifest's own meme_bytes.
pub const APP_HEAP_FRAMES: u64 = 16;
const APP_HEAP_BYTES: u64 = APP_HEAP_FRAMES * 4096;
/// The app's storage region: one whole extent (RD_STORAGE_FRAMES 256 × 4 KiB),
/// so a store is exactly the region and page i maps to extent page i.
pub const APP_EXTENT_FRAMES: u64 = 256;
const APP_EXTENT_BYTES: u64 = APP_EXTENT_FRAMES * 4096;
/// The store's index: the last of ENV_STORAGE_MAX (8), clear of the boot
/// environments' own stores.
pub const APP_EXTENT_INDEX: u32 = 7;
const FRAME: u64 = 4096;
/// A packed 310 manifest is a few hundred bytes; 4 KiB is the ceiling.
const MANIFEST_MAX: usize = 4096;

struct Buf {
    bytes: [u8; 160],
    pos: usize,
}

impl Buf {
    fn new() -> Self {
        Self { bytes: [0; 160], pos: 0 }
    }
    fn as_str(&self) -> &str {
        core::str::from_utf8(&self.bytes[..self.pos]).unwrap_or("[app]")
    }
}

impl core::fmt::Write for Buf {
    fn write_str(&mut self, s: &str) -> core::fmt::Result {
        let room = &mut self.bytes[self.pos..];
        let n = s.len().min(room.len());
        room[..n].copy_from_slice(&s.as_bytes()[..n]);
        self.pos += n;
        Ok(())
    }
}

fn log_fmt(args: core::fmt::Arguments<'_>) {
    let mut b = Buf::new();
    let _ = b.write_fmt(args);
    serial_log(b.as_str());
}

/// Hand back everything an import allocated, in the order that keeps no cap
/// naming freed frames and no store naming a freed region.
fn unwind(image_base: u64, image_cap: i32, heap_base: u64, extent_base: u64,
          extent_cap: i32, has_store: bool) {
    if has_store {
        let _ = RealKernel.env_storage_release(extent_base);
    }
    if extent_cap >= 0 {
        let _ = RealKernel.cap_revoke(extent_cap as u32);
    }
    if image_cap >= 0 {
        let _ = RealKernel.cap_revoke(image_cap as u32);
    }
    if extent_base != 0 {
        RealKernel.free_region_in(extent_base, APP_EXTENT_FRAMES, 0);
    }
    if image_base != 0 {
        RealKernel.free_region_in(image_base, APP_IMAGE_FRAMES, 0);
    }
    if heap_base != 0 {
        RealKernel.free_region_in(heap_base, APP_HEAP_FRAMES, 0);
    }
}

/// Import the boot bundle, attach its store and launch its app in init's own
/// partition.
///
/// `Ok((chan_r, chan_w))` — init's messenger handles to the new app, the same
/// pair a boot sidecar returns; `Err(kernel code)` after everything this
/// module allocated was handed back.
pub fn import_and_launch() -> Result<(u32, u32), i32> {
    let image_frames_cap = (APP_IMAGE_FRAMES * FRAME) as u32;
    let extent_bytes_cap = APP_EXTENT_BYTES as u32;

    // Placement first, so a shortage is refused (ERR_NOMEM) before the
    // kernel stages anything into a region that does not exist.
    let image_base = RealKernel.alloc_region_in(APP_IMAGE_FRAMES, 1, 0);
    let heap_base = RealKernel.alloc_region_in(APP_HEAP_FRAMES, 1, 0);
    let extent_base = RealKernel.alloc_region_in(APP_EXTENT_FRAMES, 1, 0);
    if image_base == 0 || heap_base == 0 || extent_base == 0 {
        unwind(image_base, -1, heap_base, extent_base, -1, false);
        log_fmt(format_args!(
            "[APP] import refused: ERR_NOMEM (no region for the app)\n"
        ));
        return Err(ERR_NOMEM);
    }

    // The verb writes into every destination only if the caller's own MEM caps
    // cover them. The image and extent regions are fresh frame-pool memory
    // with no cap, so mint one over each now; a failure here means the import
    // cannot be asked safely.
    let image_cap = match RealKernel.create_mem(image_base, APP_IMAGE_FRAMES as u32, 0x3) {
        Ok(idx) => idx as i32,
        Err(e) => {
            unwind(image_base, -1, heap_base, extent_base, -1, false);
            log_fmt(format_args!(
                "[APP] import refused: no MEM cap for the image region (code {})\n", e
            ));
            return Err(e);
        }
    };
    let extent_cap = match RealKernel.create_mem(extent_base, APP_EXTENT_FRAMES as u32, 0x3) {
        Ok(idx) => idx as i32,
        Err(e) => {
            unwind(image_base, image_cap, heap_base, extent_base, -1, false);
            log_fmt(format_args!(
                "[APP] import refused: no MEM cap for the extent region (code {})\n", e
            ));
            return Err(e);
        }
    };

    // Boot tooth: 0x1000 is covered by no cap, so the kernel must refuse this
    // before it copies a byte. Expected, and the real import below must work.
    match RealKernel.app_import_at(
        0x1000, MANIFEST_MAX as u32, image_base, image_frames_cap,
        extent_base, extent_bytes_cap, APP_EXTENT_INDEX,
    ) {
        Ok(_) => log_fmt(format_args!(
            "[APP] cap probe: WARNING — the verb accepted an uncovered address\n"
        )),
        Err(_) => log_fmt(format_args!(
            "[APP] cap probe: uncovered manifest address refused, as expected\n"
        )),
    }

    // Allocated from the bump heap, which sits inside init's `budget` MEM cap —
    // this is what makes the destination covered.
    let mut manifest = alloc::vec![0u8; MANIFEST_MAX];

    // The same tooth for the second destination: the manifest buffer is now
    // cap-covered, so the image check is the one that must refuse.
    match RealKernel.app_import_at(
        manifest.as_mut_ptr() as u64,
        MANIFEST_MAX as u32,
        0x1000,
        MANIFEST_MAX as u32,
        extent_base,
        extent_bytes_cap,
        APP_EXTENT_INDEX,
    ) {
        Ok(_) => log_fmt(format_args!(
            "[APP] cap probe: WARNING — the verb accepted an uncovered image region\n"
        )),
        Err(_) => log_fmt(format_args!(
            "[APP] cap probe: uncovered image region refused, as expected\n"
        )),
    }

    // Over-quota tooth: a destination that STARTS inside the image MEM cap and
    // ENDS past it. The image the bundle carries (856 B) is smaller than the
    // last 512 bytes of the cap, so that start is covered and the range still
    // runs off the end. Both destinations are covered this time, so a refusal
    // can only be the range check — not a missing cap.
    let over_quota = image_base + image_frames_cap as u64 - 512;
    match RealKernel.app_import_at(
        manifest.as_mut_ptr() as u64,
        MANIFEST_MAX as u32,
        over_quota,
        image_frames_cap,
        extent_base,
        extent_bytes_cap,
        APP_EXTENT_INDEX,
    ) {
        Ok(_) => log_fmt(format_args!(
            "[APP] cap probe: WARNING — the verb accepted an over-quota image dst 0x{:x}\n",
            over_quota
        )),
        Err(_) => log_fmt(format_args!(
            "[APP] cap probe: over-quota image dst 0x{:x} refused, as expected\n",
            over_quota
        )),
    }

    let rc = RealKernel.app_import(
        &mut manifest,
        image_base,
        image_frames_cap,
        extent_base,
        extent_bytes_cap,
        APP_EXTENT_INDEX,
    );
    let (manifest_len, image_len, extent_len) = match rc {
        Ok(v) => v,
        Err(e) => {
            // The kernel already logged the named AB_REFUSE_* code; give the
            // frames back so a refused import holds nothing (E4's rule). The
            // caps go first: they must not outlive the frames they name.
            unwind(image_base, image_cap, heap_base, extent_base, extent_cap, false);
            log_fmt(format_args!("[APP] import refused: kernel code {}\n", e));
            return Err(e);
        }
    };

    // Boot tooth: the store's key is now TAKEN, and the same key asked for
    // with a different region size must be refused BY NAME, not quietly
    // re-placed on this environment's frames. A second attach of (partition,
    // index) with other bytes is ENV_STORAGE_ERR_ID, which the verb reports as
    // AB_REFUSE_STORE before it copies a byte. Expected, and the real store is
    // untouched by it.
    match RealKernel.app_import(
        &mut manifest,
        image_base,
        image_frames_cap,
        extent_base,
        (APP_EXTENT_BYTES / 2) as u32,
        APP_EXTENT_INDEX,
    ) {
        Ok(_) => log_fmt(format_args!(
            "[APP] store probe: WARNING — the verb re-placed the store at index {}\n",
            APP_EXTENT_INDEX
        )),
        Err(_) => log_fmt(format_args!(
            "[APP] store probe: taken index {} with other bytes refused, as expected\n",
            APP_EXTENT_INDEX
        )),
    }

    // The store exists (the verb attached it before copying). Write the
    // staged bytes through: first-touch charging happens here, and a quota
    // refusal reverts the touched pages. The bytes move kernel-side; init
    // never dereferences the region.
    if extent_len != 0 {
        match RealKernel.env_storage_write(extent_base, 0, extent_len) {
            Ok(()) => log_fmt(format_args!(
                "[APP] extent written through: {} bytes @lba 0 (store index {}, region 0x{:x})\n",
                extent_len, APP_EXTENT_INDEX, extent_base
            )),
            Err(e) => {
                unwind(image_base, image_cap, heap_base, extent_base, extent_cap, true);
                log_fmt(format_args!(
                    "[APP] import refused: extent write-through failed (code {})\n", e
                ));
                return Err(e);
            }
        }
    }

    // Re-key the placement facts: the budget cap's base is the heap we own,
    // and the footer carries the image region we own. Everything the bundle's
    // digest covers stays as it was (kernel/app_bundle.h, §4).
    let patched = match repack(&manifest[..manifest_len as usize], heap_base, image_base, image_len) {
        Ok(b) => b,
        Err(e) => {
            unwind(image_base, image_cap, heap_base, extent_base, extent_cap, extent_len != 0);
            log_fmt(format_args!("[APP] import refused: manifest not usable ({})\n", e));
            return Err(e);
        }
    };
    log_fmt(format_args!(
        "[APP] manifest patched: image=0x{:x} ({} B) heap=0x{:x} ({} B) blob={} B\n",
        image_base, image_len, heap_base, APP_HEAP_BYTES, patched.len()
    ));

    match RealKernel.create_sidecar_in(&patched, 0) {
        Ok((r, w)) => {
            log_fmt(format_args!("[APP] launched: CHAN_R={} CHAN_W={}\n", r, w));
            Ok((r, w))
        }
        Err(e) => {
            unwind(image_base, image_cap, heap_base, extent_base, extent_cap, extent_len != 0);
            log_fmt(format_args!("[APP] create_sidecar_in failed: {}\n", e));
            Err(e)
        }
    }
}

/// Patch the bundle's packed manifest: budget base, image address, CRC.
/// Returns the blob ready for `create_sidecar`.
fn repack(
    manifest: &[u8],
    heap_base: u64,
    image_base: u64,
    image_len: u32,
) -> Result<alloc::vec::Vec<u8>, i32> {
    let m = parse_manifest(manifest).map_err(|_| ERR_NOMEM)?;

    // The image the bundle signed must be the image the kernel staged: a
    // disagreement is a refusal, never a create from bytes nobody verified.
    match m.image.as_ref() {
        Some(img) if img.size == image_len => {}
        _ => return Err(ERR_NOMEM),
    }

    let mut caps = m.caps;
    let mut budget_seen = false;
    for slot in caps.iter_mut() {
        if let Some(c) = slot {
            if c.name == "budget" {
                *slot = Some(ManifestCap {
                    name: c.name,
                    rights: c.rights,
                    kind: CapKind::Mem {
                        base: heap_base,
                        size: APP_HEAP_BYTES,
                    },
                });
                budget_seen = true;
            }
        }
    }
    if !budget_seen {
        return Err(ERR_NOMEM);
    }

    let rekeyed = Manifest { caps, ..m };
    let mut blob = build_manifest(&rekeyed);
    blob.extend_from_slice(&image_base.to_le_bytes());
    let total = blob.len() as u32;
    blob[16..20].copy_from_slice(&total.to_le_bytes());
    let crc = crc32(&blob[HEADER_LEN..]);
    blob[20..24].copy_from_slice(&crc.to_le_bytes());
    Ok(blob)
}
