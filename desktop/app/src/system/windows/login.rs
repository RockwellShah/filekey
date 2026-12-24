//! Opening at login: an entry among the person's own startup apps. Windows' Settings and Task Manager list those too, and keep apart
//! which of them are turned off there.

use crate::errand::command_line;
use filekey_core::{Error, Result};
use std::path::{Component, Path, Prefix};
use std::{env, fs};
use windows::Win32::Storage::FileSystem::GetDriveTypeW;
use windows::Win32::System::WindowsProgramming::DRIVE_FIXED;
use windows::core::HSTRING;
use windows_registry::CURRENT_USER;

const ENTRIES: &str = r"Software\Microsoft\Windows\CurrentVersion\Run";
const SWITCHES: &str = r"Software\Microsoft\Windows\CurrentVersion\Explorer\StartupApproved\Run";
const NAME: &str = "FileKey";

/// Where it stays is on a disk of the computer's own, and not among the temporary files, which is where a program runs that's opened
/// right in a .zip.
pub fn is_installed() -> bool {
    let Ok(program) = env::current_exe().and_then(fs::canonicalize) else { return false };
    !fs::canonicalize(env::temp_dir()).is_ok_and(|folder| program.starts_with(folder)) && is_on_fixed_disk(&program)
}

fn is_on_fixed_disk(path: &Path) -> bool {
    let Some(Component::Prefix(prefix)) = path.components().next() else { return false };
    let (Prefix::Disk(letter) | Prefix::VerbatimDisk(letter)) = prefix.kind() else { return false };
    let root = HSTRING::from(format!(r"{}:\", char::from(letter)));
    // SAFETY: It only reads the name.
    unsafe { GetDriveTypeW(&root) == DRIVE_FIXED }
}

pub fn is_on() -> bool {
    let entry = CURRENT_USER.open(ENTRIES).and_then(|entries| entries.get_string(NAME));
    let switch = CURRENT_USER.open(SWITCHES).and_then(|switches| switches.get_bytes(NAME));
    entry.is_ok() && switch.map_or(true, |switch| is_enabled(&switch))
}

/// The first byte is an odd number for what's turned off. The rest is when that was.
fn is_enabled(switch: &[u8]) -> bool {
    switch.first().is_none_or(|first| first % 2 == 0)
}

pub fn set(on: bool) -> Result<()> {
    let failed = |why: String| Error::new("autostart", why);
    let program = env::current_exe().map_err(|e| failed(filekey_core::os_message(&e)))?;
    let command =
        command_line(&program, "at-login").ok_or_else(|| failed("the folder that FileKey is in can't be used for that".into()))?;
    // Turned on here, it's on, whatever was said there before.
    let changed = remove(SWITCHES).and_then(|()| match on {
        true => CURRENT_USER.create(ENTRIES)?.set_string(NAME, &command),
        false => remove(ENTRIES),
    });
    changed.map_err(|e| failed(e.message()))
}

/// Remove FileKey's value from `key`, if it's there.
fn remove(key: &str) -> windows_registry::Result<()> {
    let Ok(key) = CURRENT_USER.options().read().write().open(key) else { return Ok(()) };
    if key.get_type(NAME).is_err() { Ok(()) } else { key.remove_value(NAME) }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn windows_settings_can_turn_it_off() {
        assert!(is_enabled(&[2, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0]) && is_enabled(&[6, 0]) && is_enabled(&[]));
        assert!(!is_enabled(&[3, 0, 0, 0, 0xA0, 0x12, 0x5C, 0x1B, 0x0E, 0x4D, 0xDB, 1]) && !is_enabled(&[7]));
    }

    #[test]
    fn a_shared_folder_isnt_where_it_stays() {
        assert!(!is_on_fixed_disk(Path::new(r"\\server\share\FileKey.exe")) && !is_on_fixed_disk(Path::new("FileKey.exe")));
        assert!(is_on_fixed_disk(Path::new(r"C:\FileKey.exe")) && is_on_fixed_disk(Path::new(r"\\?\C:\FileKey.exe")));
    }
}
