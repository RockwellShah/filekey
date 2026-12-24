//! Gives the library its description on Windows.

#[path = "../windows/describe.rs"]
mod describe;

fn main() {
    println!("cargo::rerun-if-changed=build.rs");
    if std::env::var_os("CARGO_CFG_WINDOWS").is_some() {
        let list = describe::describe("filekey_explorer.dll", "FileKey in File Explorer's menu", env!("CARGO_PKG_VERSION"), "");
        embed_resource::compile_for_cdylib(&list, embed_resource::NONE).manifest_required().expect("the library's description");
    }
}
