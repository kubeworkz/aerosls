//! app_launch.rs — App-Bundles A1: run an IMPORTED app from this sidecar,
//! with the files its bundle carried.
//!
//! A1's first shape spawned the bundle's flat SLS image through 310, inside
//! init. That cannot work for a Linux app: a LINUX-personality child forwards
//! EVERY syscall to its parent's sidecar (kernel/syscall_dispatch.c), and
//! init has no Linux service. The app is therefore a Linux ELF, and the
//! environment's POSIX sidecar — the component whose `linux::service` is the
//! only implementation of those answers — spawns it with 328
//! (`SYS_SLS_LINUX_SPAWN`), exactly as every other Linux child in this tree.
//!
//! ─── The crossing ─────────────────────────────────────────────────────────
//! init imports the bundle (SYS_SLS_APP_IMPORT, 330), which stages the image
//! AND the extent into memory init owns, and sends them here over the
//! messenger channel its create returned. A message payload is bounded at
//! CAP_MSG_MAX_PAYLOAD (4096), so the image transfer is chunked: a fixed
//! header, then the bytes at their offset. This module reassembles them into
//! ONE heap allocation — the budget region is identity-mapped (the kernel
//! reads `image_kaddr` as a physical address), so the buffer's own address is
//! the address the create copies from.
//!
//! ─── The extent ───────────────────────────────────────────────────────────
//! The bundle's files are its extent, and the extent is a store attached to
//! INIT's partition — a region the app has no cap for. init therefore grants
//! this sidecar a READ-only MEM cap over that region on the first launch
//! message. The kernel identity-maps a granted MEM cap into the receiver
//! (kernel/cap.c's grant hook), so the bytes are readable here at the cap's
//! base.
//!
//! The app opens `/app.store`, and the fd class serves EVERY read from that
//! region at the moment of the read — there is no inode, no copy and no
//! cache. A write that lands in the store after the import is therefore
//! visible, and a read past the bundle's extent is not EOF (the view is the
//! whole store region, not the extent's length). The child still holds zero
//! caps: it opens a path, and the authority to read the region stays here.
//!
//! ─── What the child gets ──────────────────────────────────────────────────
//! A zero-capability manifest, like every E7 spawn: the child's table holds
//! only the messenger pair the create inserts, and its answers live in
//! `linux::service` through `linux::track`. The manifest's numbers are the
//! candidate fixture's (64 KiB mem span, 16 KiB stack) — enough for a small
//! static ELF and nothing this fixture does not use.
//!
//! A refused or incomplete transfer is logged and dropped. It never wedges
//! this sidecar's event loop: the boot's other work is not the app's to block.

use alloc::vec::Vec;

use aerosls_proto::manifest::{
    build_manifest, crc32, ArgEnv, Bootstrap, Budget, Cpu, Image, Limits, Manifest,
    ManifestCap, HEADER_LEN, MAX_MANIFEST_CAPS,
};
use aerosls_proto::kabi::Kernel;
use aerosls_vfs::{BufferAlloc, Vfs};

use crate::linux::LINUX_DEFAULT_ENV;

#[cfg(feature = "target")]
use crate::entry::klog;

/// init's launch message tag (user/init/src/app_import.rs's `MSG_APP_LAUNCH`
/// — one number, two crates, pinned by the boot gate's line).
pub const MSG_APP_LAUNCH: u32 = 0x0007;

/// Payload header: magic u32, total u32, offset u32, extent_len u32,
/// name_len u32, reserved u32, name (24 bytes, NUL-padded). The image chunk's
/// bytes follow.
pub const MAGIC: u32 = 0x5050_4141; /* "AAPP" little-endian */
pub const HEADER_BYTES: usize = 48;
pub const NAME_OFFSET: usize = 24;
pub const NAME_MAX: usize = 24;
/// A small static ELF with slack; the bundle's image is 4.7 KiB today and a
/// larger one is refused by name rather than silently truncated.
pub const MAX_IMAGE: usize = 16 * 1024;
/// The published extent's ceiling: one whole store region. Larger is refused
/// rather than read past the grant.
pub const MAX_EXTENT: usize = 1024 * 1024;

/// The chunk a sender can put behind the header in one 4 KiB message.
pub const CHUNK_BYTES: usize = 4096 - HEADER_BYTES;

/// The one-byte notice the fd class sends init when the app first reads the
/// store at the marker's offset. It is what makes the boot's write come AFTER
/// the app's first read by construction, not by a timer: init waits for this
/// before it writes the marker (A1d).
pub const MSG_STORE_READ: u32 = 0x0008;

/// The offset the notice keys on: the store page the boot writes its marker
/// into after the launch. Mirrored by user/init/src/app_import.rs's
/// `STORE_MARKER_OFF` — 4096 is past the fixture's 4096-byte extent.
pub const STORE_MARKER_OFF: u64 = 4096;

/// Where the app finds its store. The POSIX fd class resolves this path to the
/// store view rather than to a VFS file: every read is served from the granted
/// region at the moment of the read, so a later store write is visible and a
/// read past the bundle's extent succeeds (a copy of the extent would end
/// there).
pub const EXTENT_PATH: &str = "/app.store";

