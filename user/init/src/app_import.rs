//! App-Bundles A1: import the cold bundle from the initrd, attach its store,
//! and hand its app to the POSIX sidecar.
//!
//! The kernel verifies `boot/app.bundle` and stages its three parts
//! (`SYS_SLS_APP_IMPORT`, 330) into buffers THIS sidecar names. This module
//! owns the things the kernel could not do:
//!
//!   1. it allocates the app's durable store — a 1 MiB storage region from
//!      the frame pool, charged to init's partition, with a MEM cap over it,
//!   2. it imports into two buffers it owns: the packed 310 manifest (from
//!      the bump heap, inside init's `budget` MEM cap) and the app image
//!      (also the bump heap), and
//!   3. it sends the image to the POSIX sidecar over the messenger channel
//!      that sidecar's create returned (`MSG_APP_LAUNCH`, chunked).
//!
//! ─── Why the launch moved to the POSIX sidecar ─────────────────────────
//! A1's first shape spawned the bundle's flat SLS image here, through 310.
//! That app could never print: a LINUX-personality child — which is what a
//! 328 spawn makes — forwards EVERY syscall to its parent's sidecar, and
//! init has no Linux service. The app is therefore a Linux ELF, and the
//! environment's POSIX sidecar spawns it with 328, because `linux::service`
//! is the only implementation of those answers in the tree. The bundle's
//! 310 manifest is still verified and staged: it is the bundle's own record
//! of what it carries, and the image size init checks against it is the
//! byte count it sends.
//!
//! ─── The extent (A1c) ──────────────────────────────────────────────────
//! The bundle carries the app's files as its extent. The kernel attaches the
//! storage region under (`partition`, index) BEFORE it copies a byte, so an
//! over-quota attach refuses the whole import by name and no frame is taken.
//! After the import returns, this module writes the staged bytes through
//! (`env_storage_write`), which charges the partition and persists them. The
//! index is the last of the eight stores, well clear of the boot
//! environments' own stores.
//!
//! The region is a cap init holds, not memory mapped into its page table, so
//! the kernel stages and the verb copies through physical addresses: the
//! bytes only ever move kernel-side until A1d. A1d's live-write tooth is the
//! one deliberate exception, and it is a GATE PROFILE (`AB_STORE_PROOF=1`):
//! after the launch, init maps its OWN cap over the region (CAP_PERM_MAP) at
//! `STORE_MAP_VA`, waits for the sidecar's notice that the app read offset
//! 4096, stores the 8-byte marker there, and unmaps. That is a plain store by
//! init, not a kernel copy, and it lands in the same frames the sidecar serves
//! to the app. An ordinary build maps nothing and writes nothing, so a real
//! launch is never held and the app's store is left as the app leaves it.
//! Durability itself is not claimed here: init runs before the NVMe queue is
//! up, so this boot's store is RAM-backed by design (env_storage.h), and the
//! serial line says so. tests/env_storage_host_test.c owns the device half.
//!
//! ─── The verb's cap gate ────────────────────────────────────────────────
//! SYS_SLS_APP_IMPORT writes into the addresses the request names, so the
//! kernel refuses a destination no MEM cap of the caller covers. All three
//! destinations here are therefore cap-backed before the call:
//!   * the manifest and image buffers come from the bump heap, which lives
//!     inside the `budget` MEM cap from init's own BIB, and
//!   * the extent region gets a MEM cap (R|W) minted over it right after
//!     `alloc_region_in` returns it.
//! Three probes ask the verb for a destination it must refuse, so a real boot
//! shows the AB_REFUSE_CAP refusal three ways: an uncovered manifest buffer,
//! an uncovered image buffer, and an image range that starts inside the
//! extent cap and ends past it. Their failures are expected and ignored.
//!
//! The bundle's own identity digest is NOT recomputed: it was taken over the
//! canonical form, which zeroes the placement facts (kernel/app_bundle.h,
//! §4 re-keying). The image is sent unmodified, so the bytes the sidecar runs
//! are the bytes the kernel verified.
//!
//! Every failure is a named refusal where the kernel has a name for it, and
//! releases what it allocated — a refused import leaves no frames held and no
//! store behind.

