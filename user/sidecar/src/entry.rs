//! The sidecar entry point over the real kernel ABI (cargo feature
//! `target`). Bootstrap per Phase 2 §6.2:
//!
//! 1. crt0 hands us the BootInfo pointer (a0/rdi).
//! 2. Parse the BIB; resolve budget/console/ramdisk caps by name.
//! 3. Init the heap over the budget region; bind `BudgetAlloc` to the
//!    budget cap for request buffers.
//! 4. `boot()`: connect the block cache to the ramdisk channel, mount
//!    `/`, `/dev`, `/tmp`, install the applet registry, spawn init (the
//!    boot script runner — it executes `/etc/init.rc`) with console stdio.
//! 5. Run the scheduler; when it quiesces, park on the console channel
//!    (the event loop — typed input arrives there as messages; the ChanDev
//!    adapter that feeds the in-memory console is future work, so v1 just
//!    waits).
//!
//! Like the ramdisk driver's entry, this is forward-declared: it compiles
//! against the not-yet-existing kernel (`k_chan_*` externs in
//! `aerosls_proto::kabi`); the rootfs image (with `/etc/init.rc` and the
//! applet script files) is the image-build's business.

use crate::allocator::BudgetAlloc;
use crate::boot::{boot, BootCaps};
use crate::heap::Bump;
use aerosls_proto::bootinfo::BootInfo;
use aerosls_proto::kabi::{CAP_CHAN, CAP_CHAN_W, CAP_TYPE_DEV, Kernel, RealKernel, TIMEOUT_NONE};

extern "C" {
    fn k_chan_send(chan: u32, tag: u32, flags: u16, payload: *const u8,
                   payload_len: u32, caps: *const core::ffi::c_void,
                   n_caps: u32, timeout_ns: u64) -> i32;
    fn k_chan_recv(chan: u32, buf: *mut u8, buf_len: u32,
                   slots: *mut core::ffi::c_void, n_slots: u32,
                   out: *mut core::ffi::c_void) -> i32;
    fn k_chan_wait(chans: *const u32, n: u32, timeout_ns: u64,
                   out: *mut core::ffi::c_void) -> i32;
    fn k_yield();
}

/// Mirror of the kernel's SLSChanWaitOut: which channel woke + the head's
/// kind. Only the error code matters here (recv does the real work).
#[repr(C)]
struct WaitOut {
    idx: u32,
    kind: u16,
    pad: u16,
}

/// Result of the NET_INFO handshake, stored here so the linker cannot
/// eliminate the function call (the write is to a `#[used]` static).
#[used]
static mut NET_INFO_RESULT: u32 = 0;

/// Direct serial print for applets that need output immune to the
/// event-loop drain (gate lines of irqtest): sends straight to the kernel
/// via serial_write_raw, whose explicit NUL bound makes the 165 strlen
/// exact. # Safety: caller passes a valid pointer; bytes are copied out
/// before the syscall.
#[no_mangle]
pub unsafe extern "C" fn posix_serial_print(data: *const u8, len: u32) {
    if data.is_null() {
        return;
    }
    let s = core::slice::from_raw_parts(data, len as usize);
    serial_write_raw(s);
}

/// Network channel slot numbers, exported for fork children (nettest applet)
/// that can't access the BIB.
#[used]
pub static mut NET_W_SLOT: u32 = 0xFF;
#[used]
pub static mut NET_R_SLOT: u32 = 0xFF;

/// NET_INFO handshake — called unconditionally from `rust_entry` via a
/// `#[no_mangle]` symbol so the compiler cannot prove it dead and
/// eliminate it.  Pass 0xFF for either handle to skip.
///
/// Uses a timeout + retry loop to avoid hanging if the network sidecar
/// hasn't adopted the POSIX channel yet.
#[no_mangle]
pub extern "C" fn posix_net_info_handshake(net_w: u32, net_r: u32) -> u32 {
    if net_w == 0xFF || net_r == 0xFF {
        return 0;
    }
    // 1. Build NET_INFO payload (NetFrame: 16-byte header)
    //    magic[8] = "AEROSNT\x01", version=1, ty=NET_INFO=1, flags=0, pad=0
    let mut payload = [0u8; 16];
    payload[0..8].copy_from_slice(b"AEROSNT\x01");
    payload[8..10].copy_from_slice(&[1, 0]); // version=1
    payload[10..12].copy_from_slice(&[1, 0]); // ty=NET_INFO=1
    payload[12..16].fill(0); // flags=0, pad=0

    // Retry loop: send NET_INFO, recv reply with 200ms timeout.
    // The network sidecar may not have adopted the POSIX channel yet
    // when we first send, so we retry up to 10 times (2s total).
    const NET_INFO_TIMEOUT_NS: u64 = 200_000_000; // 200ms
    const MAX_RETRIES: u32 = 10;

    // ── IMPORTANT: send NET_INFO exactly ONCE ───────────────────────────
    // The network server replies to every NET_INFO it receives.  If we
    // re-sent on each retry (old behavior), the queue would accumulate
    // stale tag=1 replies; NetClient now starts at tag 2, reserving 1
    // for this handshake, so a late reply is skipped by the matcher
    // instead of being consumed as socket()'s reply.
    // So: send once, and only retry the RECV (the server processes the
    // single queued message as soon as it adopts our channel).
    let send_rc = unsafe {
        k_chan_send(
            net_w,              // CHAN_W slot
            1,                  // tag=1
            0,                  // flags
            payload.as_ptr(),
            16,                 // payload_len
            core::ptr::null(),  // no caps
            0,                  // n_caps=0
            NET_INFO_TIMEOUT_NS, // timeout_ns (non-zero = finite deadline)
        )
    };
    if send_rc != 0 {
        klog(b"[POSIX] NETBOOT FAILED: NET_INFO send rc=", send_rc as u32, b"\n");
        return 0;
    }

    // 2. Recv reply on chan_r — retried (with yield) until it arrives.
    //    The recv is non-blocking; the server may not have adopted our
    //    channel yet, so poll until the single reply lands.
    let mut buf = [0u8; 256];
    #[repr(C)]
    struct RecvOut {
        kind: u16,
        flags: u16,
        tag: u32,
        len: u32,
        n_caps: u16,
        needed: u16,
    }
    let mut out = RecvOut { kind: 0, flags: 0, tag: 0, len: 0, n_caps: 0, needed: 0 };
    let mut wo = WaitOut { idx: 0, kind: 0, pad: 0 };
    for _attempt in 0..MAX_RETRIES {
        out = RecvOut { kind: 0, flags: 0, tag: 0, len: 0, n_caps: 0, needed: 0 };
        let recv_rc = unsafe {
            k_chan_recv(
                net_r,                    // CHAN_R slot
                buf.as_mut_ptr(),
                buf.len() as u32,
                core::ptr::null_mut(),    // no slot caps
                0,                        // n_slots=0
                &mut out as *mut RecvOut as *mut core::ffi::c_void,
            )
        };
        if recv_rc == 0 {
            unsafe { crate::applets::NETBOOT_OK = 1; }
            return 1;
        }
        // Recv failed or timed out — the server hasn't replied yet.  Park
        // on the net channel with a finite deadline instead of spinning
        // k_yield: once this sidecar is the only runnable process (init is
        // parked in its supervisor loop, the drivers in theirs), k_yield
        // returns INSTANTLY and the retry loop would give the network
        // server's 200ms discovery poll zero wall time — NETBOOT FAILED
        // every boot. A deadline park wakes at the deadline via the timer
        // ISR (or early when the reply lands), so the server's poll +
        // adopt + reply happens inside the retry window.
        wo = WaitOut { idx: 0, kind: 0, pad: 0 };
        let net_r_handle = net_r;
        let _ = unsafe {
            k_chan_wait(
                &net_r_handle as *const u32,
                1,
                NET_INFO_TIMEOUT_NS,
                &mut wo as *mut WaitOut as *mut core::ffi::c_void,
            )
        };
    }
    klog(b"[POSIX] NETBOOT FAILED: no NET_INFO reply after ", MAX_RETRIES, b" recv retries\n");
    0
}

/* The crt0 (crt0.S) is assembled by rustc's LLVM integrated assembler
 * through global_asm — no external cross-GCC — and linked at address 0 by
 * posix.ld (ENTRY(_start)). It saves rdi (the BIB pointer) and switches
 * to the sidecar's own boot stack before calling rust_entry. */
#[cfg(all(feature = "target", target_arch = "x86_64", target_os = "none"))]
core::arch::global_asm!(include_str!("crt0.S"), options(att_syntax));

/// Reserved heap over the budget region (single-threaded sidecar; access is
/// confined to `rust_entry`).
static mut HEAP: Bump = Bump::new();

/* Global allocator: bump over the budget region. The heap is
 * initialized in rust_entry (after the BIB is parsed). Until then,
 * alloc returns null (no heap allocs happen before init). */
#[cfg(all(feature = "target", target_os = "none"))]
struct HeapAlloc;

#[cfg(all(feature = "target", target_os = "none"))]
unsafe impl core::alloc::GlobalAlloc for HeapAlloc {
    #[allow(static_mut_refs)]
    unsafe fn alloc(&self, layout: core::alloc::Layout) -> *mut u8 {
        match unsafe { HEAP.alloc(layout.size(), layout.align()) } {
            Some(addr) => addr as *mut u8,
            None => core::ptr::null_mut(),
        }
    }
    unsafe fn dealloc(&self, _ptr: *mut u8, _layout: core::alloc::Layout) {
        // bump allocator: no dealloc
    }
}

#[cfg(all(feature = "target", target_os = "none"))]
#[global_allocator]
static GLOBAL_ALLOC: HeapAlloc = HeapAlloc;

/* Panic handler: write to kernel serial log (SYS_SLS_SERIAL_WRITE = 165). */
#[cfg(all(feature = "target", target_os = "none"))]
struct PanicBuf { buf: [u8; 256], pos: usize }

#[cfg(all(feature = "target", target_os = "none"))]
impl core::fmt::Write for PanicBuf {
    fn write_str(&mut self, s: &str) -> core::fmt::Result {
        let room = &mut self.buf[self.pos..];
        let n = s.len().min(room.len());
        room[..n].copy_from_slice(&s.as_bytes()[..n]);
        self.pos += n;
        Ok(())
    }
}

