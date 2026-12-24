//! FileKey's passkeys on a USB security key, asked directly over CTAP2 the way Chrome asks. A passkey saved here and one that
//! Chrome saved on the same key on filekey.app are the same kind of thing, and each gives the same key in both:
//!
//! - the site is filekey.app, the passkey is kept on the key (discoverable), and verification is required;
//! - FileKey's PRF input becomes the hmac-secret salt as WebAuthn's PRF extension says, and what comes back is PRF's result;
//! - every sign-in verifies the person (by fingerprint or PIN), since a key's hmac-secret is another one without that.
//!
//! A session finds the one key that's plugged in, verifies the person, then saves a passkey or signs in. Its prompter is
//! FileKey's window: it shows what the key needs, and asks for the PIN. It all runs on the caller's thread.

use crate::cbor::{Cbor, malformed, map};
use crate::ctap2::{self, Client, Fault, GAVE_UP_AFTER, Info, MAY_SAVE, MAY_SIGN_IN, Proof, Token, normal_pin, status};
use crate::ctaphid::{Channel, busy, cancelled, not_allowed};
pub use crate::ctaphid::{Report, ReportLink};
use crate::pin_uv::Version;
use crate::{Answer, Created, Key, Via};
use filekey_core::files::CancelFlag;
use filekey_core::{Error, Result, sha256};
use std::cell::{Cell, RefCell};
use std::sync::mpsc;
use std::thread::sleep;
use std::time::{Duration, Instant};
use zeroize::Zeroizing;

/// What FileKey's window says about the security key.
#[derive(Clone, Debug, PartialEq)]
pub enum Step {
    /// None is plugged in.
    PlugIn,
    /// More than one is. FileKey asks just one.
    Several,
    /// FileKey can't use this one, and why. Only while a phone is asked too, which goes on.
    Unusable(Error),
    /// It wants a touch.
    Touch,
    /// It wants a fingerprint, after `misses` that it didn't know, with `left` tries before it takes only its PIN.
    Fingerprint { misses: u32, left: Option<i64> },
    /// FileKey is talking to it: there's nothing to do.
    Working,
}

/// Why the PIN is asked for.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum PinAsk {
    /// The first time, with how many tries there are before the key locks.
    Enter {
        left: Option<i64>,
    },
    Wrong {
        left: Option<i64>,
    },
    /// It never went to the key, so there are as many tries as before.
    TooShort {
        minimum: usize,
        left: Option<i64>,
    },
}

/// Takes the person's answer to a question. Letting it go without one is a no.
pub type Reply<T> = mpsc::Sender<T>;

/// FileKey's window. A question returns at once, and its answer comes through `reply`. One that a stop ended is the window's to
/// close, and an answer that's late goes nowhere.
pub trait Prompter: Sync {
    fn show(&self, step: Step);
    fn ask_pin(&self, ask: PinAsk, reply: Reply<Zeroizing<String>>);
    /// Which of several passkeys to use.
    fn pick(&self, passkeys: Vec<String>, reply: Reply<usize>);
    /// What happens, for FileKey's log. There are no keys, IDs, names or PINs in it.
    fn log(&self, line: &str);
}

/// The security keys plugged in.
pub trait Finder: Sync {
    /// Each by a name that's another one whenever it's plugged in again.
    fn plugged_in(&self) -> Vec<String>;
    fn open(&self, key: &str) -> Result<Box<dyn ReportLink>>;
}

/// This computer's.
pub fn plugged_in() -> &'static dyn Finder {
    &crate::hidraw::HidRaw
}

/// The hmac-secret salt for a WebAuthn PRF input (WebAuthn, section 10.1.4), as every browser makes it.
pub(crate) fn hmac_salt(prf_input: &[u8; 32]) -> [u8; 32] {
    sha256(&[b"WebAuthn PRF\0", &prf_input[..]].concat())
}

mod say {
    use super::Error;

    macro_rules! errors {
        ($($name:ident: $code:literal, $message:literal;)*) => { $(pub fn $name() -> Error { Error::new($code, $message) })* };
    }

