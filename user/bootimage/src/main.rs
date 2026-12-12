//! CLI for the Phase 5 boot-image builder.
//!
//! ```text
//! aerosls-bootimage --init <init.bin> --dm <dm.bin> --posix <posix.bin>
//!                  --ramdisk <ramdisk.bin> --net <net.bin> --e1000 <e1000.bin>
//!                  -o sidecars.cpio
//! aerosls-bootimage flatten --input <init.elf> --output <init.bin>
//! ```
//!
//! The first form reads the flat sidecar binaries, computes the
//! physical layout, packs all manifests, and writes the `newc` initrd
//! archive. The layout (every image's declared physical address) is
//! printed to stderr and embedded in the archive as `boot/layout`.
//!
//! `flatten` is the mini-objcopy: it converts the ELF that
//! `cargo build --target x86_64-unknown-none --bin init` produces into the
//! flat binary the kernel maps (`flatten.rs` — PT_LOAD segments with
//! zero-filled gaps/BSS, entry at offset 0). `make selfhost-bootimage`
//! uses it to turn the cross-built ELF into `init.bin`.

use aerosls_bootimage::{BootImageSpec, build_boot_image, flatten_elf};
use std::path::PathBuf;

fn usage() -> ! {
    eprintln!(
        "usage: aerosls-bootimage --init <init.bin> --dm <dm.bin> --posix <posix.bin> \\\n         --ramdisk <ramdisk.bin> --net <net.bin> --e1000 <e1000.bin> [--wasm <wasm.bin>] \\\n         -o sidecars.cpio \\\n         [--init-entry <off>] [--dm-entry <off>] [--posix-entry <off>] [--net-entry <off>] \\\n         [--base-phys <addr>] [--quiet-init]\n\n\
         aerosls-bootimage flatten --input <init.elf> --output <init.bin> \n         [--load-vaddr <hex>]  (default 0x400000000000 = USER_PROC_CODE_BASE)"
    );
    std::process::exit(2);
}

fn main() {
    let mut args = std::env::args().skip(1);
    if let Some(first) = args.next() {
        if first == "flatten" {
            return cmd_flatten(args);
        }
        if first == "app-manifest" {
            return cmd_app_manifest(args);
        }
        // Re-queue for the shared parser below.
        let all = std::iter::once(first).chain(args);
        return cmd_build(all);
    }
    usage();
}

fn cmd_flatten(mut args: impl Iterator<Item = String>) {
    let mut input = None;
    let mut output = None;
    // The kernel maps sidecar images at USER_PROC_CODE_BASE (kernel/cap.c
    // cap_create_sidecar step 5) and the ELF is ET_DYN (static PIE), so
    // every relocation carries that runtime load bias. `flatten` must add
    // it or the image's GOT points into the low address space.
    let mut load_vaddr = 0x4000_0000_0000u64;
    while let Some(a) = args.next() {
        let mut next = || args.next().unwrap_or_else(|| {
            eprintln!("missing value for {a}");
            usage();
        });
        match a.as_str() {
            "--input" => input = Some(PathBuf::from(next())),
            "--output" | "-o" => output = Some(PathBuf::from(next())),
            "--load-vaddr" => {
                load_vaddr = u64::from_str_radix(
                    next().trim_start_matches("0x"),
                    16,
                )
                .unwrap_or_else(|_| {
                    eprintln!("bad --load-vaddr");
                    usage();
                })
            }
            "-h" | "--help" => usage(),
            other => {
                eprintln!("unknown argument: {other}");
                usage();
            }
        }
    }
    let (input, output) = match (input, output) {
        (Some(i), Some(o)) => (i, o),
        _ => usage(),
    };
    let elf = std::fs::read(&input).unwrap_or_else(|e| panic!("read {}: {e}", input.display()));
    let flat = flatten_elf(&elf, load_vaddr)
        .unwrap_or_else(|e| panic!("flatten {}: {e}", input.display()));
    std::fs::write(&output, &flat.image)
        .unwrap_or_else(|e| panic!("write {}: {e}", output.display()));
    eprintln!(
        "[BOOTIMAGE] flattened {} -> {} ({} bytes, entry offset 0x{:x})",
        input.display(),
        output.display(),
        flat.image.len(),
        flat.entry,
    );
}

