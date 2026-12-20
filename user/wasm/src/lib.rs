//! AeroSLS WebAssembly sidecar (`wasm.wasm.0`) — the interpreter-only half of
//! the polyglot story, built for `x86_64-unknown-none`.
//!
//! ## Why an interpreter, and only an interpreter
//!
//! The kernel refuses a page that is writable and executable at the same time
//! (W^X; the shim repeats the refusal, `tests/linux_personality_check.sh`'s
//! H2 clause). A JIT — wasmtime, Wasmer's Cranelift, V8 — must write machine
//! code and then run it. It cannot run here, and that is a deliberate
//! property, not a gap to route around.
//!
//! So the runtime is `wasmi` 0.31 with every default feature turned off:
//! `default-features = false` drops `std`, and nothing enables `simd` or
//! `extra-checks`. What remains is the bytecode interpreter plus its arena,
//! which needs one thing from its host: an allocator. No page ever becomes
//! executable.
//!
//! ## What this crate is, today
//!
//! - [`run_add`] — the host-testable core: compile a module from bytes,
//!   instantiate it with no imports, and call its `add` export. It is the
//!   smallest useful wasmi use: `Engine`, `Module`, `Store`, `Linker`,
//!   `TypedFunc`, nothing else.
//! - [`encoded`] — one hand-assembled module in its binary form, so the
//!   crate needs no `.wat` parser and no build-time tool. The bytes are
//!   written out and commented in the module; they are also the image's
//!   payload, so a broken encoding is a failing boot line, not a silent
//!   no-op.
//! - `entry` (feature `target`) — the flat-binary sidecar: crt0 at address 0,
//!   a heap over the `budget` MEM cap the kernel stamped at create (the e1000
//!   driver's pattern), one run of the module, one `[wasm] PASS` line on the
//!   kernel serial log, then `SYS_YIELD` forever. A budget below
//!   [`HEAP_FLOOR`] is a named `[wasm] FAIL: budget too small` line, and so is
//!   an arena that runs out during the run.
//!
//! ## What it does not do yet
//!
//! It has no imports and no host functions, no module store, no way to load
//! a `.wasm` from the VFS, and no entry in the shipped archive. Each of those
//! is a manifest/ABI decision, not a wasmi one; the crate is the engine that
//! makes those decisions worth making.
//!
//! See `docs/AeroSLS-Polyglot-Nexus-Phase3-Design-v0.1.md` for the wider
//! polyglot design this sidecar is the first in-OS step of.

#![cfg_attr(not(test), no_std)]

extern crate alloc;

pub mod encoded;
pub mod engine;

#[cfg(feature = "target")]
mod entry;

/// The smallest budget region this image runs on: one compile, instantiate and
/// call of the built-in module, with headroom. It is a floor, not the size —
/// the heap is whatever the manifest's `budget` MEM cap grants, and this only
/// says where a region is too small to try at all.
///
/// The number is checked from both sides: `tests/heap.rs` measures the peak the
/// host allocator sees during the same `run_add` and fails if it comes within a
/// quarter of this floor, so a wasmi change that needs more memory reddens a
/// test instead of quietly eating a margin nobody watches.
pub const HEAP_FLOOR: usize = 64 * 1024;

pub use engine::{run_add, RunError};
