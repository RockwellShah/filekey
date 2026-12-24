//! Waiting without holding up the windows: everything that shows runs on the event loop, and anything slow on a thread of its own.

use filekey_core::{Error, Result};
use std::future::{Future, poll_fn};
use std::pin::pin;
use std::task::Poll;
use std::thread;
use std::time::Duration;
use tokio::sync::oneshot;

/// Start `step` on the event loop.
pub fn start(step: impl Future<Output = ()> + 'static) {
    slint::spawn_local(step).expect("the event loop");
}

/// Wait, while everything else goes on.
pub async fn sleep(time: Duration) {
    let (done, waited) = oneshot::channel();
    slint::Timer::single_shot(time, move || {
        let _ = done.send(());
    });
    let _ = waited.await;
}

/// What `work` gives, unless that takes longer than `time`. Then it's let go.
pub async fn within<T>(time: Duration, work: impl Future<Output = T>) -> Option<T> {
    let (mut over, mut work) = (pin!(sleep(time)), pin!(work));
    poll_fn(|context| match work.as_mut().poll(context) {
        Poll::Ready(given) => Poll::Ready(Some(given)),
        Poll::Pending => over.as_mut().poll(context).map(|()| None),
    })
    .await
}

/// Run `work` on a thread of its own, and wait for what it gives. It fails if the work itself breaks.
pub async fn background<T: Send + 'static>(work: impl FnOnce() -> Result<T> + Send + 'static) -> Result<T> {
    let (done, result) = oneshot::channel();
    let start = thread::Builder::new().name("filekey-work".into()).spawn(move || {
        let _ = done.send(work());
    });
    match start {
        Ok(_) => result.await.unwrap_or_else(|_| Err(Error::new("broke", "something went wrong in FileKey"))),
        Err(e) => Err(Error::new("no_thread", filekey_core::os_message(&e))),
    }
}
