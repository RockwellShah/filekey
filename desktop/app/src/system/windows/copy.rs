//! One FileKey at a time in a session. It holds a mutex, and another copy hands its errand over to its hidden window.

use super::window::{CLASS, Door, ERRAND, HiddenWindow, Said};
use crate::app::{Request, Route};
use crate::errand::Errand;
use crate::system::note;
use crate::tasks;
use std::cell::Cell;
use std::ffi::OsString;
use std::io::{self, Read};
use std::os::windows::ffi::{OsStrExt, OsStringExt};
use std::rc::Rc;
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::{Duration, Instant};
use tokio::sync::mpsc::{UnboundedReceiver, unbounded_channel};
use windows::Win32::Foundation::{CloseHandle, HANDLE, LPARAM, WAIT_ABANDONED, WAIT_OBJECT_0, WPARAM};
use windows::Win32::System::DataExchange::COPYDATASTRUCT;
use windows::Win32::System::Threading::{CreateMutexW, ReleaseMutex, WaitForSingleObject};
use windows::Win32::UI::WindowsAndMessaging::{
    AllowSetForegroundWindow, FindWindowExW, GetWindowThreadProcessId, SMTO_ABORTIFHUNG, SendMessageTimeoutW, WM_COPYDATA,
};
use windows::core::w;

/// FileKey's name: what its mutex and its hidden window are called.
pub const NAME: &str = "app.filekey.FileKey";

/// How long to try with a copy that has just started, or that's quitting.
const PATIENCE: Duration = Duration::from_secs(10);
/// Files that are opened together arrive one by one, this far apart at most.
const TOGETHER: Duration = Duration::from_millis(300);

/// The only copy's thread has it for as long as FileKey runs.
struct Mutex {
    handle: HANDLE,
    is_ours: Cell<bool>,
}

impl Mutex {
    /// It fails for a copy that runs as an administrator, or as another person, beside one that doesn't. Each is on its own then.
    fn open() -> Option<Self> {
        // SAFETY: The name is one of the program's own.
        let handle = unsafe { CreateMutexW(None, false, w!(r"Local\app.filekey.FileKey")) };
        let handle = handle.inspect_err(|e| note(&format!("another FileKey can't be reached: {e}"))).ok()?;
        Some(Self { handle, is_ours: Cell::new(false) })
    }

    /// A copy that ended without giving it back has left it.
    fn take(&self, wait: Duration) -> bool {
        // SAFETY: The handle is open for as long as `self` is there.
        let taken = unsafe { WaitForSingleObject(self.handle, wait.as_millis() as u32) };
        self.is_ours.set(matches!(taken, WAIT_OBJECT_0 | WAIT_ABANDONED));
        self.is_ours.get()
    }

    fn release(&self) {
        if self.is_ours.replace(false) {
            // SAFETY: As above.
            let _ = unsafe { ReleaseMutex(self.handle) };
        }
    }
}

impl Drop for Mutex {
    fn drop(&mut self) {
        self.release();
        // SAFETY: Nobody else has it.
        let _ = unsafe { CloseHandle(self.handle) };
    }
}

/// This is the copy that runs.
pub struct OnlyCopy {
    errands: UnboundedReceiver<Errand>,
    /// One that came while files that were opened together were still arriving, and that isn't of them.
    held: Option<Errand>,
    mutex: Option<Rc<Mutex>>,
    is_shut: Arc<AtomicBool>,
    pub(super) window: Option<Rc<HiddenWindow>>,
    pub(super) said: Cell<Option<UnboundedReceiver<Said>>>,
}

/// Be the only copy, or hand `errand` over to the one that is. Then this gives `None`.
pub fn claim(errand: &Errand) -> Option<OnlyCopy> {
    let (started, mutex) = (Instant::now(), Mutex::open());
    if let Some(mutex) = &mutex {
        while !mutex.take(Duration::from_millis(20)) && started.elapsed() < PATIENCE {
            if hand_over(errand) {
                return None;
            }
        }
    }
    let ((to, errands), (says, said)) = (unbounded_channel(), unbounded_channel());
    // One that's here only to quit takes nothing that comes.
    let is_shut = Arc::new(AtomicBool::new(*errand == Errand::Quit));
    // Before any that's handed over.
    let _ = to.send(errand.clone());
    let window = HiddenWindow::open(Door { errands: to, said: says, is_shut: Arc::clone(&is_shut) });
    let window = window.inspect_err(|e| note(&format!("no hidden window: {e}"))).ok().map(Rc::new);
    Some(OnlyCopy { errands, held: None, mutex: mutex.map(Rc::new), is_shut, window, said: Cell::new(Some(said)) })
}

