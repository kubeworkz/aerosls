//! Integration tests for the VFS, driven end to end: the *real* ramdisk
//! driver runs in its own thread against the fake kernel, the block cache
//! (the protocol client) connects to it, and the VFS mounts aerofs-lite on
//! top — so the full chain `VFS → block cache → wire → driver → storage` is
//! exercised for real. The respawn tests kill the driver and remount a
//! replacement, exactly as the device half of the respawn state machine
//! prescribes (respawn decision §5, §6).

use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::Arc;

use aerosls_blockcache::{BlockCache, BufferAlloc};
use aerosls_kernel_sim::{FakeClient, FakeKernel, DRIVER_CONSOLE, DRIVER_STORAGE};
use aerosls_proto::kabi::{CapInfo, GrantedCap, Kernel, RecvResult, SendCap};
use aerosls_proto::kwrap::{AWrap, KWrap};
use aerosls_proto::*;
use aerosls_ramdisk::endpoints::EndpointSet;
use aerosls_ramdisk::server::{self, Device};
use aerosls_vfs::{
    Errno, FileType, ImageBuilder, MountState, Vfs, O_APPEND, O_CREAT, O_EXCL, O_RDONLY, O_RDWR,
    O_WRONLY, SEEK_SET,
};
use std::thread::JoinHandle;

const PASSWD: &[u8] = b"root:x:0:0:root:/root:/bin/sh\n";

/// A boot image with the layout the Phase 2 doc sketches
/// (`/etc/passwd`, `/bin/busybox`, ...).
fn sample_image() -> Vec<u8> {
    let mut b = ImageBuilder::new();
    b.add_dir("/etc", 0o755);
    b.add_dir("/bin", 0o755);
    b.add_file("/etc/passwd", PASSWD, 0o644);
    b.add_file("/etc/group", b"root:x:0:\n", 0o644);
    b.add_file("/bin/busybox", &[0x7f; 3000], 0o755);
    b.build()
}

/// The same image but with different content — the "different device behind
/// the same name" case for revalidation.
fn other_image() -> Vec<u8> {
    let mut b = ImageBuilder::new();
    b.add_dir("/etc", 0o755);
    b.add_file("/etc/passwd", b"DIFFERENT IMAGE\n", 0o644);
    b.build()
}

fn perms_image() -> Vec<u8> {
    let mut b = ImageBuilder::new();
    b.add_dir("/etc", 0o755);
    b.add_file("/etc/secret", b"top secret", 0o600);
    b.add_file("/etc/readme", b"public", 0o644);
    b.build()
}

/// Boot the real ramdisk driver the way `rust_entry` would.
fn boot_driver(fake: FakeKernel) -> JoinHandle<()> {
    let (base, len) = fake.storage_info();
    let dev = Device {
        storage_slot: DRIVER_STORAGE,
        storage_base: base,
        storage_len: len,
        storage_writable: false,
    };
    let mut eps = EndpointSet::new(DRIVER_CONSOLE);
    for h in fake.initial_chan_caps() {
        eps.adopt(h);
    }
    std::thread::spawn(move || {
        let _ = server::run(&fake, &mut eps, &dev);
    })
}

/// Fake-side `BufferAlloc`: each request gets a fresh fake-kernel region.
#[derive(Clone)]
struct FakeAlloc(FakeClient);

impl BufferAlloc for FakeAlloc {
    fn alloc(&mut self, len: usize) -> Result<(SendCap, u64), i32> {
        let handle = self.0.new_region(vec![0u8; len], R | W);
        let info = self.0.cap_info(handle)?;
        Ok((
            SendCap {
                slot: handle,
                offset: 0,
                len: len as u32,
                rights: R | W,
                flags: 0,
            },
            info.base,
        ))
    }
}

/// A `Kernel` that delegates to the fake client and counts `RD_FLUSH`
/// frames. `FakeKernel::driver_requests` counts messages, not their type,
/// and the flush count is exactly what a single VFS write is allowed to
/// spend: one, however many blocks the write allocates.
#[derive(Clone)]
struct FlushCounter {
    inner: FakeClient,
    flushes: Arc<AtomicU64>,
    /// Every RD_READ/RD_WRITE as (is_write, lba), so a test can isolate the
    /// allocation map by its extent instead of counting all device traffic.
    rw: Arc<std::sync::Mutex<Vec<(bool, u64)>>>,
}

impl Kernel for FlushCounter {
    fn wait(&self, chans: &[u32], timeout_ns: u64) -> Result<(usize, u16), i32> {
        <FakeClient as Kernel>::wait(&self.inner, chans, timeout_ns)
    }

    fn recv(
        &self,
        chan: u32,
        buf: &mut [u8],
        slots: &mut [GrantedCap],
    ) -> Result<RecvResult, i32> {
        <FakeClient as Kernel>::recv(&self.inner, chan, buf, slots)
    }

    fn send(
        &self,
        chan: u32,
        tag: u32,
        flags: u16,
        payload: &[u8],
        caps: &[SendCap],
        timeout_ns: u64,
    ) -> Result<(), i32> {
        if let Some(f) = RdFrame::parse(payload) {
            if f.ty == RD_FLUSH {
                self.flushes.fetch_add(1, Ordering::SeqCst);
            }
            // RD_READ/RD_WRITE carry `{lba u64, count u32}` after the frame
            // header; the LBA is what puts a request on the allocation map.
            if f.ty == RD_READ || f.ty == RD_WRITE {
                if let Some((lba, _)) = parse_rw_body(&payload[RdFrame::SIZE..]) {
                    self.rw.lock().unwrap().push((f.ty == RD_WRITE, lba));
                }
            }
        }
        <FakeClient as Kernel>::send(&self.inner, chan, tag, flags, payload, caps, timeout_ns)
    }

    fn close(&self, chan: u32, reason: u16, detail: u32) -> Result<(), i32> {
        <FakeClient as Kernel>::close(&self.inner, chan, reason, detail)
    }

    fn cap_info(&self, handle: u32) -> Result<CapInfo, i32> {
        <FakeClient as Kernel>::cap_info(&self.inner, handle)
    }

