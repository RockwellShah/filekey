//! address FOLDER: adds the package that's in a folder, with each way to write where that is, and removes it again.
#[cfg(not(windows))]
fn main() {}

#[cfg(windows)]
fn main() {
    use std::fmt::Write;
    use std::path::Path;
    use windows::Foundation::Uri;
    use windows::Management::Deployment::{AddPackageOptions, PackageManager};
    use windows::core::{Error, HSTRING, Result};
    fn escape(path: &str, all: bool) -> String {
        let mut text = String::from("file:///");
        for c in path.chars() {
            let mut bytes = [0; 4];
            match c {
                '\\' => text.push('/'),
                'A'..='Z' | 'a'..='z' | '0'..='9' | ':' | '-' | '.' | '_' | '~' => text.push(c),
                _ if !all && c != '%' && c != '#' && c != '?' => text.push(c),
                _ => c.encode_utf8(&mut bytes).bytes().for_each(|byte| write!(text, "%{byte:02X}").unwrap()),
            }
        }
        text
    }
    fn try_it(package: &str, folder: &str) -> Result<String> {
        let packages = PackageManager::new()?;
        let options = AddPackageOptions::new()?;
        let address = |text: &str| Uri::CreateUri(&HSTRING::from(text));
        options.SetExternalLocationUri(&address(folder)?)?;
        let result = packages.AddPackageByUriAsync(&address(package)?, &options)?.join()?;
        result.ExtendedErrorCode()?.ok().map_err(|e| Error::new(e.code(), result.ErrorText().unwrap_or_default().to_string_lossy()))?;
        let mut there = String::from("nowhere");
        for package in packages.FindPackagesByUserSecurityId(&HSTRING::new())? {
            let id = package.Id()?;
            if id.Name()? == "app.filekey.FileKey" {
                there = package.EffectiveExternalPath()?.to_string_lossy();
                let _ = packages.RemovePackageAsync(&id.FullName()?)?.join()?;
            }
        }
        Ok(there)
    }
    let folder = std::env::args().nth(1).unwrap();
    let package = Path::new(&folder).join("FileKey.msix").display().to_string();
    for (form, folder_text, package_text) in [
        ("all escaped", escape(&folder, true), escape(&package, true)),
        ("only % and #", escape(&folder, false), escape(&package, false)),
        ("as it is", folder.clone(), package.clone()),
        ("folder as it is", folder.clone(), escape(&package, true)),
    ] {
        match try_it(&package_text, &folder_text) {
            Ok(there) => println!("   {form}: {}", if there == folder { "fine".into() } else { format!("WRONG {there}") }),
            Err(e) => println!("   {form}: FAILS {:?} {}", e.code(), e.message().lines().next().unwrap_or_default()),
        }
    }
}
