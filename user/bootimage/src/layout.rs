//! The Phase 5 boot image layout — the contract between the boot-image
//! builder (this crate), the bootloader, and the kernel's boot-time
//! sidecar loader (`kernel/boot_image.h` mirrors these constants).
//!
//! # Model
//!
//! The kernel's `cap_create_sidecar` copies each sidecar's image from a
//! physical address (`image_kaddr`, the manifest blob's 8-byte footer) into
//! freshly allocated frames, and mints the manifest's MEM caps against
//! their declared physical bases as-is (`cap_create_mem`: page-aligned,
//! inside the 4 GiB identity map, disjoint from the kernel image, the
//! arena, and every other MEM object). So the boot image must:
//!
//!   1. assign every sidecar a **physical address** the builder can bake
//!      into the manifest footer (`image_kaddr`) and the parent's MEM caps,
//!   2. reserve those regions from the frame pool before any sidecar is
//!      created (the loader's job — `kernel/boot_image.h` documents the
//!      reservation span `[base_phys, base_phys + total_size)`),
//!   3. lay the regions out page-aligned and non-overlapping, below 4 GiB.
//!
//! The archive (a plain newc CPIO) carries the *bytes*; the loader copies
//! each image from the archive to its declared address. The heap and
//! registry regions are implicit — the loader reserves and zeroes them
//! (the archive carries no 16 MiB of zeros). `boot/layout` inside the
//! archive records every region and file so the loader needs no knowledge
//! beyond this module's mirror in `kernel/boot_image.h`.
//!
//! # Regions (in order, each page-aligned, contiguous)
//!
//! ```text
//! base_phys (0x2000_0000 = 512 MiB — above the kernel image, below 4 GiB)
//!   ├─ init.image  the init sidecar flat binary        (size = init_bin.len)
//!   ├─ init.heap   init's budget MEM cap (bump heap)   (16 MiB, §1.4)
//!   ├─ dm.image    the Device Manager flat binary      (size = dm_bin.len)
//!   ├─ dm.heap     the DM's budget MEM cap             (256 KiB, dm_manifest.rs)
//!   ├─ ...  (posix, ramdisk, storage, net regions)
//!   ├─ e1000.image the drv.e1000.0 driver flat binary  (size = e1000_bin.len)
//!   ├─ e1000.heap  the driver's budget MEM cap         (512 KiB)
//!   └─ registry    kernel-populated SidecarDeviceInfo  (4 KiB, devreg.rs)
//! ```
//!
//! The e1000 driver is the first DM-spawned sidecar: init never creates it.
//! The DM spawns it at runtime from the driver image region (learned via a
//! transient grant on the registry message) with a budget cap over the
//! e1000.heap region and a DEV cap for the handed-off NIC's BAR0 (from the
//! device registry) — see `user/dm/src/drv_manifest.rs`.

/// Physical base of the reserved boot-image region (512 MiB). Must satisfy
/// `cap_create_mem`: ≥ 0x100000, disjoint from the kernel image
/// `[0x100000, _kernel_image_end)` and from the arena. Mirrored in
/// `kernel/boot_image.h` (`BOOT_IMAGE_BASE_PHYS`).
pub const BOOT_IMAGE_BASE_PHYS: u64 = 0x2000_0000;

/// Init's budget heap (design doc §1.4 `mem_bytes` = 16 MiB).
pub const INIT_HEAP_BYTES: u64 = 16 * 1024 * 1024;

/// The Device Manager's budget heap — must match `dm_budget_base`'s 256 KiB
/// in `user/init/src/dm_manifest.rs`.
pub const DM_HEAP_BYTES: u64 = 256 * 1024;

/// The POSIX sidecar's budget heap — 8 MiB. Four MiB covered the VFS caches,
/// process table and applet scripts; the E7 live Go gate additionally stages
/// its 2.3 MiB ELF at the budget tail, so the heap must leave that tail
/// unclaimed (e7_go_gate subtracts GO_GATE_RESERVE from HEAP.init).
pub const POSIX_HEAP_BYTES: u64 = 8 * 1024 * 1024;

/// The ramdisk driver's budget heap — 256 KiB, same as the DM.
pub const RAMDISK_HEAP_BYTES: u64 = 256 * 1024;

