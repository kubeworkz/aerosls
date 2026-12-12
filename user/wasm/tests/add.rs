//! Host test for the interpreter core: the same `run_add` the sidecar image
//! calls, against the same hand-encoded module, on the host.
//!
//! This is the check that makes the image's `[wasm] PASS` line meaningful: if
//! the encoding or the wasmi wiring is wrong, it fails here in milliseconds
//! instead of on a boot.

use aerosls_wasm::{encoded::ADD_MODULE, run_add, RunError};

#[test]
fn the_hand_encoded_module_adds() {
    assert_eq!(run_add(ADD_MODULE, 2, 3).unwrap(), 5);
    assert_eq!(run_add(ADD_MODULE, -7, 7).unwrap(), 0);
    assert_eq!(run_add(ADD_MODULE, i32::MAX, 0).unwrap(), i32::MAX);
}

#[test]
fn a_bad_module_is_an_error_not_a_panic() {
    assert!(matches!(run_add(b"not a module", 1, 2), Err(RunError::Wasm(_))));
}

#[test]
fn a_module_without_add_is_named() {
    // A valid module with no `add` export: header + empty type/function
    // sections, an empty export section and an empty code section.
    const EMPTY: &[u8] = &[
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00, // header
        0x01, 0x01, 0x00, // type section: no types
        0x03, 0x01, 0x00, // function section: no functions
        0x07, 0x01, 0x00, // export section: no exports
        0x0A, 0x01, 0x00, // code section: no bodies
    ];
    assert!(matches!(run_add(EMPTY, 1, 2), Err(RunError::NoAddExport)));
}
