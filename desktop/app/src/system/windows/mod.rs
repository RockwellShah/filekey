//! Windows' own ways.

mod chooser;
mod copy;
mod desktop;
mod login;
mod passkeys;
mod window;

pub use copy::{NAME, Name, OnlyCopy, claim};
pub use desktop::Desktop;
pub use window::Said;

use slint::PhysicalPosition;
use slint::winit_030::WinitWindowAccessor;
use slint::winit_030::winit::raw_window_handle::{HasWindowHandle, RawWindowHandle};
use std::ffi::OsString;
use std::os::windows::ffi::OsStringExt;
use std::path::PathBuf;
use std::process;
use windows::Win32::Foundation::{POINT, RECT};
use windows::Win32::Graphics::Gdi::{GetMonitorInfoW, MONITOR_DEFAULTTONEAREST, MONITORINFO, MonitorFromPoint};
use windows::Win32::System::Com::CoTaskMemFree;
use windows::Win32::System::Console::{ATTACH_PARENT_PROCESS, AttachConsole};
use windows::Win32::System::Threading::{GetCurrentProcess, TerminateProcess};
use windows::Win32::UI::HiDpi::{GetDpiForMonitor, MDT_EFFECTIVE_DPI};
use windows::Win32::UI::Shell::{FOLDERID_Documents, FOLDERID_LocalAppData, KF_FLAG_DEFAULT, SHGetKnownFolderPath};
use windows::Win32::UI::WindowsAndMessaging::{GetCursorPos, SPI_GETSCREENREADER, SystemParametersInfoW};
use windows::core::{BOOL, GUID, PWSTR};
use windows_registry::CURRENT_USER;

/// Answer in the terminal that FileKey was started in. A program with windows has none here by itself.
pub fn use_terminal() {
    // SAFETY: It only says where this process writes.
    let _ = unsafe { AttachConsole(ATTACH_PARENT_PROCESS) };
}

/// End FileKey here and now, with nothing more of it run: what still waits in its windows and tasks can wait for each other when it's
/// taken apart, and then FileKey would never be gone.
pub fn exit(code: u8) -> ! {
    // SAFETY: It only ends the process.
    let _ = unsafe { TerminateProcess(GetCurrentProcess(), code.into()) };
    process::abort()
}

/// The number that a window goes by here (its `HWND`), for what goes over it.
pub fn handle(window: &slint::Window) -> Option<isize> {
    let handle = window.with_winit_window(|window| window.window_handle().ok().map(|handle| handle.as_raw()));
    match handle? {
        Some(RawWindowHandle::Win32(handle)) => Some(handle.hwnd.get()),
        _ => None,
    }
}

/// Take over a string that Windows made.
///
/// # Safety
/// It's one that `CoTaskMemFree` lets go, and nobody else uses it any more.
unsafe fn taken(text: PWSTR) -> OsString {
    // SAFETY: The caller sees to it.
    unsafe {
        let taken = OsString::from_wide(text.as_wide());
        CoTaskMemFree(Some(text.0.cast()));
        taken
    }
}

/// A folder that Windows knows by what it's for.
fn known_folder(what: &GUID) -> Option<PathBuf> {
    // SAFETY: Windows makes the string for whoever asks.
    unsafe { SHGetKnownFolderPath(what, KF_FLAG_DEFAULT, None).ok().map(|path| taken(path).into()) }
}

/// Where FileKey's settings go.
pub fn settings_folder() -> Option<PathBuf> {
    Some(known_folder(&FOLDERID_LocalAppData)?.join("FileKey"))
}

/// Where FileKey keeps the record of what it's writing.
pub fn records_folder() -> Option<PathBuf> {
    Some(settings_folder()?.join("Scratch"))
}

/// The person's Documents folder.
pub fn documents() -> Option<PathBuf> {
    known_folder(&FOLDERID_Documents).filter(|folder| folder.is_dir())
}

/// The font for text in columns.
pub const MONOSPACE: &str = "Consolas";

/// The screen that the pointer is on: what the taskbar leaves of it, and how many of its pixels make one of FileKey's.
fn screen() -> Option<(RECT, f32)> {
    let mut at = POINT::default();
    let mut screen = MONITORINFO { cbSize: size_of::<MONITORINFO>() as u32, ..Default::default() };
    let (mut across, mut down) = (96, 96);
    // SAFETY: Each writes where it's told to, which is there.
    unsafe {
        let _ = GetCursorPos(&mut at);
        let monitor = MonitorFromPoint(at, MONITOR_DEFAULTTONEAREST);
        if !GetMonitorInfoW(monitor, &mut screen).as_bool() {
            return None;
        }
        let _ = GetDpiForMonitor(monitor, MDT_EFFECTIVE_DPI, &mut across, &mut down);
    }
    Some((screen.rcWork, across as f32 / 96.0))
}

/// Where a window of this size goes to be in the middle of the screen in use.
pub fn middle_of_screen(width: f32, height: f32) -> Option<PhysicalPosition> {
    const TITLE_BAR: f32 = 32.0;
    let (area, scale) = screen()?;
    let middle = |from: i32, to: i32, size: f32| from + ((to - from - (size * scale) as i32) / 2).max(0);
    Some(PhysicalPosition::new(middle(area.left, area.right, width), middle(area.top, area.bottom, height + TITLE_BAR)))
}

/// How tall the screen in use is, less what the taskbar takes.
pub fn screen_height() -> Option<f32> {
    screen().map(|(area, scale)| (area.bottom - area.top) as f32 / scale)
}

/// Whether a screen reader is on.
pub fn has_screen_reader() -> bool {
    let mut is_on = BOOL::default();
    // SAFETY: It writes a `BOOL` there.
    let asked = unsafe { SystemParametersInfoW(SPI_GETSCREENREADER, 0, Some((&raw mut is_on).cast()), Default::default()) };
    // Windows' own, Narrator, doesn't say so there.
    let narrator = || CURRENT_USER.open(r"Software\Microsoft\Narrator\NoRoam").and_then(|key| key.get_u32("RunningState"));
    asked.is_ok() && is_on.as_bool() || narrator().is_ok_and(|state| state == 1)
}