#[cfg(all(feature = "target", target_os = "none"))]
#[panic_handler]
fn panic(info: &core::panic::PanicInfo) -> ! {
    use core::fmt::Write as _;
    let mut b = PanicBuf { buf: [0u8; 256], pos: 0 };
    let _ = core::write!(&mut b, "[POSIX PANIC] {info}");
    unsafe {
        core::arch::asm!(
            "syscall",
            inlateout("rax") 165u64 => _,  // SYS_SLS_SERIAL_WRITE
            inlateout("rdi") b.buf.as_ptr() => _,
            // The kernel's syscall path uses every caller-saved register
            // (do_syscall's args) and never restores them — declare ALL of
            // them clobbered so the compiler cannot reuse a stale value.
            lateout("rcx") _, lateout("r11") _, lateout("rsi") _, lateout("rdx") _, lateout("r8") _, lateout("r9") _, lateout("r10") _,
            options(nostack),
        );
    }
    loop { core::hint::spin_loop(); }
}

/// Kernel-serial log (SYS_SLS_SERIAL_WRITE = 165): `tag`, then the value
/// as 8 hex digits, then `extra`. NUL-terminated like the kernel's
/// `kernel_serial_print` expects. Lives in the binary crate so the call
/// survives release LTO.
/// LTO-proof: write the last syscall return value here so the
/// compiler cannot eliminate the preceding asm block.
/// The read_volatile in `touch_cookie` forces the compiler to
/// keep the write, and `touch_cookie` is called from rust_entry
/// so the linker cannot eliminate it.
#[used]
static mut SYSCALL_COOKIE: u64 = 0;

/// Force the compiler to keep SYSCALL_COOKIE alive.
#[inline(never)]
fn touch_cookie() {
    unsafe { core::ptr::read_volatile(&SYSCALL_COOKIE); }
}

pub(crate) fn klog(tag: &[u8], val: u32, extra: &[u8]) {
    /* 192, not 96: the shim's refusal lines carry a request's own words
     * (openat's dirfd/flags/path, mmap's len/prot/flags) behind
     * `child=<name>`, and E7 TG-1's census question is answered by that
     * tail — a truncated line would hide the fact it exists to record.
     * tag (<=24) + 8 hex + a space + extra + '\n' must fit. */
    let mut msg = [0u8; 192];
    let n = tag.len().min(24);
    msg[..n].copy_from_slice(&tag[..n]);
    let mut off = n;
    let hex = b"0123456789ABCDEF";
    for i in (0..8).rev() {
        msg[off] = hex[((val >> (i * 4)) & 0xF) as usize];
        off += 1;
    }
    msg[off] = b' ';
    off += 1;
    let ne = extra.len().min(msg.len() - 1 - off);
    msg[off..off + ne].copy_from_slice(&extra[..ne]);
    off += ne;
    msg[off] = b'\n';
    unsafe {
        let mut rax: u64;
        core::arch::asm!(
            "syscall",
            inlateout("rax") 165u64 => rax,
            inlateout("rdi") msg.as_ptr() => _,
            // The kernel's syscall path uses every caller-saved register
            // (do_syscall's args) and never restores them — declare ALL of
            // them clobbered so the compiler cannot reuse a stale value
            // after the syscall (caught live: the msg-pointer survived in
            // rsi, the kernel clobbered rsi, and the post-syscall msg
            // tail-zeroing wrote through the garbage → #PF at 0x430).
            lateout("rcx") _, lateout("r11") _, lateout("rsi") _, lateout("rdx") _, lateout("r8") _, lateout("r9") _, lateout("r10") _,
            options(nostack),
        );
        SYSCALL_COOKIE = rax;
    }
    touch_cookie();
}

/// Raw serial write: send `data` directly to kernel serial via
/// SYS_SLS_SERIAL_WRITE (165).  Same syscall as klog but without the
/// tag/hex/extra framing - just raw bytes.
pub(crate) fn serial_write_raw(data: &[u8]) {
    // The kernel's 165 handler is kernel_serial_print((const char*)arg) —
    // a strlen. Bound it EXACTLY: copy the payload then write an explicit
    // NUL terminator. Without it, an elided memset leaves stale stack
    // bytes after an odd-length copy and the kernel prints garbage/truncates
    // (observed: "3/3 rec\x01" from a previous drain's stack residue).
    let mut buf = [0u8; 512];
    let n = data.len().min(511);
    buf[..n].copy_from_slice(&data[..n]);
    buf[n] = 0;
    unsafe {
        let mut rax: u64;
        core::arch::asm!(
            "syscall",
            inlateout("rax") 165u64 => rax,
            inlateout("rdi") buf.as_ptr() => _,
            lateout("rcx") _, lateout("r11") _, lateout("rsi") _,
            lateout("rdx") _, lateout("r8") _, lateout("r9") _, lateout("r10") _,
            options(nostack),
        );
        SYSCALL_COOKIE = rax;
    }
    touch_cookie();
}

/// E7 §10.14's STALL DRILL (`e7_slow_boot`, gate profile only): keep THIS
/// sidecar's boot unfinished — and RUNNING, not parked — past the pour's old
/// fixed bound, so the live arm reproduces the failure the stall window was
/// added for: at the old deadline the sidecar is switched in, serving its own
/// boot, and a fixed clock answers "the posture never arrived" and the pour
/// refuses a healthy environment by name.
///
/// One pure compute burst, deliberately parked-nowhere: the RUNNING state is
/// the point. A stretch built from timed waits would leave the sidecar parked
/// at most samples, and the pour would then land under the OLD code too — it
/// would prove the wait extended, but not the refusal being fixed.
///
/// Duration: 60 s of GUEST time, read from SYS_SLS_NOW_NS (`Kernel::now_ns`),
/// which is kernel_tick_counter * KERNEL_TICK_NS — the SAME clock EP_WAIT_TICKS
/// and EP_WAIT_CEIL_TICKS count in. That makes the stretch mean one thing on
/// every accelerator: above EP_WAIT_TICKS (3,000 ticks / ~30 s) with 2x on the
/// fast side, and under EP_WAIT_CEIL_TICKS (18,000 / ~180 s) with 3x on the
/// slow side. It used to be a fixed 45G-iteration multiply-add chain
/// calibrated on the TCG host (~6.7M iterations per timer tick); under
/// `-accel kvm` on a slower guest that same chain outlasted the ceiling and
/// the replay was refused by name on both attempts (2026-11-30). Iterations
/// measure the host's throughput, not the guest's clock — so they are not the
/// unit this drill can be sized in. The chain is still pure compute between
/// clock reads (a few thousand iterations apart): it never parks, which is the
/// RUNNING state the drill exists to produce.
///
/// The announcement (`[env-id]`) is written by the main loop after this
/// returns, so `announced=0` holds throughout and no posture inside the
/// burst can make the wait's predicate look ready.
///
/// This is a DRILL: it exists for the run's transcript, is compiled only when
/// the feature is on, and is never enabled by a shipped image.
#[cfg(feature = "e7_slow_boot")]
fn gate_boot_stretch(k: &RealKernel, console_r: Option<u32>) {
    const STRETCH_NS: u64 = 60_000_000_000;   /* 60 s of guest time */
    const SAMPLE: u64 = 8_192;                /* iterations between clock reads */
    const TAIL_CYCLES: u32 = 10;
    const TAIL_NS: u64 = 100_000_000;

    /* klog truncates its tag at 24 bytes: keep both markers inside it. */
    klog(b"[E7-GATE] stretch-start", (STRETCH_NS / 1_000_000) as u32, b"ms");
    let start = k.now_ns();
    let mut acc: u64 = 0x9E37_79B9_7F4A_7C15;
    let mut i: u64 = 0;
    while k.now_ns().wrapping_sub(start) < STRETCH_NS {
        for _ in 0..SAMPLE {
            acc = acc.wrapping_mul(6364136223846793005)
                     .wrapping_add(i ^ 0xA5A5);
            i = i.wrapping_add(1);
        }
        /* Volatile so the chain cannot be folded away with the accumulator
         * it feeds between clock reads. */
        unsafe { core::ptr::read_volatile(&acc as *const u64); }
    }

    /* A short parked tail, not a pacing mechanism: it keeps the done marker
     * after a real park and gives the replay's wait a clean transition out of
     * the burst. If the console end is absent the burst still ran, and the
     * marker says so rather than pretending the drill did not. */
    match console_r {
        Some(cr) => {
            let mut buf = [0u8; 64];
            let mut slots = [aerosls_proto::kabi::GrantedCap::default(); 1];
            for _ in 0..TAIL_CYCLES {
                if k.wait(&[cr], TAIL_NS).is_ok() {
                    let _ = k.recv(cr, &mut buf, &mut slots);
                }
            }
        }
        None => klog(b"[E7-GATE] stretch-nochan", 0, b"skipped"),
    }
    klog(b"[E7-GATE] stretch-done", (STRETCH_NS / 1_000_000) as u32, b"ms");
}

