//! One WebAssembly module, in its binary form — no `.wat` parser, no
//! build-time assembler, no `wat` crate.
//!
//! The module is the smallest thing that proves the interpreter works:
//!
//! ```wat
//! (module
//!   (func (export "add") (param i32 i32) (result i32)
//!     local.get 0
//!     local.get 1
//!     i32.add))
//! ```
//!
//! Every byte is written out below with the section it belongs to, because a
//! hand-encoded module is exactly the kind of artifact that rots without a
//! comment (and `tests/add.rs` compiles it, so a wrong byte fails there and
//! not on a boot).

/// `(module (func (export "add") (param i32 i32) (result i32) local.get 0
/// local.get 1 i32.add))`, encoded by hand.
pub const ADD_MODULE: &[u8] = &[
    // ── header ───────────────────────────────────────────────────────────
    0x00, 0x61, 0x73, 0x6D, // "\0asm"
    0x01, 0x00, 0x00, 0x00, // version 1
    // ── type section (1): one type, (i32, i32) -> i32 ────────────────────
    0x01, 0x07, // id 1, payload 7 bytes
    0x01, // 1 type
    0x60, // functype
    0x02, 0x7F, 0x7F, // 2 params, both i32
    0x01, 0x7F, // 1 result, i32
    // ── function section (3): one function, type 0 ──────────────────────
    0x03, 0x02, // id 3, payload 2 bytes
    0x01, 0x00, // 1 function, type index 0
    // ── export section (7): "add" -> function 0 ─────────────────────────
    0x07, 0x07, // id 7, payload 7 bytes
    0x01, // 1 export
    0x03, b'a', b'd', b'd', // name "add"
    0x00, 0x00, // kind 0 (function), index 0
    // ── code section (10): one body ─────────────────────────────────────
    0x0A, 0x09, // id 10, payload 9 bytes
    0x01, // 1 body
    0x07, // body 7 bytes
    0x00, // 0 local declarations
    0x20, 0x00, // local.get 0
    0x20, 0x01, // local.get 1
    0x6A, // i32.add
    0x0B, // end
];
