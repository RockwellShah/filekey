//! Linux's passkey window is FileKey's own. It asks a phone and a security key at the same time, and whichever the person uses
//! answers.

use crate::ctaphid::cancelled;
use crate::phone::no_bluetooth;
use crate::security_key::{self, Finder, Prompter};
use crate::{Answer, Created, Via, phone};
use filekey_core::Result;
use filekey_core::files::CancelFlag;
use std::sync::mpsc::{RecvTimeoutError, channel};
use std::sync::{Mutex, PoisonError};
use std::thread;
use std::time::{Duration, Instant};

/// FileKey's window, while it asks for a passkey. It's called from other threads.
pub trait Window: Prompter {
    fn show_phone(&self, step: phone::Step);
    /// The person is using this one, so from here on the window is about nothing else.
    fn using(&self, via: Via);
}

/// How often FileKey looks whether Bluetooth has been turned on, while no phone can be asked without it.
const LOOK_AGAIN: Duration = Duration::from_secs(2);

/// One time that the person is asked for a passkey.
pub struct Asking<'a> {
    pub rp_id: &'a str,
    /// Where it can only be, when that's known.
    pub only: Option<Via>,
    pub finder: &'a dyn Finder,
    pub window: &'a dyn Window,
    pub cancel: &'a CancelFlag,
}