    fn poll(&self, chan: u32) -> Result<u16, i32> {
        <FakeClient as Kernel>::poll(&self.inner, chan)
    }
}

/// Boot a driver over `img` and return (fake, client, driver thread).
fn boot(img: Vec<u8>) -> (FakeKernel, FakeClient, JoinHandle<()>) {
    let (fake, client) = FakeKernel::new(img, 1);
    let t = boot_driver(fake.clone());
    (fake, client, t)
}

/// A VFS with `/` mounted on the connected aerofs device and `/tmp` ramfs.
fn mount_root(client: &FakeClient) -> Vfs<FakeClient, FakeAlloc> {
    let cache = BlockCache::connect(
        KWrap(Arc::new(client.clone())),
        0,
        0,
        AWrap(Arc::new(Mutex::new(FakeAlloc(client.clone())))),
    )
    .unwrap();
    let mut vfs = Vfs::new();
    vfs.mount_aerofs("/", cache).unwrap();
    vfs.mount_ramfs("/tmp").unwrap();
    vfs
}

#[test]
fn mount_and_open_passwd() {
    let (fake, client, t) = boot(sample_image());
    let mut vfs = mount_root(&client);

    let fd = vfs.open(0, "/etc/passwd", O_RDONLY, 0).unwrap();
    let mut buf = [0u8; 64];
    let n = vfs.read(0, fd, &mut buf).unwrap();
    assert_eq!(&buf[..n], PASSWD, "content matches the image");
    assert_eq!(vfs.offset_of(0, fd), Some(PASSWD.len() as u64));

    // stat agrees.
    let st = vfs.fstat(0, fd).unwrap();
    assert_eq!(st.size, PASSWD.len() as u64);
    let st = vfs.stat(0, "/etc/passwd").unwrap();
    assert_eq!(st.size, PASSWD.len() as u64);

    // Reading past EOF returns 0, not an error.
    let mut tail = [0u8; 8];
    assert_eq!(vfs.read(0, fd, &mut tail).unwrap(), 0);

    client.kill_driver(0);
    t.join().unwrap();
    let _ = fake;
}

#[test]
fn path_resolution_and_dirs() {
    let (fake, client, t) = boot(sample_image());
    let mut vfs = mount_root(&client);

    // Root lists the image's top-level dirs (mount points are not overlaid
    // in v1 — a documented limitation).
    let root = vfs.read_dir(0, "/").unwrap();
    let names: Vec<&str> = root.iter().map(|e| e.name.as_str()).collect();
    assert!(names.contains(&"etc"), "root lists etc: {names:?}");
    assert!(names.contains(&"bin"));
    assert!(!names.contains(&"tmp"), "mount points are not overlaid in v1");

    let etc = vfs.read_dir(0, "/etc").unwrap();
    let names: Vec<&str> = etc.iter().map(|e| e.name.as_str()).collect();
    assert!(names.contains(&"passwd"), "etc lists passwd: {names:?}");
    assert!(names.contains(&"group"));

    // Errors.
    assert_eq!(vfs.open(0, "/nope", O_RDONLY, 0), Err(Errno::ENoent));
    assert_eq!(
        vfs.open(0, "/etc/passwd/x", O_RDONLY, 0),
        Err(Errno::ENotdir)
    );
    assert_eq!(vfs.open(0, "/etc", O_RDONLY, 0), Err(Errno::EIsdir));
    assert_eq!(vfs.read_dir(0, "/etc/passwd"), Err(Errno::ENotdir));

    client.kill_driver(0);
    t.join().unwrap();
    let _ = fake;
}

#[test]
fn fd_semantics_shared_offset_rights_close() {
    let (fake, client, t) = boot(sample_image());
    let mut vfs = mount_root(&client);

    let fd = vfs.open(0, "/etc/passwd", O_RDONLY, 0).unwrap();
    let mut a = [0u8; 4];
    vfs.read(0, fd, &mut a).unwrap();
    assert_eq!(&a, b"root");

    // dup shares the offset (POSIX open file description).
    let d = vfs.dup(0, fd).unwrap();
    let mut b = [0u8; 4];
    vfs.read(0, d, &mut b).unwrap();
    assert_eq!(&b, b":x:0", "dup'd fd continues where the original left off");

    // lseek on one fd is visible through the other.
    vfs.lseek(0, fd, 0, SEEK_SET).unwrap();
    assert_eq!(vfs.offset_of(0, d), Some(0));

    // Rights minted at open: an O_RDONLY fd cannot write.
    assert_eq!(vfs.write(0, fd, b"x"), Err(Errno::EBadf));

    // dup2 replaces the target entry (the /etc/group fd is gone) and the
    // dup'd entry shares the source node/offset.
    let f2 = vfs.open(0, "/etc/group", O_RDONLY, 0).unwrap();
    vfs.dup2(0, fd, f2).unwrap();
    let mut c = [0u8; 8];
    let n = vfs.read(0, f2, &mut c).unwrap();
    assert_eq!(&c[..n], b"root:x:0", "dup2'd fd now names passwd at its offset");
    assert!(vfs.fd_ino(0, f2) == vfs.fd_ino(0, fd), "dup2 shares the node");

    // close then read → EBADF.
    vfs.close(0, fd).unwrap();
    assert_eq!(vfs.read(0, fd, &mut c), Err(Errno::EBadf));
    assert_eq!(vfs.close(0, fd), Err(Errno::EBadf));

    client.kill_driver(0);
    t.join().unwrap();
    let _ = fake;
}