use aerosls_proto::kabi::{Kernel, RealKernel, SendCap, ERR_NOMEM};
use aerosls_proto::manifest::{parse_manifest, HEADER_LEN};
use core::fmt::Write as _;

use crate::chan::InitChannel;
use crate::serial::serial_log;

/// The app image buffer: the fixture (4.7 KiB ELF) with a wide margin. The
/// kernel refuses by name if the bundle's image does not fit, before it
/// copies a byte.
pub const APP_IMAGE_MAX: usize = 16 * 1024;
/// The app's storage region: one whole extent (RD_STORAGE_FRAMES 256 × 4 KiB),
/// so a store is exactly the region and page i maps to extent page i.
pub const APP_EXTENT_FRAMES: u64 = 256;
const APP_EXTENT_BYTES: u64 = APP_EXTENT_FRAMES * 4096;
/// The store's index: the last of ENV_STORAGE_MAX (8), clear of the boot
/// environments' own stores.
pub const APP_EXTENT_INDEX: u32 = 7;
/// A packed 310 manifest is a few hundred bytes; 4 KiB is the ceiling.
const MANIFEST_MAX: usize = 4096;

/// The marker the boot writes into the store AFTER the launch, and where: at
/// offset 4096 — page 1 of the region, past the bundle's 4096-byte extent, a
/// page the import left zeroed. The app polls for it through `/app.store`, so
/// the boot's own line and the app's read together prove the read is live: a
/// copy of the extent cannot hold these bytes.
const STORE_MARKER: [u8; 8] = *b"LIVESTOR";
pub const STORE_MARKER_OFF: u64 = 4096;
/// Where init maps its own cap over the region to write the marker. High in
/// the user half, clear of the image (0x400000000000) and the heap.
const STORE_MAP_VA: u64 = 0x0000_5000_0000_0000;
/// The sidecar's notice that the app has read the store at the marker's
/// offset (user/sidecar/src/app_launch.rs's `MSG_STORE_READ`). It arrives on
/// the launch channel's reverse end, and init writes the marker only after it
/// — so the app's first read is zero BY CONSTRUCTION, not by a timer.
const MSG_STORE_READ: u32 = 0x0008;
/// The live-write proof is a GATE PROFILE: only a build made with
/// `AB_STORE_PROOF=1` maps the region, waits for the notice and writes the
/// marker. An ordinary build does none of that, so a real app launch is never
/// held and its store is left untouched. Rust records the value as a build
/// input (`option_env!`), so switching it rebuilds this crate.
const STORE_READ_PROOF: bool = option_env!("AB_STORE_PROOF").is_some();
/// The proof build's ceiling on the wait for that notice. It is a MEASURED
/// bound: the app reached its read at 1.1–4.8 s on an idle build host and at
/// 4.9–7.7 s while six busy loops loaded that host, so 10 s is about 30 %
/// above the worst of those. A larger ceiling buys no safety (a boot that
/// misses it reds by name) and only lengthens the tooth's timeout; a smaller
/// one leaves no margin. tests/app_bundle_import_check.sh pins this value and
/// refuses a notice that uses all of it.
const STORE_READ_WAIT_NS: u64 = 10_000_000_000;

/// The launch message: tag, 48-byte header (magic u32, total u32, offset u32,
/// extent_len u32, name_len u32, reserved u32, name 24 bytes), then the image
/// chunk. The first message also carries a READ-only MEM cap over the store
/// region. Mirrored by user/sidecar/src/app_launch.rs — the two ends of one
/// wire.
pub const MSG_APP_LAUNCH: u32 = 0x0007;
const MAGIC: u32 = 0x5050_4141; /* "AAPP" little-endian */
const HEADER_BYTES: usize = 48;
const NAME_OFFSET: usize = 24;
const NAME_MAX: usize = 24;
const CHUNK_BYTES: usize = 4096 - HEADER_BYTES;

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
fn unwind(extent_base: u64, extent_cap: i32, has_store: bool) {
    if has_store {
        let _ = RealKernel.env_storage_release(extent_base);
    }
    if extent_cap >= 0 {
        let _ = RealKernel.cap_revoke(extent_cap as u32);
    }
    if extent_base != 0 {
        RealKernel.free_region_in(extent_base, APP_EXTENT_FRAMES, 0);
    }
}

