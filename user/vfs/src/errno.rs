//! POSIX errno codes, shared by the fs layers and the VFS syscall surface.
//!
//! The VFS is the *only* place that maps internal failures to errno; the fs
//! layers below return these directly. `EIO` is the one the respawn spec
//! (§6) cares about most: a stale device must fail `EIO`, never `ENOENT`
//! (as if the file never existed) and never silently succeed.

/// A POSIX errno. The numeric codes match Linux (asm-generic).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Errno {
    /// No such file or directory.
    ENoent,
    /// I/O error — the device is stale/dead, or a driver/transport failure.
    EIo,
    /// Permission denied.
    EAcces,
    /// Bad file descriptor.
    EBadf,
    /// Is a directory.
    EIsdir,
    /// Not a directory.
    ENotdir,
    /// File exists.
    EExist,
    /// Directory not empty.
    ENotempty,
    /// No space left on device.
    ENospc,
    /// Disk quota exceeded — the partition's storage quota refused the write
    /// (POSIX EDQUOT; P1b). Deliberately its own errno and not ENospc's:
    /// ENospc is the device having no room, EDQUOT is the tenant's own
    /// ceiling saying no, and v0.2 §5 requires the two be tellable apart
    /// ("the quota's own error, not a frame-pool exhaustion").
    EDquot,
    /// Read-only filesystem.
    ERofs,
    /// File too large — the format's per-file block ceiling, or a write past
    /// it. (POSIX EFBIG; the v2 format's ceiling is `MAX_FILE_BYTES_V2`.)
    EFbig,
    /// Invalid argument.
    EInval,
    /// File name too long.
    ENametoolong,
    /// Out of memory.
    ENomem,
    /// Directory — the operation requires a regular file.
    EAgain,
    /// Device or resource busy.
    EBusy,
    /// Too many open files.
    EMfile,
    /// Exec format error (the file is not a runnable image).
    ENoexec,
    /// Function not implemented (E7 step 4: fsync on a device-backed fs
    /// until the cache has a flush entry point; an open flag this shim
    /// refuses by name rather than silently dropping).
    ENosys,
    /// Illegal seek — the fd names a non-seekable object (pipe, device).
    ESPipe,
    /// Broken pipe — a write to a pipe whose read ends are all closed.
    EPipe,
    /// No such process (used by signal delivery to a nonexistent task).
    ESRCH,
    /// Inappropriate ioctl for device.
    ENotty,
    /// Address already in use.
    EAddrInuse,
    /// Cross-device link (rename across mounts).
    EXDev,
    /// Address family not supported.
    EAfNoSupport,
    /// Socket operation on a non-socket descriptor.
    ENotsock,
}

impl Errno {
    pub const fn code(self) -> i32 {
        match self {
            Errno::ENoent => 2,
            Errno::EIo => 5,
            Errno::EAcces => 13,
            Errno::EBadf => 9,
            Errno::EIsdir => 21,
            Errno::ENotdir => 20,
            Errno::EExist => 17,
            Errno::ENotempty => 39,
            Errno::ENospc => 28,
            Errno::EDquot => 122,
            Errno::ERofs => 30,
            Errno::EFbig => 27,
            Errno::EInval => 22,
            Errno::ENametoolong => 36,
            Errno::ENomem => 12,
            Errno::EAgain => 11,
            Errno::EBusy => 16,
            Errno::EMfile => 24,
            Errno::ENoexec => 8,
            Errno::ESPipe => 29,
            Errno::EPipe => 32,
            Errno::ESRCH => 3,
            Errno::ENosys => 38,
            Errno::ENotty => 25,
            Errno::EAddrInuse => 98,
            Errno::EXDev => 18,
            Errno::EAfNoSupport => 97,
            Errno::ENotsock => 88,
        }
    }
}

/// File metadata (struct stat, the fields aerofs-lite and ramfs carry).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Stat {
    pub mode: u16,
    pub uid: u16,
    pub gid: u16,
    pub size: u64,
    pub mtime: u32,
    pub ty: crate::aerofs::FileType,
}

/// One directory entry as returned by `read_dir`.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct DirEnt {
    pub name: alloc::string::String,
    pub ino: u64,
    pub ty: crate::aerofs::FileType,
}