/// The ramdisk storage region — 16 MiB of block data that the POSIX sidecar
/// reads via the block cache. In a real deployment this would contain an
/// aerofs-lite or ext2 rootfs image; for the Phase 5 demo it is zero-filled
/// (the POSIX shell boots in console-only mode until a real image is placed
/// here).
pub const STORAGE_BYTES: u64 = 16 * 1024 * 1024;

/// The network sidecar's budget heap — 512 KiB, enough for the mock network
/// backend's socket buffers and the server loop's message buffers.
pub const NET_HEAP_BYTES: u64 = 512 * 1024;

/// The e1000 driver's budget heap — 512 KiB (the driver's DMA layout needs
/// ~36 KiB: rings + RX buffers; the rest is headroom). Must match
/// `E1000_HEAP_BYTES` in `user/dm/src/drv_manifest.rs` (the DM declares the
/// driver's budget cap against this region at spawn time).
pub const E1000_HEAP_BYTES: u64 = 512 * 1024;

/// The WebAssembly sidecar's budget heap — 256 KiB. The runtime is a
/// `wasmi` interpreter (never a JIT: the kernel refuses W|X), and its floor
/// is `aerosls_wasm::HEAP_FLOOR` (64 KiB) for the built-in module. The
/// region is 4x that floor so a manifest can grow the module set before the
/// floor becomes the limit, and `tests/wasm_sidecar_boot_check.sh` reads the
/// `[wasm] budget:` line to prove the heap really came from this cap.
pub const WASM_HEAP_BYTES: u64 = 256 * 1024;

/// A1b: the fixture app's budget heap — declared by the cold bundle's
/// manifest and patched to the region init allocates at import (64 KiB).
pub const APP_HEAP_BYTES: u64 = 64 * 1024;

/// The device registry region: `4 + MAX_DEVICES(16) × 64` = 1028 bytes
/// (devreg.rs), rounded to one page.
pub const REGISTRY_BYTES: u64 = 4096;

/// Init's registry name (the manifest's TAG_NAME; the kernel registers it
/// in the sidecar registry). Mirrors the design doc's `aerosls.init.v1`
/// personality; the instance name follows the `drv.*`/`aerosls.*` pattern.
pub const INIT_MANIFEST_NAME: &str = "aerosls.init.0";
/// The Device Manager's registry name — must match
/// `dm_manifest::DM_MANIFEST_NAME` in `user/init/src/dm_manifest.rs`.
pub const DM_MANIFEST_NAME: &str = "drv.device_manager.0";
/// The POSIX sidecar's registry name.
pub const POSIX_MANIFEST_NAME: &str = "aerosls.posix.0";
/// The ramdisk driver's registry name.
pub const RAMDISK_MANIFEST_NAME: &str = "drv.ramdisk.0";
/// The network sidecar's registry name.
pub const NET_MANIFEST_NAME: &str = "drv.network.0";
/// The e1000 driver's registry name — the role-less NIC's driver_manifest
/// field in the device registry, and the name the DM registers when it
/// spawns this sidecar.
pub const E1000_MANIFEST_NAME: &str = "drv.e1000.0";
/// The WebAssembly sidecar's registry name (init creates it at boot from the
/// `wasm.image` cap, exactly as it creates the POSIX sidecar).
pub const WASM_MANIFEST_NAME: &str = "wasm.wasm.0";

/// Archive entry paths (the loader walks the CPIO for `INIT_MANIFEST_PATH`).
pub const INIT_BIN_PATH: &str = "boot/init.bin";
pub const INIT_MANIFEST_PATH: &str = "boot/init.manifest";
pub const DM_BIN_PATH: &str = "boot/dm.bin";
pub const DM_MANIFEST_PATH: &str = "boot/dm.manifest";
pub const POSIX_BIN_PATH: &str = "boot/posix.bin";
pub const POSIX_MANIFEST_PATH: &str = "boot/posix.manifest";
pub const RAMDISK_BIN_PATH: &str = "boot/ramdisk.bin";
pub const RAMDISK_MANIFEST_PATH: &str = "boot/ramdisk.manifest";
pub const NET_BIN_PATH: &str = "boot/net.bin";
pub const NET_MANIFEST_PATH: &str = "boot/net.manifest";
pub const E1000_BIN_PATH: &str = "boot/e1000.bin";
/// The WebAssembly sidecar's flat binary. There is no `boot/wasm.manifest`:
/// init builds that manifest at spawn time from its `wasm.image` cap (the
/// e1000 driver's shape), so the archive carries just the bytes.
pub const WASM_BIN_PATH: &str = "boot/wasm.bin";
pub const ROOTFS_BIN_PATH: &str = "boot/rootfs.bin";
/// A1b: a cold app bundle (cold header + record + packed 310 manifest +
/// image + extent), written by `tools/app_bundle.py write --manifest`. Kept
/// as an opaque blob here: the format belongs to the A0 tool and the kernel
/// reader, never to this builder. The kernel's import verb (330) reads it
/// out of the archive and stages it for init.
pub const APP_BUNDLE_PATH: &str = "boot/app.bundle";
pub const LAYOUT_PATH: &str = "boot/layout";

