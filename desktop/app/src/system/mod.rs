//! What each system does its own way.

mod clipboard;
#[cfg(target_os = "linux")]
mod linux;
#[cfg(windows)]
mod windows;

pub use clipboard::Clipboard;
#[cfg(target_os = "linux")]
pub use linux::*;
#[cfg(windows)]
pub use windows::*;

use crate::computer::Later;
use crate::tasks;
use crate::wording::StopReason;
use std::cell::Cell;
use std::rc::Rc;
use std::time::{Duration, Instant};

/// For whoever looks into what went wrong: on Linux it goes to the session's log (`journalctl --user`), and on Windows to wherever
/// FileKey's errors are sent (`FileKey.exe 2> log.txt`). It never has a file's name in it, or anything of a passkey's.
pub fn note(line: &str) {
    eprintln!("FileKey: {line}");
}

/// A prompt that was closed while it saved a passkey has this long to give one that was saved all the same.
const LAST_WORD: Duration = Duration::from_secs(4);

/// Told when the computer goes to sleep, and when the screen locks. It gives what the computer's sleep should wait for.
pub type Stop = Rc<dyn Fn(StopReason) -> Later<()>>;

/// Tells of screen locks. One can be told of in several ways, so what comes within a few seconds of the last sign is the same lock, unless
/// the screen was unlocked in between.
struct ScreenLocks {
    stop: Stop,
    last: Cell<Option<Instant>>,
}

impl ScreenLocks {
    fn new(stop: Stop) -> Self {
        Self { stop, last: Cell::new(None) }
    }

    fn locked(&self) {
        let now = Instant::now();
        if self.last.replace(Some(now)).is_none_or(|last| now - last > Duration::from_secs(5)) {
            tasks::start((self.stop)(StopReason::Screen));
        }
    }

    fn unlocked(&self) {
        self.last.set(None);
    }
}
