//! What FileKey asks of the system about files, folders and disks: one set of calls for Linux and Windows, each written
//! in its own file.
//!
//! A folder is held open while FileKey works in it, and what's in it is reached by name through that. So the work stays
//! in that very folder, even when something on its path is renamed, or replaced by a link to somewhere else, meanwhile.

#[cfg(target_os = "linux")]
mod linux;
#[cfg(target_os = "linux")]
pub use linux::*;
#[cfg(windows)]
mod windows;
#[cfg(windows)]
pub use windows::*;

use std::io::{self, ErrorKind};

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Kind {
    File,
    Folder,
    Link,
    /// A pipe, a socket, a device.
    Other,
}

/// Which item something is, whatever its name: its disk, and its number there.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub struct Id {
    pub disk: u64,
    pub item: u128,
}

/// A moment, counted from the start of 1970.
#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord)]
pub struct Time {
    pub seconds: i64,
    pub nanos: u32,
}

impl Time {
    pub fn now() -> Self {
        let since = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap_or_default();
        Self { seconds: since.as_secs() as i64, nanos: since.subsec_nanos() }
    }

    pub fn as_seconds(self) -> f64 {
        self.seconds as f64 + f64::from(self.nanos) / 1e9
    }
}

/// What the system says about an item.
#[derive(Clone, Copy, Debug)]
pub struct Stat {
    pub kind: Kind,
    pub size: u64,
    /// Its type and permissions, as Unix has them.
    pub mode: u32,
    pub id: Id,
    pub modified: Time,
    /// When anything about it last changed. Unlike the time above, nothing but the system sets it.
    pub changed: Time,
    /// Its attributes as DOS has them, which is how a zip keeps them: read-only 1, hidden 2, system 4, folder 16.
    pub dos: u8,
    /// Whether it's this user's own.
    pub mine: bool,
}

impl Stat {
    /// Whether an item is as it was: the same size and times.
    pub fn same_state(&self, was: &Stat) -> bool {
        self.size == was.size && self.modified == was.modified && self.changed == was.changed
    }
}

pub fn is_denied(e: &io::Error) -> bool {
    e.kind() == ErrorKind::PermissionDenied
}

pub fn is_taken(e: &io::Error) -> bool {
    e.kind() == ErrorKind::AlreadyExists
}

pub fn is_full(e: &io::Error) -> bool {
    matches!(e.kind(), ErrorKind::StorageFull | ErrorKind::QuotaExceeded)
}
