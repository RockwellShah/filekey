//! FileKey as a package, which is what the Microsoft Store has (windows/AppxManifest.xml says what's in it). Windows itself installs a
//! package, updates and removes it, and has ways of its own for a few things that FileKey sees to when its own installer brought it.

use filekey_core::{Error, Result};
use windows::ApplicationModel::{Package, StartupTask, StartupTaskState};
use windows::Win32::Foundation::APPMODEL_ERROR_NO_PACKAGE;
use windows::Win32::Storage::Packaging::Appx::GetCurrentPackageFullName;
use windows::Win32::System::Recovery::{RESTART_NO_CRASH, RESTART_NO_HANG, RESTART_NO_REBOOT, RegisterApplicationRestart};
use windows::core::{h, w};

/// Whether this FileKey is one.
pub fn is_packaged() -> bool {
    let mut length = 0;
    // SAFETY: It only says how long the name is.
    unsafe { GetCurrentPackageFullName(&mut length, None) != APPMODEL_ERROR_NO_PACKAGE }
}

/// FileKey's page in the Microsoft Store, which has a button to update it if there's something newer.
pub fn store_page() -> Option<String> {
    let family = Package::Current().and_then(|package| package.Id()?.FamilyName()).ok()?;
    Some(format!("ms-windows-store://pdp/?PFN={family}"))
}

/// Be there again after an update. Windows waits with that until FileKey is started the next time (as the package asks it to), but before
/// Windows 11 24H2 it ends the one that runs.
pub fn stay_through_updates() {
    // SAFETY: Windows keeps a copy of the command line.
    let _ = unsafe { RegisterApplicationRestart(w!("--at-login"), RESTART_NO_CRASH | RESTART_NO_HANG | RESTART_NO_REBOOT) };
}

/// What Windows calls opening at login.
fn startup_task() -> windows::core::Result<StartupTask> {
    StartupTask::GetAsync(h!("FileKey"))?.join()
}

pub fn opens_at_login() -> bool {
    let state = startup_task().and_then(|task| task.State());
    state.is_ok_and(|state| matches!(state, StartupTaskState::Enabled | StartupTaskState::EnabledByPolicy))
}

pub fn set_open_at_login(on: bool) -> Result<()> {
    let set = || {
        let task = startup_task()?;
        if on { task.RequestEnableAsync()?.join() } else { task.Disable().and_then(|()| task.State()) }
    };
    let failed = |why: String| Err(Error::new("autostart", why));
    match set() {
        Err(e) => failed(e.message()),
        // An app can't turn on again what the person turned off there.
        Ok(StartupTaskState::DisabledByUser) if on => failed("it's turned off in Windows' Settings, under Apps > Startup".into()),
        Ok(StartupTaskState::DisabledByPolicy) if on => failed("whoever manages this computer has turned it off".into()),
        Ok(StartupTaskState::EnabledByPolicy) if !on => failed("whoever manages this computer has turned it on".into()),
        Ok(_) => Ok(()),
    }
}