/// An errand as it's handed over: its name, and then its files, with a zero after each.
fn pack(errand: &Errand) -> Vec<u16> {
    let (name, paths) = errand.parts();
    let mut words: Vec<u16> = name.encode_utf16().chain([0]).collect();
    for path in paths {
        words.extend(path.as_os_str().encode_wide().chain([0]));
    }
    words
}

pub fn unpack(given: &[u8]) -> Option<Errand> {
    let words: Vec<_> = given.chunks_exact(2).map(|word| u16::from_le_bytes([word[0], word[1]])).collect();
    let mut parts = words.strip_suffix(&[0])?.split(|word| *word == 0);
    let name = String::from_utf16(parts.next()?).ok()?;
    Errand::from_parts(&name, parts.map(|path| OsString::from_wide(path).into()).collect())
}

/// What this copy is started for: what its command line says, or its input, where Explorer's right-click menu hands it over. A
/// command line has no room for a large selection.
pub fn errand(arguments: impl Iterator<Item = OsString>) -> Option<Errand> {
    let mut arguments = arguments.peekable();
    if arguments.next_if(|first| first == "--stdin").is_none() {
        return Errand::read(arguments);
    }
    let mut given = Vec::new();
    io::stdin().lock().read_to_end(&mut given).ok()?;
    unpack(&given)
}

/// Give `errand` to the copy that runs, if it takes it.
fn hand_over(errand: &Errand) -> bool {
    let mut words = pack(errand);
    let given = COPYDATASTRUCT { dwData: ERRAND, cbData: size_of_val(&words[..]) as u32, lpData: words.as_mut_ptr().cast() };
    let mut last = None;
    // SAFETY: Windows copies what's given before the call returns, and says so of a window that's gone meanwhile.
    unsafe {
        while let Ok(window) = FindWindowExW(None, last, CLASS, None) {
            let (mut process, mut taken) = (0, 0);
            GetWindowThreadProcessId(window, Some(&mut process));
            // Its windows come up in front of whatever this copy was started from.
            let _ = AllowSetForegroundWindow(process);
            let given = LPARAM(&raw const given as isize);
            SendMessageTimeoutW(window, WM_COPYDATA, WPARAM(0), given, SMTO_ABORTIFHUNG, 5_000, Some(&mut taken));
            if taken != 0 {
                return true;
            }
            last = Some(window);
        }
    }
    false
}

/// What makes this the only copy.
pub struct Name {
    mutex: Option<Rc<Mutex>>,
    is_shut: Arc<AtomicBool>,
}

impl Name {
    /// The next copy that's started is on its own from now on.
    pub fn release(&self) {
        self.is_shut.store(true, Ordering::Relaxed);
        if let Some(mutex) = &self.mutex {
            mutex.release();
        }
    }
}

impl OnlyCopy {
    pub fn name(&self) -> Name {
        Name { mutex: self.mutex.clone(), is_shut: self.is_shut.clone() }
    }

    /// The next errand: what this copy was started for, and then what others hand over.
    pub async fn next(&mut self) -> Option<Errand> {
        let errand = match self.held.take() {
            Some(errand) => errand,
            None => self.errands.recv().await?,
        };
        let Errand::Request(Request { mode, mut paths, route: Route::Opened }) = errand else { return Some(errand) };
        // Windows starts FileKey once for each of the files that are opened together.
        while let Some(more) = tasks::within(TOGETHER, self.errands.recv()).await {
            match more {
                Some(Errand::Request(more)) if more.route == Route::Opened => {
                    let more: Vec<_> = more.paths.into_iter().filter(|path| !paths.contains(path)).collect();
                    paths.extend(more);
                }
                other => {
                    self.held = other;
                    break;
                }
            }
        }
        Some(Errand::Request(Request { mode, paths, route: Route::Opened }))
    }
}