#[no_mangle]
// The `static mut` heap is deliberate on a bare-metal single-threaded
// target; the lint fires at this use site.
#[allow(static_mut_refs)]
pub extern "C" fn rust_entry(bib_ptr: *const u8) -> ! {
    let bib = unsafe { BootInfo::from_raw(bib_ptr) }.expect("[POSIX] corrupt boot info");
    let caps = BootCaps::from_bib(&bib).expect("missing initial caps");
    klog(b"[POSIX] budget_len=", caps.budget_len as u32, b"");

    // Budget → heap and the request-buffer arena. The budget MEM cap is the
    // whole region; the main bump heap and BudgetAlloc must NOT both claim
    // [base, base+len) from the same cursor — the block cache's RD_READ /
    // RD_WRITE grant buffers (carved by BudgetAlloc, 4 KiB each) would then
    // alias the heap's first allocations (the console Arc, the VFS), and
    // the ramdisk driver's reply write would overwrite them. Caught live:
    // the rootfs superblock reply (block 0, 4096 bytes) landed on the
    // console CharNode's ConsoleIo, smashing the output RefCell's borrow
    // field to a nonzero value, and the console pump's first drain panicked
    // "RefCell already borrowed". Split the region: BudgetAlloc owns the
    // first MiB (256 x 4 KiB buffers — ample for the mount + demo reads),
    // the main heap owns the rest.
    const REQ_BUF_ARENA: u64 = 1024 * 1024;   /* grant-buffer arena within the budget */
    /* The live Go gate stages its 2.3 MiB ELF at the budget tail just
     * before SYS_SLS_LINUX_SPAWN. That tail is NOT heap: without this
     * reservation the copy starts at budget_base + 1 MiB — the bump heap's
     * first page — and replaces the console Arc/VFS objects with Go bytes
     * (observed live: the console pump's first drain panicked
     * "not a console"). The regular profiles reserve nothing. */
    let gate_reserve = if cfg!(feature = "e7_go_gate") {
        crate::e7_go_gate::GO_GATE_RESERVE
    } else if cfg!(feature = "e7_group_ckpt") {
        crate::e7_group_ckpt::GROUP_RESERVE
    } else {
        0
    };
    #[cfg(any(feature = "e7_busybox", feature = "e7_busybox_rest"))]
    let gate_reserve = gate_reserve + crate::e7_busybox::BB_RESERVE;
    /* A tenant environment console spawns the pinned BusyBox sh from the
     * same budget tail (console_shell.rs), so its image needs the reserve. */
    let gate_reserve = gate_reserve
        + if caps.identity.is_some() { crate::console_shell::BB_RESERVE } else { 0 };
    /* The last slice before the gate/probe tail is the Linux stage arena:
     * identity-mapped budget pages the kernel can read for large exec images
     * and file-backed mmap payloads. The bump heap must stop before it. */
    let arena_len = if caps.budget_len
        > REQ_BUF_ARENA + gate_reserve + crate::linux::LINUX_STAGE_ARENA_BYTES as u64
    {
        crate::linux::LINUX_STAGE_ARENA_BYTES as u64
    } else {
        0u64
    };
    let arena_base = caps.budget_base + caps.budget_len - gate_reserve - arena_len;
    unsafe {
        HEAP.init(
            (caps.budget_base + REQ_BUF_ARENA) as usize,
            caps.budget_len
                .saturating_sub(REQ_BUF_ARENA)
                .saturating_sub(gate_reserve)
                .saturating_sub(arena_len) as usize,
        );
    }
    crate::linux::set_stage_arena(arena_base as usize, arena_len as usize);
    let alloc = BudgetAlloc::new(caps.budget_slot, caps.budget_base, REQ_BUF_ARENA);

    // Debug: log ramdisk caps found in BIB.
    {
        let rw = caps.ramdisk_chan_w.map_or(0xFFu32, |v| v);
        let rr = caps.ramdisk_chan_r.map_or(0xFFu32, |v| v);
        let cw = caps.console_chan.map_or(0xFFu32, |v| v);
        let nw = caps.net_chan_w.map_or(0xFFu32, |v| v);
        let mut msg = [0u8; 80];
        let s = b"[POSIX] boot: rw=";
        msg[..s.len()].copy_from_slice(s);
        let mut off = s.len();
        let hex = b"0123456789ABCDEF";
        msg[off] = hex[(rw >> 4) as usize & 0xF]; off += 1;
        msg[off] = hex[(rw & 0xF) as usize]; off += 1;
        let s2 = b" rr=";
        msg[off..off+s2.len()].copy_from_slice(s2); off += s2.len();
        msg[off] = hex[(rr >> 4) as usize & 0xF]; off += 1;
        msg[off] = hex[(rr & 0xF) as usize]; off += 1;
        let s3 = b" cw=";
        msg[off..off+s3.len()].copy_from_slice(s3); off += s3.len();
        msg[off] = hex[(cw >> 4) as usize & 0xF]; off += 1;
        msg[off] = hex[(cw & 0xF) as usize]; off += 1;
        let s4 = b" nw=";
        msg[off..off+s4.len()].copy_from_slice(s4); off += s4.len();
        msg[off] = hex[(nw >> 4) as usize & 0xF]; off += 1;
        msg[off] = hex[(nw & 0xF) as usize]; off += 1;
        msg[off] = b'\n'; off += 1;
        unsafe {
            core::arch::asm!("syscall",
                inlateout("rax") 165u64 => _,
                inlateout("rdi") msg.as_ptr() => _,
                lateout("rcx") _, lateout("r11") _, lateout("rsi") _, lateout("rdx") _, lateout("r8") _, lateout("r9") _, lateout("r10") _,
                options(nostack),
            );
        }
    }

    let console = alloc::sync::Arc::new(aerosls_vfs::CharNode::console());
    let mut booted = boot(RealKernel, &caps, console, alloc)
        .unwrap_or_else(|e| panic!("sidecar boot failed: {e:?}"));

    /* POSIX-Console shell: a tenant environment runs the pinned BusyBox sh
     * (ash) as a Linux task on its own console channel instead of the
     * built-in `sh` applet (boot() skipped init for identity sidecars).
     * Each spawn failure falls back to the built-in shell so the console
     * still works, and logs why. */
    #[cfg(feature = "e7_ro_access")]
    let mut ro_shell_vt: Option<u32> = None;
    if caps.identity.is_some() {
        let mut ok = false;
        match crate::console_shell::spawn(&RealKernel, caps.budget_base, caps.budget_len) {
            Ok(sp) => match booted.proc.vfs.add_task() {
                Ok(vt) => {
                    #[cfg(feature = "e7_ro_access")]
                    { ro_shell_vt = Some(vt); }
                    if crate::linux::track(
                        sp.ch_r,
                        sp.ch_w,
                        crate::console_shell::SHELL_NAME,
                        0,
                        sp.heap_base,
                        sp.heap_limit,
                        vt,
                        false,
                    ) {
                        klog(b"[POSIX] console shell: BusyBox sh spawned ch_r=", sp.ch_r, b"\n");
                        ok = true;
                    } else {
                        klog(b"[POSIX] console shell: TRACK TABLE FULL ch_r=", sp.ch_r, b"\n");
                    }
                }
                Err(_) => klog(b"[POSIX] console shell: VFS task alloc FAILED", 0, b"\n"),
            },
            Err(rc) => klog(b"[POSIX] console shell: spawn FAILED rc=", rc as u32, b"\n"),
        }
        if !ok {
            booted.proc.spawn_init(aerosls_procmgr::Program::new("sh", crate::applets::sh));
            klog(b"[POSIX] console shell: built-in sh fallback", 0, b"\n");
        }
    }

    /* Test-only `e7_ro_access` profile: stage the guest-console probe ELF at
     * /tmp/ro_access_probe in this environment's VFS. The guard sends that
     * path to the BusyBox console to prove access(21) W_OK -> EROFS on the
     * read-only v1 root (seeded by boot.rs). Never compiled when the feature
     * is off. */
    #[cfg(feature = "e7_ro_access")]
    if let Some(vt) = ro_shell_vt {
        match crate::ro_access_probe::stage(&mut booted.proc.vfs, vt) {
            Ok(()) => klog(b"[RO-ACCESS] probe staged at /tmp/ro_access_probe", 0, b"\n"),
            Err(_) => klog(b"[RO-ACCESS] probe stage FAILED", 0, b"\n"),
        }
    }

    // NET_INFO handshake: #[no_mangle] function called unconditionally
    // so the compiler cannot eliminate it.  Pass 0xFF sentinel for absent caps.
    {
        let net_w = caps.net_chan_w.map_or(0xFFu32, |v| v);
        let net_r = caps.net_chan_r.map_or(0xFFu32, |v| v);
        // Export channel slots for fork children (nettest applet).
        unsafe {
            NET_W_SLOT = net_w;
            NET_R_SLOT = net_r;
        }
        let rc = unsafe { posix_net_info_handshake(net_w, net_r) };
        unsafe { NET_INFO_RESULT = rc; }
    }
    // Install the network client into the ProcManager so applets can
    // call ctx.net() for socket I/O.
    if let Some(nc) = booted.net.take() {
        booted.proc.set_net(alloc::boxed::Box::new(nc));
    }
    // Install the catalog client into the ProcManager so applets can call
    // ctx.catalog() for §9.1's mediated, read-only, partition-scoped view
    // of the object catalog. Absent when the manifest named no `catalog`
    // cap — then `ctx.catalog()` is None and the applet says so.
    if let Some(cc) = booted.catalog.take() {
        booted.proc.set_catalog(alloc::boxed::Box::new(cc));
    }

    // The console channel's WRITE endpoint (CHAN_R is `caps.console_chan`).
    // Applet/init stdout lands in the in-memory console (CharNode); the
    // pump below forwards it here, and the kernel console service
    // (console_service.c) prints every message it receives to serial — so
    // the sidecar's output becomes visible in the QEMU log.
    let console_w = bib.find_cap(CAP_CHAN_W, "console").map(|c| c.slot);

    // App-Bundles A1: the messenger pair the create minted into this
    // sidecar's table. The kernel writes it as BIB caps 0 and 1 with NO
    // name (manifest caps are always named), so the unnamed CHAN_R is this
    // sidecar's receive end of the pair its creator holds the other end of.
    // init sends the imported app's image here; see `app_launch`.
    let parent_r = bib
        .caps()
        .iter()
        .find(|c| c.name.is_empty() && c.ty == CAP_CHAN)
        .map(|c| c.slot);
    // The pair's OTHER unnamed end: the write end back to init. A1d's
    // store-read notice goes out on it, so init writes its marker only after
    // the app has read the store once.
    let parent_w = bib
        .caps()
        .iter()
        .find(|c| c.name.is_empty() && c.ty == CAP_CHAN_W)
        .map(|c| c.slot);
    crate::linux::set_parent_chan(parent_w);

    // NOTE: nettest is now run via init.rc (applet ctx.net() path),
    // not via raw syscalls in the event loop.  The set_net() call
    // above installs the NetClient into the ProcManager so applets
    // can call ctx.net() for socket I/O.

    // E7 census scope (§10.12): the probe/candidate pair is spawned ONLY
    // by the environment that owns hardware — the system POSIX profile
    // mints `nic0.bar0` (CAP_TYPE_DEV) and the tenant profile carries no
    // hardware caps at all (env_manager's tests pin "uart", "irq.timer.0"
    // and "nic0.bar0" absent from every tenant manifest). The census is a
    // SERIAL-measured instrument: its [LOADER] lines, markers and klogs
    // all ride the one UART, and in a multi-environment boot they ride it
    // DURING the irqtest's serial-loopback window — measured on an
    // e3_multi_env boot, that volume overflowed the kernel's TX deferral
    // ring (`[serial] loopback window overflow: 0x16e0 byte(s) dropped`)
    // and took the tenants' own drop-proof `aero state=` lines with it,
    // failing e3_multi_env_boot_check on a boot whose environments had
    // actually come up. One pair per boot (the system POSIX and its
    // watchdog respawn) keeps the proof and leaves each tenant's wire as
    // quiet as it was before increment 7.
    let census_host = bib.find_cap(CAP_TYPE_DEV, "nic0.bar0").is_some();
    // Increment 19: the gate profile is the BIB's FLAG_GATE bit, copied by
    // the create from the tenant manifest's header flags. It is a profile
    // selector, not a grant: the tenant's caps are exactly the plain
    // profile's, and the BIB is the one thing every sidecar already reads.
    let gate = bib.is_gate_profile();
    // POSIX-Environments E3: an E3 image's system POSIX carries
    // FLAG_E3_PROFILE (BOOT_INFO_FLAG_E3_PROFILE). Its boot already carries
    // three tenant environments, and the E7 census work below (the native
    // probes and the first-user measurement) is an instrument for the plain
    // image: on E3 it only competes with those tenants for the serial wire
    // and boot time. A gate TENANT is a different manifest and does not carry
    // the flag, so the E7 gate image still runs its own workload.
    let e3_profile = bib.is_e3_profile();
    // E7 census scope: the plain boot that measures it (its system POSIX owns
    // the NIC) or a gate tenant. An E3 image drops it — there it would only
    // compete with the tenants for the serial wire.
    let e7_census = !cfg!(feature = "e7_go_gate")
        && !cfg!(feature = "e7_group_ckpt")
        && !cfg!(feature = "e7_busybox")
        && !cfg!(feature = "e7_busybox_rest")
        && (census_host || gate)
        && !e3_profile;
    // The thread-death arms in the event loop keep that scope WITHOUT the E3
    // exclusion: an E3 boot (the unified env boot, the M1 net image) has always
    // run them, and dropping them there perturbs the sidecar's event-loop
    // timing — CI showed it as `[nettest] FAIL: accept()` and a destroy left
    // unanswered. What they must NOT do is spawn in a tenant ENVIRONMENT's
    // POSIX sidecar: that one has no `nic0.bar0` and no gate profile, and its
    // children outlived the environment — parked BLOCKED on a killed parent's
    // channels — holding proc_table slots (PROC_MAX = 16) that the next create
    // needed (measured: 3–5 leaked slots per environment, which is what stopped
    // E5's recycle loop at cycle 5–10 with CAP_ETABLEFULL). NIC-less is exactly
    // what this predicate keeps.
    // Increment 25: `caps.identity.is_none()` — a tenant ENVIRONMENT's POSIX
    // is never where the thread-death arms belong, and on the gate image it
    // was the thing that kept the replay's ramdisk busy: the six children
    // spawned into a gate tenant are held for the restore pour, but the spawn
    // sequence (and each child's first reads) runs inside the restore's own
    // wait, so drv.ramdisk.1 was woken and refused the pour by name on BOTH
    // accelerators (2026-11-30: state=1, waiting=65535 at the pour). The
    // system POSIX (no identity) still runs them, which is where the comment
    // above always meant them to be.
    let e7_arms = !cfg!(feature = "e7_go_gate")
        && !cfg!(feature = "e7_group_ckpt")
        && !cfg!(feature = "e7_busybox")
        && !cfg!(feature = "e7_busybox_rest")
        && (census_host || gate)
        && caps.identity.is_none();
    /* Minimal BusyBox applet boot-check profile: a dedicated feature-gated
     * build (never the shipped image) spawns the fixture's applets from the
     * system POSIX sidecar. Two sets keep each boot within the tracking
     * table; the boot check asserts exits, output, and the printf writev
     * clamp/retry chunks. */
    #[cfg(any(feature = "e7_busybox", feature = "e7_busybox_rest"))]
    {
        if !e3_profile && !gate {
            for app in crate::e7_busybox::apps() {
                match crate::e7_busybox::spawn(
                    &RealKernel,
                    caps.budget_base,
                    caps.budget_len,
                    app,
                ) {
                    Ok(sp) => match booted.proc.vfs.add_task() {
                        Ok(vt) => {
                            if crate::linux::track(
                                sp.ch_r,
                                sp.ch_w,
                                app.name,
                                0,
                                sp.heap_base,
                                sp.heap_limit,
                                vt,
                                false,
                            ) {
                                klog(b"[E7] busybox: spawned ch_r=", sp.ch_r, b"");
                            } else {
                                klog(b"[E7] busybox: TRACK TABLE FULL ch_r=", sp.ch_r, b"");
                            }
                        }
                        Err(_) => klog(b"[E7] busybox: VFS task alloc FAILED", 0, b""),
                    },
                    Err(rc) => klog(b"[E7] busybox: spawn FAILED rc=", rc as u32, b""),
                }
            }
        }
    }
    /* E7 TG-1's live Go acceptance profile: a dedicated build (never the
     * shipped image) spawns the real static Go fixture from the system POSIX
     * sidecar instead of the native probes. Its markers are the G1.1–G1.5
     * evidence; the kernel's clone/exit lines are G1.2/G1.7. */
    if cfg!(feature = "e7_go_gate") {
        if !e3_profile {
            match crate::e7_go_gate::stage(&mut booted.proc.vfs, 0) {
                Ok(()) => match crate::e7_go_gate::spawn(
                    &RealKernel,
                    caps.budget_base,
                    caps.budget_len,
                ) {
                    Ok(sp) => match booted.proc.vfs.add_task() {
                        Ok(vt) => {
                            if crate::linux::track(
                                sp.ch_r,
                                sp.ch_w,
                                crate::e7_go_gate::GO_GATE_NAME,
                                0,
                                sp.heap_base,
                                sp.heap_limit,
                                vt,
                                false,
                            ) {
                                klog(b"[GTG] spawned ch_r=", sp.ch_r, b"");
                            } else {
                                klog(b"[GTG] TRACK TABLE FULL ch_r=", sp.ch_r, b"");
                            }
                        }
                        Err(_) => klog(b"[GTG] VFS task alloc FAILED ch_r=", sp.ch_r, b""),
                    },
                    Err(rc) => klog(b"[GTG] spawn FAILED rc=", rc as u32, b""),
                },
                Err(e) => klog(b"[GTG] stage-fail", e.code() as u32, b"errno"),
            }
        }
    }
    if e7_census {
        if !gate {
            // E7 boot proof (Linux ABI Shim Design §3.3 steps 5-7): spawn the
            // Linux-personality probe from THIS sidecar — the design-true creator
            // (§3.5: its one capability is the channel back to us, and the answers
            // in linux::service below are the only path by which its syscalls
            // succeed or fail). Failures are logged, never fatal: the proof is a
            // proof, not a dependency of this sidecar's own boot.
            match crate::e7_probe::spawn(&RealKernel, caps.budget_base, caps.budget_len) {
                Ok(sp) => {
                    /* E7 step 4: each Linux child gets its own VFS task —
                     * the table the file-class arms operate over (a failure
                     * is logged, never fatal, like every other spawn step:
                     * an untracked child parks unanswered, and its guard
                     * line says so). */
                    match booted.proc.vfs.add_task() {
                        Ok(vt) => {
                            if crate::linux::track(
                                sp.ch_r,
                                sp.ch_w,
                                crate::e7_probe::PROBE_NAME,
                                0,
                                sp.heap_base,
                                sp.heap_limit,
                                vt,
                                false,
                            ) {
                                klog(b"[E7] probe: spawned ch_r=", sp.ch_r, b"");
                            } else {
                                klog(b"[E7] probe: spawned but TRACK TABLE FULL ch_r=", sp.ch_r, b"");
                            }
                        }
                        Err(_) => klog(b"[E7] probe: VFS task alloc FAILED ch_r=", sp.ch_r, b""),
                    }
                }
                Err(rc) => klog(b"[E7] probe: spawn FAILED rc=", rc as u32, b""),
            }

            // E7 TG-1 I2: the native two-thread probe. Same creator tree and
            // same real create path; its clone/gettid/getpid/shared-write/
            // exit flow is what tests/linux_thread_probe_check.sh asserts on
            // a live boot. Logged, never fatal, like the probe above.
            match crate::e7_thread_probe::spawn(&RealKernel, caps.budget_base, caps.budget_len) {
                Ok(sp) => {
                    match booted.proc.vfs.add_task() {
                        Ok(vt) => {
                            if crate::linux::track(
                                sp.ch_r,
                                sp.ch_w,
                                crate::e7_thread_probe::PROBE_NAME,
                                0,
                                sp.heap_base,
                                sp.heap_limit,
                                vt,
                                false,
                            ) {
                                klog(b"[E7] thread-probe: spawned ch_r=", sp.ch_r, b"");
                            } else {
                                klog(b"[E7] thread-probe: spawned but TRACK TABLE FULL ch_r=", sp.ch_r, b"");
                            }
                        }
                        Err(_) => klog(b"[E7] thread-probe: VFS task alloc FAILED ch_r=", sp.ch_r, b""),
                    }
                }
                Err(rc) => klog(b"[E7] thread-probe: spawn FAILED rc=", rc as u32, b""),
            }

            // E7 increment 49: the no-vDSO live probe. It walks its own auxv
            // (AT_SYSINFO_EHDR absent) and traps clock_gettime/gettimeofday
            // so the sidecar logs the two real syscall crossings. Smallest
            // probe reserve, same create path; logged, never fatal.
            match crate::e7_vdso_probe::spawn(&RealKernel, caps.budget_base, caps.budget_len) {
                Ok(sp) => {
                    match booted.proc.vfs.add_task() {
                        Ok(vt) => {
                            if crate::linux::track(
                                sp.ch_r,
                                sp.ch_w,
                                crate::e7_vdso_probe::PROBE_NAME,
                                0,
                                sp.heap_base,
                                sp.heap_limit,
                                vt,
                                false,
                            ) {
                                klog(b"[E7] vdso-probe: spawned ch_r=", sp.ch_r, b"");
                            } else {
                                klog(b"[E7] vdso-probe: spawned but TRACK TABLE FULL ch_r=", sp.ch_r, b"");
                            }
                        }
                        Err(_) => klog(b"[E7] vdso-probe: VFS task alloc FAILED ch_r=", sp.ch_r, b""),
                    }
                }
                Err(rc) => klog(b"[E7] vdso-probe: spawn FAILED rc=", rc as u32, b""),
            }

            // E7 TG-1 I5b's two death arms are created from the EVENT LOOP
            // below, not here: see the block after linux::service().

            // E7 TG-1 I3/I4's futex and openat probes each clone a sibling.
            // They are staged from the event loop after the first census
            // wave exits: PROC_MAX is 16 and the synchronous census fleet
            // already fills it, so starting them here makes their clone
            // return -EAGAIN. See the late-probe stage after linux::service.

            // E7 increment 52: the eventfd/epoll live probe. Same create
            // path; the child proves an eventfd write makes epoll_pwait
            // return the registered event+data and a 20 ms empty wait parks
            // and returns 0. Logged, never fatal.
            match crate::e7_epoll_probe::spawn(&RealKernel, caps.budget_base, caps.budget_len) {
                Ok(sp) => {
                    match booted.proc.vfs.add_task() {
                        Ok(vt) => {
                            if crate::linux::track(
                                sp.ch_r,
                                sp.ch_w,
                                crate::e7_epoll_probe::PROBE_NAME,
                                0,
                                sp.heap_base,
                                sp.heap_limit,
                                vt,
                                false,
                            ) {
                                klog(b"[E7] epoll-probe: spawned ch_r=", sp.ch_r, b"");
                            } else {
                                klog(b"[E7] epoll-probe: spawned but TRACK TABLE FULL ch_r=", sp.ch_r, b"");
                            }
                        }
                        Err(_) => klog(b"[E7] epoll-probe: VFS task alloc FAILED ch_r=", sp.ch_r, b""),
                    }
                }
                Err(rc) => klog(b"[E7] epoll-probe: spawn FAILED rc=", rc as u32, b""),
            }


            // P1-E execve live probe: stage a second-stage ELF in the
            // shared ramfs, then spawn the first stage. It forks, the child
            // execs the ELF with argv/envp, and the parent checks exit code 7
            // through wait4. tests/linux_exec_probe_check.sh asserts markers.
            match crate::e7_exec_probe::stage(&mut booted.proc.vfs, 0) {
                Ok(()) => match crate::e7_exec_probe::spawn(&RealKernel, caps.budget_base, caps.budget_len) {
                    Ok(sp) => match booted.proc.vfs.add_task() {
                        Ok(vt) => {
                            if crate::linux::track(
                                sp.ch_r,
                                sp.ch_w,
                                crate::e7_exec_probe::PROBE_NAME,
                                0,
                                sp.heap_base,
                                sp.heap_limit,
                                vt,
                                false,
                            ) {
                                klog(b"[E7] exec-probe: spawned ch_r=", sp.ch_r, b"");
                            } else {
                                klog(b"[E7] exec-probe: spawned but TRACK TABLE FULL ch_r=", sp.ch_r, b"");
                            }
                        }
                        Err(_) => klog(b"[E7] exec-probe: VFS task alloc FAILED ch_r=", sp.ch_r, b""),
                    },
                    Err(rc) => klog(b"[E7] exec-probe: spawn FAILED rc=", rc as u32, b""),
                },
                Err(e) => klog(b"[E7] exec-probe: stage FAILED errno=", e.code() as u32, b""),
            }

            // The ten Python-census rows' boot probe: fstat/ioctl/readv/
            // getcwd/readlink and getuid/getgid/geteuid/getegid/getrandom are
            // classified in kernel/linux_abi.c; this child calls each one so
            // the serial records what the seam answers, not just the class.
            // Logged, never fatal, like every probe above.
            match crate::e7_abi_rows_probe::spawn(&RealKernel, caps.budget_base, caps.budget_len) {
                Ok(sp) => {
                    match booted.proc.vfs.add_task() {
                        Ok(vt) => {
                            if crate::linux::track(
                                sp.ch_r,
                                sp.ch_w,
                                crate::e7_abi_rows_probe::PROBE_NAME,
                                0,
                                sp.heap_base,
                                sp.heap_limit,
                                vt,
                                false,
                            ) {
                                klog(b"[E7] abi-probe: spawned ch_r=", sp.ch_r, b"");
                            } else {
                                klog(b"[E7] abi-probe: spawned but TRACK TABLE FULL ch_r=", sp.ch_r, b"");
                            }
                        }
                        Err(_) => klog(b"[E7] abi-probe: VFS task alloc FAILED ch_r=", sp.ch_r, b""),
                    }
                }
                Err(rc) => klog(b"[E7] abi-probe: spawn FAILED rc=", rc as u32, b""),
            }

            // E7 increment 7 (§5.1/§5.2): the SAME create over a REAL ELF64 image
            // — the census candidate fixture, segments at their linked vaddrs and
            // entry at e_entry — a controlled pair with the .flat probe above:
            // identical machine code, only the IMAGE FORMAT differs, so the serial
            // log measures exactly how far a real ELF gets (§10.12 records the
            // run). Like the probe: logged, never fatal.
            match crate::e7_candidate::spawn(&RealKernel, caps.budget_base, caps.budget_len) {
                Ok(sp) => {
                    match booted.proc.vfs.add_task() {
                        Ok(vt) => {
                            if crate::linux::track(
                                sp.ch_r,
                                sp.ch_w,
                                crate::e7_candidate::CAND_NAME,
                                0,
                                sp.heap_base,
                                sp.heap_limit,
                                vt,
                                false,
                            ) {
                                klog(b"[E7] candidate: spawned ch_r=", sp.ch_r, b"");
                            } else {
                                klog(b"[E7] candidate: spawned but TRACK TABLE FULL ch_r=", sp.ch_r, b"");
                            }
                        }
                        Err(_) => klog(b"[E7] candidate: VFS task alloc FAILED ch_r=", sp.ch_r, b""),
                    }
                }
                Err(rc) => klog(b"[E7] candidate: spawn FAILED rc=", rc as u32, b""),
            }
        }

        // The designated first user (§10.12's named boundary): backup/
        // aerobackup's OWN static musl binary (tools/linux_abi_candidate.
        // conf), embedded as built — ET_EXEC, unmodified, the census target
        // finally executing instead of being straced on the host. The gate
        // profile stages its source image and six old backups first, then
        // crosses the real nine-entry command line; the system POSIX keeps
        // v1's `argv = { name }` measurement. Like the pair above: logged,
        // never fatal.
        let firstuser = if gate {
            (match crate::e7_firstuser::stage_gate(&mut booted.proc.vfs, 0) {
                Ok(()) => {
                    let used = unsafe { HEAP.used() };
                    let remaining = unsafe { HEAP.remaining() };
                    klog(b"[E7-GATE] stage", crate::e7_firstuser::GATE_IMAGE_BYTES as u32, b"bytes");
                    klog(b"[E7-GATE] heap-used", used as u32, b"");
                    klog(b"[E7-GATE] heap-free", remaining as u32, b"");
                    let tail = caps.budget_base
                        + caps.budget_len.saturating_sub(
                            crate::e7_firstuser::USER_RESERVE,
                        );
                    let heap_limit = caps.budget_base + REQ_BUF_ARENA
                        + caps.budget_len.saturating_sub(REQ_BUF_ARENA)
                            .saturating_sub(gate_reserve)
                            .saturating_sub(arena_len);
                    let need = heap_limit.saturating_sub(tail) as usize + 4096;
                    if remaining < need {
                        klog(b"[E7-GATE] no-headroom", remaining as u32, b"refused");
                        Err(-2)
                    } else {
                        /* E7 §10.14's drill build only: stretch the boot
                         * BEFORE the tenant exists, so the replay's sidecar is
                         * still working when the pour's wait passes the old
                         * fixed bound (see gate_boot_stretch). */
                        #[cfg(feature = "e7_slow_boot")]
                        gate_boot_stretch(&RealKernel, caps.console_chan);
                        crate::e7_firstuser::spawn_gate(
                            &RealKernel,
                            caps.budget_base,
                            caps.budget_len,
                        )
                    }
                }
                Err(e) => {
                    klog(b"[E7-GATE] stage-fail", e.code() as u32, b"errno");
                    Err(-3)
                }
            })
            .map(|sp| (sp.ch_r, sp.ch_w, sp.heap_base, sp.heap_limit))
        } else {
            crate::e7_firstuser::spawn(&RealKernel, caps.budget_base, caps.budget_len)
                .map(|sp| (sp.ch_r, sp.ch_w, sp.heap_base, sp.heap_limit))
        };

        match firstuser {
            Ok((ch_r, ch_w, heap_base, heap_limit)) => {
                match booted.proc.vfs.add_task() {
                    Ok(vt) => {
                        if crate::linux::track(
                            ch_r,
                            ch_w,
                            if gate {
                                crate::e7_firstuser::GATE_TASK_NAME
                            } else {
                                crate::e7_firstuser::USER_NAME
                            },
                            0,
                            heap_base,
                            heap_limit,
                            vt,
                            gate,
                        ) {
                            klog(b"[E7] firstuser: spawned ch_r=", ch_r, b"");
                        } else {
                            klog(b"[E7] firstuser: spawned but TRACK TABLE FULL ch_r=", ch_r, b"");
                        }
                    }
                    Err(_) => klog(b"[E7] firstuser: VFS task alloc FAILED ch_r=", ch_r, b""),
                }
            }
            Err(rc) => klog(b"[E7] firstuser: spawn FAILED rc=", rc as u32, b""),
        }
    }

    /* TG-2d's group profile replaces the census block above: stage and spawn
     * only the two-thread fixture from the gate tenant. The tenant is the
     * designated first user, so it keeps the same name/track/gate flag; the
     * sibling appears later through the fixture's raw clone, not here. */
    if cfg!(feature = "e7_group_ckpt") && gate && !e3_profile {
        let group_firstuser = (match crate::e7_group_ckpt::stage(&mut booted.proc.vfs, 0) {
            Ok(()) => {
                let used = unsafe { HEAP.used() };
                let remaining = unsafe { HEAP.remaining() };
                klog(b"[E7-GROUP] stage", 64 * 1024, b"bytes");
                klog(b"[E7-GROUP] heap-used", used as u32, b"");
                klog(b"[E7-GROUP] heap-free", remaining as u32, b"");
                let need = (crate::e7_group_ckpt::GROUP_RESERVE + 4096) as usize;
                if remaining < need {
                    klog(b"[E7-GROUP] no-headroom", remaining as u32, b"refused");
                    Err(-2)
                } else {
                    crate::e7_group_ckpt::spawn(
                        &RealKernel,
                        caps.budget_base,
                        caps.budget_len,
                    )
                }
            }
            Err(e) => {
                klog(b"[E7-GROUP] stage-fail", e.code() as u32, b"errno");
                Err(-3)
            }
        })
        .map(|sp| (sp.ch_r, sp.ch_w, sp.heap_base, sp.heap_limit));

        match group_firstuser {
            Ok((ch_r, ch_w, heap_base, heap_limit)) => {
                match booted.proc.vfs.add_task() {
                    Ok(vt) => {
                        if crate::linux::track(
                            ch_r,
                            ch_w,
                            crate::e7_firstuser::GATE_TASK_NAME,
                            0,
                            heap_base,
                            heap_limit,
                            vt,
                            true,
                        ) {
                            klog(b"[E7] firstuser: spawned ch_r=", ch_r, b"");
                        } else {
                            klog(b"[E7] firstuser: spawned but TRACK TABLE FULL ch_r=", ch_r, b"");
                        }
                    }
                    Err(_) => klog(b"[E7] firstuser: VFS task alloc FAILED ch_r=", ch_r, b""),
                }
            }
            Err(rc) => klog(b"[E7] firstuser: spawn FAILED rc=", rc as u32, b""),
        }
    }

    // M1: the live Linux TCP round trip. Compiled only into an image built
    // with M1_NET_PROBE=1; the child is spawned by the initial POSIX sidecar
    // (no E3 identity), whose `network` cap is the live driver path the
    // system nettest exercises. The E3 tenant's kernel.net.socket channel is
    // registered but its NET_INFO/socket replies do not reach the sidecar
    // yet, so it cannot host the probe. One environment binds :9999. The
    // track flag mirrors the child's own write(1) markers to serial — the
    // tenant console has no attach surface in this boot.
    #[cfg(feature = "m1_net_probe")]
    {
        if !gate && caps.identity.is_none() {
            match crate::m1_net_probe::spawn(&RealKernel, caps.budget_base, caps.budget_len) {
                Ok(sp) => match booted.proc.vfs.add_task() {
                    Ok(vt) => {
                        if crate::linux::track(
                            sp.ch_r,
                            sp.ch_w,
                            crate::m1_net_probe::PROBE_NAME,
                            0,
                            sp.heap_base,
                            sp.heap_limit,
                            vt,
                            true,
                        ) {
                            klog(b"[M1] net probe: spawned ch_r=", sp.ch_r, b"");
                        } else {
                            klog(b"[M1] net probe: TRACK TABLE FULL ch_r=", sp.ch_r, b"");
                        }
                    }
                    Err(_) => klog(b"[M1] net probe: VFS task alloc FAILED ch_r=", sp.ch_r, b""),
                },
                Err(rc) => klog(b"[M1] net probe: spawn FAILED rc=", rc as u32, b""),
            }
        }
    }

    let mut boot_stats_sent = false;
    /* Increment 21: the gate profile still owes the kernel ONE console line.
     * boot.rs writes the `[env-id]` announcement before init runs, and the
     * restore's wait (kernel/env_payload.c's env_payload_wait_parked) reads
     * exactly that line out of this environment's console to tell "finished
     * booting and parked" from "parked mid-boot in the ramdisk handshake".
     * The drain below is dropped in the gate profile to keep this sidecar off
     * the environment console (the child's own stdout is mirrored to serial in
     * the write arm), but dropping the announcement too made that wait
     * unsatisfiable: it burned its whole bound and poured at an arbitrary
     * instant. So the announcement alone still goes, once. */
    let mut gate_identity_sent = false;
    /* The announcement is held back until the gate profile's own post-boot
     * work is finished (see the console arm below): the thread-death arms in
     * this loop spawn six Linux children, and every spawn reads its image off
     * this environment's ramdisk. Announcing first let the restore's wait
     * accept "parked + announced" between two of those reads; the pour then
     * found drv.ramdisk.1 woken by the read still in flight and refused by
     * name (measured on -accel kvm, both attempts: state=1, waiting=65535).
     *
     * The one-shot boot diagnostic and the applet suite are the SAME hazard,
     * one build later: both run after this console arm, so they kept waking
     * this environment's ramdisk inside the restore. Measured on -accel tcg:
     * the pour's straight-line posture found drv.ramdisk.1 woken by the
     * diagnostic's own `open("/etc/init.rc")` (state=1, waiting=65535) on
     * both attempts; with that probe dropped, the applet suite's reads woke
     * it just as well. Neither runs in the gate profile (see both sites):
     * this boot's workload is the Linux tenant, its rootfs has already been
     * walked by the stage, and the demo applets are the IRQ storm the gate
     * image's quiet init.rc exists to keep away. */
    static E7_ARMS_DONE: core::sync::atomic::AtomicBool =
        core::sync::atomic::AtomicBool::new(false);
    static E7_LATE_PROBES_DONE: core::sync::atomic::AtomicBool =
        core::sync::atomic::AtomicBool::new(false);
    let mut gate_identity = [0u8; 64];
    let mut gate_identity_len = 0usize;
    // App-Bundles A1: the imported app's image, reassembled across messages.
    let mut app_asm = crate::app_launch::Assembler::new();
    let mut app_launched = false;
    loop {
        // An environment runs its init script, which starts the shell. When
        // the shell exits (`exit`) the script ends and PID 0 exits. With no
        // live task left, the environment is over: close the console channels
        // so the kernel sees the peer go, then park. The kernel ends the
        // environment through its normal destroy path (which kills both
        // sidecars and frees the regions); this sidecar must not exit itself,
        // because a ring-3 self-exit with no other runnable process halts the
        // node. The system POSIX sidecar (identity None) is left alone.
        if caps.identity.is_some()
            && !booted.proc.has_live_tasks()
            && !crate::linux::is_active(crate::console_shell::SHELL_NAME)
        {
            if let Some(cr) = caps.console_chan {
                let _ = RealKernel.close(cr, 0, 0);
            }
            if let Some(cw) = console_w {
                let _ = RealKernel.close(cw, 0, 0);
            }
            let park = caps.ramdisk_chan_r.or(caps.console_chan);
            loop {
                match park {
                    Some(ch) => {
                        let _ = RealKernel.wait(&[ch], TIMEOUT_NONE);
                    }
                    None => {
                        RealKernel.sched_yield();
                    }
                }
            }
        }
        // ── Console input: recv from kernel, push into ConsoleIo ──
        // The kernel's console_service_tick polls serial input and sends
        // bytes on the console CHAN_W. We recv from our CHAN_R and push
        // into the in-memory ConsoleIo buffer for shell stdin.
        if let Some(cr) = caps.console_chan {
            let mut input_buf = [0u8; 256];
            let mut input_caps = [aerosls_proto::kabi::GrantedCap::default(); 1];
            match RealKernel.recv(cr, &mut input_buf, &mut input_caps) {
                Ok(rr) if rr.kind == aerosls_proto::CH_KIND_MSG && rr.len > 0 => {
                    booted.console.console_io().push_input(&input_buf[..rr.len]);
                }
                _ => {}
            }
        }
        // ── App-Bundles A1: the imported app's image arrives from init ──
        // One non-blocking recv per pass on the messenger pair's receive
        // end. The bytes are reassembled, then spawned through the real 328
        // path, so THIS sidecar's linux::service is what answers the app —
        // the reason the launch lives here and not in init.
        if let Some(pr) = parent_r {
            if !app_launched {
                let mut m = [0u8; 4096];
                let mut mc = [aerosls_proto::kabi::GrantedCap::default(); 1];
                if let Ok(rr) = RealKernel.recv(pr, &mut m, &mut mc) {
                    if rr.kind == aerosls_proto::CH_KIND_MSG && rr.len > 0 {
                        if let Some(assembled) =
                            app_asm.feed(&m[..rr.len], mc[0].base, mc[0].len)
                        {
                            klog(b"[APP] launch received", assembled.image.len() as u32, b"bytes");
                            match crate::app_launch::spawn(
                                &RealKernel, &mut booted.proc.vfs, assembled,
                            ) {
                                Ok((r, _w)) => {
                                    app_launched = true;
                                    klog(b"[APP] app running ch_r=", r, b"");
                                }
                                Err(rc) => {
                                    klog(b"[APP] launch FAILED rc=", rc as u32, b"")
                                }
                            }
                        }
                    }
                }
            }
        }
        // Drain console output to the kernel console channel, chunked
        // under the transport's payload bound (CAP_MSG_MAX_PAYLOAD). A
        // send parks while the queue is full; the kernel console service
        // drains every tick, so this is simple flow control, not a stall.
        if let Some(cw) = console_w {
            let out = booted.console.console_io().drain_output();
            /* Increment 19: the gate tenant's console is an ENVIRONMENT
             * console with no attach surface in this run, and the boot's
             * own serial storm can hold the port. Posting there (or
             * mirroring there) parks the sidecar and it never reaches
             * linux::service; the child's stdout is already mirrored
             * byte-for-byte in the write arm, so the gate profile drops
             * this sidecar-console drain entirely. The default path keeps
             * its env console untouched. */
            if !gate {
                /* A TENANT environment's console is its own environment
                 * console, and in a boot nobody attaches to it the tenant's
                 * output (its identity line, the shell's prompt, every
                 * applet or Linux-task write) is delivered here and then
                 * sits unread. Mirror the same bytes to the kernel serial
                 * log. Only identity-carrying sidecars qualify: a system
                 * POSIX (`caps.identity == None`, e.g. aerosls.posix.0) has
                 * the kernel transcript as its console already, so mirroring
                 * it here would print every byte twice. The gate profile's
                 * own mirror lives in the Linux write arm (linux.rs) and
                 * this branch is never reached for it, so the gate transcript
                 * is unchanged. Mirroring happens before the send, so the
                 * byte order the attach reader sees and the order serial
                 * shows are the same. */
                let mirror_tenant = caps.identity.is_some();
                for chunk in out.chunks(1024) {
                    #[cfg(feature = "target")]
                    if mirror_tenant {
                        serial_write_raw(chunk);
                    }
                    let _ = RealKernel.send(cw, 0, 0, chunk, &[], TIMEOUT_NONE);
                }
            } else if !gate_identity_sent {
                /* Exactly the announcement line — never the rest of the
                 * buffer. One message of one line cannot park this sidecar,
                 * and it is the only byte the restore's predicate reads.
                 *
                 * Increment 25: it is CAPTURED here and SENT only once the
                 * thread-death arms below have all been spawned. The drain
                 * that finds it runs before those arms, and their spawns are
                 * this environment's own ramdisk reads; sending the line
                 * while they are still to come makes "announced" mean "boot
                 * started", and the pour can land on a ramdisk woken by a
                 * read that is still in flight. `E7_ARMS_DONE` is set by the
                 * arms block below on the pass their last child is tracked,
                 * so the predicate finally means what the wait reads it as:
                 * this boot finished its own I/O and parked. */
                let m = crate::boot::IDENTITY_MARKER.as_bytes();
                if gate_identity_len == 0 {
                    if let Some(at) = out.windows(m.len()).position(|w| w == m) {
                        if let Some(rel) = out[at..].iter().position(|&b| b == b'\n') {
                            let n = core::cmp::min(rel + 1, gate_identity.len());
                            gate_identity[..n].copy_from_slice(&out[at..at + n]);
                            gate_identity_len = n;
                        }
                    }
                }
                if gate_identity_len > 0 &&
                   (!e7_arms || E7_ARMS_DONE.load(core::sync::atomic::Ordering::Relaxed)) {
                    let _ =
                        RealKernel.send(cw, 0, 0, &gate_identity[..gate_identity_len], &[], TIMEOUT_NONE);
                    gate_identity_sent = true;
                }
            }
        }
        // E7 increment 3: answer any Linux-personality child's forwarded
        // syscalls (its channel was registered by the spawn path via
        // linux::track). Non-blocking per pass, like the console arm above —
        // the parked sidecar's quiesce wait set includes these channels
        // (linux::append_wait), so a forward wakes this loop instead of
        // spinning it.
        let (vfs, net) = booted.proc.vfs_and_net();
        crate::linux::service(&RealKernel, &booted.console, vfs, net);
        booted.proc.drain_wakes();
        // Late census stage: the futex and openat probes clone a sibling in
        // their first instruction. Wait until the first census wave has
        // exited, then run them one at a time so each has room for its
        // parent and child under PROC_MAX. They are also kept ahead of the
        // death arms, which need two or three slots each.
        let mut e7_late_pending = e7_census && !gate &&
            !E7_LATE_PROBES_DONE.load(core::sync::atomic::Ordering::Relaxed);
        if e7_late_pending {
            use core::sync::atomic::{AtomicBool, Ordering};
            static FUTEX_STARTED: AtomicBool = AtomicBool::new(false);
            static OPENAT_STARTED: AtomicBool = AtomicBool::new(false);
            let early_gone = !crate::linux::is_active("e7.linux.probe.0")
                && !crate::linux::is_active("e7.thread.probe.0")
                && !crate::linux::is_active("e7.vdso.probe.0")
                && !crate::linux::is_active("e7.epoll.probe.0")
                && !crate::linux::is_active("e7.exec.probe.0")
                && !crate::linux::is_active("e7.abi.probe.0")
                && !crate::linux::is_active("e7.linux.cand.0")
                && !crate::linux::is_active("e7.linux.user.0");
            if early_gone && !FUTEX_STARTED.load(Ordering::Relaxed) {
                if let Ok(sp) = crate::e7_futex_probe::spawn(
                    &RealKernel, caps.budget_base, caps.budget_len) {
                    FUTEX_STARTED.store(true, Ordering::Relaxed);
                    match booted.proc.vfs.add_task() {
                        Ok(vt) => {
                            if crate::linux::track(
                                sp.ch_r, sp.ch_w,
                                crate::e7_futex_probe::PROBE_NAME,
                                0, sp.heap_base, sp.heap_limit, vt, false,
                            ) {
                                klog(b"[E7] futex-probe: spawned ch_r=", sp.ch_r, b"");
                            } else {
                                klog(b"[E7] futex-probe: spawned but TRACK TABLE FULL ch_r=", sp.ch_r, b"");
                            }
                        }
                        Err(_) => klog(b"[E7] futex-probe: VFS task alloc FAILED ch_r=", sp.ch_r, b""),
                    }
                }
            } else if FUTEX_STARTED.load(Ordering::Relaxed)
                && !crate::linux::is_active(crate::e7_futex_probe::PROBE_NAME)
                && !OPENAT_STARTED.load(Ordering::Relaxed)
            {
                if let Ok(sp) = crate::e7_openat_probe::spawn(
                    &RealKernel, caps.budget_base, caps.budget_len) {
                    OPENAT_STARTED.store(true, Ordering::Relaxed);
                    match booted.proc.vfs.add_task() {
                        Ok(vt) => {
                            if crate::linux::track(
                                sp.ch_r, sp.ch_w,
                                crate::e7_openat_probe::PROBE_NAME,
                                0, sp.heap_base, sp.heap_limit, vt, false,
                            ) {
                                klog(b"[E7] openat-probe: spawned ch_r=", sp.ch_r, b"");
                            } else {
                                klog(b"[E7] openat-probe: spawned but TRACK TABLE FULL ch_r=", sp.ch_r, b"");
                            }
                        }
                        Err(_) => klog(b"[E7] openat-probe: VFS task alloc FAILED ch_r=", sp.ch_r, b""),
                    }
                }
            } else if OPENAT_STARTED.load(Ordering::Relaxed)
                && !crate::linux::is_active(crate::e7_openat_probe::PROBE_NAME)
            {
                E7_LATE_PROBES_DONE.store(true, Ordering::Relaxed);
                e7_late_pending = false;
            }
        }
        // E7 TG-1 I5b: the two death arms — I5 proves the clear on exit(60);
        // these prove it where a joiner would otherwise hang: a thread that
        // dies of a Ring-3 #PF, and a group that goes down through exit_group,
        // each with a sibling parked on the dying thread's TID word.
        //
        // They are created HERE rather than at boot because of a measured
        // refusal: a synchronous create at boot answers -EAGAIN ("group cap or
        // resources exhausted") — PROC_MAX is 16 and this boot's probe fleet
        // already holds every slot, while the two arms need three descriptors
        // each. Retrying every few passes (the loop is woken by the parked
        // forwards, so it does pass) creates them through the SAME real create
        // path as soon as the earlier probes release their slots.
        if e7_arms && !e7_late_pending {
            use core::sync::atomic::{AtomicBool, AtomicU32, Ordering};
            static PASSES: AtomicU32 = AtomicU32::new(0);
            static FAULT_SPAWNED: AtomicBool = AtomicBool::new(false);
            static GROUP_SPAWNED: AtomicBool = AtomicBool::new(false);
            static FH_SPAWNED: AtomicBool = AtomicBool::new(false);
            static FR_SPAWNED: AtomicBool = AtomicBool::new(false);
            static FRV_SPAWNED: AtomicBool = AtomicBool::new(false);
            static AB_SPAWNED: AtomicBool = AtomicBool::new(false);
            let n = PASSES.fetch_add(1, Ordering::Relaxed) + 1;
            if n % 4 == 0 {
                if !FAULT_SPAWNED.load(Ordering::Relaxed) {
                    if let Ok(sp) = crate::e7_thread_death::spawn_fault(
                        &RealKernel, caps.budget_base, caps.budget_len) {
                        if let Ok(vt) = booted.proc.vfs.add_task() {
                            if crate::linux::track(
                                sp.ch_r, sp.ch_w,
                                crate::e7_thread_death::FAULT_NAME,
                                0, sp.heap_base, sp.heap_limit, vt, false,
                            ) {
                                FAULT_SPAWNED.store(true, Ordering::Relaxed);
                                klog(b"[E7] death-fault: spawned ch_r=", sp.ch_r, b"");
                            }
                        }
                    }
                }
                if !GROUP_SPAWNED.load(Ordering::Relaxed) {
                    if let Ok(sp) = crate::e7_thread_death::spawn_group(
                        &RealKernel, caps.budget_base, caps.budget_len) {
                        if let Ok(vt) = booted.proc.vfs.add_task() {
                            if crate::linux::track(
                                sp.ch_r, sp.ch_w,
                                crate::e7_thread_death::GROUP_NAME,
                                0, sp.heap_base, sp.heap_limit, vt, false,
                            ) {
                                GROUP_SPAWNED.store(true, Ordering::Relaxed);
                                klog(b"[E7] death-group: spawned ch_r=", sp.ch_r, b"");
                            }
                        }
                    }
                }
                // E7 increment 31: the SAME #PF with a handler installed. One
                // arm is a kill and the other is a delivery, on one boot, so
                // the difference is the handler and nothing else.
                if !FH_SPAWNED.load(Ordering::Relaxed) {
                    if let Ok(sp) = crate::e7_thread_death::spawn_fault_handler(
                        &RealKernel, caps.budget_base, caps.budget_len) {
                        if let Ok(vt) = booted.proc.vfs.add_task() {
                            if crate::linux::track(
                                sp.ch_r, sp.ch_w,
                                crate::e7_thread_death::FAULT_HANDLER_NAME,
                                0, sp.heap_base, sp.heap_limit, vt, false,
                            ) {
                                FH_SPAWNED.store(true, Ordering::Relaxed);
                                klog(b"[E7] fault-handler: spawned ch_r=", sp.ch_r, b"");
                            }
                        }
                    }
                }
                // E7 increment 32: the handler RETURNS. It fixes the faulted
                // register in its own ucontext and issues rt_sigreturn(15),
                // so the kernel must resume the instruction that faulted —
                // the arm writes E7FR-OK only if the retried load saw the
                // pointer the handler supplied.
                if !FR_SPAWNED.load(Ordering::Relaxed) {
                    if let Ok(sp) = crate::e7_thread_death::spawn_fault_return(
                        &RealKernel, caps.budget_base, caps.budget_len) {
                        if let Ok(vt) = booted.proc.vfs.add_task() {
                            if crate::linux::track(
                                sp.ch_r, sp.ch_w,
                                crate::e7_thread_death::FAULT_RETURN_NAME,
                                0, sp.heap_base, sp.heap_limit, vt, false,
                            ) {
                                FR_SPAWNED.store(true, Ordering::Relaxed);
                                klog(b"[E7] fault-return: spawned ch_r=", sp.ch_r, b"");
                            }
                        }
                    }
                }
                // E7 increment 34: an UNMASK inside a trap handler must
                // REVEAL what it frees. SIGTERM is blocked and pended before
                // the fault; the handler unblocks it, so the sidecar's reveal
                // ladder runs inside that call and the task dies there — a
                // boot line naming sig=15 is the positive, and the handler's
                // own E7RV-AFTER is the failure.
                if !FRV_SPAWNED.load(Ordering::Relaxed) {
                    if let Ok(sp) = crate::e7_thread_death::spawn_fault_reveal(
                        &RealKernel, caps.budget_base, caps.budget_len) {
                        if let Ok(vt) = booted.proc.vfs.add_task() {
                            if crate::linux::track(
                                sp.ch_r, sp.ch_w,
                                crate::e7_thread_death::FAULT_REVEAL_NAME,
                                0, sp.heap_base, sp.heap_limit, vt, false,
                            ) {
                                FRV_SPAWNED.store(true, Ordering::Relaxed);
                                klog(b"[E7] fault-reveal: spawned ch_r=", sp.ch_r, b"");
                            }
                        }
                    }
                }
                // E7 increment 35: a handler that LEAVES its fault frame by
                // longjmp never sends the 15 that closes the mask window. The
                // first 14 made above the frame must close it — the mask goes
                // back to the frame's recorded set and the frame is dropped,
                // so the query is answered by the sidecar and a later 15 is
                // -EINVAL again.
                if !AB_SPAWNED.load(Ordering::Relaxed) {
                    if let Ok(sp) = crate::e7_thread_death::spawn_fault_abandon(
                        &RealKernel, caps.budget_base, caps.budget_len) {
                        if let Ok(vt) = booted.proc.vfs.add_task() {
                            if crate::linux::track(
                                sp.ch_r, sp.ch_w,
                                crate::e7_thread_death::FAULT_ABANDON_NAME,
                                0, sp.heap_base, sp.heap_limit, vt, false,
                            ) {
                                AB_SPAWNED.store(true, Ordering::Relaxed);
                                klog(b"[E7] fault-abandon: spawned ch_r=", sp.ch_r, b"");
                            }
                        }
                    }
                }
            }
            /* Increment 25: the churn is over — every arm this boot owes has
             * been spawned and tracked (the spawns above are paced over
             * passes because PROC_MAX has no room for them at once). Only
             * now may the gate profile announce its identity: the console
             * arm's send is gated on this flag, so the restore's wait cannot
             * accept the parked posture while a spawn's ramdisk read is still
             * to come. */
            if FAULT_SPAWNED.load(Ordering::Relaxed)
                && GROUP_SPAWNED.load(Ordering::Relaxed)
                && FH_SPAWNED.load(Ordering::Relaxed)
                && FR_SPAWNED.load(Ordering::Relaxed)
                && FRV_SPAWNED.load(Ordering::Relaxed)
                && AB_SPAWNED.load(Ordering::Relaxed)
            {
                E7_ARMS_DONE.store(true, Ordering::Relaxed);
            }
        }
        // One-shot boot diagnostic: report what task 0 (init) did and how
        // many tasks are live, so a quiet boot can be told apart from a
        // crashed one. Runs ONCE after boot — the per-iteration repetition
        // interleaved with the shell prompt and re-read /etc/init.rc on
        // every idle pass.
        if !boot_stats_sent {
            let code = booted.proc.exit_code(0);
            let live = booted.proc.task_count() as u32;
            // Show the exit code if the init task has exited, else
            // report 0xFEEDFACE as a "still running" sentinel (avoids
            // the confusing 0xFFFFFFFF from unwrap_or(-1)).
            let code_u32 = code.map(|c| c as u32).unwrap_or(0xFEEDu32);
            klog(b"[POSIX] loop exit0=", code_u32, b"");
            klog(b"[POSIX] loop tasks=", live, b"");
            // Probe the rootfs directly: open /etc/init.rc through the
            // VFS and report the errno (0 = ok). If the open succeeds,
            // report the script length. This isolates a data/transport
            // problem (corrupted block 0) from an init-applet logic one.
            //
            // NOT in the gate profile: this open+read is a ramdisk request,
            // the diagnostic runs after boot.rs wrote the identity line, and
            // the restore's wait reads that line as "this boot is finished".
            // Measured on -accel tcg: the driver was woken by this very read
            // when the pour checked its posture (state=1, waiting=65535), on
            // both attempts. The gate profile walked this rootfs already (it
            // staged the 512 KiB image through it), so the probe is dropped
            // there and kept everywhere else.
            if !gate {
                match booted.proc.vfs.open(0, "/etc/init.rc", aerosls_vfs::O_RDONLY, 0) {
                    Ok(fd) => {
                        let mut b = [0u8; 128];
                        match booted.proc.vfs.read(0, fd, &mut b) {
                            Ok(n) => klog(b"[POSIX] rc read=", n as u32, b""),
                            Err(e) => klog(b"[POSIX] rc read err=", e.code() as u32, b""),
                        }
                        booted.proc.vfs.close(0, fd).ok();
                    }
                    Err(e) => klog(b"[POSIX] rc open err=", e.code() as u32, b""),
                }
            } else {
                klog(b"[POSIX] rc probe=", 0, b"skipped (gate)");
            }
            // Report the root aerofs cache's device state (0 = Live;
            // otherwise the stale-reason code) so an EIO can be attributed
            // to a stale device vs. a parse failure.
            klog(b"[POSIX] aero state=", booted.proc.vfs.aerofs_state(), b"");
            /* Set LAST, not first: the gate profile's identity send is gated
             * on it (see the announcement comment), so the flag has to mean
             * "the diagnostic's own ramdisk I/O is done", not "the diagnostic
             * has started". */
            boot_stats_sent = true;
        }
        /* The dedicated Go gate image runs the fixture, not the E7 applet
         * suite. `irqtest` p4 deliberately kills its driver process and
         * relies on init respawning the environment; when the gate fixture
         * is the co-resident workload that kill orphans the Go child mid-run
         * and G1.6/G1.7 can never be read from one clean run. Ordinary and
         * E7 gate images keep the suite unchanged. */
        /* The gate profile runs no demo applet suite either: every applet
         * step is another read of this environment's ramdisk, and the
         * restore's pour needs the driver parked at the instant it checks —
         * the wait's "parked + announced" is only honest if nothing in this
         * boot is still reading. Measured on -accel tcg: with the suite
         * running, the applet reads woke drv.ramdisk.1 right after the
         * announcement and the pour refused by name on both attempts. The
         * gate's own workload is the Linux tenant (serviced by linux::service
         * above), and the gate image's init.rc is already the quiet one. */
        match if cfg!(feature = "e7_go_gate") || cfg!(feature = "e7_group_ckpt") || gate {
            None
        } else {
            booted.proc.run_next()
        } {
            Some(_) => {
                // Drain irqtest's pending output ring. The applet only
                // stores (ptr,len) of 'static byte strings and yields; this
                // pump emits them via the proven serial_write_raw (165)
                // path — task-context serial calls are dropped inside the
                // IRQ-delivery windows, pump-context calls never are.
                unsafe {
                    while crate::applets::IRQTEST_TX_HEAD
                        != crate::applets::IRQTEST_TX_TAIL
                    {
                        let (pp, ll) = crate::applets::IRQTEST_TX_RING
                            [crate::applets::IRQTEST_TX_HEAD as usize];
                        if !pp.is_null() && ll > 0 {
                            serial_write_raw(core::slice::from_raw_parts(pp, ll as usize));
                        }
                        crate::applets::IRQTEST_TX_HEAD =
                            (crate::applets::IRQTEST_TX_HEAD + 1) % 256;
                    }
                }
            }
            None => {
                // Quiesced — nothing runnable, nothing blocked. Park until
                // the kernel delivers work: a wake on ANY wired channel
                // (the console for typed input, the ramdisk for a blocked
                // task's device reply). Parking on the console channel
                // ONLY is wrong: a task blocked on a ramdisk read would
                // never see its reply — the message sits in the channel
                // queue while the sidecar sleeps (caught live: init
                // quiesced with its /etc/init.rc data never delivered).
                // The kernel wakes the park on any listed channel; a
                // spurious wake just re-runs the loop (drain_wakes + a
                // re-poll re-check everything).
                // The kernel wakes the park on any listed channel; a
                // spurious wake just re-runs the loop (drain_wakes + a
                // re-poll re-check everything). E7 increment 3: the Linux
                // children's forward channels join the set — a child's
                // request must wake us, not wait for an idle pass.
                let mut chans = [u32::MAX; 32];
                let mut n = 0usize;
                if let Some(c) = caps.console_chan {
                    chans[n] = c;
                    n += 1;
                }
                if let Some(r) = caps.ramdisk_chan_r {
                    chans[n] = r;
                    n += 1;
                }
                crate::linux::append_wait(&mut chans, &mut n);
                if n == 0 {
                    // No wired channels: spin (v1 debug only).
                    continue;
                }
                // E7 increment 24: a parked poll's finite deadline must
                // wake this loop even when no channel event arrives. The
                // helper returns TIMEOUT_NONE when nothing is pending on a
                // clock (blocking console reads and POSIX's -1), so the
                // quiesce park keeps its old shape in every other case.
                let mut timeout = crate::linux::next_wait_ns(&RealKernel);
                /* Keep the late-probe stage and the death-arm retries
                 * moving when the tracked children have nothing queued. */
                if timeout == TIMEOUT_NONE
                    && (e7_late_pending
                        || (e7_arms && !E7_ARMS_DONE.load(core::sync::atomic::Ordering::Relaxed)))
                {
                    timeout = 10_000_000;
                }
                let _ = RealKernel.wait(&chans[..n], timeout);
            }
        }
    }
}