    errors! {
        no_hmac_secret: "security_key_no_prf", "This security key can't make FileKey's key. It needs one that supports hmac-secret, such as a YubiKey 5 or Bio";
        no_passkeys: "security_key_no_passkey", "There's no FileKey passkey on this security key";
        no_prf: "no_prf", "This passkey on the security key can't make FileKey's key";
        no_pin: "security_key_no_pin", "Set a PIN on this security key first, then try again. Chrome's settings can set one";
        cant_verify: "security_key_no_uv", "This security key can't check that it's you, so FileKey can't use it";
        pin_locked: "security_key_pin_blocked", "This security key's PIN is locked after too many wrong tries";
        unplug_and_retry: "security_key_pin_auth_blocked", "Too many wrong PINs. Unplug the security key, plug it back in and try again";
        full: "security_key_full", "This security key has no room for another passkey";
        denied: "security_key_denied", "The security key said no";
        not_verified: "security_key_not_verified", "The security key didn't check that it's you";
        too_old: "security_key_too_old", "This security key is too old for FileKey's passkeys";
        change_pin: "security_key_change_pin", "This security key's PIN has to be changed before it can be used. Chrome's settings can change it";
        pin_rules: "security_key_pin_policy", "This security key won't take that PIN";
        not_touched: "security_key_not_touched", "The security key wasn't used";
        too_slow: "security_key_timeout", "The security key wasn't touched in time";
        needs_fingerprint: "security_key_needs_fingerprint", "This security key only takes a fingerprint for FileKey, and it isn't taking fingerprints now. Unlock its fingerprints with its PIN in Chrome's settings";
    }
}

/// How the person was verified.
enum Verified {
    Token(Token),
    /// The key does it while it answers.
    InRequest,
}

/// One time that a security key is asked.
pub struct Session<'a> {
    rp_id: &'a str,
    finder: &'a dyn Finder,
    prompter: &'a dyn Prompter,
    cancel: &'a CancelFlag,
    chosen: Option<&'a dyn Fn() -> bool>,
    /// The person has used the key.
    touched: Cell<bool>,
    shown: RefCell<Option<Step>>,
    // The tests are in more of a hurry.
    gave_up_after: Duration,
    /// How long a key may be there before FileKey says that Linux doesn't let it in. That comes a moment after the key itself.
    let_in_within: Duration,
}

impl<'a> Session<'a> {
    pub fn new(rp_id: &'a str, finder: &'a dyn Finder, prompter: &'a dyn Prompter, cancel: &'a CancelFlag) -> Self {
        Self {
            rp_id,
            finder,
            prompter,
            cancel,
            chosen: None,
            touched: Cell::new(false),
            shown: RefCell::new(None),
            gave_up_after: GAVE_UP_AFTER,
            let_in_within: Duration::from_secs(3),
        }
    }

    /// A phone is asked at the same time, and whichever the person uses answers. `chosen` is called when they use the key: by a
    /// fingerprint on one that has a reader, or by a touch on another, whose PIN is only then asked for. It says whether the
    /// key was first. A key that FileKey can't use doesn't end it: the window says why, and another key can still be plugged
    /// in.
    pub fn beside_phone(mut self, chosen: &'a dyn Fn() -> bool) -> Self {
        self.chosen = Some(chosen);
        self
    }

    /// Save a new passkey called `name` on the key. Its own key comes from a sign-in afterwards: few security keys give it
    /// when they save. One that was saved just as a stop came is given all the same, since it's on the key now.
    pub fn create(&self, name: &str) -> Result<Created> {
        self.with_key(true, &|client, info| {
            if !info.keeps_passkeys() {
                return Err(say::too_old().into());
            }
            let mut extensions = map! {"hmac-secret" => true};
            // As Chrome asks for a passkey that's kept on the key: it shows only after verification, or by its ID.
            if info.cred_protect() {
                extensions.insert("credProtect", 2);
            }
            let auth = self.verified(client, info, MAY_SAVE, &|proof, _| {
                let request = ctap2::save_request(self.rp_id, name, extensions.clone(), proof)?;
                self.still_on()?;
                client.save(&request)
            })?;
            let id = auth.credential_id.as_ref().filter(|_| auth.is_for(self.rp_id)).ok_or_else(malformed)?;
            if !auth.is_verified() {
                return Err(say::not_verified().into());
            }
            let prf = auth.extensions.as_ref().and_then(|e| e.get("hmac-secret")).and_then(Cbor::as_bool) == Some(true);
            self.prompter.log(&format!("saved prf={prf}"));
            Ok(Created { credential_id: id.clone(), via: Via::SecurityKey, prf, key: None })
        })
    }