/// The driver has NO `boot/e1000.manifest`: its manifest is built at spawn
/// time by the DM (the handed-off NIC's BAR0 address only exists on the
/// target), so the archive carries just the binary bytes.

/// One reserved physical region.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Region {
    /// Physical base (page-aligned).
    pub phys: u64,
    /// Size in bytes.
    pub size: u64,
}

impl Region {
    pub const fn end(&self) -> u64 {
        self.phys + self.size
    }
}

/// The computed layout for one boot image.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct BootLayout {
    pub base_phys: u64,
    pub init_image: Region,
    pub init_heap: Region,
    pub dm_image: Region,
    pub dm_heap: Region,
    pub posix_image: Region,
    pub posix_heap: Region,
    pub ramdisk_image: Region,
    pub ramdisk_heap: Region,
    pub storage: Region,
    pub net_image: Region,
    pub net_heap: Region,
    pub e1000_image: Region,
    pub e1000_heap: Region,
    /// The `wasm.wasm.0` sidecar's image and budget heap. Zero-sized on a
    /// build that carries no wasm binary (the archive then has no
    /// `boot/wasm.bin` and the init manifest no `wasm.image` cap).
    pub wasm_image: Region,
    pub wasm_heap: Region,
    pub registry: Region,
}

impl BootLayout {
    /// The whole reserved span `[base_phys, base_phys + total_size)` — the
    /// loader reserves exactly this from the frame pool.
    pub fn total_size(&self) -> u64 {
        self.registry.end() - self.base_phys
    }