fn cmd_build(mut args: impl Iterator<Item = String>) {
    let mut init = None;
    let mut dm = None;
    let mut posix = None;
    let mut ramdisk = None;
    let mut net = None;
    let mut e1000 = None;
    let mut wasm = None;
    let mut out = None;
    let mut init_entry = 0u64;
    let mut dm_entry = 0u64;
    let mut posix_entry = 0u64;
    let mut ramdisk_entry = 0u64;
    let mut net_entry = 0u64;
    let mut e1000_entry = 0u64;
    let mut app_bundle = None;
    let mut base_phys = None;
    let mut quiet_init = false;

    while let Some(a) = args.next() {
        let mut next = || args.next().unwrap_or_else(|| {
            eprintln!("missing value for {a}");
            usage();
        });
        match a.as_str() {
            "--init" => init = Some(PathBuf::from(next())),
            "--dm" => dm = Some(PathBuf::from(next())),
            "--posix" => posix = Some(PathBuf::from(next())),
            "--ramdisk" => ramdisk = Some(PathBuf::from(next())),
            "--net" => net = Some(PathBuf::from(next())),
            "--e1000" => e1000 = Some(PathBuf::from(next())),
            // The wasm sidecar's flat binary. Optional: without it the
            // archive carries no boot/wasm.bin and the layout no wasm
            // regions, so an older image builds byte for byte as before.
            "--wasm" => wasm = Some(PathBuf::from(next())),
            // A1b: the cold app bundle, embedded verbatim as boot/app.bundle.
            "--app-bundle" => app_bundle = Some(PathBuf::from(next())),
            "-o" | "--output" => out = Some(PathBuf::from(next())),
            "--init-entry" => init_entry = parse_hex(&next(), &a),
            "--dm-entry" => dm_entry = parse_hex(&next(), &a),
            "--posix-entry" => posix_entry = parse_hex(&next(), &a),
            "--ramdisk-entry" => ramdisk_entry = parse_hex(&next(), &a),
            "--net-entry" => net_entry = parse_hex(&next(), &a),
            "--e1000-entry" => e1000_entry = parse_hex(&next(), &a),
            "--base-phys" => base_phys = Some(parse_hex(&next(), &a)),
            // The E7 gate image's quiet /etc/init.rc: the demo applets'
            // IRQ storm owns the serial port while the gate tenant runs.
            "--quiet-init" => quiet_init = true,
            "-h" | "--help" => usage(),
            other => {
                eprintln!("unknown argument: {other}");
                usage();
            }
        }
    }

    let (init_path, dm_path, posix_path, ramdisk_path, net_path, e1000_path, out_path) =
        match (init, dm, posix, ramdisk, net, e1000, out) {
            (Some(i), Some(d), Some(p), Some(r), Some(n), Some(e), Some(o)) => (i, d, p, r, n, e, o),
            _ => usage(),
        };

    let init_bin = std::fs::read(&init_path)
        .unwrap_or_else(|e| panic!("read {}: {e}", init_path.display()));
    let dm_bin = std::fs::read(&dm_path)
        .unwrap_or_else(|e| panic!("read {}: {e}", dm_path.display()));
    let posix_bin = std::fs::read(&posix_path)
        .unwrap_or_else(|e| panic!("read {}: {e}", posix_path.display()));
    let ramdisk_bin = std::fs::read(&ramdisk_path)
        .unwrap_or_else(|e| panic!("read {}: {e}", ramdisk_path.display()));
    let net_bin = std::fs::read(&net_path)
        .unwrap_or_else(|e| panic!("read {}: {e}", net_path.display()));
    let e1000_bin = std::fs::read(&e1000_path)
        .unwrap_or_else(|e| panic!("read {}: {e}", e1000_path.display()));

    let mut spec = BootImageSpec::new(init_bin, dm_bin, posix_bin, ramdisk_bin, net_bin, e1000_bin);
    spec.init_entry = init_entry;
    spec.dm_entry = dm_entry;
    spec.posix_entry = posix_entry;
    spec.ramdisk_entry = ramdisk_entry;
    spec.net_entry = net_entry;
    spec.e1000_entry = e1000_entry;
    spec.quiet_init = quiet_init;
    if let Some(p) = wasm {
        spec = spec.with_wasm(
            std::fs::read(&p).unwrap_or_else(|e| panic!("read {}: {e}", p.display())),
        );
    }
    if let Some(p) = app_bundle {
        spec.app_bundle = std::fs::read(&p)
            .unwrap_or_else(|e| panic!("read {}: {e}", p.display()));
    }
    if let Some(b) = base_phys {
        spec.base_phys = b;
    }

    let image = build_boot_image(&spec);
    std::fs::write(&out_path, &image.archive)
        .unwrap_or_else(|e| panic!("write {}: {e}", out_path.display()));

    eprintln!("[BOOTIMAGE] {} ({} bytes, newc initrd)", out_path.display(), image.archive.len());
    eprintln!("[BOOTIMAGE] base phys 0x{:x}", image.layout.base_phys);
    for (name, r) in image.layout.regions() {
        eprintln!("[BOOTIMAGE]   region {name:<11} 0x{:016x} + 0x{:x}", r.phys, r.size);
    }
    eprintln!(
        "[BOOTIMAGE] reserved span: 0x{:x}..0x{:x} ({} KiB)",
        image.layout.base_phys,
        image.layout.base_phys + image.layout.total_size(),
        image.layout.total_size() >> 10
    );
    eprintln!("[BOOTIMAGE]   init manifest -> boot/init.manifest (image @ 0x{:x})", image.layout.init_image.phys);
    eprintln!("[BOOTIMAGE]   dm   manifest -> boot/dm.manifest   (image @ 0x{:x})", image.layout.dm_image.phys);
    eprintln!("[BOOTIMAGE]   posix manifest -> boot/posix.manifest (image @ 0x{:x})", image.layout.posix_image.phys);
    if image.layout.wasm_image.size != 0 {
        eprintln!(
            "[BOOTIMAGE]   wasm binary -> boot/wasm.bin (image @ 0x{:x}, heap @ 0x{:x} + 0x{:x})",
            image.layout.wasm_image.phys,
            image.layout.wasm_heap.phys,
            image.layout.wasm_heap.size
        );
    }
}

