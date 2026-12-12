//! The sidecar entry point over the real kernel ABI (cargo feature `target`).
//!
//! 1. crt0 (`src/crt0.S`, at address 0 by wasm.ld) hands us the BootInfo
//!    pointer in `rdi`.
//! 2. Find the `budget` MEM cap and make the region it names the heap. This
//!    is the e1000 driver's pattern, for the same reason: a sidecar's memory
//!    is the budget the kernel stamped at create, identity-mapped at its
//!    physical base, and a fixed `.bss` arena is a size the manifest cannot
//!    negotiate. `wasmi` needs an allocator the moment it parses a module
//!    (the arena, the store, the module's own evidence), so the region must
//!    outlast the run.
//! 3. A region below [`HEAP_FLOOR`] is a NAMED failure before anything is
//!    built: `[wasm] FAIL: budget too small: ...`. The same is true if the
//!    arena runs out mid-run — the allocator writes `[wasm] FAIL: heap
//!    exhausted: ...` before it answers null. Both lines exist so a boot log
//!    says WHICH size was too small, instead of a bare allocation abort.
//! 4. Run the hand-encoded module and write ONE line — `[wasm] PASS` with
//!    the guest's own arithmetic — to the kernel serial log
//!    (`SYS_SLS_SERIAL_WRITE`, 165), the line a boot gate can grep.
//! 5. A failure writes `[wasm] FAIL: <reason>` and `#UD`s, so the kernel
//!    kills the process instead of leaving a half-built runtime parked. A
//!    successful run yields (`SYS_YIELD`, 300) forever: an idle sidecar must
//!    not spin, and v1 has nothing to serve yet.

use aerosls_proto::bootinfo::BootInfo;
use aerosls_proto::kabi::CAP_MEM;

use crate::encoded::ADD_MODULE;
use crate::engine::run_add;
use crate::HEAP_FLOOR;

/// Kernel serial log (`SYS_SLS_SERIAL_WRITE`, 165) — the boot log a gate greps.
const SYS_SERIAL_WRITE: u64 = 165;
/// `SYS_YIELD` (300) — the v1 idle loop's pace.
const SYS_YIELD: u64 = 300;

/// The allocator over the budget region: a bump pointer, because wasmi frees
/// only at teardown and this sidecar runs one module, once. `base` 0 means
/// "not initialised", which cannot happen after `rust_entry` refuses a BIB
/// with no budget cap.
struct Bump {
    base: usize,
    len: usize,
    used: usize,
}

impl Bump {
    const fn new() -> Self {
        Bump { base: 0, len: 0, used: 0 }
    }
    unsafe fn init(&mut self, base: usize, len: usize) {
        self.base = base;
        self.len = len;
        self.used = 0;
    }
    unsafe fn alloc(&mut self, size: usize, align: usize) -> *mut u8 {
        let a = align.max(1);
        let used = (self.used + a - 1) & !(a - 1);
        let end = used.checked_add(size).unwrap_or(usize::MAX);
        if self.base == 0 || end > self.len {
            // Named: this is the line a short budget must produce. The panic
            // that follows (alloc's handler) says the same thing in its own
            // words; this one carries the numbers.
            klog_fmt(core::format_args!(
                "[wasm] FAIL: heap exhausted: used {:#x} of {:#x} budget bytes, wanted {:#x} more\n",
                self.used, self.len, size
            ));
            return core::ptr::null_mut();
        }
        self.used = end;
        (self.base as *mut u8).add(used)
    }
}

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
#[allow(static_mut_refs)]
pub extern "C" fn rust_entry(bib_ptr: *const u8) -> ! {
    klog!(
        "[wasm] rust_entry (wasm.wasm.0) — wasmi {} interpreter, no JIT\n",
        "0.31"
    );

    // ── the heap is the budget MEM cap, not a .bss array ─────────────────
    // The kernel stamped this region's size at create, and the manifest is
    // where a size belongs: a sidecar that asks for 8 MiB gets 8 MiB, and one
    // that gets 32 KiB learns it in one named line.
    let bib = match unsafe { BootInfo::from_raw(bib_ptr) } {
        Ok(b) => b,
        Err(e) => die(core::format_args!("BIB parse error: {e:?}")),
    };
    let Some(budget) = bib.find_cap(CAP_MEM, "budget") else {
        die(core::format_args!("no budget MEM cap in the BIB"));
    };
    if budget.base == 0 {
        die(core::format_args!("budget MEM cap has no base address"));
    }
    let len = match usize::try_from(budget.len) {
        Ok(n) => n,
        Err(_) => die(core::format_args!("budget MEM cap length {:#x} does not fit this target", budget.len)),
    };
    if len < HEAP_FLOOR {
        die(core::format_args!(
            "budget too small: {len} bytes at {:#x}, the runtime needs at least {HEAP_FLOOR}",
            budget.base
        ));
    }
    klog!(
        "[wasm] budget: base={:#x} len={:#x} ({} KiB)\n",
        budget.base, budget.len, len / 1024
    );
    unsafe { HEAP.init(budget.base as usize, len) };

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
