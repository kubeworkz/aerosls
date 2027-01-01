//! ro_access_probe.rs — test-only `e7_ro_access` profile.
//!
//! Never compiled into a shipped image. Selected only by
//! `make x86-iso-ro-access` and tests/env_console_access_ro_check.sh.
//!
//! The profile makes a tenant environment's root mount read-only and stages
//! the guest-console probe ELF at `/tmp/ro_access_probe`:
//!
//!   * boot.rs writes a minimal v1 aerofs image (`ImageBuilder`, which always
//!     builds v1) into the tenant's blank ramdisk before the mount, so
//!     `mount_aerofs_or_format` mounts it read-only instead of formatting v2.
//!   * entry.rs stages the probe into the environment's `/tmp` ramfs once the
//!     BusyBox console shell has a VFS task.
//!   * the guard sends `/tmp/ro_access_probe` through the environment console;
//!     the probe calls access(21) with W_OK on "/root" and prints EROFS.
//!
//! The probe bytes are a committed ELF fixture (fixtures/ro_access_probe.elf).

use aerosls_proto::kabi::Kernel;
use aerosls_vfs::{BufferAlloc, Errno, Vfs, O_CREAT, O_RDWR, O_TRUNC};

static PROBE: &[u8] = include_bytes!("../fixtures/ro_access_probe.elf");

/// The path the staged probe is executed at from the guest console.
pub const PROBE_PATH: &str = "/tmp/ro_access_probe";

/// Create `/tmp/ro_access_probe` in the VFS with the probe ELF bytes.
pub fn stage<K: Kernel, A: BufferAlloc>(
    vfs: &mut Vfs<K, A>,
    task: u32,
) -> Result<(), Errno> {
    let fd = vfs.open(task, PROBE_PATH, O_CREAT | O_RDWR | O_TRUNC, 0o755)?;
    let mut off = 0usize;
    while off < PROBE.len() {
        match vfs.write(task, fd, &PROBE[off..]) {
            Ok(0) => {
                let _ = vfs.close(task, fd);
                return Err(Errno::EIo);
            }
            Ok(n) => off += n,
            Err(e) => {
                let _ = vfs.close(task, fd);
                return Err(e);
            }
        }
    }
    vfs.close(task, fd)?;
    Ok(())
}
