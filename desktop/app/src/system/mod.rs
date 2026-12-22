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

/// Told when the computer goes to sleep, and when the screen locks. It gives what the computer's sleep should wait for.
pub type Stop = Rc<dyn Fn(StopReason) -> Later<()>>;

/// What to call for each sign of a screen lock. One lock can be told of in several ways.
fn on_lock(stop: Stop) -> impl Fn() + 'static {
    let last = Cell::new(None::<Instant>);
    move || {
        let now = Instant::now();
        if last.replace(Some(now)).is_none_or(|last| now - last > Duration::from_secs(5)) {
            tasks::start(stop(StopReason::Screen));
        }
    }
}