    /// Every region, in memory order, for iteration in tests and the
    /// `boot/layout` file.
    pub fn regions(&self) -> [(&'static str, Region); 16] {
        [
            ("init.image", self.init_image),
            ("init.heap", self.init_heap),
            ("dm.image", self.dm_image),
            ("dm.heap", self.dm_heap),
            ("posix.image", self.posix_image),
            ("posix.heap", self.posix_heap),
            ("ramdisk.image", self.ramdisk_image),
            ("ramdisk.heap", self.ramdisk_heap),
            ("storage", self.storage),
            ("net.image", self.net_image),
            ("net.heap", self.net_heap),
            ("e1000.image", self.e1000_image),
            ("e1000.heap", self.e1000_heap),
            ("wasm.image", self.wasm_image),
            ("wasm.heap", self.wasm_heap),
            ("registry", self.registry),
        ]
    }
}

/// The inputs to one boot-image build.
#[derive(Clone, Debug)]
pub struct BootImageSpec {
    /// The init sidecar flat binary (entry at `init_entry`).
    pub init_bin: Vec<u8>,
    /// The Device Manager flat binary (entry at `dm_entry`).
    pub dm_bin: Vec<u8>,
    /// The POSIX sidecar flat binary.
    pub posix_bin: Vec<u8>,
    /// The ramdisk driver flat binary.
    pub ramdisk_bin: Vec<u8>,
    /// The network sidecar flat binary.
    pub net_bin: Vec<u8>,
    /// The drv.e1000.0 driver flat binary (spawned by the DM, not init).
    pub e1000_bin: Vec<u8>,
    /// The `wasm.wasm.0` flat binary (spawned by init). Empty on a build
    /// without one: the archive carries no entry and the layout no region.
    pub wasm_bin: Vec<u8>,
    /// A1b: the cold app bundle bytes (`boot/app.bundle`). Empty on a build
    /// that did not ask for one; the entry is then zero-length and the
    /// kernel's import verb refuses by name rather than reading nothing.
    pub app_bundle: Vec<u8>,
    /// Size of init's budget heap region.
    pub init_heap_bytes: u64,
    /// Size of the DM's budget heap region.
    pub dm_heap_bytes: u64,
    /// Size of the POSIX sidecar's budget heap region.
    pub posix_heap_bytes: u64,
    /// Size of the ramdisk driver's budget heap region.
    pub ramdisk_heap_bytes: u64,
    /// Size of the network sidecar's budget heap region.
    pub net_heap_bytes: u64,
    /// Size of the e1000 driver's budget heap region.
    pub e1000_heap_bytes: u64,
    /// Size of the WebAssembly sidecar's budget heap region. Forced to 0 by
    /// `compute_layout` when `wasm_bin` is empty.
    pub wasm_heap_bytes: u64,
    /// Size of the ramdisk storage region.
    pub storage_bytes: u64,
    /// Size of the device-registry region.
    pub registry_bytes: u64,
    /// Physical base of the whole boot-image region.
    pub base_phys: u64,
    /// Entry-point offset within the init binary.
    pub init_entry: u64,
    /// Entry-point offset within the DM binary.
    pub dm_entry: u64,
    /// Entry-point offset within the POSIX binary.
    pub posix_entry: u64,
    /// Entry-point offset within the ramdisk binary.
    pub ramdisk_entry: u64,
    /// Entry-point offset within the network binary.
    pub net_entry: u64,
    /// Entry-point offset within the e1000 driver binary.
    pub e1000_entry: u64,
    /// Write the gate image's quiet /etc/init.rc (no demo applets).
    /// False for every shipped and E3-default build; only the E7 gate
    /// image sets it, from the build line's `--quiet-init`.
    pub quiet_init: bool,
}

impl BootImageSpec {
    /// A spec with the documented defaults.
    pub fn new(
        init_bin: Vec<u8>,
        dm_bin: Vec<u8>,
        posix_bin: Vec<u8>,
        ramdisk_bin: Vec<u8>,
        net_bin: Vec<u8>,
        e1000_bin: Vec<u8>,
    ) -> Self {
        Self {
            init_bin,
            dm_bin,
            posix_bin,
            ramdisk_bin,
            net_bin,
            e1000_bin,
            wasm_bin: Vec::new(),
            app_bundle: Vec::new(),
            init_heap_bytes: INIT_HEAP_BYTES,
            dm_heap_bytes: DM_HEAP_BYTES,
            posix_heap_bytes: POSIX_HEAP_BYTES,
            ramdisk_heap_bytes: RAMDISK_HEAP_BYTES,
            net_heap_bytes: NET_HEAP_BYTES,
            e1000_heap_bytes: E1000_HEAP_BYTES,
            wasm_heap_bytes: WASM_HEAP_BYTES,
            storage_bytes: STORAGE_BYTES,
            registry_bytes: REGISTRY_BYTES,
            base_phys: BOOT_IMAGE_BASE_PHYS,
            init_entry: 0,
            dm_entry: 0,
            posix_entry: 0,
            ramdisk_entry: 0,
            net_entry: 0,
            e1000_entry: 0,
            quiet_init: false,
        }
    }