/// The child's layout, mirrored from the kernel's create-side arithmetic
/// (kernel/cap.c steps 5-6) — the twin discipline of e7_candidate.rs.
const IMAGE_VBASE: u64 = 0x4000_0000_0000; /* USER_PROC_CODE_BASE */
const HEAP_GUARD_BYTES: u64 = 4096;
const MEM_BUDGET_BYTES: u64 = 64 * 1024;
const STACK_BUDGET_BYTES: u64 = 16 * 1024;

/// What the last chunk completes into.
pub struct Assembled {
    pub image: Vec<u8>,
    pub name: [u8; NAME_MAX],
    pub name_len: usize,
    pub extent_len: u32,
    pub extent_base: u64,
    pub extent_cap_len: u64,
}

/// Reassembles the image from the chunks init sends.
pub struct Assembler {
    total: u32,
    got: u32,
    name: [u8; NAME_MAX],
    name_len: usize,
    extent_len: u32,
    extent_base: u64,
    extent_cap_len: u64,
    image: Option<Vec<u8>>,
}

impl Assembler {
    pub fn new() -> Self {
        Self {
            total: 0,
            got: 0,
            name: [0; NAME_MAX],
            name_len: 0,
            extent_len: 0,
            extent_base: 0,
            extent_cap_len: 0,
            image: None,
        }
    }

    /// Take one message payload and the grant that came with it. Returns the
    /// assembled image once the last byte has arrived; `None` while more are
    /// owed, and also `None` after a refusal (logged, transfer dropped — the
    /// next chunk starts over).
    pub fn feed(
        &mut self,
        payload: &[u8],
        grant_base: u64,
        grant_len: u64,
    ) -> Option<Assembled> {
        if payload.len() < HEADER_BYTES {
            self.drop_and_log(b"[APP] launch refused: short header");
            return None;
        }
        let magic = u32::from_le_bytes([payload[0], payload[1], payload[2], payload[3]]);
        let total = u32::from_le_bytes([payload[4], payload[5], payload[6], payload[7]]);
        let off = u32::from_le_bytes([payload[8], payload[9], payload[10], payload[11]]);
        let extent_len = u32::from_le_bytes([payload[12], payload[13], payload[14], payload[15]]);
        let name_len = u32::from_le_bytes([payload[16], payload[17], payload[18], payload[19]])
            as usize;
        let data = &payload[HEADER_BYTES..];

        if magic != MAGIC {
            self.drop_and_log(b"[APP] launch refused: bad magic");
            return None;
        }
        if total == 0 || total as usize > MAX_IMAGE || name_len == 0 || name_len > NAME_MAX {
            self.drop_and_log(b"[APP] launch refused: bad header field");
            return None;
        }
        if off as usize + data.len() > total as usize {
            self.drop_and_log(b"[APP] launch refused: chunk past the image");
            return None;
        }

        if off == 0 {
            // A fresh transfer: allocate exactly once, at its declared size.
            self.total = total;
            self.got = 0;
            self.name = [0; NAME_MAX];
            self.name_len = name_len;
            self.name[..name_len]
                .copy_from_slice(&payload[NAME_OFFSET..NAME_OFFSET + name_len]);
            self.extent_len = extent_len;
            self.extent_base = grant_base;
            self.extent_cap_len = grant_len;
            self.image = Some(alloc::vec![0u8; total as usize]);
        } else if self.image.is_none() || self.total != total {
            self.drop_and_log(b"[APP] launch refused: chunk without its first");
            return None;
        }

        let image = match self.image.as_mut() {
            Some(v) => v,
            None => return None,
        };
        image[off as usize..off as usize + data.len()].copy_from_slice(data);
        self.got = self.got.saturating_add(data.len() as u32);
        if self.got < self.total {
            return None;
        }
        if self.got > self.total {
            self.drop_and_log(b"[APP] launch refused: more bytes than declared");
            return None;
        }

        let image = self.image.take()?;
        let out = Assembled {
            image,
            name: self.name,
            name_len: self.name_len,
            extent_len: self.extent_len,
            extent_base: self.extent_base,
            extent_cap_len: self.extent_cap_len,
        };
        self.total = 0;
        self.got = 0;
        Some(out)
    }

    fn drop_and_log(&mut self, why: &[u8]) {
        self.total = 0;
        self.got = 0;
        self.image = None;
        log_tag(why, 0);
    }
}

impl Default for Assembler {
    fn default() -> Self {
        Self::new()
    }
}

/// Install the store view the fd class serves (`FD_KIND_STORE`). The grant is
/// READ-only and the kernel identity-mapped it into this address space
/// (kernel/cap.c's grant hook), so `base..base+cap_len` is readable here — and
/// read AT READ TIME, never copied: that is what keeps a later store write
/// visible and a read past the extent answerable.
fn publish_store(base: u64, extent_len: u32, cap_len: u64) -> Result<(), i32> {
    if extent_len == 0 {
        return Ok(());
    }
    if base == 0 || cap_len == 0 || extent_len as u64 > cap_len
        || cap_len as usize > MAX_EXTENT
    {
        log_tag(b"[APP] store refused: cap too small", extent_len);
        return Err(-4);
    }
    crate::linux::set_store_view(base, cap_len);
    log_tag(b"[APP] store view bytes=", cap_len as u32);
    Ok(())
}

