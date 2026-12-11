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
//!   a static heap, one run of the module, one `[wasm] PASS` line on the
//!   kernel serial log, then `SYS_YIELD` forever.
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

pub use engine::{run_add, RunError};
