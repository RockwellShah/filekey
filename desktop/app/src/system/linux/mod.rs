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
use slint::fontique_012::fontique::GenericFamily;
use slint::fontique_012::shared_collection;
use slint::winit_030::WinitWindowAccessor;
use slint::winit_030::winit::raw_window_handle::{HasWindowHandle, RawWindowHandle};
use slint::{LogicalSize, PhysicalPosition, PhysicalSize, SharedString};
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

/// What encrypts here asks the processor what it can do.
pub fn can_encrypt() -> bool {
    true
}

/// Have large pieces of memory go back to Linux as soon as they're free. glibc begins that way, but once a folder with a great many files
/// has come by it keeps up to 64 MB for as long as FileKey runs, unless it's told not to change that (mallopt(3), M_MMAP_THRESHOLD).
pub fn keep_memory_low() {
    // SAFETY: It sets that and nothing else.
    #[cfg(target_env = "gnu")]
    unsafe {
        libc::mallopt(libc::M_MMAP_THRESHOLD, 128 * 1024);
    }
}

/// The small pieces go back too, now that the work is done.
pub fn give_back_memory() {
    // SAFETY: Only what's free goes.
    #[cfg(target_env = "gnu")]
    unsafe {
        libc::malloc_trim(0);
    }
}

/// The number that a window goes by here, for what goes over it. There's none that other programs know.
pub fn handle(_window: &slint::Window) -> Option<isize> {
    None
}

/// Whether it's the desktop that says where a window goes, and how large it is.
fn is_on_wayland(window: &slint::Window) -> bool {
    window.with_winit_window(|its| matches!(its.window_handle().map(|handle| handle.as_raw()), Ok(RawWindowHandle::Wayland(_))))
        == Some(true)
}

/// Whether a program can't put a window that's open in front of the others here, or bring one back that was minimized, while a new one
/// opens in front.
pub fn only_opens_in_front(window: &slint::Window) -> bool {
    is_on_wayland(window)
}

/// A window that can't be resized gets another size. It keeps `its_own`, and this gives whether it does: on Wayland the desktop can give it
/// another. GNOME's gives it an older one of its own once another window comes in front, and fills the screen with it when asked to, as
/// the title bar that the window library draws there offers.
pub fn keep_size(window: &slint::Window, its_own: LogicalSize, new: PhysicalSize) -> bool {
    let is_own = |size: PhysicalSize| {
        let size = size.to_logical(window.scale_factor());
        (size.width - its_own.width).abs() <= 1.0 && (size.height - its_own.height).abs() <= 1.0
    };
    if is_own(new) || !is_on_wayland(window) {
        return false;
    }
    window.with_winit_window(|its| {
        if its.is_maximized() {
            its.set_maximized(false);
        }
    });
    window.set_size(its_own);
    // A desktop that insists has the last word.
    is_own(window.size())
}

/// Give a new window that can't be resized its size again. Where the desktop draws no title bars, as GNOME on Wayland, the window library
/// draws one, but only once the window is there: its height comes off what's in the window, and it offers to make a window larger that
/// can't be, until it's told both once more. And of a window that was closed and is opened again there, Slint doesn't say that it can't be
/// resized. The icon is that of FileKey's entry among the applications.
pub fn dress(window: &slint::Window, fixed: Option<LogicalSize>) {
    if let Some(size) = fixed.filter(|_| is_on_wayland(window)) {
        window.set_size(size);
        window.with_winit_window(|its| {
            its.set_resizable(true);
            its.set_resizable(false);
        });
    }
}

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

/// The font for text in columns: the one that the desktop has for it, by its own name, since Slint takes "monospace" for a font's name.
pub fn monospace() -> SharedString {
    let mut fonts = shared_collection();
    let its = fonts.generic_families(GenericFamily::Monospace).next();
    its.and_then(|font| fonts.family_name(font)).unwrap_or("monospace").into()
}

/// Where a window of this size goes to be in the middle of the screen in use. Desktops here place windows themselves.
pub fn middle_of_screen(_width: f32, _height: f32) -> Option<PhysicalPosition> {
    None
}

/// A window grew by `more`. Desktops here see to it that it's all there to see, as far as they do.
pub fn keep_on_screen(_window: &slint::Window, _more: i32) {}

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
