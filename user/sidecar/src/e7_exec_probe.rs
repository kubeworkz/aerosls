//! e7_exec_probe.rs — P1-E live execve probe.
//!
//! The sidecar stages `fixtures/e7_exec_stage.elf` into the VFS and spawns
//! `fixtures/e7_exec_probe.flat` through the real Linux create path. The
//! first stage forks; the child calls execve with argv and envp; the parent
//! waits with wait4 and requires exit status 7. It then checks vfork parent
//! suspension through a failed execve followed by a successful exec, and
//! through a failed execve followed by child exit without exec. It then
//! runs a sh-shaped loop of three fork/exec/wait4(-1) iterations, each
//! child exec'ing the second stage and each parent wait requiring exit
//! status 7. The second stage checks its initial stack (argc, argv[1],
//! argv[2], two envp strings), prints E7EX-STAGE-OK, and exits with status 7.
//! The probe's last phase forks, execs the dynamically linked PIE fixture
//! /tmp/e7-dyn/main (ET_DYN + PT_INTERP /tmp/e7-dyn/ld.so), the guest ld.so
//! relocates the main image and loads /tmp/e7-dyn/lib.so, then follows the
//! main DT_RUNPATH to open /tmp/e7-dyn/lib2/libgnu.so with old open and
//! fstat, maps its multiple PT_LOAD segments and resolves gnu_answer via
//! DT_GNU_HASH. The parent waits for exit status 0 (E7DYN-WAIT-OK). It then
//! forks and execs /tmp/e7-std/main, whose PT_INTERP is the standard musl
//! path /lib/ld-musl-x86_64.so.1, staged there with the same guest ld.so,
//! and waits for exit status 0 (E7STD-WAIT-OK).

use aerosls_proto::manifest::{
    build_manifest, crc32, ArgEnv, Bootstrap, Budget, Cpu, Image, Limits,
    Manifest, ManifestCap, HEADER_LEN, MAX_MANIFEST_CAPS,
};
use aerosls_proto::kabi::Kernel;
use aerosls_vfs::{BufferAlloc, Errno, Vfs, O_CREAT, O_RDWR, O_TRUNC};
use crate::linux::LINUX_DEFAULT_ENV;

static PROBE: &[u8] = include_bytes!("../fixtures/e7_exec_probe.flat");
static STAGE: &[u8] = include_bytes!("../fixtures/e7_exec_stage.elf");
static DYN_MAIN: &[u8] = include_bytes!("../fixtures/e7_dyn_main.elf");
static DYN_LDSO: &[u8] = include_bytes!("../fixtures/e7_dyn_ldso.elf");
static DYN_LIB: &[u8] = include_bytes!("../fixtures/e7_dyn_lib.elf");
static DYN_LIBGNU: &[u8] = include_bytes!("../fixtures/e7_dyn_libgnu.elf");
static STD_MAIN: &[u8] = include_bytes!("../fixtures/e7_std_main.elf");

pub const PROBE_NAME: &str = "e7.exec.probe.0";
pub const PROBE_RESERVE: u64 = 64 * 1024;
const PROBE_SLOT_DROP: u64 = 0x4000;
const STAGE_PATH: &str = "/tmp/e7-exec/stage.elf";
const DYN_DIR: &str = "/tmp/e7-dyn";
const DYN_MAIN_PATH: &str = "/tmp/e7-dyn/main";
const DYN_LDSO_PATH: &str = "/tmp/e7-dyn/ld.so";
const DYN_LIB_PATH: &str = "/tmp/e7-dyn/lib.so";
const DYN_GNU_DIR: &str = "/tmp/e7-dyn/lib2";
const DYN_GNU_PATH: &str = "/tmp/e7-dyn/lib2/libgnu.so";
const STD_DIR: &str = "/tmp/e7-std";
const STD_MAIN_PATH: &str = "/tmp/e7-std/main";
const STD_INTERP_PATH: &str = "/lib/ld-musl-x86_64.so.1";

const IMAGE_VBASE: u64 = 0x4000_0000_0000;
const HEAP_GUARD_BYTES: u64 = 4096;
const MEM_BUDGET_BYTES: u64 = 128 * 1024;
const STACK_BUDGET_BYTES: u64 = 16 * 1024;

pub struct Spawned {
    pub ch_r: u32,
    pub ch_w: u32,
    pub heap_base: u64,
    pub heap_limit: u64,
}