    /// Sign in with one of the passkeys `allow`, or with any of the site's that's kept on the key when that's empty. Then every
    /// one of them answers.
    pub fn sign_in(&self, prf_input: &[u8; 32], allow: &[&[u8]]) -> Result<Vec<Answer>> {
        self.with_key(false, &|client, info| {
            let (answers, shared) = self.verified(client, info, MAY_SIGN_IN, &|proof, version| {
                // hmac-secret has a key agreement of its own, a fresh one each time.
                let (mine, shared) = client.agree(version)?;
                let salt = shared.encrypt(&hmac_salt(prf_input))?;
                let mut hmac_secret = map! {1 => mine, 2 => &salt[..], 3 => &shared.authenticate(&salt)[..]};
                if version == Version::Two {
                    hmac_secret.insert(4, 2);
                }
                let request = ctap2::sign_in_request(self.rp_id, allow, map! {"hmac-secret" => hmac_secret}, proof)?;
                self.still_on()?;
                Ok((client.sign_in(&request, allow)?, shared))
            })?;
            let count = answers.len();
            let mut with_key = Vec::new();
            for answer in answers {
                if !answer.auth.is_for(self.rp_id) {
                    return Err(malformed().into());
                }
                // Without verification it would be another key.
                if !answer.auth.is_verified() {
                    return Err(say::not_verified().into());
                }
                let Some(sealed) = answer.auth.extensions.as_ref().and_then(|e| e.get("hmac-secret")).and_then(Cbor::as_bytes) else {
                    continue;
                };
                let key = shared.decrypt(sealed)?;
                let key = Key::new(key[..].try_into().map_err(|_| malformed())?);
                with_key.push(Answer { credential_id: answer.credential_id, key, name: answer.name, via: Via::SecurityKey });
            }
            self.prompter.log(&format!("answered passkeys={count} with-key={}", with_key.len()));
            if with_key.is_empty() { Err(say::no_prf().into()) } else { Ok(with_key) }
        })
    }

    /// Sign in and settle on one passkey: the only one, or the one the person picks. Each is shown as `describe` says, with
    /// `preferred`, the one that was used last, on top.
    pub fn sign_in_one(
        &self,
        prf_input: &[u8; 32],
        allow: &[&[u8]],
        preferred: Option<&[u8]>,
        describe: &dyn Fn(&Answer) -> String,
    ) -> Result<Answer> {
        let mut answers = self.sign_in(prf_input, allow)?;
        answers.sort_by_key(|answer| Some(&answer.credential_id[..]) != preferred);
        let mut i = 0;
        if answers.len() > 1 {
            let names = answers.iter().map(describe).collect();
            i = self.until_cancelled(|reply| self.prompter.pick(names, reply))?;
        }
        if i < answers.len() { Ok(answers.swap_remove(i)) } else { Err(cancelled()) }
    }

    // Verifying the person

    /// Verify the person, then make a request that shows it (`ask`). A CTAP 2.0 key that checks a fingerprint in the request
    /// itself wants its PIN once its fingerprints fail. Then the request is made again, with that.
    fn verified<T>(&self, client: &Client, info: &Info, may: i64, ask: &dyn Fn(Proof, Version) -> ctap2::Result<T>) -> ctap2::Result<T> {
        let (verified, version) = self.verify(client, info, may)?;
        let result = match &verified {
            Verified::Token(token) => ask(Proof::Token(token), version),
            Verified::InRequest => ask(Proof::InRequest, version),
        };
        match result {
            Err(Fault::Status(status::PUAT_REQUIRED)) if matches!(verified, Verified::InRequest) && info.pin() == Some(true) => {
                self.use_key()?;
                self.prompter.log("fingerprint in the request failed");
                let token = self.token_by_pin(client, info, version, may)?;
                ask(Proof::Token(&token), version)
            }
            Ok(done) => {
                self.use_key()?;
                Ok(done)
            }
            Err(e) => Err(e),
        }
    }