#[test]
fn ramfs_writes_and_mutations() {
    let (fake, client, t) = boot(sample_image());
    let mut vfs = mount_root(&client);

    // Create + write + read in /tmp.
    let fd = vfs.open(0, "/tmp/f", O_CREAT | O_RDWR, 0o644).unwrap();
    vfs.write(0, fd, b"hello").unwrap();
    vfs.lseek(0, fd, 0, SEEK_SET).unwrap();
    let mut buf = [0u8; 16];
    let n = vfs.read(0, fd, &mut buf).unwrap();
    assert_eq!(&buf[..n], b"hello");
    assert_eq!(vfs.fstat(0, fd).unwrap().size, 5);

    // O_APPEND (a second fd on the same file) writes at the end regardless
    // of the offset.
    let ap = vfs.open(0, "/tmp/f", O_RDWR | O_APPEND, 0o644).unwrap();
    vfs.lseek(0, fd, 0, SEEK_SET).unwrap();
    vfs.write(0, ap, b" world").unwrap();
    assert_eq!(vfs.fstat(0, fd).unwrap().size, 11);
    vfs.lseek(0, fd, 0, SEEK_SET).unwrap();
    let n = vfs.read(0, fd, &mut buf).unwrap();
    assert_eq!(&buf[..n], b"hello world");

    // O_EXCL rejects a second create.
    assert_eq!(
        vfs.open(0, "/tmp/f", O_CREAT | O_EXCL | O_RDWR, 0o644),
        Err(Errno::EExist)
    );

    // mkdir / rmdir / unlink.
    vfs.mkdir(0, "/tmp/d", 0o755).unwrap();
    vfs.rmdir(0, "/tmp/d").unwrap();
    vfs.unlink(0, "/tmp/f").unwrap();
    assert_eq!(vfs.open(0, "/tmp/f", O_RDONLY, 0), Err(Errno::ENoent));
    assert_eq!(vfs.open(0, "/tmp/d", O_RDONLY, 0), Err(Errno::ENoent));

    // ramfs never goes stale: it works even after the device died.
    client.kill_driver(0);
    t.join().unwrap();
    let fd = vfs.open(0, "/tmp/after", O_CREAT | O_RDWR, 0o644).unwrap();
    vfs.write(0, fd, b"still here").unwrap();
    let _ = fake;
}

#[test]
fn rename_existing_file_across_mounts_returns_exdev() {
    let (fake, client, t) = boot(sample_image());
    let mut vfs = mount_root(&client);

    // Create a real file on the ramfs mount, then rename it to the aerofs mount.
    let fd = vfs.open(0, "/tmp/f", O_CREAT | O_RDWR, 0o644).unwrap();
    vfs.write(0, fd, b"hello").unwrap();
    assert_eq!(vfs.rename(0, "/tmp/f", "/moved"), Err(Errno::EXDev));
    // The source is still there after the failed rename.
    assert_eq!(vfs.open(0, "/tmp/f", O_RDONLY, 0).is_ok(), true);

    // The other direction also returns EXDev when the source exists.
    assert_eq!(vfs.rename(0, "/etc/passwd", "/tmp/passwd"), Err(Errno::EXDev));

    client.kill_driver(0);
    t.join().unwrap();
    let _ = fake;
}

#[test]
fn aerofs_is_read_only() {
    let (fake, client, t) = boot(sample_image());
    let mut vfs = mount_root(&client);

    assert_eq!(vfs.open(0, "/etc/passwd", O_WRONLY, 0), Err(Errno::ERofs));
    assert_eq!(vfs.open(0, "/etc/passwd", O_RDWR, 0), Err(Errno::ERofs));
    assert_eq!(
        vfs.open(0, "/etc/new", O_CREAT | O_WRONLY, 0o644),
        Err(Errno::ERofs)
    );
    assert_eq!(vfs.unlink(0, "/etc/passwd"), Err(Errno::ERofs));
    assert_eq!(vfs.mkdir(0, "/etc/newdir", 0o755), Err(Errno::ERofs));
    assert_eq!(vfs.rmdir(0, "/etc"), Err(Errno::ERofs));

    // access(2): W_OK on the read-only aerofs mount is EROFS (root too);
    // R_OK succeeds, and the ramfs mount grants W_OK. A missing path is
    // ENOENT before any permission rule.
    assert_eq!(vfs.access(0, "/etc/passwd", 2), Err(Errno::ERofs));
    assert_eq!(vfs.access(0, "/etc", 2), Err(Errno::ERofs));
    assert_eq!(vfs.access(0, "/etc/passwd", 4), Ok(()));
    assert_eq!(vfs.access(0, "/tmp", 6), Ok(()));
    assert_eq!(vfs.access(0, "/nope", 2), Err(Errno::ENoent));

    client.kill_driver(0);
    t.join().unwrap();
    let _ = fake;
}

#[test]
fn stale_mount_fails_eio_not_enoent() {
    let (fake, client, t) = boot(sample_image());
    let mut vfs = mount_root(&client);

    // Hold an fd open across the death.
    let fd = vfs.open(0, "/etc/passwd", O_RDONLY, 0).unwrap();
    let mut buf = [0u8; 4];
    vfs.read(0, fd, &mut buf).unwrap();

    client.kill_driver(0);

    // The mount still resolves — EIO, never ENOENT (respawn §4.2, §6).
    assert_eq!(vfs.open(0, "/etc/passwd", O_RDONLY, 0), Err(Errno::EIo));
    assert_eq!(vfs.stat(0, "/etc/passwd"), Err(Errno::EIo));
    assert_eq!(vfs.read_dir(0, "/etc"), Err(Errno::EIo));
    // The held fd fails permanently.
    assert_eq!(vfs.read(0, fd, &mut buf), Err(Errno::EIo));

    // Observability: the device mount is stale, ramfs is active.
    let m = vfs.mounts();
    assert_eq!(m[0], (String::from("/"), MountState::Stale));
    assert_eq!(m[1], (String::from("/tmp"), MountState::Active));

    // And a stale mount must not shadow a path that never existed: a
    // non-existent path on the stale device is still EIO, not ENOENT —
    // the device is down, that's the honest answer.
    assert_eq!(vfs.open(0, "/definitely/not/here", O_RDONLY, 0), Err(Errno::EIo));

    t.join().unwrap();
    let _ = fake;
}

