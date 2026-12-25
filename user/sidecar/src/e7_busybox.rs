//! e7_busybox.rs — feature-gated minimal BusyBox applet runner.
//!
//! `fixtures/busybox_minimal.elf` is a static, non-PIE BusyBox 1.36.1 build
//! with only the applets the Linux shim is measured against. This module
//! spawns each applet through the same `linux_spawn` create path as the
//! census probes. The boot check `tests/busybox_applets_check.sh` asserts
//! the applet exits, the >1 KiB `printf` flush's writev chunks, and the
//! absence of kernel faults.
//!
//! Two feature sets keep each boot within the sidecar's 8-slot tracking
//! table:
//!   * `e7_busybox`      — echo, cat, ls, wc, head, tail, seq, printf;
//!   * `e7_busybox_rest` — true, false, ash.
//!
//! A normal build compiles neither feature nor this module. Failures are
//! logged, never fatal, like the other E7 probes.

use aerosls_proto::manifest::{
    build_manifest, crc32, ArgEnv, Bootstrap, Budget, Cpu, Image, Limits,
    Manifest, ManifestCap, HEADER_LEN, MAX_MANIFEST_CAPS,
};
use crate::linux::LINUX_DEFAULT_ENV;

static BUSYBOX: &[u8] = include_bytes!("../fixtures/busybox_minimal.elf");

/// The fixture is 141,088 bytes; reserve 256 KiB at the budget tail.
pub const BB_RESERVE: u64 = 256 * 1024;

const IMAGE_VBASE: u64 = 0x4000_0000_0000; /* USER_PROC_CODE_BASE */
const HEAP_GUARD_BYTES: u64 = 4096;
const MEM_BUDGET_BYTES: u64 = 1024 * 1024;
const STACK_BUDGET_BYTES: u64 = 256 * 1024;

/// One BusyBox applet invocation: the child task name and its argv.
pub struct Applet {
    pub name: &'static str,
    pub argv: &'static [&'static str],
}

#[cfg(feature = "e7_busybox")]
static APPS: &[Applet] = &[
    Applet { name: "e7.bb.echo.0", argv: &["busybox", "echo", "BB-ECHO-OK"] },
    Applet { name: "e7.bb.cat.0", argv: &["busybox", "cat", "/etc/init.rc"] },
    Applet { name: "e7.bb.ls.0", argv: &["busybox", "ls", "/"] },
    Applet { name: "e7.bb.wc.0", argv: &["busybox", "wc", "-l", "/etc/init.rc"] },
    Applet { name: "e7.bb.head.0", argv: &["busybox", "head", "-n", "1", "/etc/init.rc"] },
    Applet { name: "e7.bb.tail.0", argv: &["busybox", "tail", "-n", "1", "/etc/init.rc"] },
    Applet { name: "e7.bb.seq.0", argv: &["busybox", "seq", "1", "3"] },
    Applet { name: "e7.bb.printf.0", argv: &["busybox", "printf", "%01050d\\n", "0"] },
];

#[cfg(all(feature = "e7_busybox_rest", not(feature = "e7_busybox")))]
static APPS: &[Applet] = &[
    Applet { name: "e7.bb.true.0", argv: &["busybox", "true"] },
    Applet { name: "e7.bb.false.0", argv: &["busybox", "false"] },
    Applet { name: "e7.bb.ash.0", argv: &["busybox", "ash", "-c", "echo BB-ASH-OK"] },
];

#[cfg(any(feature = "e7_busybox", feature = "e7_busybox_rest"))]
pub fn apps() -> &'static [Applet] {
    APPS
}

pub struct Spawned {
    pub ch_r: u32,
    pub ch_w: u32,
    pub heap_base: u64,
    pub heap_limit: u64,
}

/// Plant the fixture at the budget tail and spawn one applet through the
/// real kernel path. The kernel copies the image synchronously while
/// `linux_spawn` is on the stack, so the next applet can reuse the tail.
pub fn spawn<K: aerosls_proto::kabi::Kernel>(
    k: &K,
    budget_base: u64,
    budget_len: u64,
    app: &Applet,
) -> Result<Spawned, i32> {
    if budget_len < BB_RESERVE + 0x1000 {
        return Err(-1);
    }
    if BUSYBOX.len() as u64 > BB_RESERVE {
        return Err(-1);
    }
    let tail = budget_base + budget_len - BB_RESERVE;
    unsafe {
        core::ptr::copy_nonoverlapping(BUSYBOX.as_ptr(), tail as *mut u8, BUSYBOX.len());
    }

    let caps: [Option<ManifestCap<'_>>; MAX_MANIFEST_CAPS] =
        [None; MAX_MANIFEST_CAPS];
    let m = Manifest {
        version_major: 1,
        version_minor: 0,
        flags: 0,
        name: Some(app.name),
        personality: Some("e7.linux.v1"),
        image: Some(Image {
            offset: 0,
            size: BUSYBOX.len() as u32,
            entry: 0,
        }),
        budget: Some(Budget {
            mem_bytes: MEM_BUDGET_BYTES,
            stack_bytes: STACK_BUDGET_BYTES as u32,
            heap_initial: 0,
        }),
        cpu: Some(Cpu {
            share: 10,
            preemptible: true,
        }),
        limits: Some(Limits {
            max_tasks: 1,
            max_fds: 0,
            max_channels: 2,
            max_open_files: 0,
            chan_queue_depth: 4,
        }),
        caps,
        n_caps: 0,
        bootstrap: Some(Bootstrap {
            console: None,
            debug: None,
            log_level: 1,
        }),
        flags_value: Some(0),
        argenv: Some(ArgEnv::new(app.argv, LINUX_DEFAULT_ENV)),
        signature: None,
    };

    let mut blob = build_manifest(&m);
    blob.extend_from_slice(&tail.to_le_bytes());
    let total = blob.len() as u32;
    blob[16..20].copy_from_slice(&total.to_le_bytes());
    let crc = crc32(&blob[HEADER_LEN..]);
    blob[20..24].copy_from_slice(&crc.to_le_bytes());

    let (ch_r, ch_w) = k.linux_spawn(&blob, 0)?;

    let n_img_pages = (BUSYBOX.len() as u64 + 4095) / 4096;
    let stack_base = IMAGE_VBASE + n_img_pages * 4096 + HEAP_GUARD_BYTES;
    let stk_pages = (STACK_BUDGET_BYTES + 4095) / 4096;
    let heap_base = stack_base + stk_pages * 4096;
    let heap_limit = heap_base + ((MEM_BUDGET_BYTES + 4095) / 4096) * 4096;

    Ok(Spawned { ch_r, ch_w, heap_base, heap_limit })
}
