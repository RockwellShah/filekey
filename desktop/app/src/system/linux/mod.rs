//! Linux desktops' own ways.

mod bus;
mod copy;
mod desktop;
mod login;
mod passkeys;

pub use copy::{NAME, OnlyCopy, claim};
pub use desktop::Desktop;
pub use passkeys::Passkeys;

use crate::errand::Errand;
use slint::PhysicalPosition;
use std::ffi::OsString;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};
use std::{env, fs};

/// Answer in the terminal that FileKey was started in, as it does here anyway.
pub fn use_terminal() {}

/// What this copy is started for. A command line has room for a large selection here.
pub fn errand(arguments: impl Iterator<Item = OsString>) -> Option<Errand> {
    Errand::read(arguments)
}

/// End FileKey here and now, with nothing more of it run: what still waits in its windows and tasks can wait for each other when it's
/// taken apart, and then FileKey would never be gone.
pub fn exit(code: u8) -> ! {
    // SAFETY: It only ends the process.
    unsafe { libc::_exit(code.into()) }
}

/// The number that a window goes by here, for what goes over it. There's none that other programs know.
pub fn handle(_window: &slint::Window) -> Option<isize> {
    None
}

/// A window's icon is that of the program's entry among the applications.
pub fn dress(_window: &slint::Window) {}

fn home() -> Option<PathBuf> {
    env::home_dir().filter(|home| home.is_absolute())
}

/// A folder of the XDG Base Directory Specification: where `name` says, or else `usual` in the person's home.
fn base_folder(name: &str, usual: &str) -> Option<PathBuf> {
    env::var_os(name).map(PathBuf::from).filter(|folder| folder.is_absolute()).or_else(|| Some(home()?.join(usual)))
}

fn config_folder() -> Option<PathBuf> {
    base_folder("XDG_CONFIG_HOME", ".config")
}

/// Where FileKey's settings go.
pub fn settings_folder() -> Option<PathBuf> {
    Some(config_folder()?.join("filekey"))
}

/// Where FileKey keeps the record of what it's writing.
pub fn records_folder() -> Option<PathBuf> {
    Some(base_folder("XDG_STATE_HOME", ".local/state")?.join("filekey/scratch"))
}

/// The person's Documents folder.
pub fn documents() -> Option<PathBuf> {
    let home = home()?;
    let named = fs::read_to_string(config_folder()?.join("user-dirs.dirs")).ok().and_then(|text| documents_in(&text, &home));
    Some(named.unwrap_or_else(|| home.join("Documents"))).filter(|folder| folder.is_dir())
}

/// What `user-dirs.dirs` says, as `XDG_DOCUMENTS_DIR="$HOME/Documents"`.
fn documents_in(text: &str, home: &Path) -> Option<PathBuf> {
    let value = text.lines().find_map(|line| line.trim().strip_prefix("XDG_DOCUMENTS_DIR="))?.trim_matches('"');
    let folder = value.strip_prefix("$HOME/").map_or_else(|| PathBuf::from(value), |rest| home.join(rest));
    folder.is_absolute().then_some(folder)
}

/// The font for text in columns.
pub const MONOSPACE: &str = "monospace";

/// Where a window of this size goes to be in the middle of the screen in use. Desktops here place windows themselves.
pub fn middle_of_screen(_width: f32, _height: f32) -> Option<PhysicalPosition> {
    None
}

/// How tall the screen in use is, less what the desktop keeps for itself.
pub fn screen_height() -> Option<f32> {
    None
}

static SCREEN_READER: AtomicBool = AtomicBool::new(false);

/// Whether a screen reader is on.
pub fn has_screen_reader() -> bool {
    SCREEN_READER.load(Ordering::Relaxed)
}

fn set_screen_reader(on: bool) {
    SCREEN_READER.store(on, Ordering::Relaxed);
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_documents_folder_can_have_any_name() {
        let home = Path::new("/home/me");
        let named = |text| documents_in(text, home);
        assert_eq!(
            named("# A comment\nXDG_DESKTOP_DIR=\"$HOME/Bureau\"\nXDG_DOCUMENTS_DIR=\"$HOME/Mes documents\"\n"),
            Some(home.join("Mes documents"))
        );
        assert_eq!(named("XDG_DOCUMENTS_DIR=\"/data/papers\""), Some("/data/papers".into()));
        assert_eq!(named("XDG_DOCUMENTS_DIR=\"papers\""), None);
        assert_eq!(named(""), None);
    }
}