#[test]
fn open_fd_fails_permanently_across_remount() {
    let img = sample_image();
    let (fake, client, t) = boot(img.clone());
    let mut vfs = mount_root(&client);

    let old_fd = vfs.open(0, "/etc/passwd", O_RDONLY, 0).unwrap();
    let mut buf = [0u8; 4];
    vfs.read(0, old_fd, &mut buf).unwrap();
    assert_eq!(&buf, b"root");

    client.kill_driver(0);
    t.join().unwrap();
    assert_eq!(vfs.read(0, old_fd, &mut buf), Err(Errno::EIo));

    // Respawn: a *fresh* driver serving the *same* image, re-attached.
    let (fake2, client2, t2) = boot(img);
    let new_cache = BlockCache::connect(
        KWrap(Arc::new(client2.clone())),
        0,
        0,
        AWrap(Arc::new(Mutex::new(FakeAlloc(client2.clone())))),
    )
    .unwrap();
    vfs.remount_aerofs(0, new_cache).unwrap();

    // The mount is live again; fresh opens work and see the same content.
    let new_fd = vfs.open(0, "/etc/passwd", O_RDONLY, 0).unwrap();
    let n = vfs.read(0, new_fd, &mut buf).unwrap();
    assert_eq!(&buf[..n], &PASSWD[..n]);

    // But the pre-death fd fails permanently — it must never silently
    // reconnect to the replacement (respawn §6).
    assert_eq!(vfs.read(0, old_fd, &mut buf), Err(Errno::EIo));
    assert_eq!(vfs.lseek(0, old_fd, 0, SEEK_SET), Err(Errno::EIo));

    // ramfs is untouched by the respawn.
    let fd = vfs.open(0, "/tmp/x", O_CREAT | O_RDWR, 0o644).unwrap();
    vfs.write(0, fd, b"ok").unwrap();

    client2.kill_driver(0);
    t2.join().unwrap();
    let _ = (fake, fake2);
}

#[test]
fn remount_revalidation_rejects_different_device() {
    let img = sample_image();
    let (fake, client, t) = boot(img);
    let mut vfs = mount_root(&client);
    client.kill_driver(0);
    t.join().unwrap();

    // A replacement driver behind the same name serves a *different* image.
    let (_fake2, client2, t2) = boot(other_image());
    let new_cache = BlockCache::connect(
        KWrap(Arc::new(client2.clone())),
        0,
        0,
        AWrap(Arc::new(Mutex::new(FakeAlloc(client2.clone())))),
    )
    .unwrap();
    assert_eq!(
        vfs.remount_aerofs(0, new_cache),
        Err(Errno::EIo),
        "superblock identity mismatch must fail the attach"
    );
    // The mount stays stale; nothing resolves.
    assert_eq!(vfs.open(0, "/etc/passwd", O_RDONLY, 0), Err(Errno::EIo));
    assert_eq!(vfs.open(0, "/etc/passwd", O_RDONLY, 0), Err(Errno::EIo));
    let m = vfs.mounts();
    assert_eq!(m[0].1, MountState::Stale);

    client2.kill_driver(0);
    t2.join().unwrap();
    let _ = fake;
}

#[test]
fn permission_checks_gate_open() {
    let (fake, client, t) = boot(perms_image());
    let mut vfs = mount_root(&client);

    // Task 0 is root: reads even a 0o600 file.
    let fd = vfs.open(0, "/etc/secret", O_RDONLY, 0).unwrap();
    let mut buf = [0u8; 16];
    let n = vfs.read(0, fd, &mut buf).unwrap();
    assert_eq!(&buf[..n], b"top secret");

    // An unprivileged task cannot.
    let t1 = vfs.add_task().unwrap();
    vfs.set_cred(t1, 1000, 1000).unwrap();    assert_eq!(vfs.open(t1, "/etc/secret", O_RDONLY, 0), Err(Errno::EAcces));

    // World-readable files work for anyone.
    let fd = vfs.open(t1, "/etc/readme", O_RDONLY, 0).unwrap();
    let mut buf = [0u8; 8];
    let n = vfs.read(t1, fd, &mut buf).unwrap();
    assert_eq!(&buf[..n], b"public");

    client.kill_driver(0);
    t.join().unwrap();
    let _ = fake;
}

#[test]
fn relative_paths_and_cwd() {
    let (fake, client, t) = boot(sample_image());
    let mut vfs = mount_root(&client);

    // Default cwd is /.
    let fd = vfs.open(0, "etc/passwd", O_RDONLY, 0).unwrap();
    let mut buf = [0u8; 8];
    let n = vfs.read(0, fd, &mut buf).unwrap();
    assert_eq!(&buf[..n], b"root:x:0");

    vfs.set_cwd(0, "/etc").unwrap();
    let fd = vfs.open(0, "passwd", O_RDONLY, 0).unwrap();
    let mut buf = [0u8; 8];
    let n = vfs.read(0, fd, &mut buf).unwrap();
    assert_eq!(&buf[..n], b"root:x:0");
    // ".." climbs out of the cwd.
    let fd = vfs.open(0, "../etc/group", O_RDONLY, 0).unwrap();
    let n = vfs.read(0, fd, &mut buf).unwrap();
    assert_eq!(&buf[..n], b"root:x:0");

    // set_cwd validates the target.
    assert_eq!(vfs.set_cwd(0, "/nope"), Err(Errno::ENoent));
    assert_eq!(vfs.set_cwd(0, "/etc/passwd"), Err(Errno::ENotdir));

    client.kill_driver(0);
    t.join().unwrap();
    let _ = fake;
}

#[test]
fn block_cache_is_used_under_the_vfs() {
    let (fake, client, t) = boot(sample_image());
    let mut vfs = mount_root(&client);

    let before = fake.driver_requests();
    // The mount already read the superblock; a fresh read of a small file
    // should reach the driver for its data block.
    let fd = vfs.open(0, "/etc/group", O_RDONLY, 0).unwrap();
    let mut buf = [0u8; 16];
    let n = vfs.read(0, fd, &mut buf).unwrap();
    assert_eq!(&buf[..n], b"root:x:0:\n");
    assert!(fake.driver_requests() > before, "the read must reach the driver");

    client.kill_driver(0);
    t.join().unwrap();
}

