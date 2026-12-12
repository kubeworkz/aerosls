//! The AeroSLS init sidecar (`aerosls.init.v1`) — Phase 5 system orchestrator.
//!
//! This crate is the first sidecar the kernel spawns after boot.  It:
//!
//! 1. Parses the Boot Info Block to resolve initial capabilities.
//! 2. Initialises the heap from the budget MEM cap.
//! 3. Reads the device registry (kernel-populated PCI enumeration table).
//! 4. Spawns the Device Manager via `create_sidecar` (SYS_SLS_CREATE_SIDECAR).
//! 5. Sends the device registry snapshot over the parent channel.
//! 6. Waits for the Device Manager's "devices ready" signal.
//! 7. Spawns the POSIX sidecar (and optionally WASM/Lisp runtimes).
//! 8. Parks in the scheduler event loop.
//!
//! # Modules
//!
//! - `heap`       — bump allocator over the budget region.
//! - `devreg`     — device registry parser (reads the kernel-populated table).
//! - `chan`       — thin channel helpers over the `Kernel` trait.
//! - `demo`       — the demo server loop: blocking wait/send + the finite-
//!                 deadline Device Manager handshake, plus the watchdog
//!                 respawn (bounded backoff, crash-loop breaker) that
//!                 self-heals a dead DM (the Phase 5 "real sidecar
//!                 workload" proof).
//! - `entry`      — the `extern "C"` entry point (feature `target`).
//! - `sim`        — host-side fake kernel for testing.

#![cfg_attr(not(test), no_std)]

extern crate alloc;

// The cold import drives the real kernel (`RealKernel`) and is reached only
// from `entry`, so it exists on the target build alone. On the host test build
// the crate has no `RealKernel`, and gating this module here is what lets
// `cargo test -p aerosls-init` compile and use the test harness's allocator
// instead of `entry`'s target-only one.
#[cfg(feature = "target")]
pub mod app_import;
pub mod app_warm;
pub mod chan;
pub mod demo;
pub mod dm_manifest;
pub mod env_manager;
pub mod heap;
pub mod posix_manifest;
pub mod ramdisk_manifest;
pub mod net_manifest;
pub mod wasm_manifest;

#[cfg(feature = "target")]
mod entry;

/// The one copy of the serial-write syscall: compiled for every build (the
/// target issues `SYS_SLS_SERIAL_WRITE`, a host build gets the no-op), so the
/// modules that log do not each carry its register-clobber asm.
mod serial;

#[cfg(test)]
pub mod sim;

/// The device-registry wire format lives in `aerosls_proto` (shared with
/// the Device Manager sidecar, which parses the same table from the MEM
/// cap init grants it); re-export the module so `crate::devreg::*` keeps
/// working exactly as before.
pub use aerosls_proto::devreg;
pub use chan::{ChannelError, InitChannel};
pub use heap::Bump;