/// Plant the received image, publish its extent, and spawn the app through
/// the real 328 path. The buffer is the heap allocation the image already
/// lives in (identity-mapped budget memory), so no second copy happens.
pub fn spawn<K: Kernel, A: BufferAlloc>(
    k: &K,
    vfs: &mut Vfs<K, A>,
    a: Assembled,
) -> Result<(u32, u32), i32> {
    let image = &a.image[..];
    if image.is_empty() {
        return Err(-1);
    }
    let name = core::str::from_utf8(&a.name[..a.name_len]).unwrap_or("app");

    // The store view first: a child that starts before its store is reachable
    // would see a missing file, and "it was there a moment later" is not a
    // claim this launch makes.
    publish_store(a.extent_base, a.extent_len, a.extent_cap_len)?;

    let image_kaddr = image.as_ptr() as u64;

    // §3.5 as construction: zero capability records — the child's table will
    // hold only the messenger channel pair the create inserts.
    let caps: [Option<ManifestCap<'_>>; MAX_MANIFEST_CAPS] = [None; MAX_MANIFEST_CAPS];
    let m = Manifest {
        version_major: 1,
        version_minor: 0,
        flags: 0,
        name: Some(name),
        personality: Some("e7.linux.v1"),
        image: Some(Image {
            offset: 0,
            size: image.len() as u32,
            /* Ignored for an ELF: the magic dispatches to the ELF mapper,
             * whose entry is e_entry. It must still be VALID (0 < size)
             * because manifest validation runs before the magic dispatch. */
            entry: 0,
        }),
        budget: Some(Budget {
            mem_bytes: MEM_BUDGET_BYTES,
            stack_bytes: STACK_BUDGET_BYTES as u32,
            heap_initial: 0,
        }),
        cpu: Some(Cpu { share: 10, preemptible: true }),
        limits: Some(Limits {
            max_tasks: 1,
            max_fds: 0,
            max_channels: 2,
            max_open_files: 0,
            chan_queue_depth: 4,
        }),
        caps,
        n_caps: 0,
        bootstrap: Some(Bootstrap { console: None, debug: None, log_level: 1 }),
        flags_value: Some(0),
        argenv: Some(ArgEnv::new(&[name], LINUX_DEFAULT_ENV)),
        signature: None,
    };

    // Packed blob + image_kaddr footer, with total_len and the body CRC
    // patched to cover records + footer — one parser in the kernel.
    let mut blob = build_manifest(&m);
    blob.extend_from_slice(&image_kaddr.to_le_bytes());
    let total = blob.len() as u32;
    blob[16..20].copy_from_slice(&total.to_le_bytes());
    let crc = crc32(&blob[HEADER_LEN..]);
    blob[20..24].copy_from_slice(&crc.to_le_bytes());

    // target_partition 0 = inherit (this sidecar's — the boot tree's).
    let (ch_r, ch_w) = k.linux_spawn(&blob, 0)?;

    // The §5.4 span, derived from the SAME manifest numbers the create stamps.
    let n_img_pages = (image.len() as u64 + 4095) / 4096;
    let stack_base = IMAGE_VBASE + n_img_pages * 4096 + HEAP_GUARD_BYTES;
    let stk_pages = (STACK_BUDGET_BYTES + 4095) / 4096;
    let heap_base = stack_base + stk_pages * 4096;
    let heap_limit = heap_base + ((MEM_BUDGET_BYTES + 4095) / 4096) * 4096;

    // The child's VFS task: the file-class arms operate over it. A failure is
    // a refusal, not a spawn nobody can serve.
    let vt = match vfs.add_task() {
        Ok(vt) => vt,
        Err(_) => {
            log_tag(b"[APP] launch refused: no VFS task", 0);
            return Err(-2);
        }
    };
    /* gate = false: this sidecar's console IS the kernel transcript (the
     * system POSIX profile), so the loop's own console drain already prints
     * the child's write(1) bytes. The gate flag exists for a tenant console
     * with no attach surface, and it mirrors — using it here would print every
     * line twice. */
    if !crate::linux::track(ch_r, ch_w, name, 0, heap_base, heap_limit, vt, false) {
        log_tag(b"[APP] launch refused: track table full", 0);
        return Err(-3);
    }

    log_tag(b"[APP] launched 328 ch_r=", ch_r);
    Ok((ch_r, ch_w))
}

/// `klog` on the target build; silent on the host, where `entry` does not
/// exist (this module is part of the host-testable library too).
#[cfg(feature = "target")]
fn log_tag(tag: &[u8], val: u32) {
    klog(tag, val, b"");
}

#[cfg(not(feature = "target"))]
fn log_tag(_tag: &[u8], _val: u32) {}
