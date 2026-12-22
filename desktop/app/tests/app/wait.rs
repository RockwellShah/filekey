//! Waiting for what FileKey does next, while its windows and its work go on.

use filekey_app::tasks::sleep;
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
