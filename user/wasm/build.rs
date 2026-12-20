// user/wasm/build.rs — links the wasm bin with wasm.ld (the flat-binary
// linker script: ENTRY(_start), .text._start at address 0). Same mechanism
// as user/e1000_driver/build.rs and user/network/build.rs.
fn main() {
    let ld = concat!(env!("CARGO_MANIFEST_DIR"), "/wasm.ld");
    println!("cargo:rustc-link-arg-bins=-T{ld}");
    println!("cargo:rerun-if-changed=wasm.ld");
    println!("cargo:rerun-if-changed=src/crt0.S");
}
