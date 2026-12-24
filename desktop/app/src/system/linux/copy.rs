//! One FileKey at a time in a session. It has a name on the session's bus, and another copy hands its errand over there.

use crate::errand::Errand;
use crate::system::note;
use crate::tasks;
use enumflags2::BitFlags;
use std::cell::Cell;
use std::env;
use std::ffi::OsString;
use std::os::unix::ffi::{OsStrExt, OsStringExt};
use std::path::PathBuf;
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
use tokio::sync::mpsc::{UnboundedReceiver, UnboundedSender, unbounded_channel};
use zbus::Connection;
use zbus::blocking::{Connection as Blocking, connection::Builder};
use zbus::fdo::{RequestNameFlags, RequestNameReply};

/// FileKey's name: on the bus, for its windows, and as its desktop entry's.
pub const NAME: &str = "app.filekey.FileKey";
const PATH: &str = "/app/filekey/FileKey";

/// This is the copy that runs.
pub struct OnlyCopy {
    /// There's none in some sessions that aren't a desktop's. Then every copy is on its own.
    pub bus: Option<Connection>,
    errands: UnboundedReceiver<(Errand, String)>,
    is_shut: Arc<AtomicBool>,
}

/// Where other copies hand their errands over.
struct Door {
    to: UnboundedSender<(Errand, String)>,
    /// This copy is quitting. Whatever comes now is for the next one, which its giver becomes.
    is_shut: Arc<AtomicBool>,
}

#[zbus::interface(name = "app.filekey.FileKey")]
impl Door {
    /// `token` lets the window that comes of it take the keyboard, on Wayland.
    fn hand_over(&self, name: &str, paths: Vec<Vec<u8>>, token: String) -> bool {
        let paths = paths.into_iter().map(|path| PathBuf::from(OsString::from_vec(path))).collect();
        let Some(errand) = Errand::from_parts(name, paths) else { return false };
        let was_shut = self.is_shut.fetch_or(errand == Errand::Quit, Ordering::Relaxed);
        !was_shut && self.to.send((errand, token)).is_ok()
    }
}

/// Be the only copy, or hand `errand` over to the one that is. Then this gives `None`.
pub fn claim(errand: &Errand) -> Option<OnlyCopy> {
    // One that's here only to quit takes nothing that comes.
    let ((to, errands), is_shut) = (unbounded_channel(), Arc::new(AtomicBool::new(*errand == Errand::Quit)));
    // Before any that's handed over.
    let _ = to.send((errand.clone(), String::new()));
    let bus = match open(Door { to, is_shut: Arc::clone(&is_shut) }) {
        Ok(bus) => bus,
        Err(e) => {
            note(&format!("no session bus: {e}"));
            return Some(OnlyCopy { bus: None, errands, is_shut });
        }
    };
    if !matches!(bus.request_name_with_flags(NAME, RequestNameFlags::DoNotQueue.into()), Ok(RequestNameReply::PrimaryOwner)) {
        if hand_over(&bus, errand).unwrap_or(false) {
            return None;
        }
        // That one is quitting. This gets its name as soon as it's free.
        let _ = bus.request_name_with_flags(NAME, BitFlags::empty());
    }
    Some(OnlyCopy { bus: Some(bus.into_inner()), errands, is_shut })
}

fn open(door: Door) -> zbus::Result<Blocking> {
    Builder::session()?.serve_at(PATH, door)?.build()
}

fn hand_over(bus: &Blocking, errand: &Errand) -> zbus::Result<bool> {
    let (name, paths) = errand.parts();
    let paths: Vec<_> = paths.iter().map(|path| path.as_os_str().as_bytes()).collect();
    let token = ["XDG_ACTIVATION_TOKEN", "DESKTOP_STARTUP_ID"].iter().find_map(|name| env::var(name).ok()).unwrap_or_default();
    bus.call_method(Some(NAME), PATH, Some(NAME), "HandOver", &(name, paths, token))?.body().deserialize()
}

/// What makes this the only copy.
pub struct Name {
    bus: Cell<Option<Connection>>,
    is_shut: Arc<AtomicBool>,
}

impl Name {
    /// The next copy that's started is on its own from now on.
    pub fn release(&self) {
        self.is_shut.store(true, Ordering::Relaxed);
        if let Some(bus) = self.bus.take() {
            tasks::start(async move {
                let _ = bus.release_name(NAME).await;
            });
        }
    }
}

impl OnlyCopy {
    pub fn name(&self) -> Name {
        Name { bus: Cell::new(self.bus.clone()), is_shut: self.is_shut.clone() }
    }

    /// The next errand: what this copy was started for, and then what others hand over.
    pub async fn next(&mut self) -> Option<Errand> {
        let (errand, token) = self.errands.recv().await?;
        if !token.is_empty() {
            // SAFETY: This is the event loop's thread, where the window library takes the token from the environment and removes it, for
            // the next window that it makes. No other thread of FileKey's reads the environment by then.
            unsafe { env::set_var("XDG_ACTIVATION_TOKEN", token) };
        }
        Some(errand)
    }
}
