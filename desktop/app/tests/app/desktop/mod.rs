//! What each kind of desktop does for FileKey.

#[cfg(target_os = "linux")]
mod linux;
#[cfg(windows)]
mod windows;

#[cfg(target_os = "linux")]
pub use linux::*;
#[cfg(windows)]
pub use windows::*;

use crate::wait::{a_moment, until};
use filekey_app::computer::{Chooser, Choosing, Computer, Later};
use filekey_app::system::Desktop;
use filekey_app::tasks;
use filekey_app::wording::StopReason;
use filekey_core::Result;
use std::cell::{Cell, RefCell};
use std::future::poll_fn;
use std::path::{Path, PathBuf};
use std::rc::Rc;
use std::task::Poll;
use tokio::sync::oneshot;

type Paths = Result<Vec<PathBuf>>;

/// A chooser that's up, and what was chosen in it once something was.
struct Chosen {
    chooser: Rc<RefCell<Option<Later<Paths>>>>,
    paths: Rc<RefCell<Option<Paths>>>,
}

impl Chosen {
    fn new(desktop: &Desktop, what: Choosing, start: Option<&Path>) -> Self {
        let chooser = Chooser { title: "Choose files", button: "Take", what, start: start.map(PathBuf::from), over: None };
        let chosen = Self { chooser: Rc::new(RefCell::new(Some(desktop.choose(chooser)))), paths: Rc::default() };
        let (chooser, paths) = (chosen.chooser.clone(), chosen.paths.clone());
        tasks::start(poll_fn(move |context| {
            let Some(answer) = chooser.borrow_mut().as_mut().map(|chooser| chooser.as_mut().poll(context)) else { return Poll::Ready(()) };
            answer.map(|answer| *paths.borrow_mut() = Some(answer))
        }));
        chosen
    }

    async fn paths(self) -> Paths {
        until("the chooser's answer", || self.paths.borrow().is_some()).await;
        self.paths.take().unwrap()
    }

    fn let_go(self) {
        self.chooser.take();
    }
}

/// What FileKey was told to stop for, and how its last stop ends.
#[derive(Clone, Default)]
struct Stops {
    reasons: Rc<RefCell<Vec<StopReason>>>,
    over: Rc<Cell<Option<oneshot::Sender<()>>>>,
}

impl Stops {
    fn watch(desktop: &Desktop) -> Self {
        let stops = Self::default();
        let told = stops.clone();
        desktop.watch(Rc::new(move |reason| {
            told.reasons.borrow_mut().push(reason);
            let (over, waits) = oneshot::channel();
            told.over.set(Some(over));
            Box::pin(async move { drop(waits.await) })
        }));
        stops
    }

    async fn next(&self) -> StopReason {
        until("FileKey to be stopped", || !self.reasons.borrow().is_empty()).await;
        self.reasons.borrow_mut().remove(0)
    }

    async fn has_none(&self) {
        a_moment().await;
        assert!(self.reasons.borrow().is_empty());
    }
}
