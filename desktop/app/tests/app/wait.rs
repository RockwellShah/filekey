//! Waiting for what FileKey does next, while its windows and its work go on.

use filekey_app::tasks::sleep;
use slint::platform::duration_until_next_timer_update;
use std::time::{Duration, Instant};

/// Wait for something that has to come.
pub async fn until(what: &str, is_so: impl Fn() -> bool) {
    let ends = Instant::now() + Duration::from_secs(20);
    while !is_so() {
        assert!(Instant::now() < ends, "waited for {what}, which never came");
        sleep(Duration::from_millis(1)).await;
    }
}

/// A moment, for what mustn't happen to happen.
pub async fn a_moment() {
    sleep(Duration::from_millis(40)).await;
}

/// Wait until nothing in FileKey goes on by itself. It's in the background all day, so once it's done, nothing in it may: not even a
/// text cursor that blinks in a window that's closed. What's further off, like the end of a wait, doesn't count.
pub async fn rest() {
    until("FileKey to rest", || duration_until_next_timer_update().is_none_or(|next| next > Duration::from_secs(2))).await;
}
