//! Give the shared library a name. Without one, a program that links it
//! remembers the path it had then, and runs only from that folder.
fn main() {
    println!("cargo:rerun-if-changed=build.rs");
    match std::env::var("CARGO_CFG_TARGET_OS").as_deref() {
        Ok("linux" | "android" | "freebsd") => println!("cargo:rustc-link-arg=-Wl,-soname,libviewport_runtime.so"),
        Ok("macos") => println!("cargo:rustc-link-arg=-Wl,-install_name,@rpath/libviewport_runtime.dylib"),
        _ => {}
    }
}