/// A write's metadata cost is per OPERATION, not per block: eight fresh
/// blocks still buy one inode update, one flush, and one pass over the
/// allocation map. Before the flush moved to the operation's end,
/// `store_alloc_map` flushed on every allocation, so this 4 KiB write spent
/// nine flushes — eight of them pure bookkeeping. Before the map reservation,
/// it also read and rewrote the bitmap once per block.
#[test]
fn one_write_issues_one_flush_however_many_blocks_it_allocates() {
    // The writable tenant store, so the mount is v2 and every write here is
    // a real allocation path rather than a read-only refusal.
    let (_fake, client, t) = boot_writable(vec![0u8; V2_STORE_BYTES]);
    let flushes = Arc::new(AtomicU64::new(0));
    let rw = Arc::new(std::sync::Mutex::new(Vec::new()));
    let cache = BlockCache::connect(
        KWrap(Arc::new(FlushCounter {
            inner: client.clone(),
            flushes: flushes.clone(),
            rw: rw.clone(),
        })),
        0,
        0,
        AWrap(Arc::new(Mutex::new(FakeAlloc(client.clone())))),
    )
    .unwrap();
    let mut vfs: Vfs<FlushCounter, FakeAlloc> = Vfs::new();
    assert!(vfs.mount_aerofs_or_format("/", cache).unwrap());
    vfs.mount_ramfs("/tmp").unwrap();

    // Where the allocation map lives, from the store's own superblock: the
    // write's map traffic is the RD_READ/RD_WRITE set whose LBA is in here.
    let sb = aerosls_vfs::aerofs::parse_superblock(&client.storage_bytes()[..512])
        .expect("the formatted store has a v2 superblock");
    let map = sb.alloc_start as u64..(sb.alloc_start + sb.alloc_blocks) as u64;
    let map_io = |from: usize| -> (usize, usize) {
        let events = rw.lock().unwrap();
        let mut reads = 0usize;
        let mut writes = 0usize;
        for &(write, lba) in &events[from..] {
            if map.contains(&lba) {
                if write {
                    writes += 1;
                } else {
                    reads += 1;
                }
            }
        }
        (reads, writes)
    };
    let map_blocks = sb.alloc_blocks as usize;

    let fd = vfs.open(0, "/batchy", O_CREAT | O_RDWR, 0o644).unwrap();
    let buf = [0x5au8; 4096];

    let before = flushes.load(Ordering::SeqCst);
    let events = rw.lock().unwrap().len();
    assert_eq!(vfs.write(0, fd, &buf).unwrap(), buf.len());
    assert_eq!(
        flushes.load(Ordering::SeqCst) - before,
        1,
        "the first 4 KiB write allocates eight blocks and must still flush once"
    );
    let (reads, writes) = map_io(events);
    assert_eq!(
        writes, map_blocks,
        "the first write rewrites the allocation map once, not once per block"
    );
    assert!(
        reads <= map_blocks,
        "the first write reads the allocation map once, not once per block ({reads} reads)"
    );

    // A second 4 KiB write at the end allocates eight MORE blocks.
    let before = flushes.load(Ordering::SeqCst);
    let events = rw.lock().unwrap().len();
    assert_eq!(vfs.write(0, fd, &buf).unwrap(), buf.len());
    assert_eq!(
        flushes.load(Ordering::SeqCst) - before,
        1,
        "the second 4 KiB write allocates eight more blocks and flushes once"
    );
    let (reads, writes) = map_io(events);
    assert_eq!(writes, map_blocks, "the second write rewrites the map once");
    assert!(reads <= map_blocks, "the second write reads the map once");

    // Overwriting blocks that are already allocated is one flush too, and
    // allocates nothing — so it touches no allocation map at all.
    assert_eq!(vfs.lseek(0, fd, 0, SEEK_SET).unwrap(), 0);
    let before = flushes.load(Ordering::SeqCst);
    let events = rw.lock().unwrap().len();
    assert_eq!(vfs.write(0, fd, &buf).unwrap(), buf.len());
    assert_eq!(flushes.load(Ordering::SeqCst) - before, 1);
    assert_eq!(
        map_io(events),
        (0, 0),
        "an overwrite allocates nothing and must not touch the map"
    );

    // The bytes are there: the batching is bookkeeping only.
    assert_eq!(vfs.lseek(0, fd, 0, SEEK_SET).unwrap(), 0);
    let mut got = [0u8; 64];
    assert_eq!(vfs.read(0, fd, &mut got).unwrap(), got.len());
    assert_eq!(got, [0x5au8; 64]);

    client.kill_driver(0);
    t.join().unwrap();
}

#[test]
fn mount_table_rejects_duplicates_and_longest_prefix_wins() {
    let (fake, client, t) = boot(sample_image());
    let cache = BlockCache::connect(
        KWrap(Arc::new(client.clone())),
        0,
        0,
        AWrap(Arc::new(Mutex::new(FakeAlloc(client.clone())))),
    )
    .unwrap();
    let mut vfs = Vfs::new();
    vfs.mount_aerofs("/", cache).unwrap();
    let cache2 = BlockCache::connect(
        KWrap(Arc::new(client.clone())),
        0,
        0,
        AWrap(Arc::new(Mutex::new(FakeAlloc(client.clone())))),
    )
    .unwrap();
    assert_eq!(vfs.mount_aerofs("/", cache2), Err(Errno::EExist));

    // /tmp goes to ramfs; a sibling /tmpx path does NOT match /tmp.
    vfs.mount_ramfs("/tmp").unwrap();
    let fd = vfs.open(0, "/tmp/a", O_CREAT | O_RDWR, 0o644).unwrap();
    vfs.write(0, fd, b"tmpfs").unwrap();
    // /tmpx isn't mounted → resolves to / → ENoent (aerofs has no tmpx).
    assert_eq!(vfs.open(0, "/tmpx", O_RDONLY, 0), Err(Errno::ENoent));

    client.kill_driver(0);
    t.join().unwrap();
    let _ = fake;
}

