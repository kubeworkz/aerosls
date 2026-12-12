//! The WebAssembly sidecar flat binary (feature `target`).
//!
//! The real entry point is `_start` — the crt0 in the LIB (global_asm! in
//! entry.rs), placed at address 0 by wasm.ld. This crate root exists only so
//! cargo links the binary.

#![cfg_attr(target_os = "none", no_std)]
#![cfg_attr(target_os = "none", no_main)]

#[cfg(target_os = "none")]
extern crate aerosls_wasm;

#[cfg(not(target_os = "none"))]
fn main() {
    panic!("the wasm sidecar binary is only buildable for x86_64-unknown-none");
}