/// `app-manifest`: write the packed 310 manifest the A1b cold bundle carries
/// for its fixture app. The image's SIZE is pinned here; the image address and
/// the budget base are left zero because init patches them at import (see
/// builder::build_app_manifest). The bytes go to `--out` for
/// `tools/app_bundle.py write --manifest ...`.
fn cmd_app_manifest(mut args: impl Iterator<Item = String>) {
    let mut image = None;
    let mut out = None;
    while let Some(a) = args.next() {
        let mut next = || args.next().unwrap_or_else(|| {
            eprintln!("missing value for {a}");
            usage();
        });
        match a.as_str() {
            "--image" => image = Some(PathBuf::from(next())),
            "-o" | "--out" => out = Some(PathBuf::from(next())),
            "-h" | "--help" => usage(),
            other => {
                eprintln!("unknown argument: {other}");
                usage();
            }
        }
    }
    let (image, out) = match (image, out) {
        (Some(i), Some(o)) => (i, o),
        _ => usage(),
    };
    let len = std::fs::metadata(&image)
        .unwrap_or_else(|e| panic!("stat {}: {e}", image.display()))
        .len();
    let manifest = aerosls_bootimage::builder::build_app_manifest(len as u32);
    std::fs::write(&out, &manifest)
        .unwrap_or_else(|e| panic!("write {}: {e}", out.display()));
    eprintln!(
        "[BOOTIMAGE] app manifest -> {} ({} bytes, image {} bytes, name {})",
        out.display(),
        manifest.len(),
        len,
        aerosls_bootimage::builder::APP_MANIFEST_NAME,
    );
}

fn parse_hex(s: &str, arg: &str) -> u64 {
    u64::from_str_radix(s.trim_start_matches("0x"), 16)
        .unwrap_or_else(|_| {
            eprintln!("{arg}: not a hex number: {s}");
            usage();
        })
}
