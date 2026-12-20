//! WebAssembly sidecar manifest construction — the real `k_create_sidecar`
//! path for the interpreter-only `wasmi` runtime (`wasm.wasm.0`).
//!
//! Same shape as `posix_manifest.rs`: init reads the sidecar image's physical
//! address from its `wasm.image` MEM cap and the heap base from the layout
//! (the region is contiguous right after the image, like `posix.heap`), then
//! packs a manifest blob for `Kernel::create_sidecar`.
//!
//! The sidecar needs ONE cap: its budget region. It writes its boot line to
//! the kernel serial log (`SYS_SLS_SERIAL_WRITE`, 165), not through a console
//! channel, and it serves no requests yet — so there is no console, storage or
//! network cap to wire, and no peer to register.

use aerosls_proto::manifest::{
    Bootstrap, Budget, CapKind, Cpu, Image, Limits, Manifest, ManifestCap,
    build_manifest, crc32, HEADER_LEN,
};
use alloc::vec::Vec;

/// The sidecar's registry name — `wasm.wasm.0`, following the
/// `aerosls.*`/`drv.*` instance-name pattern.
pub const WASM_MANIFEST_NAME: &str = "wasm.wasm.0";

/// The budget heap the boot image reserves for this sidecar: 256 KiB.
/// MUST match `WASM_HEAP_BYTES` in `user/bootimage/src/layout.rs`: the boot
/// image reserves this region right after `wasm.image`, and the kernel mints
/// exactly it as the sidecar's budget. A mismatch is not a build error — it
/// is a `cap_create_mem` refusal at boot — so the two constants are kept
/// beside the comments that name each other.
pub const WASM_HEAP_BYTES: u64 = 256 * 1024;

/// Build the packed WebAssembly sidecar manifest blob (header + records +
/// image_kaddr footer + patched total_len/CRC), ready for
/// `Kernel::create_sidecar`.
///
/// `image_kaddr`/`image_size` come from the `wasm.image` MEM cap;
/// `heap_base` is the page-aligned end of that image and `heap_bytes` is
/// [`WASM_HEAP_BYTES`]. The sidecar's entry is offset 0 (flat binary).
pub fn build_wasm_manifest(
    image_kaddr: u64,
    image_size: u32,
    heap_base: u64,
    heap_bytes: u64,
) -> Vec<u8> {
    let caps = [
        Some(ManifestCap {
            name: "budget",
            rights: 0x3, // R | W
            kind: CapKind::Mem {
                base: heap_base,
                size: heap_bytes,
            },
        }),
        None,
        None,
        None,
        None,
        None,
        None,
        None,
        None,
        None,
        None,
        None,
        None,
        None,
        None,
        None,
    ];
    let m = Manifest {
        version_major: 1,
        version_minor: 0,
        flags: 0,
        name: Some(WASM_MANIFEST_NAME),
        personality: Some("aerosls.wasm.v1"),
        image: Some(Image {
            offset: 0,
            size: image_size,
            entry: 0,
        }),
        budget: Some(Budget {
            mem_bytes: heap_bytes,
            // The sidecar's crt0 stack is 128 KiB (wasmi recurses one Rust
            // frame per wasm call frame), and the heap starts small: the
            // whole 256 KiB region is the ceiling, not the initial claim.
            stack_bytes: 128 * 1024,
            heap_initial: 64 * 1024,
        }),
        cpu: Some(Cpu {
            share: 50,
            preemptible: true,
        }),
        limits: Some(Limits {
            max_tasks: 1,
            max_fds: 0,
            max_channels: 0,
            max_open_files: 0,
            chan_queue_depth: 4,
        }),
        caps,
        n_caps: 1,
        bootstrap: Some(Bootstrap {
            console: None,
            debug: None,
            log_level: 1,
        }),
        flags_value: Some(0),
        argenv: None,
        signature: None,
    };

    let mut blob = build_manifest(&m);
    // Append the image_kaddr footer, then patch total_len and body CRC —
    // exactly what kernel/cap.c's parser and image mapper expect.
    blob.extend_from_slice(&image_kaddr.to_le_bytes());
    let total = blob.len() as u32;
    blob[16..20].copy_from_slice(&total.to_le_bytes());
    let crc = crc32(&blob[HEADER_LEN..]);
    blob[20..24].copy_from_slice(&crc.to_le_bytes());
    blob
}

#[cfg(test)]
mod tests {
    use super::*;
    use aerosls_proto::manifest::parse_manifest;

    #[test]
    fn the_blob_parses_with_the_budget_cap_and_the_footer() {
        let blob = build_wasm_manifest(0x2000_0000, 0x1234, 0x2000_1000, WASM_HEAP_BYTES);
        let m = parse_manifest(&blob).expect("the packed manifest parses");

        assert_eq!(m.name, Some(WASM_MANIFEST_NAME));
        assert_eq!(m.personality, Some("aerosls.wasm.v1"));
        let img = m.image.expect("image record");
        assert_eq!((img.offset, img.size, img.entry), (0, 0x1234, 0));
        assert_eq!(m.budget.expect("budget record").mem_bytes, WASM_HEAP_BYTES);

        let cap = m.find_cap("budget").expect("budget cap");
        assert_eq!(cap.rights, 0x3);
        match cap.kind {
            CapKind::Mem { base, size } => {
                assert_eq!(base, 0x2000_1000);
                assert_eq!(size, WASM_HEAP_BYTES);
            }
            _ => panic!("budget must be a MEM cap"),
        }
        assert_eq!(m.caps().iter().flatten().count(), 1, "the sidecar needs one cap");

        // The footer is the last 8 bytes, after the records.
        let n = blob.len();
        let mut foot = [0u8; 8];
        foot.copy_from_slice(&blob[n - 8..]);
        assert_eq!(u64::from_le_bytes(foot), 0x2000_0000);
    }

    #[test]
    fn a_different_region_moves_the_budget_cap_and_the_footer() {
        // The function must not bake a constant address: init resolves these
        // from the boot image's layout, which moves when a sidecar before it
        // changes size.
        let blob = build_wasm_manifest(0x3000_0000, 0x2000, 0x3000_2000, WASM_HEAP_BYTES);
        let m = parse_manifest(&blob).unwrap();
        match m.find_cap("budget").unwrap().kind {
            CapKind::Mem { base, .. } => assert_eq!(base, 0x3000_2000),
            _ => panic!("budget must be a MEM cap"),
        }
        let n = blob.len();
        assert_eq!(&blob[n - 8..], &0x3000_0000u64.to_le_bytes());
    }
}