impl Asking<'_> {
    /// Save a new passkey called `name`. With `prf_input` its key is asked for right away, which only some phones give.
    pub fn create(&self, name: &str, prf_input: Option<&[u8; 32]>) -> Result<Created> {
        self.either(&|phone| phone.create(name, prf_input), &|key| key.create(name))
    }

    /// Sign in with one of the passkeys `allow`, or with any of the site's when that's empty. When a security key has several,
    /// the window shows each as `describe` says, with `preferred` on top.
    pub fn sign_in(
        &self,
        prf_input: &[u8; 32],
        allow: &[&[u8]],
        preferred: Option<&[u8]>,
        describe: &(dyn Fn(&Answer) -> String + Sync),
    ) -> Result<Answer> {
        self.either(&|phone| phone.sign_in(prf_input, allow), &|key| key.sign_in_one(prf_input, allow, preferred, describe))
    }

    fn either<T: Send>(
        &self,
        phone: &(dyn Fn(&phone::Session) -> Result<T> + Sync),
        key: &(dyn Fn(&security_key::Session) -> Result<T> + Sync),
    ) -> Result<T> {
        let (stop_phone, stop_key) = (CancelFlag::new(), CancelFlag::new());
        let used = Mutex::new(self.only);
        // Whichever is used first ends the other. It's told whether it was.
        let choose = |via: Via, other: &CancelFlag| {
            let mut used = used.lock().unwrap_or_else(PoisonError::into_inner);
            if used.is_none() {
                *used = Some(via);
                other.cancel();
                self.window.log(&format!("using {via:?}"));
                self.window.using(via);
            }
            *used == Some(via)
        };
        let ask_phone = || {
            let session = phone::Session {
                rp_id: self.rp_id,
                show: &|step| self.window.show_phone(step),
                cancel: &stop_phone,
                chosen: &|| choose(Via::Phone, &stop_key),
                log: &|line| self.window.log(line),
            };
            let mut said = false;
            loop {
                match phone(&session) {
                    // The key goes on, and the person can still turn Bluetooth on.
                    Err(e) if e == no_bluetooth() && self.only.is_none() => {
                        if !std::mem::replace(&mut said, true) {
                            self.window.log(&format!("Phone: {}", e.code));
                            self.window.show_phone(phone::Step::Unavailable(e));
                        }
                    }
                    result => return result,
                }
                let again = Instant::now() + LOOK_AGAIN;
                while Instant::now() < again {
                    if stop_phone.is_cancelled() {
                        return Err(cancelled());
                    }
                    thread::sleep(Duration::from_millis(50));
                }
            }
        };
        let ask_key = || {
            let session = security_key::Session::new(self.rp_id, self.finder, self.window, &stop_key);
            let chosen = || choose(Via::SecurityKey, &stop_phone);
            key(&if self.only.is_none() { session.beside_phone(&chosen) } else { session })
        };
        thread::scope(|threads| {
            let (done, results) = channel();
            if self.only != Some(Via::SecurityKey) {
                let done = done.clone();
                threads.spawn(move || done.send((Via::Phone, ask_phone())));
            }
            if self.only != Some(Via::Phone) {
                threads.spawn(move || done.send((Via::SecurityKey, ask_key())));
            }
            loop {
                match results.recv_timeout(Duration::from_millis(50)) {
                    Ok((via, result)) => {
                        let used = *used.lock().unwrap_or_else(PoisonError::into_inner);
                        match result {
                            // It was never used, so the other one goes on.
                            Err(e) if used != Some(via) => {
                                self.window.log(&format!("{via:?} ended: {}", e.code));
                                if via == Via::Phone && e != cancelled() {
                                    self.window.show_phone(phone::Step::Unavailable(e));
                                }
                            }
                            result => return result,
                        }
                    }
                    Err(RecvTimeoutError::Timeout) => {}
                    Err(RecvTimeoutError::Disconnected) => return Err(cancelled()),
                }
                if self.cancel.is_cancelled() {
                    stop_phone.cancel();
                    stop_key.cancel();
                }
            }
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::security_key::{PinAsk, Reply, ReportLink, Step};
    use filekey_core::Error;
    use std::sync::atomic::{AtomicUsize, Ordering};
    use zeroize::Zeroizing;

    struct NoKeys;

    impl Finder for NoKeys {
        fn plugged_in(&self) -> Vec<String> {
            Vec::new()
        }

        fn open(&self, _: &str) -> Result<Box<dyn ReportLink>> {
            unreachable!("there's none")
        }
    }

    /// What the window says of the phone.
    #[derive(Default)]
    struct Said(Mutex<Vec<phone::Step>>);

    impl Prompter for Said {
        fn show(&self, _: Step) {}
        fn ask_pin(&self, _: PinAsk, _: Reply<Zeroizing<String>>) {}
        fn pick(&self, _: Vec<String>, _: Reply<usize>) {}
        fn log(&self, _: &str) {}
    }

    impl Window for Said {
        fn show_phone(&self, step: phone::Step) {
            self.0.lock().unwrap().push(step);
        }

        fn using(&self, _: Via) {}
    }

    #[test]
    fn a_phone_can_be_asked_once_bluetooth_is_turned_on() {
        let (window, cancel, looks) = (Said::default(), CancelFlag::new(), AtomicUsize::new(0));
        let asking = Asking { rp_id: "filekey.app", only: None, finder: &NoKeys, window: &window, cancel: &cancel };
        let answer = asking.either(
            &|session: &phone::Session| {
                if looks.fetch_add(1, Ordering::Relaxed) < 2 {
                    return Err(no_bluetooth());
                }
                (session.show)(phone::Step::Scan("a code".into()));
                assert!((session.chosen)());
                Ok("the phone's")
            },
            &|key: &security_key::Session| key.sign_in(&[0; 32], &[]).map(|_| "the key's"),
        );
        assert_eq!(answer, Ok("the phone's"));
        let off = phone::Step::Unavailable(no_bluetooth());
        assert_eq!(*window.0.lock().unwrap(), [off, phone::Step::Scan("a code".into())], "it says so once");
    }

    #[test]
    fn a_stop_ends_the_wait_for_bluetooth() {
        let (window, cancel) = (Said::default(), CancelFlag::new());
        let asking = Asking { rp_id: "filekey.app", only: None, finder: &NoKeys, window: &window, cancel: &cancel };
        let started = Instant::now();
        let answer: Result<()> = asking.either(
            &|_: &phone::Session| {
                cancel.cancel();
                Err(no_bluetooth())
            },
            &|key: &security_key::Session| key.sign_in(&[0; 32], &[]).map(drop),
        );
        assert_eq!(answer, Err(cancelled()));
        assert!(started.elapsed() < LOOK_AGAIN);
        // A passkey that's on a phone and nowhere else can't be asked for then.
        let asking = Asking { only: Some(Via::Phone), cancel: &CancelFlag::new(), ..asking };
        let failed: Result<()> =
            asking.either(&|_: &phone::Session| Err(no_bluetooth()), &|_: &security_key::Session| Err(Error::new("x", "")));
        assert_eq!(failed, Err(no_bluetooth()));
    }
}
