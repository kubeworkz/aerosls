//! The wasmi core: compile bytes, instantiate without imports, call `add`.
//!
//! This is the whole host surface a portable interpreter needs from the
//! sidecar: an allocator, and somewhere to put the result. Nothing here
//! opens a file, maps a page, creates a thread, or asks the kernel anything.

use wasmi::{Engine, Linker, Module, Store};

/// Why a module did not produce a result.
///
/// `wasmi::Error` carries the parser/validator/linker reasons; a missing or
/// mistyped export is its own case so the caller can say which contract the
/// module broke. `Display` is implemented with `core::fmt`, so this works
/// without `std`.
#[derive(Debug)]
pub enum RunError {
    /// `wasmi` refused the bytes (bad header, bad section, bad code).
    Wasm(wasmi::Error),
    /// The call started and trapped (division by zero, out-of-bounds, ...).
    Trap(wasmi::core::Trap),
    /// The module compiled but does not export `add(i32, i32) -> i32`.
    NoAddExport,
}

impl core::fmt::Display for RunError {
    fn fmt(&self, f: &mut core::fmt::Formatter<'_>) -> core::fmt::Result {
        match self {
            RunError::Wasm(e) => write!(f, "wasm: {e}"),
            RunError::Trap(t) => write!(f, "wasm: trap: {t}"),
            RunError::NoAddExport => f.write_str("wasm: module has no add(i32, i32) -> i32 export"),
        }
    }
}

/// Run `add(a, b)` from `module_bytes` and return what the guest computed.
///
/// `module_bytes` must be a complete Wasm binary with no imports. The engine
/// is the interpreter (`Engine::default()` with no compiler), and the store
/// carries unit host data because this module has no host functions.
pub fn run_add(module_bytes: &[u8], a: i32, b: i32) -> Result<i32, RunError> {
    let engine = Engine::default();
    let module = Module::new(&engine, module_bytes).map_err(RunError::Wasm)?;
    let mut store = Store::new(&engine, ());
    let linker = Linker::new(&engine);
    let instance = linker
        .instantiate(&mut store, &module)
        .map_err(RunError::Wasm)?
        .start(&mut store)
        .map_err(RunError::Wasm)?;
    let add = instance
        .get_typed_func::<(i32, i32), i32>(&mut store, "add")
        .map_err(|_| RunError::NoAddExport)?;
    add.call(&mut store, (a, b)).map_err(RunError::Trap)
}