#[test]
fn mount_state_derived_from_device() {
    let (fake, client, t) = boot(sample_image());
    let mut vfs = mount_root(&client);
    assert_eq!(vfs.mounts()[0].1, MountState::Active);
    // A live device but no op yet: still Active (state is checked lazily).
    assert_eq!(vfs.mounts()[0].1, MountState::Active);
    client.kill_driver(0);
    // Force the close event to be observed (the sidecar event loop's job in
    // the real system; here the first op surfaces it).
    let _ = vfs.open(0, "/etc/passwd", O_RDONLY, 0);
    assert_eq!(vfs.mounts()[0].1, MountState::Stale);
    assert_eq!(vfs.mounts()[1].1, MountState::Active);
    t.join().unwrap();
    let _ = fake;
}

// ── P1b part 1: aerofs-lite v2, the writable format, end to end ─────────────
//
// These run the whole real chain — VFS → block cache → wire → ramdisk driver
// → storage — with the WRITABLE driver (the manifest a tenant environment's
// ramdisk gets). What they add to the tests above is the version rule and the
// format's ceiling: an empty store formats v2 and mounts writable, a v1 image
// is mounted as-is and stays read-only, and a file LARGER than v1's
// 71,168-byte ceiling survives a reboot — where "reboot" is the store's own
// bytes re-booted as a fresh kernel, a fresh driver and a fresh mount.

/// The first-cut tenant store: 1 MiB (what `RD_STORAGE_FRAMES` 256 is).
const V2_STORE_BYTES: usize = 1024 * 1024;
/// Past v1's ceiling of 71,168 bytes, so the write proves the format moved.
const BIG_FILE: usize = 71_200;

/// Boot a driver whose storage cap is WRITABLE, over `storage`.
fn boot_writable(storage: Vec<u8>) -> (FakeKernel, FakeClient, JoinHandle<()>) {
    let (fake, client) = FakeKernel::new_writable(storage, 1);
    let (base, len) = fake.storage_info();
    let dev = Device {
        storage_slot: DRIVER_STORAGE,
        storage_base: base,
        storage_len: len,
        storage_writable: true,
    };
    let mut eps = EndpointSet::new(DRIVER_CONSOLE);
    for h in fake.initial_chan_caps() {
        eps.adopt(h);
    }
    let driver_fake = fake.clone();
    let t = std::thread::spawn(move || {
        let _ = server::run(&driver_fake, &mut eps, &dev);
    });
    (fake, client, t)
}

/// A VFS whose `/` is mounted through `mount_aerofs_or_format` — the tenant
/// environment's boot path — and `/tmp` ramfs. Returns whether the store was
/// formatted (i.e. it was empty).
fn mount_root_or_format(client: &FakeClient) -> (Vfs<FakeClient, FakeAlloc>, bool) {
    let cache = BlockCache::connect(
        KWrap(Arc::new(client.clone())),
        0,
        0,
        AWrap(Arc::new(Mutex::new(FakeAlloc(client.clone())))),
    )
    .unwrap();
    let mut vfs = Vfs::new();
    let formatted = vfs.mount_aerofs_or_format("/", cache).unwrap();
    vfs.mount_ramfs("/tmp").unwrap();
    (vfs, formatted)
}

/// Write `data` to `path` through the VFS (O_CREAT|O_RDWR), returning the fd.
fn write_file(vfs: &mut Vfs<FakeClient, FakeAlloc>, path: &str, data: &[u8]) -> u32 {
    let fd = vfs.open(0, path, O_CREAT | O_RDWR, 0o644).unwrap();
    assert_eq!(vfs.write(0, fd, data).unwrap(), data.len(), "the write is whole");
    fd
}

/// Read a whole file through the VFS, asserting it has exactly `want.len()`
/// bytes.
fn read_file(vfs: &mut Vfs<FakeClient, FakeAlloc>, path: &str, want: &[u8]) -> Vec<u8> {
    let fd = vfs.open(0, path, O_RDONLY, 0).unwrap();
    let mut got = vec![0u8; want.len()];
    let mut off = 0usize;
    while off < got.len() {
        let n = vfs.read(0, fd, &mut got[off..]).unwrap();
        assert!(n > 0, "no premature EOF at {off}");
        off += n;
    }
    let mut extra = [0u8; 1];
    assert_eq!(vfs.read(0, fd, &mut extra).unwrap(), 0, "no bytes past the size");
    vfs.close(0, fd).unwrap();
    got
}

#[test]
fn v2_empty_store_formats_writable() {
    let (_fake, client, t) = boot_writable(vec![0u8; V2_STORE_BYTES]);
    let (mut vfs, formatted) = mount_root_or_format(&client);
    assert!(formatted, "an all-zero store has no superblock and is formatted");
    assert_eq!(vfs.mounts()[0].1, MountState::Active);

    // A file past v1's 71,168-byte ceiling, patterned so a shifted byte
    // cannot pass as an equal one.
    let big: Vec<u8> = (0..BIG_FILE).map(|i| (i % 251) as u8).collect();
    let fd = write_file(&mut vfs, "/big.bin", &big);
    vfs.close(0, fd).unwrap();
    let small = b"the small one\n";
    let fd = write_file(&mut vfs, "/small.txt", small);
    vfs.close(0, fd).unwrap();

    assert_eq!(read_file(&mut vfs, "/big.bin", &big), big);
    assert_eq!(read_file(&mut vfs, "/small.txt", small), small);
    assert_eq!(vfs.stat(0, "/big.bin").unwrap().size, BIG_FILE as u64);

    // The store now holds a v2 image — the writer's half of the version rule.
    let bytes = client.storage_bytes();
    assert_eq!(&bytes[..4], b"AFSL");
    assert_eq!(
        u32::from_le_bytes([bytes[4], bytes[5], bytes[6], bytes[7]]),
        2,
        "the format wrote v2"
    );

    client.kill_driver(0);
    t.join().unwrap();
}