/// Import the boot bundle, attach its store, and send its image to `posix`.
///
/// `Ok(image_len)` — the bytes handed to the POSIX sidecar; `Err(kernel code)`
/// after everything this module allocated was handed back.
pub fn import_and_launch(posix: Option<&InitChannel<RealKernel>>) -> Result<u32, i32> {
    let extent_bytes_cap = APP_EXTENT_BYTES as u32;

    // Placement first, so a shortage is refused (ERR_NOMEM) before the
    // kernel stages anything into a region that does not exist.
    let extent_base = RealKernel.alloc_region_in(APP_EXTENT_FRAMES, 1, 0);
    if extent_base == 0 {
        unwind(extent_base, -1, false);
        log_fmt(format_args!(
            "[APP] import refused: ERR_NOMEM (no region for the app's store)\n"
        ));
        return Err(ERR_NOMEM);
    }

    // The verb writes into every destination only if the caller's own MEM caps
    // cover them. The extent region is fresh frame-pool memory with no cap, so
    // mint one over it now; a failure here means the import cannot be asked
    // safely.
    // 0x3 = R|W for the import's copy and the marker write; 0x08 =
    // CAP_PERM_MAP, which is what lets init map the region into its OWN page
    // table to write the marker (the store's bytes are otherwise only ever
    // touched kernel-side).
    let extent_cap = match RealKernel.create_mem(extent_base, APP_EXTENT_FRAMES as u32, 0x3 | 0x08) {
        Ok(idx) => idx as i32,
        Err(e) => {
            unwind(extent_base, -1, false);
            log_fmt(format_args!(
                "[APP] import refused: no MEM cap for the extent region (code {})\n", e
            ));
            return Err(e);
        }
    };

    // Boot tooth: 0x1000 is covered by no cap, so the kernel must refuse this
    // before it copies a byte. Expected, and the real import below must work.
    match RealKernel.app_import_at(
        0x1000, MANIFEST_MAX as u32, 0x1000, APP_IMAGE_MAX as u32,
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
    // this is what makes the destinations covered.
    let mut manifest = alloc::vec![0u8; MANIFEST_MAX];
    let mut image = alloc::vec![0u8; APP_IMAGE_MAX];

    // The same tooth for the second destination: the manifest buffer is now
    // cap-covered, so the image check is the one that must refuse.
    match RealKernel.app_import_at(
        manifest.as_mut_ptr() as u64,
        MANIFEST_MAX as u32,
        0x1000,
        APP_IMAGE_MAX as u32,
        extent_base,
        extent_bytes_cap,
        APP_EXTENT_INDEX,
    ) {
        Ok(_) => log_fmt(format_args!(
            "[APP] cap probe: WARNING — the verb accepted an uncovered image buffer\n"
        )),
        Err(_) => log_fmt(format_args!(
            "[APP] cap probe: uncovered image buffer refused, as expected\n"
        )),
    }

    // Over-quota tooth: a destination that STARTS inside a MEM cap and ENDS
    // past it. The image destination is aimed at the extent cap's last 512
    // bytes, so the start is covered and the declared range still runs off
    // the end. The declared length is the IMAGE MAX (not the bundle's size):
    // the args check refuses a declared length smaller than the image, and
    // this probe must reach the CAP check to prove the range rule. Aiming it
    // at the extent cap (not the image buffer) is also what keeps the probe
    // before the store attach: a refused request never reaches the attach.
    let over_quota = extent_base + APP_EXTENT_BYTES - 512;
    match RealKernel.app_import_at(
        manifest.as_mut_ptr() as u64,
        MANIFEST_MAX as u32,
        over_quota,
        APP_IMAGE_MAX as u32,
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
        image.as_mut_ptr() as u64,
        APP_IMAGE_MAX as u32,
        extent_base,
        extent_bytes_cap,
        APP_EXTENT_INDEX,
    );
    let (manifest_len, image_len, extent_len) = match rc {
        Ok(v) => v,
        Err(e) => {
            // The kernel already logged the named AB_REFUSE_* code; give the
            // frames back so a refused import holds nothing (E4's rule). The
            // cap goes first: it must not outlive the frames it names.
            unwind(extent_base, extent_cap, false);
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
        image.as_mut_ptr() as u64,
        APP_IMAGE_MAX as u32,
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
                unwind(extent_base, extent_cap, true);
                log_fmt(format_args!(
                    "[APP] import refused: extent write-through failed (code {})\n", e
                ));
                return Err(e);
            }
        }
    }

    // The bundle's own name travels to the sidecar so the child's registry
    // name is the bundle's, not one this module invented.
    let app_name = match parse_manifest(&manifest[..manifest_len as usize]) {
        Ok(m) => match m.name {
            Some(n) if !n.is_empty() => n,
            _ => "",
        },
        Err(_) => "",
    };
    if app_name.is_empty() {
        unwind(extent_base, extent_cap, extent_len != 0);
        log_fmt(format_args!("[APP] import refused: manifest names no app\n"));
        return Err(ERR_NOMEM);
    }
    log_fmt(format_args!(
        "[APP] manifest staged: image={} B name={} (the POSIX sidecar builds the Linux manifest)\n",
        image_len, app_name
    ));

    // The launch host: the environment's POSIX sidecar, whose `linux::service`
    // is what answers a 328 child. A unified boot spawns none, and then the
    // import is honest about having nowhere to run the app.
    let posix = match posix {
        Some(p) => p,
        None => {
            unwind(extent_base, extent_cap, extent_len != 0);
            log_fmt(format_args!(
                "[APP] launch refused: no POSIX sidecar in this boot\n"
            ));
            return Err(ERR_NOMEM);
        }
    };

    let mut name = [0u8; NAME_MAX];
    let nlen = app_name.len().min(NAME_MAX);
    name[..nlen].copy_from_slice(&app_name.as_bytes()[..nlen]);

    // The app has no cap for the store, and this sidecar cannot read the
    // region it holds either (a cap is not a mapping). The way the files
    // reach the app is therefore a GRANT: a READ-only view of the store
    // region crosses with the first launch message, the kernel maps it into
    // the POSIX sidecar (its grant hook), and the sidecar serves `/app.store`
    // from that region at read time — no copy — so every read sees the store
    // as it is then and the view's length is the region's, not the extent's.
    // `extent_len` says what the import filled; the grant covers the region
    // init itself made, so this hands the app no authority init did not hold.
    let extent_send = SendCap {
        slot: extent_cap as u32,
        offset: 0,
        len: APP_EXTENT_BYTES as u32,
        rights: 0x01, // R only
        flags: 0x00,  // transient (default)
    };

    // A1d (proof build only): map the region NOW, while this side of the
    // archive still holds the cap. The launch message MOVES the cap across the
    // channel (the grant hook is the receive half of that move), so after the
    // send init can no longer name it — but a mapping already made stays, and
    // it is the mapping the marker write below goes through. Nothing is
    // written yet. An ordinary build maps nothing and writes nothing: the
    // app's store belongs to the app.
    let mapped = if !STORE_READ_PROOF {
        false
    } else {
        match RealKernel.cap_map(extent_cap as u16, STORE_MAP_VA, 0x3) {
            Ok(()) => true,
            Err(e) => {
                log_fmt(format_args!(
                    "[APP] store marker refused: cannot map the region (code {}) — the live write is not proven\n",
                    e
                ));
                false
            }
        }
    };

    let total = image_len as usize;
    let mut off = 0usize;
    let mut chunks = 0u32;
    while off < total {
        let n = core::cmp::min(CHUNK_BYTES, total - off);
        let mut msg = alloc::vec![0u8; HEADER_BYTES + n];
        msg[0..4].copy_from_slice(&MAGIC.to_le_bytes());
        msg[4..8].copy_from_slice(&(total as u32).to_le_bytes());
        msg[8..12].copy_from_slice(&(off as u32).to_le_bytes());
        msg[12..16].copy_from_slice(&extent_len.to_le_bytes());
        msg[16..20].copy_from_slice(&(nlen as u32).to_le_bytes());
        msg[NAME_OFFSET..NAME_OFFSET + nlen].copy_from_slice(&name[..nlen]);
        msg[HEADER_BYTES..].copy_from_slice(&image[off..off + n]);
        let sent = if off == 0 {
            // The first message carries the extent grant with it, so the
            // store view is installed before the child can open it.
            posix.send_with_cap(MSG_APP_LAUNCH, &msg, &extent_send)
        } else {
            posix.request(MSG_APP_LAUNCH, &msg)
        };
        if let Err(e) = sent {
            unwind(extent_base, extent_cap, extent_len != 0);
            log_fmt(format_args!("[APP] launch refused: send failed ({})\n", e));
            return Err(ERR_NOMEM);
        }
        off += n;
        chunks += 1;
    }

    log_fmt(format_args!(
        "[APP] extent handed to the POSIX sidecar: {} bytes (R cap over the store region)\n",
        extent_len
    ));
    log_fmt(format_args!(
        "[APP] launch sent: {} chunk(s), {} bytes to the POSIX sidecar\n",
        chunks, total
    ));

    // A1d: the live-write tooth. The child exists now; write 8 bytes into the
    // store through the mapping made above and say so. This is a plain store
    // by init into the same frames the sidecar serves — no kernel copy, no
    // second buffer, nothing the app's read could be a snapshot of.
    if !STORE_READ_PROOF {
        // Ordinary build: no map, no wait, no marker. The launch never touches
        // the app's store past the extent its bundle carried.
        log_fmt(format_args!(
            "[APP] store marker skipped: this is not the proof build (AB_STORE_PROOF=1)\n"
        ));
    } else if mapped {
        // The proof profile waits for the app's own first read at the marker's
        // offset. The sidecar serves that read and sends the notice on the
        // reverse end of this channel, so when init writes next, the zero the
        // app printed can only be pre-write state — and its poll then sees the
        // change.
        let mut notice = [0u8; 8];
        let started = RealKernel.now_ns();
        // The kernel reads this as a RELATIVE timeout in ns, rounds it up
        // to whole ~10 ms ticks and parks on the deadline.
        let ordered = match posix.recv_msg_deadline(&mut notice, STORE_READ_WAIT_NS) {
            Ok(tag) if tag == MSG_STORE_READ => true,
            Ok(tag) => {
                log_fmt(format_args!(
                    "[APP] store marker: unexpected notice tag 0x{:x}\n", tag
                ));
                false
            }
            Err(e) => {
                log_fmt(format_args!(
                    "[APP] store marker: no read notice ({}), the order is not proven\n", e
                ));
                false
            }
        };
        // SAFETY: cap_map mapped the region's pages at STORE_MAP_VA, and
        // offset 4096 is page 1 of that mapping; the region stays allocated
        // for the boot, so the frames cannot leave under this store.
        unsafe {
            core::ptr::write_volatile(
                (STORE_MAP_VA + STORE_MARKER_OFF) as *mut [u8; 8],
                STORE_MARKER,
            );
        }
        if ordered {
            // The measured margin over the bound: a boot that waits here must
            // be a few ms of handshake, not a timeout in disguise.
            let waited_ms = RealKernel.now_ns().saturating_sub(started) / 1_000_000;
            log_fmt(format_args!(
                "[APP] store read notice: {} ms after the launch (ceiling {} ms)\n",
                waited_ms, STORE_READ_WAIT_NS / 1_000_000
            ));
            log_fmt(format_args!(
                "[APP] store marker written: {} bytes @offset {} after the app's first read of that offset\n",
                STORE_MARKER.len(), STORE_MARKER_OFF
            ));
        } else {
            log_fmt(format_args!(
                "[APP] store marker written: {} bytes @offset {} WITHOUT the read notice (order unproven)\n",
                STORE_MARKER.len(), STORE_MARKER_OFF
            ));
        }
        // The cap moved with the launch, but the map record is keyed by the
        // slot it was made from, so the kernel can still take the mapping
        // down; a refusal here leaves init's alias in place, nothing more.
        if let Err(e) = RealKernel.cap_unmap(extent_cap as u16, STORE_MAP_VA) {
            log_fmt(format_args!(
                "[APP] store marker mapping left up (unmap code {})\n", e
            ));
        }
    }
    Ok(image_len)
}

// The header length is part of the wire both ends share; a change here is a
// change to user/sidecar/src/app_launch.rs, and the boot gate's line.
const _: () = assert!(HEADER_BYTES == 48);
const _: () = assert!(CHUNK_BYTES <= 4096);
const _: () = assert!(HEADER_BYTES == NAME_OFFSET + NAME_MAX);
const _: () = assert!(HEADER_LEN == 24);
