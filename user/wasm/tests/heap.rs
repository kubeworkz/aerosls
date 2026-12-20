//! What the interpreter actually costs, and why `HEAP_FLOOR` is the number it
//! is.
//!
//! The sidecar's heap is the `budget` MEM cap the kernel stamps at create, so
//! its size is a manifest decision — and a manifest that grants less than the
//! runtime needs must produce a named `[wasm] FAIL` line, not a bare
//! allocation abort. That only works if the floor is real: this test counts
//! every byte the same `run_add` asks for, through the test binary's own
//! allocator, and fails if the peak reaches three quarters of the floor.
//!
//! Scaling to the floor with a quarter to spare means a wasmi bump that grows
//! its arena by, say, 20% still passes here and only shrinks the margin — but
//! one that needs more than the floor can never pass unnoticed, because the
//! sidecar would refuse a region this test says is sufficient.
//!
//! The count is the HOST's: allocator headers, alignment padding and the
//! loader's own costs differ on the target. It is a floor with a margin, not
//! a promise to the byte — which is exactly why it is three quarters and not
//! 99%.

use std::alloc::{GlobalAlloc, Layout, System};
use std::sync::atomic::{AtomicUsize, Ordering};

use aerosls_wasm::{encoded::ADD_MODULE, run_add, HEAP_FLOOR};

struct Counting;

static LIVE: AtomicUsize = AtomicUsize::new(0);
static PEAK: AtomicUsize = AtomicUsize::new(0);

unsafe impl GlobalAlloc for Counting {
    unsafe fn alloc(&self, layout: Layout) -> *mut u8 {
        let p = unsafe { System.alloc(layout) };
        if !p.is_null() {
            let live = LIVE.fetch_add(layout.size(), Ordering::Relaxed) + layout.size();
            PEAK.fetch_max(live, Ordering::Relaxed);
        }
        p
    }
    unsafe fn dealloc(&self, p: *mut u8, layout: Layout) {
        LIVE.fetch_sub(layout.size(), Ordering::Relaxed);
        unsafe { System.dealloc(p, layout) }
    }
}

#[global_allocator]
static ALLOC: Counting = Counting;

#[test]
fn one_run_fits_the_floor_with_a_quarter_to_spare() {
    PEAK.store(LIVE.load(Ordering::Relaxed), Ordering::Relaxed);
    assert_eq!(run_add(ADD_MODULE, 2, 3).unwrap(), 5);
    let peak = PEAK.load(Ordering::Relaxed);
    eprintln!("run_add peak: {peak} bytes (floor {HEAP_FLOOR})");

    assert!(
        peak * 4 < HEAP_FLOOR * 3,
        "the interpreter's peak {peak} bytes is within a quarter of HEAP_FLOOR {HEAP_FLOOR}: \
         a budget region that passes the sidecar's floor check may no longer fit, and the \
         margin between 'named refusal' and 'heap exhausted' is gone. Raise HEAP_FLOOR and \
         the manifest's budget together."
    );
}
