//! FileKey as a package, which is how it gets into Windows 11's own right-click menu. There's nothing in the package but a description
//! (windows/AppxManifest.xml). The installer starts FileKey for adding it and for removing it, and where Windows doesn't take it, it
//! puts FileKey into the older menu instead.

use super::{NAME, use_terminal};
use std::env;
use std::ffi::OsStr;
use std::fmt::Write;
use std::path::Path;
use std::process::ExitCode;
use std::sync::mpsc::channel;
use std::thread;
use std::time::Duration;
use windows::Foundation::Uri;
use windows::Management::Deployment::{AddPackageOptions, DeploymentProgress, DeploymentResult, PackageManager};
use windows::Win32::Foundation::{E_INVALIDARG, ERROR_TIMEOUT};
use windows::core::{Error, HSTRING, Result};
use windows_future::IAsyncOperationWithProgress;

/// Windows does it in a service of its own, usually within a few seconds.
const PATIENCE: Duration = Duration::from_secs(60);

/// Do what the installer asks for, if that's what `option` is.
pub fn for_installer(option: &OsStr) -> Option<ExitCode> {
    let work = match option.to_str()? {
        "--add-package" => add,
        "--remove-package" => remove,
        _ => return None,
    };
    let (tell, told) = channel();
    thread::spawn(move || tell.send(work()));
    let done = told.recv_timeout(PATIENCE).unwrap_or_else(|_| Err(ERROR_TIMEOUT.into()));
    Some(done.map_or_else(
        |e| {
            use_terminal();
            eprintln!("{e}");
            ExitCode::FAILURE
        },
        |()| ExitCode::SUCCESS,
    ))
}

/// Add FileKey.msix, or update what's there to it. It's next to this program, which is what it describes.
fn add() -> Result<()> {
    let program = env::current_exe()?;
    let folder = program.parent().ok_or(E_INVALIDARG)?;
    let options = AddPackageOptions::new()?;
    options.SetExternalLocationUri(&address(folder)?)?;
    options.SetForceUpdateFromAnyVersion(true)?;
    // Windows runs the item in a process of its own, and that may still be there.
    options.SetForceTargetAppShutdown(true)?;
    let packages = PackageManager::new()?;
    let added = packages.AddPackageByUriAsync(&address(&folder.join("FileKey.msix"))?, &options).and_then(finish);
    // One from before does as well.
    added.or_else(|e| if find(&packages)?.is_some() { Ok(()) } else { Err(e) })
}

fn remove() -> Result<()> {
    let packages = PackageManager::new()?;
    find(&packages)?.map_or(Ok(()), |name| packages.RemovePackageAsync(&name).and_then(finish))
}

/// The whole name of FileKey's package, if this person has it.
fn find(packages: &PackageManager) -> Result<Option<HSTRING>> {
    for package in packages.FindPackagesByUserSecurityId(&HSTRING::new())? {
        let id = package.Id()?;
        if id.Name()? == NAME {
            return id.FullName().map(Some);
        }
    }
    Ok(None)
}

fn finish(work: IAsyncOperationWithProgress<DeploymentResult, DeploymentProgress>) -> Result<()> {
    let result = work.join()?;
    result.ExtendedErrorCode()?.ok().map_err(|e| Error::new(e.code(), result.ErrorText().unwrap_or_default().to_string_lossy()))
}

fn address(path: &Path) -> Result<Uri> {
    Uri::CreateUri(&HSTRING::from(address_text(path.to_str().ok_or(E_INVALIDARG)?)))
}

/// A path as an address has it, where some letters mean something else.
fn address_text(path: &str) -> String {
    let mut text = String::from("file:///");
    for byte in path.bytes() {
        match byte {
            b'\\' => text.push('/'),
            b'A'..=b'Z' | b'a'..=b'z' | b'0'..=b'9' | b':' | b'-' | b'.' | b'_' | b'~' => text.push(byte.into()),
            _ => write!(text, "%{byte:02X}").expect("a string takes anything"),
        }
    }
    text
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_folder_with_any_name_has_an_address() {
        assert_eq!(address_text(r"C:\Users\Jürgen #1\100% (new)"), "file:///C:/Users/J%C3%BCrgen%20%231/100%25%20%28new%29");
        assert!(address(Path::new(r"C:\Users\Jürgen #1\100% (new)")).is_ok());
    }
}
