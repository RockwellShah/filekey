//! What Windows shows of a part of FileKey, in its file's Properties and in the Task Manager. The build scripts of those parts use it.

use std::path::{Path, PathBuf};

/// A file next to this one, as the resource compiler wants it. Only the program has any.
#[allow(dead_code)]
pub fn part(name: &str) -> String {
    let part = Path::new(env!("CARGO_MANIFEST_DIR")).join("../windows").join(name);
    println!("cargo::rerun-if-changed={}", part.display());
    part.display().to_string().replace('\\', "/")
}

/// The list for the resource compiler: `file`, which is a program or a library, does `what`. `more` are other lines of the list.
pub fn describe(file: &str, what: &str, version: &str, more: &str) -> PathBuf {
    let numbers = env!("CARGO_PKG_VERSION").replace('.', ",");
    let kind = if file.ends_with(".exe") { 1 } else { 2 };
    let text = format!(
        r#"{more}
1 VERSIONINFO
FILEVERSION {numbers},0
PRODUCTVERSION {numbers},0
FILEOS 0x40004
FILETYPE {kind}
BEGIN
  BLOCK "StringFileInfo"
  BEGIN
    BLOCK "040904b0"
    BEGIN
      VALUE "FileDescription", "{what}"
      VALUE "FileVersion", "{version}"
      VALUE "InternalName", "{file}"
      VALUE "LegalCopyright", "FileKey. GPL-3.0-or-later."
      VALUE "OriginalFilename", "{file}"
      VALUE "ProductName", "FileKey"
      VALUE "ProductVersion", "{version}"
    END
  END
  BLOCK "VarFileInfo"
  BEGIN
    VALUE "Translation", 0x409, 0x4b0
  END
END
"#
    );
    let list = PathBuf::from(std::env::var_os("OUT_DIR").expect("a folder")).join("description.rc");
    std::fs::write(&list, text).expect("a description for Windows");
    list
}
