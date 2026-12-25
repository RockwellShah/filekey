//! Windows' own ways.

mod chooser;
mod copy;
mod desktop;
mod login;
mod package;
mod passkeys;
mod window;

pub use copy::{NAME, Name, OnlyCopy, claim, errand};
pub use desktop::Desktop;
pub use window::Said;

use slint::winit_030::WinitWindowAccessor;
use slint::winit_030::winit::raw_window_handle::{HasWindowHandle, RawWindowHandle};
use slint::{LogicalSize, PhysicalPosition, PhysicalSize, SharedString};
use std::cell::RefCell;
use std::collections::HashMap;
use std::ffi::OsString;
use std::os::windows::ffi::OsStringExt;
use std::path::PathBuf;
use std::{process, ptr};
use windows::Win32::Foundation::{HWND, LPARAM, POINT, RECT, WPARAM};
use windows::Win32::Graphics::Gdi::{GetMonitorInfoW, MONITOR_DEFAULTTONEAREST, MONITORINFO, MonitorFromPoint, MonitorFromWindow};
use windows::Win32::System::Com::CoTaskMemFree;
use windows::Win32::System::Console::{ATTACH_PARENT_PROCESS, AttachConsole};
use windows::Win32::System::LibraryLoader::GetModuleHandleW;
use windows::Win32::System::Threading::{
    GetCurrentProcess, IsProcessorFeaturePresent, PF_ARM_V8_CRYPTO_INSTRUCTIONS_AVAILABLE, TerminateProcess,
};
use windows::Win32::UI::HiDpi::{GetDpiForMonitor, GetDpiForWindow, GetSystemMetricsForDpi, MDT_EFFECTIVE_DPI};
use windows::Win32::UI::Shell::{
    FOLDERID_Documents, FOLDERID_LocalAppData, KF_FLAG_DEFAULT, KF_FLAG_RETURN_FILTER_REDIRECTION_TARGET, KNOWN_FOLDER_FLAG,
    SHGetKnownFolderPath,
};
use windows::Win32::UI::WindowsAndMessaging::{
    GetCursorPos, GetWindowRect, HICON, ICON_BIG, ICON_SMALL, IMAGE_ICON, LR_DEFAULTCOLOR, LoadImageW, MB_ICONERROR, MB_SETFOREGROUND,
    MessageBoxW, SM_CXICON, SM_CXSMICON, SPI_GETSCREENREADER, SWP_NOACTIVATE, SWP_NOSIZE, SWP_NOZORDER, SendMessageW, SetWindowPos,
    SystemParametersInfoW, WM_SETICON,
};
use windows::core::{BOOL, GUID, PCWSTR, PWSTR, w};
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

/// Whether FileKey can encrypt with this computer's processor. If not, this says so. With ARM, it's made to use instructions for it that a
/// few processors don't have (.cargo/config.toml).
pub fn can_encrypt() -> bool {
    // SAFETY: It only asks.
    let has_them = || unsafe { IsProcessorFeaturePresent(PF_ARM_V8_CRYPTO_INSTRUCTIONS_AVAILABLE) }.as_bool();
    let can = !cfg!(target_arch = "aarch64") || has_them();
    if !can {
        let why = w!("FileKey can't run on this computer. It needs a processor with built-in encryption.");
        // SAFETY: Both texts are the program's own.
        unsafe { MessageBoxW(None, why, w!("FileKey"), MB_ICONERROR | MB_SETFOREGROUND) };
    }
    can
}

/// Windows takes back what's free by itself.
pub fn keep_memory_low() {}

/// As above.
pub fn give_back_memory() {}

/// The number that a window goes by here (its `HWND`), for what goes over it.
pub fn handle(window: &slint::Window) -> Option<isize> {
    let handle = window.with_winit_window(|window| window.window_handle().ok().map(|handle| handle.as_raw()));
    match handle? {
        Some(RawWindowHandle::Win32(handle)) => Some(handle.hwnd.get()),
        _ => None,
    }
}

/// Whether only a new window opens in front of the others here.
pub fn only_opens_in_front(_window: &slint::Window) -> bool {
    false
}

/// Windows only gives a window another size when it's asked to.
pub fn keep_size(_window: &slint::Window, _its_own: LogicalSize, _new: PhysicalSize) -> bool {
    false
}

