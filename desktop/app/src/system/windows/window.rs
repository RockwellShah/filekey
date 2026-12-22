//! FileKey's hidden window. Other copies of FileKey hand their errands over to it, and Windows tells it when the screen locks, the
//! computer goes to sleep, or the person signs out. It has a thread of its own: Windows waits there while the event loop puts
//! FileKey's work away.

use crate::errand::Errand;
use crate::system::note;
use std::cell::OnceCell;
use std::ffi::OsString;
use std::os::windows::ffi::OsStringExt;
use std::path::PathBuf;
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::mpsc;
use std::time::Duration;
use std::{slice, thread};
use tokio::sync::mpsc::UnboundedSender;
use windows::Win32::Foundation::{HANDLE, HWND, LPARAM, LRESULT, WPARAM};
use windows::Win32::System::DataExchange::COPYDATASTRUCT;
use windows::Win32::System::LibraryLoader::GetModuleHandleW;
use windows::Win32::System::Power::RegisterSuspendResumeNotification;
use windows::Win32::System::RemoteDesktop::{NOTIFY_FOR_THIS_SESSION, WTSRegisterSessionNotification};
use windows::Win32::UI::WindowsAndMessaging::{
    CreateWindowExW, DEVICE_NOTIFY_WINDOW_HANDLE, DefWindowProcW, DispatchMessageW, GetMessageW, MSG, PBT_APMSUSPEND, PostMessageW,
    PostQuitMessage, RegisterClassW, SWP_NOACTIVATE, SWP_NOZORDER, SetWindowPos, WM_CLOSE, WM_COPYDATA, WM_DESTROY, WM_ENDSESSION,
    WM_POWERBROADCAST, WM_WTSSESSION_CHANGE, WNDCLASSW, WS_EX_TOOLWINDOW, WS_POPUP, WTS_CONSOLE_DISCONNECT, WTS_REMOTE_DISCONNECT,
    WTS_SESSION_LOCK,
};
use windows::core::{PCWSTR, Result, w};

pub const CLASS: PCWSTR = w!("app.filekey.FileKey");
/// What tells an errand from anything else that a program may hand over.
pub const ERRAND: usize = 0x46_4B_65_79;
/// Windows goes on after 2 seconds before sleep, and after 5 when it shuts down.
const BEFORE_SLEEP: Duration = Duration::from_millis(1_800);
const BEFORE_THE_END: Duration = Duration::from_secs(4);
/// About what Windows' passkey window takes.
const SIZE: (i32, i32) = (456, 480);

/// What Windows tells FileKey.
pub enum Said {
    Locked,
    /// The computer goes to sleep once this is let go.
    Sleeping(mpsc::Sender<()>),
}

/// Where what the window is told goes.
pub struct Door {
    pub errands: UnboundedSender<Errand>,
    pub said: UnboundedSender<Said>,
    /// This copy is quitting. Whatever comes now is for the next one, which its giver becomes.
    pub is_shut: Arc<AtomicBool>,
}

impl Door {
    /// An errand from another copy: its name, and then its files, with a zero after each.
    fn take(&self, given: &[u8]) -> bool {
        let words: Vec<_> = given.chunks_exact(2).map(|word| u16::from_ne_bytes([word[0], word[1]])).collect();
        let mut parts = words.strip_suffix(&[0]).unwrap_or(&words).split(|word| *word == 0);
        let name = String::from_utf16_lossy(parts.next().unwrap_or_default());
        let paths = parts.map(|path| PathBuf::from(OsString::from_wide(path))).collect();
        Errand::from_parts(&name, paths).is_some_and(|errand| self.pass_on(errand))
    }

    fn pass_on(&self, errand: Errand) -> bool {
        let was_shut = self.is_shut.fetch_or(errand == Errand::Quit, Ordering::Relaxed);
        !was_shut && self.errands.send(errand).is_ok()
    }