#[test]
fn misaligned_whole_line_writes_read_back_exactly() {
    // The live probe's shape: `seq` writes whole 20-byte lines in batches
    // capped at 4 KiB, so successive writes start mid-block. 4,445 lines is
    // 88,900 bytes.
    let (_fake, client, t) = boot_writable(vec![0u8; V2_STORE_BYTES]);
    let (mut vfs, _) = mount_root_or_format(&client);
    let fd = vfs.open(0, "/liveish", O_CREAT | O_RDWR, 0o644).unwrap();
    let mut data = Vec::new();
    for i in 0..4445u64 {
        data.extend_from_slice(format!("{:019}\n", 1_000_000_000_000_000_000u64 + i).as_bytes());
    }
    assert_eq!(data.len(), 88_900);
    for chunk in data.chunks(4080) {
        assert_eq!(vfs.write(0, fd, chunk).unwrap(), chunk.len());
    }
    vfs.lseek(0, fd, 0, SEEK_SET).unwrap();
    let mut got = vec![0u8; data.len()];
    let mut off = 0usize;
    while off < got.len() {
        let n = vfs.read(0, fd, &mut got[off..]).unwrap();
        assert!(n > 0, "premature EOF at {off}");
        off += n;
    }
    assert_eq!(got, data);
    client.kill_driver(0);
    t.join().unwrap();
}

#[test]
fn a_sequential_read_fetches_runs_not_blocks() {
    // wc's shape: a 16-byte buffer, so the VFS sees one block per call. A
    // sequential file must still be fetched in runs — one RD_READ per eight
    // contiguous blocks — and its indirect block must be read once, not once
    // per data block.
    let (_fake, client, t) = boot_writable(vec![0u8; V2_STORE_BYTES]);
    let rw = Arc::new(std::sync::Mutex::new(Vec::new()));
    let cache = BlockCache::connect(
        KWrap(Arc::new(FlushCounter {
            inner: client.clone(),
            flushes: Arc::new(AtomicU64::new(0)),
            rw: rw.clone(),
        })),
        0,
        0,
        AWrap(Arc::new(Mutex::new(FakeAlloc(client.clone())))),
    )
    .unwrap();
    let mut vfs: Vfs<FlushCounter, FakeAlloc> = Vfs::new();
    assert!(vfs.mount_aerofs_or_format("/", cache).unwrap());
    vfs.mount_ramfs("/tmp").unwrap();

    // 80 blocks: ten direct, then the rest through one indirect block.
    let data: Vec<u8> = (0..40_960).map(|i| (i % 251) as u8).collect();
    let fd = vfs.open(0, "/runs", O_CREAT | O_RDWR, 0o644).unwrap();
    for chunk in data.chunks(4096) {
        assert_eq!(vfs.write(0, fd, chunk).unwrap(), chunk.len());
    }
    rw.lock().unwrap().clear();
    vfs.lseek(0, fd, 0, SEEK_SET).unwrap();

    let mut got = Vec::with_capacity(data.len());
    let mut buf = [0u8; 16];
    loop {
        let n = vfs.read(0, fd, &mut buf).unwrap();
        if n == 0 {
            break;
        }
        got.extend_from_slice(&buf[..n]);
    }
    assert_eq!(got, data, "the run reads return the file byte-for-byte");

    let reads = rw.lock().unwrap().iter().filter(|(w, _)| !w).count();
    // 80 data blocks in runs of at most eight is 11 requests (the direct/
    // indirect boundary splits one run), plus at most the indirect block
    // itself once. A per-block path would issue ~80 data reads and ~80
    // indirect reads.
    assert!(
        (10..=12).contains(&reads),
        "the read fetched runs, not blocks ({reads} RD_READs)"
    );

    client.kill_driver(0);
    t.join().unwrap();
}

#[test]
fn v2_large_file_survives_a_reboot() {
    // Power-on #1: format, then write both files.
    let (_fake, client, t) = boot_writable(vec![0u8; V2_STORE_BYTES]);
    let (mut vfs, formatted) = mount_root_or_format(&client);
    assert!(formatted);
    let big: Vec<u8> = (0..BIG_FILE).map(|i| (i % 251) as u8).collect();
    let small = b"the small one\n";
    let fd = write_file(&mut vfs, "/big.bin", &big);
    vfs.close(0, fd).unwrap();
    let fd = write_file(&mut vfs, "/small.txt", small);
    vfs.close(0, fd).unwrap();
    client.kill_driver(0);
    t.join().unwrap();
    let store = client.storage_bytes();

    // Power-on #2: a fresh kernel and driver over the same bytes.
    let (_fake2, client2, t2) = boot_writable(store);
    let (mut vfs2, formatted2) = mount_root_or_format(&client2);
    assert!(!formatted2, "a valid v2 superblock is mounted, not re-formatted");
    assert_eq!(read_file(&mut vfs2, "/big.bin", &big), big, "byte-identical after the reboot");
    assert_eq!(read_file(&mut vfs2, "/small.txt", small), small);

    // The store is still writable after the remount: a third file lands and
    // reads back, so nothing about mounting froze the allocation state.
    let fd = write_file(&mut vfs2, "/after.txt", b"after the reboot\n");
    vfs2.close(0, fd).unwrap();
    assert_eq!(read_file(&mut vfs2, "/after.txt", b"after the reboot\n"), b"after the reboot\n");

    client2.kill_driver(0);
    t2.join().unwrap();
}