    fn verify(&self, client: &Client, info: &Info, may: i64) -> ctap2::Result<(Verified, Version)> {
        if !info.speaks_ctap2() {
            return Err(say::too_old().into());
        }
        if !info.hmac_secret() {
            return Err(say::no_hmac_secret().into());
        }
        let version = info.protocol();
        if let (Some(true), Some(version)) = (info.verifies(), version) {
            if !info.tokens() {
                if info.pin().is_some() {
                    self.wait_for_touch(client, info)?;
                }
                self.prompter.log("verified by=request");
                return Ok((Verified::InRequest, version));
            }
            if let Some(token) = self.token_by_fingerprint(client, info, version, may)? {
                return Ok((Verified::Token(token), version));
            }
            if info.no_pin_for_passkeys() {
                return Err(say::needs_fingerprint().into());
            }
        }
        let version = version.filter(|_| info.pin().is_some()).ok_or_else(say::cant_verify)?;
        Ok((Verified::Token(self.token_by_pin(client, info, version, may)?), version))
    }

    /// A token by fingerprint, or `None` when it's time for the PIN. The key says how many times to ask (3 if it doesn't). One
    /// that says 1 has the finger tried again by itself. When the last of them times out, the person isn't there, so that ends
    /// it rather than asking for the PIN.
    fn token_by_fingerprint(&self, client: &Client, info: &Info, version: Version, may: i64) -> ctap2::Result<Option<Token>> {
        let most = info.fingerprint_asks.unwrap_or(3);
        let (mut asked, mut misses, mut left) = (0, 0, None);
        while asked < most {
            self.still_on()?;
            asked += 1;
            self.show(Step::Fingerprint { misses, left });
            match client.token_by_fingerprint(version, may, self.rp_id) {
                Ok(token) => {
                    self.use_key()?;
                    self.prompter.log(&format!("verified by=fingerprint asked={asked}"));
                    return Ok(Some(token));
                }
                Err(Fault::Status(status::UV_INVALID)) => {
                    self.use_key()?; // it was a finger all the same
                    misses += 1;
                    left = client.fingerprint_tries(version).ok();
                    self.show(Step::Fingerprint { misses, left });
                    if left == Some(0) {
                        break;
                    }
                }
                Err(Fault::Status(status::USER_ACTION_TIMEOUT | status::ACTION_TIMEOUT)) => {
                    if asked >= most {
                        return Err(if self.is_waiting() { say::not_touched() } else { say::too_slow() }.into());
                    }
                }
                // It took too many wrong ones before, and says so at once. That's no touch.
                Err(Fault::Status(status::UV_BLOCKED)) => break,
                Err(e) => return Err(e),
            }
        }
        self.prompter.log(&format!("fingerprint gave up asked={asked} misses={misses}"));
        Ok(None)
    }

    /// A token by the PIN that the person types in FileKey's window. It's asked for again after a wrong one, or one that's too
    /// short.
    fn token_by_pin(&self, client: &Client, info: &Info, version: Version, may: i64) -> ctap2::Result<Token> {
        if info.pin() != Some(true) {
            return Err(say::no_pin().into());
        }
        if info.no_pin_for_passkeys() {
            return Err(say::cant_verify().into());
        }
        if info.must_change_pin {
            return Err(say::change_pin().into());
        }
        self.wait_for_touch(client, info)?;
        let mut left = self.pin_tries_left(client, version)?;
        let mut ask = PinAsk::Enter { left };
        loop {
            let pin = normal_pin(&self.until_cancelled(|reply| self.prompter.ask_pin(ask, reply))?);
            if pin.chars().count() < info.shortest_pin {
                ask = PinAsk::TooShort { minimum: info.shortest_pin, left };
                continue;
            }
            if pin.len() > 63 {
                ask = PinAsk::Wrong { left };
                continue;
            }
            self.show(Step::Working);
            match client.token_by_pin(version, &pin, may, self.rp_id, info.tokens()) {
                Ok(token) => {
                    self.prompter.log("verified by=pin");
                    return Ok(token);
                }
                Err(Fault::Status(status::PIN_INVALID)) => {
                    self.prompter.log("pin wrong");
                    left = self.pin_tries_left(client, version)?;
                    ask = PinAsk::Wrong { left };
                }
                Err(e) => return Err(e),
            }
        }
    }

