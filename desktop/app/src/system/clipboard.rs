//! The clipboard, which is the same to FileKey on both systems.

#[cfg(target_os = "linux")]
use arboard::SetExtLinux;
#[cfg(windows)]
use arboard::SetExtWindows;
use arboard::{Clipboard as System, Error};
use std::cell::RefCell;

/// It's kept open once it's used: on Linux what was copied is gone with whoever copied it.
#[derive(Default)]
pub struct Clipboard(RefCell<Option<System>>);

impl Clipboard {
    /// `private` keeps it out of the clipboard's history and off other devices, as far as a program can say so.
    pub fn copy(&self, text: &str, private: bool) -> bool {
        let mut open = self.0.borrow_mut();
        if open.is_none() {
            *open = System::new().inspect_err(|e| super::note(&format!("clipboard: {e}"))).ok();
        }
        let Some(clipboard) = &mut *open else { return false };
        let set = clipboard.set();
        #[cfg(target_os = "linux")]
        let set = if private { set.exclude_from_history() } else { set };
        #[cfg(windows)]
        let set = if private { set.exclude_from_history().exclude_from_cloud().exclude_from_monitoring() } else { set };
        set.text(text).is_ok()
    }

    /// Clear it if `is_it` says so of the text on it, which FileKey copied. It gives whether that's off it now. Another program can hold
    /// the clipboard for a moment, and then there's no telling.
    pub fn clear_if(&self, is_it: &dyn Fn(&str) -> bool) -> bool {
        let mut open = self.0.borrow_mut();
        let Some(clipboard) = &mut *open else { return true };
        match clipboard.get_text() {
            Ok(text) if is_it(&text) => clipboard.clear().is_ok(),
            // There's no text on it, or some that nobody can read.
            Ok(_) | Err(Error::ContentNotAvailable | Error::ConversionFailure) => true,
            Err(_) => false,
        }
    }

    /// FileKey is about to go. A desktop that keeps what was copied takes it over now.
    pub fn close(&self) {
        self.0.take();
    }
}