#[test]
fn v2_allocator_frees_and_refuses_clearly() {
    let (_fake, client, t) = boot_writable(vec![0u8; V2_STORE_BYTES]);
    let (mut vfs, formatted) = mount_root_or_format(&client);
    assert!(formatted);

    // Directories and unlink exist on the writable format.
    vfs.mkdir(0, "/d", 0o755).unwrap();
    let fd = write_file(&mut vfs, "/d/f", b"payload\n");
    vfs.close(0, fd).unwrap();
    assert_eq!(vfs.rmdir(0, "/d"), Err(Errno::ENotempty), "a non-empty dir is refused");
    vfs.unlink(0, "/d/f").unwrap();
    vfs.rmdir(0, "/d").unwrap();
    assert_eq!(vfs.open(0, "/d/f", O_RDONLY, 0), Err(Errno::ENoent));

    // Past the FORMAT's per-file ceiling is EFBIG — the format, not the
    // store, is what bounds a file. (These run before the ENOSPC arm below:
    // a refused write allocates nothing.)
    assert!(200 * 1024 > 136_192);
    let fd = vfs.open(0, "/efbig", O_CREAT | O_RDWR, 0o644).unwrap();
    assert_eq!(vfs.write(0, fd, &vec![0u8; 200 * 1024]), Err(Errno::EFbig));
    assert_eq!(vfs.lseek(0, fd, 140_000, SEEK_SET).unwrap(), 140_000);
    assert_eq!(vfs.write(0, fd, b"x"), Err(Errno::EFbig), "an offset past the ceiling too");
    vfs.close(0, fd).unwrap();

    // A 120 KiB file can be written, deleted and written again: the blocks
    // an unlink freed are reusable, so the second write does not run out.
    let chunk = vec![0x5A; 120 * 1024];
    let fd = write_file(&mut vfs, "/churn", &chunk);
    vfs.close(0, fd).unwrap();
    vfs.unlink(0, "/churn").unwrap();
    let fd = write_file(&mut vfs, "/churn2", &chunk);
    vfs.close(0, fd).unwrap();
    assert_eq!(read_file(&mut vfs, "/churn2", &chunk), chunk);

    // Filling the store fails ENOSPC, never a silent short write. The format
    // caps a single file at 136,192 B, so filling a 1 MiB store takes several
    // of them: eight 130 KB files is more than the store's block count.
    let fill = vec![0xA5; 130_000];
    let mut full = false;
    for i in 0..10 {
        let name = format!("/fill{i}");
        let fd = vfs.open(0, &name, O_CREAT | O_RDWR, 0o644).unwrap();
        match vfs.write(0, fd, &fill) {
            Ok(n) => assert_eq!(n, fill.len()),
            Err(e) => {
                assert_eq!(e, Errno::ENospc, "the store is full, and says so");
                assert!(i > 0, "not the first file");
                full = true;
                vfs.close(0, fd).unwrap();
                break;
            }
        }
        vfs.close(0, fd).unwrap();
    }
    assert!(full, "ten 130 KB files exceed a 1 MiB store, so one write must refuse");

    client.kill_driver(0);
    t.join().unwrap();
}

#[test]
fn v1_image_mounts_read_only_through_the_formatting_mount() {
    // The SYSTEM ramdisk path: a store holding a valid v1 image is mounted
    // as-is, read-only. It must not be re-formatted — that would turn every
    // existing image (the system rootfs included) into a v2 store.
    let (_fake, client, t) = boot(sample_image());
    let (mut vfs, formatted) = mount_root_or_format(&client);
    assert!(!formatted, "a valid v1 superblock means no format");
    let mut buf = [0u8; 8];
    let fd = vfs.open(0, "/etc/passwd", O_RDONLY, 0).unwrap();
    let n = vfs.read(0, fd, &mut buf).unwrap();
    assert_eq!(&buf[..n], b"root:x:0");
    vfs.close(0, fd).unwrap();
    // Every mutating entry point answers ERofs — the read half of the rule.
    assert_eq!(vfs.open(0, "/etc/new", O_CREAT | O_WRONLY, 0o644), Err(Errno::ERofs));
    assert_eq!(vfs.open(0, "/etc/passwd", O_WRONLY, 0), Err(Errno::ERofs));
    assert_eq!(vfs.mkdir(0, "/newdir", 0o755), Err(Errno::ERofs));
    assert_eq!(vfs.unlink(0, "/etc/passwd"), Err(Errno::ERofs));
    assert_eq!(vfs.rmdir(0, "/etc"), Err(Errno::ERofs));
    // And the image on the device is untouched: still v1, still the same
    // bytes the builder wrote for it.
    let bytes = client.storage_bytes();
    assert_eq!(u32::from_le_bytes([bytes[4], bytes[5], bytes[6], bytes[7]]), 1);
    client.kill_driver(0);
    t.join().unwrap();
}

#[test]
fn ramfs_chmod_and_hard_link_semantics() {
    let (fake, client, t) = boot(sample_image());
    let mut vfs = mount_root(&client);

    let fd = vfs.open(0, "/tmp/a", O_CREAT | O_WRONLY, 0o644).unwrap();
    vfs.write(0, fd, b"one\n").unwrap();
    vfs.close(0, fd).unwrap();

    // chmod changes only the permission bits and reports through stat.
    vfs.chmod(0, "/tmp/a", 0o755).unwrap();
    let st = vfs.stat(0, "/tmp/a").unwrap();
    assert_eq!(st.mode & 0o7777, 0o755);
    assert_eq!(st.ty, FileType::File);

    // A hard link shares the inode: chmod through one name is visible
    // through the other, and unlinking one name keeps the data alive.
    vfs.link(0, "/tmp/a", "/tmp/b").unwrap();
    assert_eq!(vfs.link(0, "/tmp/a", "/tmp/b"), Err(Errno::EExist));
    vfs.chmod(0, "/tmp/b", 0o600).unwrap();
    assert_eq!(vfs.stat(0, "/tmp/a").unwrap().mode & 0o7777, 0o600);
    vfs.unlink(0, "/tmp/a").unwrap();
    let fd = vfs.open(0, "/tmp/b", O_RDONLY, 0).unwrap();
    let mut buf = [0u8; 8];
    let n = vfs.read(0, fd, &mut buf).unwrap();
    assert_eq!(&buf[..n], b"one\n");
    vfs.close(0, fd).unwrap();

    // Cross-mount links are EXDEV, directory links are refused, and the
    // read-only aerofs root refuses chmod with ERofs.
    assert_eq!(vfs.link(0, "/tmp/b", "/x"), Err(Errno::EXDev));
    vfs.mkdir(0, "/tmp/d", 0o755).unwrap();
    assert_eq!(vfs.link(0, "/tmp/d", "/tmp/d2"), Err(Errno::EAcces));
    assert_eq!(vfs.chmod(0, "/etc/passwd", 0o600), Err(Errno::ERofs));

    client.kill_driver(0);
    t.join().unwrap();
    let _ = fake;
}
