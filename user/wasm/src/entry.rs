//! The sidecar entry point over the real kernel ABI (cargo feature `target`).
//!
//! 1. crt0 (`src/crt0.S`, at address 0 by wasm.ld) hands us the BootInfo
//!    pointer in `rdi`. This first image ignores it: the module needs no
//!    capability, no channel and no device.
//! 2. Install the static heap. `wasmi` needs an allocator the moment it
//!    parses a module (the arena, the store, the module's evidence), and a
//!    sidecar has no allocator unless it makes one. The arena lives in
//!    `.bss`; the kernel's loader zeroes it, so it starts empty.
//! 3. Run the hand-encoded module and write ONE line — `[wasm] PASS` with
//!    the guest's own arithmetic — to the kernel serial log
//!    (`SYS_SLS_SERIAL_WRITE`, 165), the line a boot gate can grep.
//! 4. A failure writes `[wasm] FAIL: <reason>` and `#UD`s, so the kernel
//!    kills the process instead of leaving a half-built runtime parked. A
//!    successful run yields (`SYS_YIELD`, 300) forever: an idle sidecar must
//!    not spin, and v1 has nothing to serve yet.

use crate::encoded::ADD_MODULE;
use crate::engine::run_add;

/// Kernel serial log (`SYS_SLS_SERIAL_WRITE`, 165) — the boot log a gate greps.
const SYS_SERIAL_WRITE: u64 = 165;
/// `SYS_YIELD` (300) — the v1 idle loop's pace.
const SYS_YIELD: u64 = 300;

/// The heap `wasmi` allocates from: a fixed `.bss` arena. 1 MiB holds the
/// interpreter's arena for the small modules this sidecar runs today. It is
/// deliberately static — sizing it from a budget MEM cap is the manifest
/// step this crate has not taken yet, and a fixed arena that runs out is a
/// `[wasm] FAIL: out of memory` line, not a silent truncation.
const HEAP_BYTES: usize = 1024 * 1024;

struct Bump {
    used: usize,
}

impl Bump {
    const fn new() -> Self {
        Bump { used: 0 }
    }
    unsafe fn alloc(&mut self, size: usize, align: usize) -> *mut u8 {
        let a = align.max(1);
        let used = (self.used + a - 1) & !(a - 1);
        let end = used.checked_add(size).unwrap_or(usize::MAX);
        if end > HEAP_BYTES {
            return core::ptr::null_mut();
        }
        self.used = end;
        core::ptr::addr_of_mut!(ARENA).cast::<u8>().add(used)
    }
}

#[allow(static_mut_refs)]
static mut ARENA: [u8; HEAP_BYTES] = [0u8; HEAP_BYTES];
static mut HEAP: Bump = Bump::new();

struct BumpAlloc;

unsafe impl core::alloc::GlobalAlloc for BumpAlloc {
    #[allow(static_mut_refs)]
    unsafe fn alloc(&self, layout: core::alloc::Layout) -> *mut u8 {
        unsafe { HEAP.alloc(layout.size(), layout.align()) }
    }
    unsafe fn dealloc(&self, _ptr: *mut u8, _layout: core::alloc::Layout) {}
}

#[global_allocator]
static GLOBAL_ALLOC: BumpAlloc = BumpAlloc;

core::arch::global_asm!(include_str!("crt0.S"), options(att_syntax));

/// LTO-proof serial write — the e1000 driver's exact pattern: copy into a
/// `#[used]` static buffer, then one raw syscall.
#[allow(static_mut_refs)]
fn serial_write(msg: &[u8]) {
    #[used]
    static mut BUF: [u8; 384] = [0u8; 384];
    let n = msg.len().min(383);
    unsafe {
        core::ptr::copy_nonoverlapping(msg.as_ptr(), BUF.as_mut_ptr(), n);
        BUF[n] = 0;
        core::arch::asm!(
            "syscall",
            inlateout("rax") SYS_SERIAL_WRITE => _,
            inlateout("rdi") BUF.as_ptr() => _,
            inlateout("rdx") (n as u64) => _,
            lateout("rcx") _, lateout("r11") _, lateout("rsi") _, lateout("r8") _, lateout("r9") _, lateout("r10") _,
            options(nostack),
        );
    }
}