thread_local!(static ICONS: RefCell<HashMap<i32, Option<HICON>>> = RefCell::default());

/// Give a window FileKey's icon as it was drawn for each size: a small one for its title bar, and a large one for the taskbar.
pub fn dress(window: &slint::Window, _fixed: Option<LogicalSize>) {
    let Some(window) = handle(window).map(|window| HWND(window as *mut _)) else { return };
    // SAFETY: The icon is number 1 of the program's own, and stays for as long as that runs.
    let load = |size| unsafe {
        let program = GetModuleHandleW(None)?.into();
        LoadImageW(Some(program), PCWSTR(ptr::without_provenance(1)), IMAGE_ICON, size, size, LR_DEFAULTCOLOR).map(|icon| HICON(icon.0))
    };
    for (which, size) in [(ICON_SMALL, SM_CXSMICON), (ICON_BIG, SM_CXICON)] {
        // SAFETY: These only ask about the window, and tell it of an icon that stays.
        unsafe {
            let size = GetSystemMetricsForDpi(size, GetDpiForWindow(window));
            if let Some(icon) = ICONS.with_borrow_mut(|icons| *icons.entry(size).or_insert_with(|| load(size).ok())) {
                SendMessageW(window, WM_SETICON, Some(WPARAM(which as usize)), Some(LPARAM(icon.0 as isize)));
            }
        }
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
fn known_folder(what: &GUID, how: KNOWN_FOLDER_FLAG) -> Option<PathBuf> {
    // SAFETY: Windows makes the string for whoever asks.
    unsafe { SHGetKnownFolderPath(what, how, None).ok().map(|path| taken(path).into()) }
}

/// Where FileKey's settings go. A package has a place of its own for them, which goes with it when it's removed.
pub fn settings_folder() -> Option<PathBuf> {
    Some(known_folder(&FOLDERID_LocalAppData, KF_FLAG_RETURN_FILTER_REDIRECTION_TARGET)?.join("FileKey"))
}

/// Where FileKey keeps the record of what it's writing.
pub fn records_folder() -> Option<PathBuf> {
    Some(settings_folder()?.join("Scratch"))
}

/// The person's Documents folder.
pub fn documents() -> Option<PathBuf> {
    known_folder(&FOLDERID_Documents, KF_FLAG_DEFAULT).filter(|folder| folder.is_dir())
}

/// The font for text in columns.
pub fn monospace() -> SharedString {
    "Consolas".into()
}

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

/// Bring a window that Windows put into the corner of the screen to the middle.
fn out_of_the_corner(window: HWND) {
    let mut at = RECT::default();
    // SAFETY: It writes to where it's told, and moves nothing but the window.
    unsafe {
        if GetWindowRect(window, &mut at).is_err() || (at.left, at.top) != (0, 0) {
            return;
        }
        if let Some((area, _)) = screen() {
            let middle = |from: i32, to: i32, size: i32| from + ((to - from - size) / 2).max(0);
            let (x, y) = (middle(area.left, area.right, at.right), middle(area.top, area.bottom, at.bottom));
            let _ = SetWindowPos(window, None, x, y, 0, 0, SWP_NOACTIVATE | SWP_NOSIZE | SWP_NOZORDER);
        }
    }
}

/// A window that grew by `more` stays above the taskbar, if that's where it was.
pub fn keep_on_screen(window: &slint::Window, more: i32) {
    let Some(window) = handle(window).map(|window| HWND(window as *mut _)) else { return };
    let mut at = RECT::default();
    let mut screen = MONITORINFO { cbSize: size_of::<MONITORINFO>() as u32, ..Default::default() };
    // SAFETY: Each writes where it's told to, which is there, and nothing moves but the window.
    unsafe {
        let monitor = MonitorFromWindow(window, MONITOR_DEFAULTTONEAREST);
        if GetWindowRect(window, &mut at).is_err() || !GetMonitorInfoW(monitor, &mut screen).as_bool() {
            return;
        }
        let under = at.bottom - screen.rcWork.bottom;
        if under > 0 && under <= more {
            let y = (at.top - under).max(screen.rcWork.top);
            let _ = SetWindowPos(window, None, at.left, y, 0, 0, SWP_NOACTIVATE | SWP_NOSIZE | SWP_NOZORDER);
        }
    }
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
