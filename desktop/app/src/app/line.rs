//! One passkey prompt at a time, in the order that the requests came. (The choosers go one at a time by the same means.)
//!
//! Each request gets a prompt of its own: if several shared one, a request from another program could ride along on a touch that was
//! meant for yours. And each takes its place as it arrives, before its files are checked. So one that comes later, and checks
//! faster, can't take the prompt that was meant for the one before it.

use std::cell::{Cell, RefCell};
use std::collections::VecDeque;
use std::rc::Rc;
use tokio::sync::oneshot;

#[derive(Default)]
pub(super) struct Line {
    /// Someone has their turn.
    busy: Cell<bool>,
    /// The places of those who haven't had theirs, in order, and how each that's ready for it hears of it.
    places: RefCell<VecDeque<(u64, Option<oneshot::Sender<Turn>>)>>,
    last: Cell<u64>,
}

/// A place in the line. Letting go of it gives it up.
pub(super) struct Place {
    line: Rc<Line>,
    number: u64,
}

/// A turn, until it's let go.
pub(super) struct Turn(Rc<Line>);

impl Line {
    pub fn place(self: &Rc<Self>) -> Place {
        let number = self.last.get() + 1;
        self.last.set(number);
        self.places.borrow_mut().push_back((number, None));
        Place { line: self.clone(), number }
    }

    pub fn is_busy(&self) -> bool {
        self.busy.get()
    }

    /// How many are ready, and wait for their turn.
    pub fn waiting(&self) -> usize {
        self.places.borrow().iter().filter(|(_, ready)| ready.is_some()).count()
    }

    /// The first in the line gets its turn, once it's ready. Until then it holds up the rest.
    fn serve(self: &Rc<Self>) {
        if self.busy.get() {
            return;
        }
        let mut places = self.places.borrow_mut();
        let Some(ready) = places.front_mut().and_then(|(_, ready)| ready.take()) else { return };
        places.pop_front();
        drop(places);
        self.busy.set(true);
        // If nobody's there to take it any more, it goes on to the next.
        let _ = ready.send(Turn(self.clone()));
    }
}

impl Place {
    /// Ready for its turn. Letting go of what this gives, before the turn comes, gives up the place.
    pub fn turn(self) -> impl Future<Output = Turn> {
        let (ready, turn) = oneshot::channel();
        if let Some(place) = self.line.places.borrow_mut().iter_mut().find(|(number, _)| *number == self.number) {
            place.1 = Some(ready);
        }
        self.line.serve();
        async move {
            let turn = turn.await;
            drop(self);
            turn.expect("a place that's held gets its turn")
        }
    }
}

impl Drop for Place {
    fn drop(&mut self) {
        self.line.places.borrow_mut().retain(|(number, _)| *number != self.number);
        self.line.serve();
    }
}

impl Drop for Turn {
    fn drop(&mut self) {
        self.0.busy.set(false);
        self.0.serve();
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::pin::Pin;
    use std::task::{Context, Poll, Waker};

    type Waiting = Pin<Box<dyn Future<Output = Turn>>>;

    fn turn(waiting: &mut Waiting) -> Option<Turn> {
        match waiting.as_mut().poll(&mut Context::from_waker(Waker::noop())) {
            Poll::Ready(turn) => Some(turn),
            Poll::Pending => None,
        }
    }

    #[test]
    fn turns_go_in_the_order_that_the_places_were_taken() {
        let line = Rc::new(Line::default());
        let (first, second, third) = (line.place(), line.place(), line.place());
        let mut third: Waiting = Box::pin(third.turn());
        let mut second: Waiting = Box::pin(second.turn());
        // The first is still checking its files.
        assert!(turn(&mut third).is_none() && turn(&mut second).is_none());
        assert_eq!((line.waiting(), line.is_busy()), (2, false));
        let mut first: Waiting = Box::pin(first.turn());
        let taken = turn(&mut first).unwrap();
        assert!(turn(&mut second).is_none() && line.is_busy());
        drop(taken);
        let taken = turn(&mut second).unwrap();
        assert!(turn(&mut third).is_none());
        drop(taken);
        assert!(turn(&mut third).is_some());
        assert_eq!((line.waiting(), line.is_busy()), (0, false));
    }

    #[test]
    fn one_that_ends_early_holds_up_nobody() {
        let line = Rc::new(Line::default());
        let (first, second, third) = (line.place(), line.place(), line.place());
        let mut third: Waiting = Box::pin(third.turn());
        let second = second.turn();
        drop(first);
        // The second had its turn, but went before it heard.
        assert!(line.is_busy() && turn(&mut third).is_none());
        drop(second);
        let taken = turn(&mut third).unwrap();
        drop(line.place());
        assert!(line.is_busy());
        drop(taken);
        assert!(!line.is_busy() && line.places.borrow().is_empty());
    }
}