/// Formatted log: `core::fmt::write` into a stack buffer, one syscall per line.
fn klog_fmt(args: core::fmt::Arguments) {
    struct Out<'a> {
        buf: &'a mut [u8],
        pos: usize,
    }
    impl core::fmt::Write for Out<'_> {
        fn write_str(&mut self, s: &str) -> core::fmt::Result {
            let free = self.buf.len() - self.pos;
            let n = s.len().min(free);
            self.buf[self.pos..self.pos + n].copy_from_slice(&s.as_bytes()[..n]);
            self.pos += n;
            Ok(())
        }
    }
    let mut b = [0u8; 384];
    let mut o = Out { buf: &mut b, pos: 0 };
    let _ = core::fmt::write(&mut o, args);
    let pos = o.pos;
    drop(o);
    serial_write(&b[..pos]);
}

macro_rules! klog {
    ($($t:tt)*) => {
        klog_fmt(core::format_args!($($t)*))
    };
}

/// Panic handler: dump to the kernel serial log, then #UD (ring 3) so the
/// kernel kills the process — the e1000 driver's exact pattern.
#[panic_handler]
fn panic(info: &core::panic::PanicInfo) -> ! {
    use core::fmt::Write as _;
    struct PanicBuf {
        buf: [u8; 256],
        pos: usize,
    }
    impl core::fmt::Write for PanicBuf {
        fn write_str(&mut self, s: &str) -> core::fmt::Result {
            let room = &mut self.buf[self.pos..];
            let n = s.len().min(room.len());
            room[..n].copy_from_slice(&s.as_bytes()[..n]);
            self.pos += n;
            Ok(())
        }
    }
    let mut b = PanicBuf { buf: [0u8; 256], pos: 0 };
    let _ = core::write!(&mut b, "[wasm PANIC] {info}");
    unsafe {
        core::arch::asm!(
            "syscall",
            inlateout("rax") SYS_SERIAL_WRITE => _,
            inlateout("rdi") b.buf.as_ptr() => _,
            inlateout("rdx") b.pos as u64 => _,
            lateout("rcx") _, lateout("r11") _, lateout("rsi") _, lateout("r8") _, lateout("r9") _, lateout("r10") _,
            options(nostack),
        );
    }
    unsafe { core::arch::asm!("ud2"); }
    loop {}
}

/// Fatal: log, then #UD in ring 3 — the kernel must kill the process.
fn die(reason: core::fmt::Arguments) -> ! {
    klog!("[wasm] FAIL: ");
    klog_fmt(reason);
    klog!("\n");
    unsafe { core::arch::asm!("ud2"); }
    loop {}
}

#[no_mangle]
pub extern "C" fn rust_entry(_bib_ptr: *const u8) -> ! {
    klog!(
        "[wasm] rust_entry (wasm.wasm.0) — wasmi {} interpreter, no JIT\n",
        "0.31"
    );

    // The guest's own arithmetic is the proof this ran: 2 + 3 = 5 came out of
    // the interpreter, not out of the log line.
    match run_add(ADD_MODULE, 2, 3) {
        Ok(5) => klog!("[wasm] PASS: add(2,3)=5 from {} bytes of wasm\n", ADD_MODULE.len()),
        Ok(other) => die(core::format_args!("add(2,3) returned {other}, expected 5")),
        Err(e) => die(core::format_args!("{e}")),
    }

    loop {
        unsafe {
            core::arch::asm!(
                "syscall",
                inlateout("rax") SYS_YIELD => _,
                lateout("rcx") _, lateout("r11") _,
                options(nostack),
            );
        }
    }
}
