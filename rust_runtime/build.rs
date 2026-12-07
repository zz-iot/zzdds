use std::env;
use std::path::PathBuf;

fn main() {
    println!("cargo:rerun-if-env-changed=ZZDDS_LIB_DIR");

    let lib_dir = if let Ok(dir) = env::var("ZZDDS_LIB_DIR") {
        PathBuf::from(dir)
    } else {
        let manifest_dir = PathBuf::from(env::var("CARGO_MANIFEST_DIR").unwrap());
        // Installed layout: zig-out/rust/zzdds -> zig-out/lib
        manifest_dir.join("..").join("..").join("lib")
    };

    if lib_dir.exists() {
        println!("cargo:rustc-link-search=native={}", lib_dir.display());
    }
    println!("cargo:rustc-link-lib=zzdds");
}
