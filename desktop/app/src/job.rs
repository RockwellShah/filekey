//! One request's work: what it does, what it's doing now, and how far it has got.

use filekey_core::files::Progress;
use std::sync::{Arc, Mutex, PoisonError};

/// What a request does to its files.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Mode {
    Lock,
    Unlock,
}

/// How far a request's work has got: which of its files, and how far into it.
#[derive(Clone, Debug, Default)]
pub struct Shown {
    pub name: String,
    pub index: usize,
    pub count: usize,
    /// `None` until the file's work says where it is.
    pub progress: Option<Progress>,
}

/// The same, for the work to write from its own thread after every piece, and the window to read a few times a second.
#[derive(Clone, Default)]
pub struct Tracker(Arc<Mutex<Shown>>);

impl Tracker {
    /// The next file, `index` of `count`, with nothing done yet.
    pub fn start(&self, name: String, index: usize, count: usize) {
        *self.lock() = Shown { name, index, count, progress: None };
    }

    pub fn update(&self, progress: Progress) {
        self.lock().progress = Some(progress);
    }

    pub fn shown(&self) -> Shown {
        self.lock().clone()
    }

    fn lock(&self) -> std::sync::MutexGuard<'_, Shown> {
        self.0.lock().unwrap_or_else(PoisonError::into_inner)
    }
}
