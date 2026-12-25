//! What can be ended before it's done: by the person, by its time running out, or by the computer going to sleep.

use filekey_core::files::CancelFlag;
use filekey_core::{Error, Result};
use std::cell::RefCell;
use std::future::{Future, poll_fn};
use std::pin::pin;
use std::task::Poll;
use tokio::sync::Notify;

/// Whether something was ended, and why. The first reason stands.
#[derive(Default)]
pub struct Ending {
    why: RefCell<Option<Error>>,
    told: Notify,
    /// The same, for its work on other threads to look at.
    flag: CancelFlag,
}

impl Ending {
    pub fn end(&self, why: Error) {
        if !self.is_ended() {
            *self.why.borrow_mut() = Some(why);
            self.flag.cancel();
            self.told.notify_waiters();
        }
    }

    pub fn is_ended(&self) -> bool {
        self.why.borrow().is_some()
    }

    /// Fail if it was ended.
    pub fn check(&self) -> Result<()> {
        self.why.borrow().clone().map_or(Ok(()), Err)
    }

    pub fn flag(&self) -> &CancelFlag {
        &self.flag
    }

    /// What `work` gives, unless this ends first. The work is let go then, and what it would have given goes nowhere.
    pub async fn or<T>(&self, work: impl Future<Output = Result<T>>) -> Result<T> {
        let mut ended = pin!(self.wait());
        let mut work = pin!(work);
        poll_fn(|context| match ended.as_mut().poll(context) {
            Poll::Ready(why) => Poll::Ready(Err(why)),
            Poll::Pending => work.as_mut().poll(context),
        })
        .await
    }

    async fn wait(&self) -> Error {
        loop {
            let told = self.told.notified();
            if let Some(why) = self.why.borrow().clone() {
                return why;
            }
            told.await;
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::future::pending;
    use std::task::{Context, Waker};
    use tokio::sync::oneshot;

    #[test]
    fn an_end_comes_before_any_answer() {
        let mut context = Context::from_waker(Waker::noop());
        let ending = Ending::default();
        let (answer, answered) = oneshot::channel();
        let mut asked = pin!(ending.or(async { answered.await.map_err(|_| Error::new("gone", "")) }));
        assert!(asked.as_mut().poll(&mut context).is_pending());
        answer.send(1).unwrap();
        ending.end(Error::new("timeout", "No answer in time"));
        ending.end(Error::new("cancelled", "Stopped"));
        // It had answered already, but nobody had heard of it.
        let Poll::Ready(Err(why)) = asked.as_mut().poll(&mut context) else { panic!("it goes on") };
        assert_eq!((why.code, ending.check().unwrap_err().code), ("timeout", "timeout"));
        assert!(ending.flag().is_cancelled());
        assert!(pin!(ending.or(pending::<Result<()>>())).poll(&mut context).is_ready());
        let other = Ending::default();
        assert_eq!(pin!(other.or(async { Ok(2) })).poll(&mut context), Poll::Ready(Ok(2)));
        assert!(other.check().is_ok());
    }
}
