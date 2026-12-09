//! App-Bundles A1b: import the cold bundle from the initrd and run its app.
//!
//! The kernel verifies `boot/app.bundle` and stages its two parts
//! (`SYS_SLS_APP_IMPORT`, 330). This module owns the three things the kernel
//! could not do:
//!
//!   1. it ALLOCATES the placement the app will live in — a 256 KiB image
//!      region (the staged image bytes) and a 64 KiB budget heap — from the
//!      frame pool, charged to init's partition,
//!   2. it PATCHES the bundle's packed 310 manifest: the budget cap's base
//!      becomes the heap it just allocated, and the `image_kaddr` footer
//!      becomes the image region's base, with `total_len` and the body CRC
//!      recomputed exactly the way the builders in this crate do it, and
//!   3. it calls `create_sidecar_in` with the patched blob, which is the same
//!      310 path every boot sidecar takes.
//!
//! ─── The verb's cap gate ────────────────────────────────────────────────
//! SYS_SLS_APP_IMPORT writes into the two addresses the request names, so the
//! kernel refuses a destination no MEM cap of the caller covers (it used to
//! accept any kernel address). Both destinations here are therefore cap-backed
//! before the call:
//!   * the manifest buffer comes from the bump heap, which lives inside the
//!     `budget` MEM cap from init's own BIB, and
//!   * the image region gets a MEM cap (R|W) minted over it right after
//!     `alloc_region_in` returns it.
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
//! frees the regions it allocated: a refused import leaves no frames held.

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

/// Import the boot bundle and launch its app in init's own partition.
///
/// `Ok((chan_r, chan_w))` — init's messenger handles to the new app, the same
/// pair a boot sidecar returns; `Err(kernel code)` after every allocated
/// region was handed back.
pub fn import_and_launch() -> Result<(u32, u32), i32> {
    let image_frames_cap = (APP_IMAGE_FRAMES * FRAME) as u32;

    // Placement first, so a shortage is refused (ERR_NOMEM) before the
    // kernel stages anything into a region that does not exist.
    let image_base = RealKernel.alloc_region_in(APP_IMAGE_FRAMES, 1, 0);
    let heap_base = RealKernel.alloc_region_in(APP_HEAP_FRAMES, 1, 0);
    if image_base == 0 || heap_base == 0 {
        if image_base != 0 {
            RealKernel.free_region_in(image_base, APP_IMAGE_FRAMES, 0);
        }
        if heap_base != 0 {
            RealKernel.free_region_in(heap_base, APP_HEAP_FRAMES, 0);
        }
        log_fmt(format_args!(
            "[APP] import refused: ERR_NOMEM (no region for the app)\n"
        ));
        return Err(ERR_NOMEM);
    }

    // The verb writes into both destinations only if the caller's own MEM caps
    // cover them. The image region is fresh frame-pool memory with no cap, so
    // mint one now; a failure here means the import cannot be asked safely.
    let image_cap = match RealKernel.create_mem(image_base, APP_IMAGE_FRAMES as u32, 0x3) {
        Ok(idx) => idx,
        Err(e) => {
            RealKernel.free_region_in(image_base, APP_IMAGE_FRAMES, 0);
            RealKernel.free_region_in(heap_base, APP_HEAP_FRAMES, 0);
            log_fmt(format_args!(
                "[APP] import refused: no MEM cap for the image region (code {})\n",
                e
            ));
            return Err(e);
        }
    };

    // Boot tooth: 0x1000 is covered by no cap, so the kernel must refuse this
    // before it copies a byte. Expected, and the real import below must work.
    match RealKernel.app_import_at(0x1000, MANIFEST_MAX as u32, image_base, image_frames_cap) {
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

    let rc = RealKernel.app_import(&mut manifest, image_base, image_frames_cap);
    let (manifest_len, image_len) = match rc {
        Ok(v) => v,
        Err(e) => {
            // The kernel already logged the named AB_REFUSE_* code; give the
            // frames back so a refused import holds nothing (E4's rule). The
            // image cap goes first: it must not outlive the frames it names.
            let _ = RealKernel.cap_revoke(image_cap as u32);
            RealKernel.free_region_in(image_base, APP_IMAGE_FRAMES, 0);
            RealKernel.free_region_in(heap_base, APP_HEAP_FRAMES, 0);
            log_fmt(format_args!("[APP] import refused: kernel code {}\n", e));
            return Err(e);
        }
    };

    // Re-key the placement facts: the budget cap's base is the heap we own,
    // and the footer carries the image region we own. Everything the bundle's
    // digest covers stays as it was (kernel/app_bundle.h, §4).
    let patched = match repack(&manifest[..manifest_len as usize], heap_base, image_base, image_len) {
        Ok(b) => b,
        Err(e) => {
            let _ = RealKernel.cap_revoke(image_cap as u32);
            RealKernel.free_region_in(image_base, APP_IMAGE_FRAMES, 0);
            RealKernel.free_region_in(heap_base, APP_HEAP_FRAMES, 0);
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
            let _ = RealKernel.cap_revoke(image_cap as u32);
            RealKernel.free_region_in(image_base, APP_IMAGE_FRAMES, 0);
            RealKernel.free_region_in(heap_base, APP_HEAP_FRAMES, 0);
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