    /// How many tries its PIN has left, or `None` when the key doesn't say. It fails when no PIN would do any more, or none until
    /// the key is plugged in again.
    fn pin_tries_left(&self, client: &Client, version: Version) -> ctap2::Result<Option<i64>> {
        match self.when_free(|| client.pin_tries(version)) {
            Ok((0, _)) => Err(say::pin_locked().into()),
            Ok((_, true)) => Err(say::unplug_and_retry().into()),
            Ok((left, false)) => Ok(Some(left)),
            Err(Fault::Status(_)) => Ok(None),
            Err(Fault::Error(e)) if e == malformed() => Ok(None),
            Err(e) => Err(e),
        }
    }

    // The key itself

    /// Find the one key that's plugged in, asking for one, or for just one, until it is, and do `work` with it, which may be
    /// something that `saves` a passkey there.
    fn with_key<T>(&self, saves: bool, work: &dyn Fn(&Client, &Info) -> ctap2::Result<T>) -> Result<T> {
        let mut unusable = None;
        // The key that was there last, and since when.
        let mut seen = (String::new(), Instant::now());
        loop {
            self.still_on()?;
            match &self.finder.plugged_in()[..] {
                [] => self.show(Step::PlugIn),
                [key] if unusable.as_ref() == Some(key) => {}
                [key] => {
                    if seen.0 != *key {
                        seen = (key.clone(), Instant::now());
                    }
                    match self.with_this_key(key, saves, work) {
                        Err(e) if e == not_allowed() && seen.1.elapsed() < self.let_in_within => {}
                        // The phone's still asked, and another key may be plugged in.
                        Err(e) if self.is_waiting() && e.code != "cancelled" => {
                            self.prompter.log(&format!("not used: {}", e.code));
                            if e == say::not_touched() {
                                continue;
                            }
                            if e != busy() {
                                unusable = Some(key.clone());
                            }
                            self.show(Step::Unusable(e));
                        }
                        result => return result,
                    }
                }
                _ => self.show(Step::Several),
            }
            self.pause(Duration::from_millis(400))?;
        }
    }

    /// Open a channel to the key, and do `work` with it. When the key says no, that becomes words a person can act on.
    fn with_this_key<T>(&self, key: &str, saves: bool, work: &dyn Fn(&Client, &Info) -> ctap2::Result<T>) -> Result<T> {
        let channel = Channel::new(self.finder.open(key)?);
        self.prompter.log(&format!("key \"{}\"", channel.product()));
        self.show(Step::Working);
        // Where a fingerprint is asked for, that's the touch.
        let touch_needed = || {
            if !matches!(*self.shown.borrow(), Some(Step::Fingerprint { .. })) {
                self.show(Step::Touch);
            }
        };
        let (channel, gave_up_after) = (RefCell::new(channel), self.gave_up_after);
        let client = Client { channel, cancel: self.cancel, touch_needed: &touch_needed, gave_up_after };
        let result = self.hello(&client).and_then(|info| work(&client, &info));
        // Nothing that comes after a stop is used. But a passkey that was saved is on the key now.
        if !saves || result.is_err() {
            self.still_on()?;
        }
        result.map_err(|fault| match fault {
            Fault::Error(e) => e,
            Fault::Status(status) => {
                self.prompter.log(&format!("status 0x{status:02X}"));
                match status {
                    status::KEEPALIVE_CANCEL | status::OPERATION_DENIED => say::denied(),
                    status::NO_CREDENTIALS => say::no_passkeys(),
                    status::KEY_STORE_FULL => say::full(),
                    status::PIN_NOT_SET | status::PUAT_REQUIRED => say::no_pin(),
                    status::PIN_POLICY_VIOLATION => say::pin_rules(),
                    status::PIN_BLOCKED => say::pin_locked(),
                    status::PIN_AUTH_BLOCKED => say::unplug_and_retry(),
                    status::USER_ACTION_TIMEOUT | status::ACTION_TIMEOUT => say::too_slow(),
                    status::UNSUPPORTED_ALGORITHM | status::UNSUPPORTED_OPTION => say::too_old(),
                    _ => Error::new("security_key_failed", format!("The security key couldn't do that (error {status})")),
                }
            }
        })
    }