    /// What to answer to a message. `None` leaves it to Windows.
    fn hear(&self, message: u32, what: WPARAM, more: LPARAM) -> Option<isize> {
        match (message, what.0 as u32) {
            (WM_COPYDATA, _) => {
                // SAFETY: Windows made a copy of what the other program gave, which stays until this is answered.
                let taken = unsafe {
                    let given = &*(more.0 as *const COPYDATASTRUCT);
                    let is_errand = given.dwData == ERRAND && !given.lpData.is_null();
                    is_errand && self.take(slice::from_raw_parts(given.lpData.cast(), given.cbData as usize))
                };
                Some(taken.into())
            }
            // The last two are for when somebody else takes the computer over, or the person was there from afar.
            (WM_WTSSESSION_CHANGE, WTS_SESSION_LOCK | WTS_CONSOLE_DISCONNECT | WTS_REMOTE_DISCONNECT) => {
                let _ = self.said.send(Said::Locked);
                Some(0)
            }
            (WM_POWERBROADCAST, PBT_APMSUSPEND) => {
                let (hold, over) = mpsc::channel();
                if self.said.send(Said::Sleeping(hold)).is_ok() {
                    let _ = over.recv_timeout(BEFORE_SLEEP);
                }
                Some(1)
            }
            // The person signs out, or an installer wants to replace FileKey.
            (WM_ENDSESSION, 1..) => {
                if self.pass_on(Errand::Quit) {
                    thread::sleep(BEFORE_THE_END); // which FileKey is gone before, as a rule
                }
                Some(0)
            }
            _ => None,
        }
    }
}

thread_local!(static DOOR: OnceCell<Door> = const { OnceCell::new() });

/// The window. It's gone once this is.
pub struct HiddenWindow(isize);

impl HiddenWindow {
    pub fn open(door: Door) -> Result<Self> {
        let (tell, told) = mpsc::channel();
        let run = move || {
            DOOR.with(|its| drop(its.set(door)));
            let window = create();
            let is_there = window.is_ok();
            let _ = tell.send(window.map(|window| Self(window.0 as isize)));
            let mut message = MSG::default();
            // SAFETY: The messages are this thread's own.
            while is_there && unsafe { GetMessageW(&mut message, None, 0, 0) }.0 > 0 {
                unsafe { DispatchMessageW(&message) };
            }
        };
        thread::Builder::new().name("filekey-window".into()).spawn(run)?;
        told.recv().unwrap_or_else(|_| Err(windows::Win32::Foundation::E_UNEXPECTED.into()))
    }

    fn handle(&self) -> HWND {
        HWND(self.0 as *mut _)
    }

    /// Its handle, for a window of Windows' that needs another to go over. It's in the middle of the screen in use from then on.
    pub fn in_the_middle(&self) -> isize {
        let (width, height) = SIZE;
        if let Some((area, scale)) = super::screen() {
            let size = |of: i32| (of as f32 * scale) as i32;
            let (x, y) = ((area.left + area.right - size(width)) / 2, (area.top + area.bottom - size(height)) / 2);
            // SAFETY: It only moves the window, if that's still there.
            let _ = unsafe { SetWindowPos(self.handle(), None, x, y, size(width), size(height), SWP_NOACTIVATE | SWP_NOZORDER) };
        }
        self.0
    }
}

impl Drop for HiddenWindow {
    fn drop(&mut self) {
        // SAFETY: Its own thread closes it.
        let _ = unsafe { PostMessageW(Some(self.handle()), WM_CLOSE, WPARAM(0), LPARAM(0)) };
    }
}

fn create() -> Result<HWND> {
    // SAFETY: What the names point to is part of the program, and so is what answers the messages.
    unsafe {
        let program = GetModuleHandleW(None)?.into();
        let class = WNDCLASSW { lpfnWndProc: Some(answer), hInstance: program, lpszClassName: CLASS, ..Default::default() };
        // In the tests it can be there already.
        RegisterClassW(&class);
        let (width, height) = SIZE;
        let window =
            CreateWindowExW(WS_EX_TOOLWINDOW, CLASS, w!("FileKey"), WS_POPUP, 0, 0, width, height, None, None, Some(program), None)?;
        if let Err(e) = WTSRegisterSessionNotification(window, NOTIFY_FOR_THIS_SESSION) {
            note(&format!("screen lock: {e}"));
        }
        // Computers that never sleep all the way ("Modern Standby") tell only those who ask.
        if let Err(e) = RegisterSuspendResumeNotification(HANDLE(window.0), DEVICE_NOTIFY_WINDOW_HANDLE) {
            note(&format!("sleep: {e}"));
        }
        Ok(window)
    }
}

unsafe extern "system" fn answer(window: HWND, message: u32, what: WPARAM, more: LPARAM) -> LRESULT {
    if let Some(answer) = DOOR.with(|door| door.get().and_then(|door| door.hear(message, what, more))) {
        return LRESULT(answer);
    }
    // SAFETY: It's all as Windows gave it.
    unsafe {
        if message == WM_DESTROY {
            PostQuitMessage(0);
        }
        DefWindowProcW(window, message, what, more)
    }
}