    /// Attach the WebAssembly sidecar's flat binary. Kept out of `new()` so
    /// every existing caller (and every older image) keeps its argument list;
    /// an empty `wasm_bin` means the image carries no wasm sidecar.
    pub fn with_wasm(mut self, wasm_bin: Vec<u8>) -> Self {
        self.wasm_bin = wasm_bin;
        self
    }
}

fn align_up(v: u64, a: u64) -> u64 {
    debug_assert!(a.is_power_of_two());
    (v + a - 1) & !(a - 1)
}

/// Compute the layout from a spec: five contiguous page-aligned regions in
/// memory order. The result is deterministic for a given spec, so the
/// builder can bake the addresses into both manifests before writing the
/// archive.
pub fn compute_layout(spec: &BootImageSpec) -> BootLayout {
    let mut next = spec.base_phys;
    let mut take = |size: u64| {
        let r = Region {
            phys: next,
            size,
        };
        next = align_up(r.end(), 4096);
        r
    };
    BootLayout {
        base_phys: spec.base_phys,
        init_image: take(spec.init_bin.len() as u64),
        init_heap: take(spec.init_heap_bytes),
        dm_image: take(spec.dm_bin.len() as u64),
        dm_heap: take(spec.dm_heap_bytes),
        posix_image: take(spec.posix_bin.len() as u64),
        posix_heap: take(spec.posix_heap_bytes),
        ramdisk_image: take(spec.ramdisk_bin.len() as u64),
        ramdisk_heap: take(spec.ramdisk_heap_bytes),
        storage: take(spec.storage_bytes),
        net_image: take(spec.net_bin.len() as u64),
        net_heap: take(spec.net_heap_bytes),
        e1000_image: take(spec.e1000_bin.len() as u64),
        e1000_heap: take(spec.e1000_heap_bytes),
        // A build without the wasm binary reserves nothing for it: a
        // zero-size region cannot overlap (nothing is minted against it),
        // and the registry keeps its address, so an old image's layout is
        // byte-identical.
        wasm_image: take(spec.wasm_bin.len() as u64),
        wasm_heap: take(if spec.wasm_bin.is_empty() { 0 } else { spec.wasm_heap_bytes }),
        registry: take(spec.registry_bytes),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn spec() -> BootImageSpec {
        let mut s = BootImageSpec::new(vec![0xAA; 0x2000], vec![0xBB; 0x4000], vec![0xCC; 0x8000], vec![0xDD; 0x1000], vec![0xEE; 0x1000], vec![0xEF; 0x2000]);
        s.quiet_init = false;
        s
    }

    #[test]
    fn regions_are_aligned_contiguous_and_in_order() {
        let l = compute_layout(&spec());
        assert_eq!(l.base_phys, BOOT_IMAGE_BASE_PHYS);
        let mut prev_end = l.base_phys;
        for (name, r) in l.regions() {
            assert_eq!(r.phys % 4096, 0, "region page-aligned");
            assert_eq!(r.phys, prev_end, "regions are contiguous");
            // The wasm regions are the only optional ones: a spec with no
            // wasm binary reserves zero bytes for them.
            if !name.starts_with("wasm.") {
                assert!(r.size > 0, "{name} has a size");
            }
            prev_end = r.end();
        }
        assert!(l.total_size() > 0);
    }

    #[test]
    fn regions_stay_below_the_4gib_identity_map() {
        let l = compute_layout(&spec());
        assert!(l.registry.end() <= 0x1_0000_0000, "within 4 GiB");
    }

    #[test]
    fn posix_image_sits_after_dm_heap() {
        let l = compute_layout(&spec());
        assert!(l.posix_image.phys >= l.dm_heap.end());
    }

    #[test]
    fn ramdisk_image_sits_after_posix_heap() {
        let l = compute_layout(&spec());
        assert!(l.ramdisk_image.phys >= l.posix_heap.end());
    }

    #[test]
    fn e1000_image_sits_after_net_heap_and_its_heap_follows_immediately() {
        // The DM computes the driver's budget base as page_align(image
        // end) — the same rule the POSIX/network spawns use — so the
        // e1000.heap region must be contiguous right after e1000.image.
        let l = compute_layout(&spec());
        assert!(l.e1000_image.phys >= l.net_heap.end());
        assert_eq!(l.e1000_heap.phys, align_up(l.e1000_image.end(), 4096));
        assert!(l.registry.phys >= l.e1000_heap.end());
    }

    #[test]
    fn heap_regions_match_the_sidecar_contracts() {
        let l = compute_layout(&spec());
        assert_eq!(l.init_heap.size, INIT_HEAP_BYTES);
        assert_eq!(l.dm_heap.size, DM_HEAP_BYTES);
        assert_eq!(l.posix_heap.size, POSIX_HEAP_BYTES);
        assert_eq!(l.ramdisk_heap.size, RAMDISK_HEAP_BYTES);
        assert_eq!(l.storage.size, STORAGE_BYTES);
        assert_eq!(l.net_heap.size, NET_HEAP_BYTES);
        assert_eq!(l.e1000_heap.size, E1000_HEAP_BYTES);
        assert_eq!(l.registry.size, REGISTRY_BYTES);
    }

    #[test]
    fn dm_heap_sits_immediately_after_dm_image_page_aligned() {
        // The same rule dm_manifest::dm_budget_base applies: the DM's heap
        // starts at page_align(image.kaddr + image.size).
        let l = compute_layout(&spec());
        let want = align_up(l.dm_image.end(), 4096);
        assert_eq!(l.dm_heap.phys, want);
    }
}
