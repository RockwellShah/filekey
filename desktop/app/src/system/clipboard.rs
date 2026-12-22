//! The clipboard, which is the same to FileKey on both systems.

use arboard::Clipboard as System;
#[cfg(target_os = "linux")]
use arboard::SetExtLinux;
#[cfg(windows)]
use arboard::SetExtWindows;
use std::cell::RefCell;

/// It's kept open once it's used: on Linux what was copied is gone with whoever copied it.
#[derive(Default)]
pub struct Clipboard(RefCell<Option<System>>);

impl Clipboard {
    fn with<T>(&self, work: impl FnOnce(&mut System) -> Result<T, arboard::Error>) -> Option<T> {
        let mut open = self.0.borrow_mut();
        if open.is_none() {
            *open = System::new().inspect_err(|e| super::note(&format!("clipboard: {e}"))).ok();
        }
        work(open.as_mut()?).ok()
    }

    /// `private` keeps it out of the clipboard's history and off other devices, as far as a program can say so.
    pub fn copy(&self, text: &str, private: bool) -> bool {
        let copied = self.with(|clipboard| {
            let set = clipboard.set();
            #[cfg(target_os = "linux")]
            let set = if private { set.exclude_from_history() } else { set };
            #[cfg(windows)]
            let set = if private { set.exclude_from_history().exclude_from_cloud().exclude_from_monitoring() } else { set };
            set.text(text)
        });
        copied.is_some()
    }

    pub fn text(&self) -> Option<String> {
        self.with(System::get_text)
    }

    pub fn clear(&self) {
        self.with(System::clear);
    }

    /// FileKey is about to go. A desktop that keeps what was copied takes it over now.
    pub fn close(&self) {
        self.0.take();
    }
}
