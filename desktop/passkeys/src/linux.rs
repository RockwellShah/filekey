//! Linux's passkey window is FileKey's own. It asks a phone and a security key at the same time, and whichever the person uses
//! answers.

use crate::ctaphid::cancelled;
use crate::security_key::{self, Finder, Prompter};
use crate::{Answer, Created, Via, phone};
use filekey_core::Result;
use filekey_core::files::CancelFlag;
use std::sync::mpsc::{RecvTimeoutError, channel};
use std::sync::{Mutex, PoisonError};
use std::thread;
use std::time::Duration;

/// FileKey's window, while it asks for a passkey. It's called from other threads.
pub trait Window: Prompter {
    fn show_phone(&self, step: phone::Step);
    /// The person is using this one, so from here on the window is about nothing else.
    fn using(&self, via: Via);
}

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
            };
            phone(&session)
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
                            // It was never used, so the other one goes on: without Bluetooth, no phone can be asked.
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
