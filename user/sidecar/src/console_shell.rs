//! console_shell.rs — the POSIX environment console's real BusyBox shell.
//!
//! A tenant environment's POSIX sidecar (`BootCaps::identity.is_some()`)
//! runs the pinned BusyBox 1.36.1 fixture as its console shell instead of
//! the built-in `sh` applet: BusyBox `sh`/`ash` is spawned as a Linux task
//! through the same `linux_spawn` path as the E7 probes, with its stdio on
//! the environment console channel.
//!
//! The fixture is a single multi-call binary. Its `ash` resolves commands
//! with `stat()` on `PATH` (`/bin`) and then `execve()`s `/bin/<applet>`.
//! The rootfs is a real VFS with no BusyBox binary in it, so once the shell
//! is armed, `linux.rs` answers for each fixture applet path itself:
//!   * `stat(/bin/<applet>)` reports a zero-byte executable (PATH lookup),
//!   * `execve(/bin/<applet>)` supplies the fixture bytes as the image.
//! No marker files are created in the rootfs (each file creation on the
//! tenant aerofs is a slow device round trip).
//!
//! A normal system POSIX sidecar (identity None) never arms this module.

use core::sync::atomic::{AtomicBool, Ordering};

use aerosls_proto::kabi::Kernel;
use aerosls_proto::manifest::{
    build_manifest, crc32, ArgEnv, Bootstrap, Budget, Cpu, Image, Limits, Manifest,
    ManifestCap, HEADER_LEN, MAX_MANIFEST_CAPS,
};
use crate::linux::LINUX_DEFAULT_ENV;

static BUSYBOX: &[u8] = include_bytes!("../fixtures/busybox_minimal.elf");

/// The fixture is 243,504 bytes; reserve 256 KiB at the budget tail.
pub const BB_RESERVE: u64 = 256 * 1024;

/// Tracking-table name of the environment's console shell task.
pub const SHELL_NAME: &str = "busybox.sh.0";

/// Applets in the pinned fixture (see `fixtures/build_busybox_minimal.sh`).
pub const APPLETS: &[&str] = &[
    "sh", "ash", "echo", "cat", "ls", "wc", "head", "tail", "seq",
    "printf", "true", "false",
    "grep", "sed", "awk", "sort", "cut", "tr", "uniq", "tee",
    "mkdir", "rmdir", "rm", "cp", "mv", "basename", "dirname", "env", "sleep",
    "yes", "uname", "date", "pwd", "find", "xargs", "cmp", "mktemp",
    "stat", "realpath", "hostname",
    "touch", "chmod", "ln", "test", "[", "whoami", "id", "which",
];

const IMAGE_VBASE: u64 = 0x4000_0000_0000; /* USER_PROC_CODE_BASE */
const HEAP_GUARD_BYTES: u64 = 4096;
const MEM_BUDGET_BYTES: u64 = 1024 * 1024;
const STACK_BUDGET_BYTES: u64 = 256 * 1024;

static ARMED: AtomicBool = AtomicBool::new(false);

/// True once this sidecar has spawned its BusyBox console shell.
pub fn armed() -> bool {
    ARMED.load(Ordering::Relaxed)
}

/// The pinned BusyBox fixture bytes.
pub fn fixture() -> &'static [u8] {
    BUSYBOX
}

/// True when `path` ends in `/` + a fixture applet name (e.g. `/bin/cat`).
pub fn is_applet_path(path: &str) -> bool {
    let base = match path.rfind('/') {
        Some(i) => &path[i + 1..],
        None => path,
    };
    APPLETS.iter().any(|a| *a == base)
}

pub struct Spawned {
    pub ch_r: u32,
    pub ch_w: u32,
    pub heap_base: u64,
    pub heap_limit: u64,
}

/// Plant the fixture at the budget tail and spawn it as `sh` (BusyBox ash,
/// interactive on the console: banner + `$ ` prompt). Arms the applet exec
/// fallback only after the kernel accepted the spawn.
pub fn spawn<K: Kernel>(
    k: &K,
    budget_base: u64,
    budget_len: u64,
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
        name: Some(SHELL_NAME),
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
            share: 50,
            preemptible: true,
        }),
        limits: Some(Limits {
            max_tasks: 16,
            max_fds: 16,
            max_channels: 8,
            max_open_files: 32,
            chan_queue_depth: 16,
        }),
        caps,
        n_caps: 0,
        bootstrap: Some(Bootstrap {
            console: None,
            debug: None,
            log_level: 1,
        }),
        flags_value: Some(0),
        argenv: Some(ArgEnv::new(&["sh"], LINUX_DEFAULT_ENV)),
        signature: None,
    };

    let mut blob = build_manifest(&m);
    blob.extend_from_slice(&tail.to_le_bytes());
    let total = blob.len() as u32;
    blob[16..20].copy_from_slice(&total.to_le_bytes());
    let crc = crc32(&blob[HEADER_LEN..]);
    blob[20..24].copy_from_slice(&crc.to_le_bytes());

    let (ch_r, ch_w) = k.linux_spawn(&blob, 0)?;
    ARMED.store(true, Ordering::Relaxed);

    let n_img_pages = (BUSYBOX.len() as u64 + 4095) / 4096;
    let stack_base = IMAGE_VBASE + n_img_pages * 4096 + HEAP_GUARD_BYTES;
    let stk_pages = (STACK_BUDGET_BYTES + 4095) / 4096;
    let heap_base = stack_base + stk_pages * 4096;
    let heap_limit = heap_base + ((MEM_BUDGET_BYTES + 4095) / 4096) * 4096;

    Ok(Spawned { ch_r, ch_w, heap_base, heap_limit })
}