    /// What the key can do.
    fn hello(&self, client: &Client) -> ctap2::Result<Info> {
        let info = self.when_free(|| client.hello())?;
        self.prompter.log(&info.to_string());
        Ok(info)
    }

    /// Ask the key something. Another program's request may hold it for a moment, and then it's asked again.
    fn when_free<T>(&self, ask: impl Fn() -> ctap2::Result<T>) -> ctap2::Result<T> {
        for _ in 0..3 {
            match ask() {
                Err(Fault::Error(e)) if e == busy() => self.pause(Duration::from_millis(500))?,
                answer => return answer,
            }
        }
        ask()
    }

    /// Before the PIN is asked for, or a request that checks a fingerprint itself: a touch, which says that the person chose the
    /// key. When the key gives up on one it's asked again, until something ends it.
    fn wait_for_touch(&self, client: &Client, info: &Info) -> ctap2::Result<()> {
        while self.is_waiting() {
            self.still_on()?;
            match client.select(self.rp_id, info.speaks_ctap21()) {
                Ok(()) => self.use_key()?,
                Err(Fault::Status(status::USER_ACTION_TIMEOUT | status::ACTION_TIMEOUT)) => {}
                Err(e) => return Err(e),
            }
        }
        Ok(())
    }

    /// A phone is asked too, and the person hasn't used the key.
    fn is_waiting(&self) -> bool {
        self.chosen.is_some() && !self.touched.get()
    }

    /// The person used the key.
    fn use_key(&self) -> Result<()> {
        if self.touched.replace(true) {
            return Ok(());
        }
        self.prompter.log("touched");
        if let Some(chosen) = self.chosen {
            if !chosen() {
                return Err(cancelled());
            }
            self.show(Step::Working);
        }
        Ok(())
    }

    // The window

    fn show(&self, step: Step) {
        if self.shown.replace(Some(step.clone())).as_ref() != Some(&step) {
            self.prompter.show(step);
        }
    }

    /// The answer to a question, or "cancelled" if there's none, and as soon as something ends the session.
    fn until_cancelled<T>(&self, question: impl FnOnce(Reply<T>)) -> Result<T> {
        self.still_on()?;
        let (reply, answer) = mpsc::channel();
        question(reply);
        *self.shown.borrow_mut() = None; // the window shows the question now
        loop {
            let answer = answer.recv_timeout(Duration::from_millis(50));
            self.still_on()?;
            match answer {
                Ok(answer) => return Ok(answer),
                Err(mpsc::RecvTimeoutError::Timeout) => {}
                Err(mpsc::RecvTimeoutError::Disconnected) => return Err(cancelled()),
            }
        }
    }

    /// Fails once something ended the session, so that nothing more goes to the key and nothing it answered is used.
    fn still_on(&self) -> Result<()> {
        if self.cancel.is_cancelled() { Err(cancelled()) } else { Ok(()) }
    }

    fn pause(&self, time: Duration) -> Result<()> {
        const SLICE: Duration = Duration::from_millis(50);
        for _ in 0..time.as_millis() / SLICE.as_millis() {
            self.still_on()?;
            sleep(SLICE);
        }
        self.still_on()
    }
}

#[cfg(test)]
mod tests;