/// Write one fixture byte slice into the shared ramfs root.
fn stage_file<K: Kernel, A: BufferAlloc>(
    vfs: &mut Vfs<K, A>,
    task: u32,
    path: &str,
    bytes: &[u8],
) -> Result<(), Errno> {
    let fd = vfs.open(task, path, O_CREAT | O_RDWR | O_TRUNC, 0o644)?;
    let mut off = 0usize;
    while off < bytes.len() {
        let n = vfs.write(task, fd, &bytes[off..])?;
        if n == 0 {
            let _ = vfs.close(task, fd);
            return Err(Errno::EIo);
        }
        off += n;
    }
    vfs.close(task, fd)?;
    Ok(())
}

/// Write the second-stage ELF and the M2 dynamic-linking fixtures into the
/// shared ramfs root.
pub fn stage<K: Kernel, A: BufferAlloc>(
    vfs: &mut Vfs<K, A>,
    task: u32,
) -> Result<(), Errno> {
    match vfs.mkdir(task, "/tmp/e7-exec", 0o755) {
        Ok(()) | Err(Errno::EExist) => {}
        Err(e) => return Err(e),
    }
    stage_file(vfs, task, STAGE_PATH, STAGE)?;
    match vfs.mkdir(task, DYN_DIR, 0o755) {
        Ok(()) | Err(Errno::EExist) => {}
        Err(e) => return Err(e),
    }
    match vfs.mkdir(task, DYN_GNU_DIR, 0o755) {
        Ok(()) | Err(Errno::EExist) => {}
        Err(e) => return Err(e),
    }
    match vfs.mkdir(task, STD_DIR, 0o755) {
        Ok(()) | Err(Errno::EExist) => {}
        Err(e) => return Err(e),
    }
    stage_file(vfs, task, DYN_LDSO_PATH, DYN_LDSO)?;
    stage_file(vfs, task, DYN_MAIN_PATH, DYN_MAIN)?;
    stage_file(vfs, task, DYN_LIB_PATH, DYN_LIB)?;
    stage_file(vfs, task, DYN_GNU_PATH, DYN_LIBGNU)?;
    stage_file(vfs, task, STD_INTERP_PATH, DYN_LDSO)?;
    stage_file(vfs, task, STD_MAIN_PATH, STD_MAIN)?;
    Ok(())
}

pub fn spawn<K: Kernel>(
    k: &K,
    budget_base: u64,
    budget_len: u64,
) -> Result<Spawned, i32> {
    if budget_len < PROBE_RESERVE + PROBE_SLOT_DROP + 0x1000 {
        return Err(-1);
    }
    let tail = budget_base + budget_len - PROBE_RESERVE - PROBE_SLOT_DROP;
    if PROBE.len() as u64 > PROBE_RESERVE {
        return Err(-1);
    }
    unsafe {
        core::ptr::copy_nonoverlapping(PROBE.as_ptr(), tail as *mut u8, PROBE.len());
    }

    let caps: [Option<ManifestCap<'_>>; MAX_MANIFEST_CAPS] =
        [None; MAX_MANIFEST_CAPS];
    let m = Manifest {
        version_major: 1,
        version_minor: 0,
        flags: 0,
        name: Some(PROBE_NAME),
        personality: Some("e7.linux.v1"),
        image: Some(Image {
            offset: 0,
            size: PROBE.len() as u32,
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
        argenv: Some(ArgEnv::new(&[PROBE_NAME], LINUX_DEFAULT_ENV)),
        signature: None,
    };

    let mut blob = build_manifest(&m);
    blob.extend_from_slice(&tail.to_le_bytes());
    let total = blob.len() as u32;
    blob[16..20].copy_from_slice(&total.to_le_bytes());
    let crc = crc32(&blob[HEADER_LEN..]);
    blob[20..24].copy_from_slice(&crc.to_le_bytes());

    let (ch_r, ch_w) = k.linux_spawn(&blob, 0)?;

    let n_img_pages = (PROBE.len() as u64 + 4095) / 4096;
    let stack_base = IMAGE_VBASE + n_img_pages * 4096 + HEAP_GUARD_BYTES;
    let stk_pages = (STACK_BUDGET_BYTES + 4095) / 4096;
    let heap_base = stack_base + stk_pages * 4096;
    let heap_limit = heap_base + ((MEM_BUDGET_BYTES + 4095) / 4096) * 4096;

    Ok(Spawned { ch_r, ch_w, heap_base, heap_limit })
}
