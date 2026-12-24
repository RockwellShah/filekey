//! A USB security key in software, for tests: CTAPHID packets in and out, and the CTAP2 commands FileKey sends, answered as CTAP
//! 2.1 says a security key answers them. It keeps its passkeys, checks its PIN, the fingerprint and the tokens, and makes
//! hmac-secret outputs from a random secret of each passkey (another one without verification, as real keys do). Its settings
//! make it a fingerprint key like a YubiKey Bio, a CTAP 2.0 key with only a PIN, one with no PIN set, and so on. It can also
//! misbehave on purpose.

use crate::cbor::{Cbor, map};
use crate::ctap2::{self, hmac_salt, status};
use crate::ctaphid::{self, BROADCAST, CHANNEL_BUSY, ChannelId, REPORT_SIZE, TOUCH_NEEDED, packets};
pub use crate::ctaphid::{Report, ReportLink};
use crate::pin_uv::{self, Shared, Version};
use filekey_core::{Result, sha256};
use p256::SecretKey;
use p256::elliptic_curve::Generate;
use std::collections::VecDeque;
use std::sync::{Arc, Mutex, MutexGuard};
use std::thread::sleep;
use std::time::{Duration, Instant};

#[derive(Clone)]
pub struct Settings {
    pub versions: Vec<&'static str>,
    pub protocols: Vec<i64>,
    /// Its option "uv": a fingerprint reader that's set up, one that isn't, or none.
    pub fingerprints: Option<bool>,
    /// Its option "clientPin".
    pub has_pin: Option<bool>,
    pub tokens: bool,
    pub hmac_secret: bool,
    pub cred_protect: bool,
    pub pin: String,
    /// Fingerprints that don't match before one does.
    pub fingerprint_misses: u32,
    /// How many times it says "touch needed" before it answers what needs a touch.
    pub keepalives: u32,
    /// It waits for a touch that never comes, until it's told to stop.
    pub never_touched: bool,
    /// It answers without saying that the person was verified (a broken key).
    pub drops_verified: bool,
    /// ...or was there.
    pub drops_present: bool,
    /// No passkey but the first gives a key.
    pub no_hmac_secret_on_next: bool,
    pub must_change_pin: bool,
    /// Its PIN does nothing for passkeys.
    pub no_pin_for_passkeys: bool,
    pub fingerprint_asks: Option<i64>,
    /// How many times nobody gives a fingerprint, or a touch that picks the key, before someone does.
    pub timeouts: u32,
    /// With `never_touched`: it answers after all when it's told to stop, as when a touch crosses that.
    pub answers_when_stopped: bool,
    /// It sends only the first packet of a long answer. Then other programs' packets come without end.
    pub floods: bool,
    /// How many times it's busy with another program when it's asked for a channel.
    pub busy: u32,
    /// Its fingerprints fail in the request itself.
    pub fingerprint_fails_in_request: bool,
    /// The last packet of a request with this command reaches it, but sending that is said to have failed.
    pub last_packet_fails: Option<u8>,
    /// Its reader took too many wrong fingerprints before.
    pub fingerprints_blocked: bool,
    /// How many tries its PIN has left.
    pub pin_tries: i64,
    /// How many times it's busy with another program when it's asked for that.
    pub busy_pin_tries: u32,
    /// It takes no PIN until it's plugged in again, and says so with the tries that are left.
    pub unplug_first: bool,
    /// Once it's touched, it answers CTAP 2.0's request for a touch with "PIN auth invalid", as many keys do.
    pub touch_says_auth_invalid: bool,
    /// How many times it answers that with "denied" first, as a Titan v2 does when nobody touches it.
    pub touch_denials: u32,
}

impl Default for Settings {
    /// A key like a YubiKey Bio.
    fn default() -> Self {
        Self {
            versions: vec!["FIDO_2_0", "FIDO_2_1"],
            protocols: vec![2, 1],
            fingerprints: Some(true),
            has_pin: Some(true),
            tokens: true,
            hmac_secret: true,
            cred_protect: true,
            pin: "1234".into(),
            fingerprint_misses: 0,
            keepalives: 2,
            never_touched: false,
            drops_verified: false,
            drops_present: false,
            no_hmac_secret_on_next: false,
            must_change_pin: false,
            no_pin_for_passkeys: false,
            fingerprint_asks: None,
            timeouts: 0,
            answers_when_stopped: false,
            floods: false,
            busy: 0,
            fingerprint_fails_in_request: false,
            last_packet_fails: None,
            fingerprints_blocked: false,
            pin_tries: 8,
            busy_pin_tries: 0,
            unplug_first: false,
            touch_says_auth_invalid: false,
            touch_denials: 0,
        }
    }
}

impl Settings {
    /// A CTAP 2.1 key with a PIN and no fingerprint reader, like a YubiKey 5.
    pub fn pin_only() -> Self {
        Self { fingerprints: None, ..Self::default() }
    }

    /// A CTAP 2.0 key with a PIN and no fingerprint reader.
    pub fn old() -> Self {
        Self { versions: vec!["U2F_V2", "FIDO_2_0"], protocols: vec![1], tokens: false, cred_protect: false, ..Self::pin_only() }
    }
}

#[derive(Clone)]
pub struct Passkey {
    pub id: Vec<u8>,
    pub rp_id: String,
    pub name: String,
    pub cred_protect: i64,
    user_id: Vec<u8>,
    with_uv: [u8; 32],
    without_uv: [u8; 32],
    hmac_secret: bool,
}

struct Issued {
    bytes: [u8; 32],
    version: i64,
    may: i64,
    rp_id: Option<String>,
    /// It came with a touch, which counts for the request after it too.
    touched: bool,
}

/// A request that comes in several packets.
struct Incoming {
    command: u8,
    len: usize,
    data: Vec<u8>,
    sequence: u8,
}

/// A passkey that's still to answer.
struct Next {
    passkey: Passkey,
    verified: bool,
    salt: Option<Vec<u8>>,
    shared: Option<Arc<Shared>>,
}

pub struct State {
    pub settings: Settings,
    pub passkeys: Vec<Passkey>,
    /// What came in: "init", "getInfo", "clientPIN 6", "makeCredential", "getAssertion allow=1", "cancel" and so on.
    pub log: Vec<String>,
    /// Called when the first packet of a request that has several comes in.
    pub on_long_request: Option<Box<dyn Fn() + Send>>,
    /// Whether anyone has it open.
    pub open: bool,
    outbox: VecDeque<Report>,
    incoming: Option<Incoming>,
    agreement_key: SecretKey,
    pin_tries: i64,
    fingerprint_tries: i64,
    misses: u32,
    token: Option<Issued>,
    /// It waits for a touch. When it's told to stop, this is what it might answer all the same.
    waiting: Option<Option<Cbor>>,
    flooding: bool,
    next: VecDeque<Next>,
}

/// The key. Its clones are the same one.
#[derive(Clone)]
pub struct SoftKey(Arc<Mutex<State>>);

const CHANNEL: ChannelId = [0x0A, 0x0B, 0x0C, 0x0D];
const INVALID_COMMAND: u8 = 0x01;
const INVALID_PARAMETER: u8 = 0x02;
const NOT_ALLOWED: u8 = 0x30;
const INVALID_SUBCOMMAND: u8 = 0x3E;
const UNAUTHORIZED_PERMISSION: u8 = 0x40;

fn random<const N: usize>() -> [u8; N] {
    crate::random().expect("the system has random bytes")
}

fn new_key() -> SecretKey {
    SecretKey::try_generate_from_rng(&mut getrandom::SysRng).expect("the system has random bytes")
}

/// A new passkey's public key, for ES256. Nobody here checks a signature, so its private key isn't kept.
fn public_key() -> Cbor {
    let mut key = pin_uv::cose(&new_key().public_key());
    if let Cbor::Map(entries) = &mut key {
        entries.retain(|(name, _)| *name != Cbor::Int(3));
    }
    key.insert(3, -7);
    key
}

fn hmac(key: &[u8], message: &[u8]) -> Vec<u8> {
    pin_uv::authenticate(Version::Two, key, message)
}

impl SoftKey {
    pub fn new(settings: Settings) -> Self {
        Self(Arc::new(Mutex::new(State {
            fingerprint_tries: if settings.fingerprints_blocked { 0 } else { 3 },
            pin_tries: settings.pin_tries,
            settings,
            passkeys: Vec::new(),
            log: Vec::new(),
            on_long_request: None,
            open: false,
            outbox: VecDeque::new(),
            incoming: None,
            agreement_key: new_key(),
            misses: 0,
            token: None,
            waiting: None,
            flooding: false,
            next: VecDeque::new(),
        })))
    }

    pub fn state(&self) -> MutexGuard<'_, State> {
        self.0.lock().unwrap_or_else(|e| e.into_inner())
    }

    /// Put a passkey on it, as if it was saved before. Gives its ID.
    pub fn add_passkey(&self, rp_id: &str, name: &str, hmac_secret: bool) -> Vec<u8> {
        let passkey = Passkey {
            id: random::<32>().to_vec(),
            rp_id: rp_id.into(),
            name: name.into(),
            cred_protect: 1,
            user_id: vec![1, 2, 3],
            with_uv: random(),
            without_uv: random(),
            hmac_secret,
        };
        let id = passkey.id.clone();
        self.state().passkeys.insert(0, passkey); // the newest first, as keys list them
        id
    }

    /// The PRF result that one of its passkeys gives for an input, with verification.
    pub fn expected(&self, id: &[u8], prf_input: &[u8; 32]) -> Vec<u8> {
        let state = self.state();
        let passkey = state.passkeys.iter().find(|p| p.id == id).expect("it's on this key");
        hmac(&passkey.with_uv, &hmac_salt(prf_input))
    }

    /// How many times something came in.
    pub fn count(&self, what: &str) -> usize {
        self.state().log.iter().filter(|line| line.starts_with(what)).count()
    }

    /// Plug it in for a session.
    pub fn link(&self) -> Box<dyn ReportLink> {
        self.state().open = true;
        Box::new(Link(self.clone()))
    }
}

/// The key as one program has it open.
struct Link(SoftKey);

impl Drop for Link {
    fn drop(&mut self) {
        self.0.state().open = false;
    }
}

impl ReportLink for Link {
    fn product(&self) -> &str {
        "Soft key"
    }

    fn send(&mut self, report: &Report) -> Result<()> {
        self.0.state().take(report)
    }

    fn receive(&mut self, _until: Instant) -> Result<Option<Report>> {
        let (report, flooding) = {
            let mut state = self.0.state();
            (state.outbox.pop_front(), state.flooding)
        };
        sleep(Duration::from_millis(1));
        if report.is_none() && flooding {
            let mut other = [0; REPORT_SIZE]; // on another program's channel
            other[..8].copy_from_slice(&[1, 2, 3, 4, ctaphid::KEEPALIVE, 0, 1, 2]);
            return Ok(Some(other));
        }
        Ok(report)
    }
}

impl State {
    /// A packet from the computer.
    fn take(&mut self, report: &Report) -> Result<()> {
        let channel: ChannelId = report[..4].try_into().expect("4 bytes");
        let command = report[4];
        if command & 0x80 == 0 {
            let Some(mut incoming) = self.incoming.take().filter(|i| channel == CHANNEL && command == i.sequence) else {
                return Ok(());
            };
            let more = (incoming.len - incoming.data.len()).min(REPORT_SIZE - 5);
            incoming.data.extend_from_slice(&report[5..5 + more]);
            incoming.sequence += 1;
            if incoming.data.len() < incoming.len {
                self.incoming = Some(incoming);
                return Ok(());
            }
            self.handle(incoming.command, &incoming.data);
            let fails = self.settings.last_packet_fails;
            return if fails.is_some() && fails == incoming.data.first().copied() { Err(ctaphid::no_answer()) } else { Ok(()) };
        }
        let len = usize::from(u16::from_be_bytes([report[5], report[6]]));
        let data = &report[7..7 + len.min(REPORT_SIZE - 7)];
        if command == ctaphid::INIT && channel == BROADCAST {
            self.log.push("init".into());
            if self.settings.busy > 0 {
                self.settings.busy -= 1;
                self.outbox.extend(packets(BROADCAST, ctaphid::ERROR, &[CHANNEL_BUSY]));
            } else {
                self.outbox.extend(packets(BROADCAST, ctaphid::INIT, &[data, &CHANNEL, &[2, 5, 6, 4, 5]].concat()));
            }
        } else if channel != CHANNEL {
        } else if command == ctaphid::CANCEL {
            self.log.push("cancel".into());
            match self.waiting.take() {
                Some(Some(answer)) if self.settings.answers_when_stopped => self.answer(&answer),
                Some(_) => self.refuse(status::KEEPALIVE_CANCEL),
                None => {}
            }
        } else if data.len() == len {
            self.handle(command, data);
        } else {
            self.incoming = Some(Incoming { command, len, data: data.to_vec(), sequence: 0 });
            if let Some(called) = &self.on_long_request {
                called();
            }
        }
        Ok(())
    }

    fn send(&mut self, status: u8, body: &[u8]) {
        let mut all = packets(CHANNEL, ctaphid::CBOR, &[&[status], body].concat());
        if self.settings.floods && all.len() > 1 {
            all.truncate(1);
            self.flooding = true;
        }
        self.outbox.extend(all);
    }

    fn refuse(&mut self, status: u8) {
        self.send(status, &[]);
    }

    fn answer(&mut self, body: &Cbor) {
        self.send(0, &body.encode());
    }

    /// Wait for a touch, which comes at once.
    fn touch(&mut self) {
        for _ in 0..self.settings.keepalives {
            self.outbox.extend(packets(CHANNEL, ctaphid::KEEPALIVE, &[TOUCH_NEEDED]));
        }
    }

    // CTAP2

    fn handle(&mut self, command: u8, data: &[u8]) {
        let (Some((&request, parameters)), ctaphid::CBOR) = (data.split_first(), command) else {
            self.log.push(format!("command {command:#04x}"));
            return self.outbox.extend(packets(CHANNEL, ctaphid::ERROR, &[INVALID_COMMAND]));
        };
        let p = Cbor::decode(parameters).unwrap_or(Cbor::Null);
        match request {
            ctap2::GET_INFO => {
                self.log.push("getInfo".into());
                self.info();
            }
            ctap2::CLIENT_PIN => {
                self.log.push(format!("clientPIN {}", p.get(2).and_then(Cbor::as_int).unwrap_or(-1)));
                self.client_pin(&p);
            }
            ctap2::MAKE_CREDENTIAL => {
                self.log.push("makeCredential".into());
                self.make_credential(&p);
            }
            ctap2::GET_ASSERTION => {
                let salted = p.get(4).is_some_and(|e| e.get("hmac-secret").is_some());
                let untouched = p.get(5).and_then(|o| o.get("up")).and_then(Cbor::as_bool) == Some(false);
                self.log.push(format!(
                    "getAssertion allow={}{}{}",
                    p.get(3).and_then(Cbor::as_array).map_or(0, <[_]>::len),
                    if salted { " hmac-secret" } else { "" },
                    if untouched { " up=false" } else { "" }
                ));
                self.get_assertion(&p);
            }
            ctap2::GET_NEXT_ASSERTION => {
                self.log.push("getNextAssertion".into());
                let Some(mut next) = self.next.pop_front() else { return self.refuse(NOT_ALLOWED) };
                next.salt = next.salt.filter(|_| !self.settings.no_hmac_secret_on_next);
                let answer = self.assertion(&next, None);
                self.answer(&answer);
            }
            ctap2::SELECTION => {
                self.log.push("selection".into());
                if !self.settings.versions.contains(&"FIDO_2_1") {
                    return self.refuse(INVALID_COMMAND);
                }
                self.touch();
                if self.settings.never_touched {
                    self.waiting = Some(None);
                } else if self.settings.timeouts > 0 {
                    self.settings.timeouts -= 1;
                    self.refuse(status::USER_ACTION_TIMEOUT);
                } else {
                    self.send(0, &[]);
                }
            }
            _ => self.refuse(INVALID_COMMAND),
        }
    }

    fn info(&mut self) {
        let s = &self.settings;
        let mut options = map! {"rk" => true, "up" => true, "plat" => false};
        if let Some(on) = s.fingerprints {
            options.insert("uv", on);
        }
        if let Some(on) = s.has_pin {
            options.insert("clientPin", on);
        }
        if s.tokens {
            options.insert("pinUvAuthToken", true);
        }
        if s.no_pin_for_passkeys {
            options.insert("noMcGaPermissionsWithClientPin", true);
        }
        let extensions = [(s.hmac_secret, "hmac-secret"), (s.cred_protect, "credProtect")];
        let mut info = map! {
            1 => Cbor::Array(s.versions.iter().map(|v| Cbor::from(*v)).collect()),
            2 => Cbor::Array(extensions.iter().filter(|(on, _)| *on).map(|(_, name)| Cbor::from(*name)).collect()),
            3 => &[0; 16][..],
            4 => options,
            0x10 => 5, // maxRPIDsForSetMinPINLength, which isn't how many times to ask for a fingerprint
        };
        if !s.protocols.is_empty() {
            info.insert(6, Cbor::Array(s.protocols.iter().map(|p| Cbor::Int(*p)).collect()));
        }
        if s.must_change_pin {
            info.insert(0x0C, true);
        }
        if let Some(n) = s.fingerprint_asks {
            info.insert(0x11, n);
        }
        self.answer(&info);
    }

    /// The secret shared with the computer, from the COSE key it sent.
    fn shared(&self, version: i64, theirs: Option<&Cbor>) -> Option<Shared> {
        let version = if version == 2 { Version::Two } else { Version::One };
        Some(Shared::between(version, &self.agreement_key, &pin_uv::public_key(theirs?).ok()?))
    }

    fn client_pin(&mut self, p: &Cbor) {
        let (Some(version), Some(sub)) = (p.get(1).and_then(Cbor::as_int), p.get(2).and_then(Cbor::as_int)) else {
            return self.refuse(INVALID_PARAMETER);
        };
        if !self.settings.protocols.is_empty() && !self.settings.protocols.contains(&version) {
            return self.refuse(INVALID_PARAMETER);
        }
        let may = p.get(9).and_then(Cbor::as_int);
        let rp_id = p.get(0x0A).and_then(Cbor::as_text).map(str::to_owned);
        match sub {
            0x01 if self.settings.busy_pin_tries > 0 => {
                self.settings.busy_pin_tries -= 1;
                self.outbox.extend(packets(CHANNEL, ctaphid::ERROR, &[CHANNEL_BUSY]));
            }
            0x01 if self.settings.unplug_first => self.answer(&map! {3 => self.pin_tries, 4 => true}),
            0x01 => self.answer(&map! {3 => self.pin_tries}),
            0x02 => self.answer(&map! {1 => pin_uv::cose(&self.agreement_key.public_key())}),
            0x07 => self.answer(&map! {5 => self.fingerprint_tries}),
            0x05 | 0x09 => {
                if self.settings.has_pin != Some(true) {
                    return self.refuse(status::PIN_NOT_SET);
                }
                if self.pin_tries == 0 {
                    return self.refuse(status::PIN_BLOCKED);
                }
                let Some(shared) = self.shared(version, p.get(3)) else { return self.refuse(INVALID_PARAMETER) };
                let Some(hash) = p.get(6).and_then(Cbor::as_bytes).and_then(|sealed| shared.decrypt(sealed).ok()) else {
                    return self.refuse(INVALID_PARAMETER);
                };
                if self.settings.no_pin_for_passkeys && (sub == 0x05 || may.unwrap_or(0) & 3 != 0) {
                    return self.refuse(UNAUTHORIZED_PERMISSION);
                }
                if hash[..] != sha256(self.settings.pin.as_bytes())[..16] {
                    self.pin_tries -= 1;
                    return self.refuse(if self.pin_tries == 0 { status::PIN_BLOCKED } else { status::PIN_INVALID });
                }
                self.pin_tries = 8;
                self.issue(version, &shared, if sub == 0x05 { 3 } else { may.unwrap_or(0) }, rp_id, false);
            }
            0x06 => {
                if self.settings.fingerprints != Some(true) || !self.settings.tokens {
                    return self.refuse(INVALID_COMMAND);
                }
                if self.fingerprint_tries == 0 {
                    return self.refuse(status::UV_BLOCKED);
                }
                let Some(shared) = self.shared(version, p.get(3)) else { return self.refuse(INVALID_PARAMETER) };
                self.touch();
                if self.settings.timeouts > 0 {
                    self.settings.timeouts -= 1;
                    return self.refuse(status::USER_ACTION_TIMEOUT);
                }
                if self.settings.never_touched {
                    self.waiting = Some(None);
                    return;
                }
                if self.misses < self.settings.fingerprint_misses {
                    self.misses += 1;
                    self.fingerprint_tries -= 1;
                    return self.refuse(if self.fingerprint_tries == 0 { status::UV_BLOCKED } else { status::UV_INVALID });
                }
                self.fingerprint_tries = 3;
                self.issue(version, &shared, may.unwrap_or(0), rp_id, true);
            }
            _ => self.refuse(INVALID_SUBCOMMAND),
        }
    }

    fn issue(&mut self, version: i64, shared: &Shared, may: i64, rp_id: Option<String>, touched: bool) {
        let bytes = random();
        self.token = Some(Issued { bytes, version, may, rp_id, touched });
        let sealed = shared.encrypt(&bytes).expect("whole blocks");
        self.answer(&map! {2 => &sealed[..]});
    }

    /// Whether the request proves that the person was verified: by a signature with a token for this permission and site, or (on
    /// a key with a fingerprint reader) with the option "uv". `None`: the proof is wrong, and that's been answered.
    fn verified(&mut self, p: &Cbor, hash: &[u8], may: i64, rp_id: &str, signature_key: i64, options_key: i64) -> Option<bool> {
        if let Some(signature) = p.get(signature_key).and_then(Cbor::as_bytes) {
            let version = p.get(signature_key + 1).and_then(Cbor::as_int);
            let wrong = match &self.token {
                None => Some(status::PIN_AUTH_INVALID),
                Some(token) => {
                    let signed = pin_uv::authenticate(if token.version == 2 { Version::Two } else { Version::One }, &token.bytes, hash);
                    if version != Some(token.version) || signature != signed {
                        Some(status::PIN_AUTH_INVALID)
                    } else if token.may & may == 0 || token.rp_id.as_ref().is_some_and(|id| id != rp_id) {
                        Some(UNAUTHORIZED_PERMISSION)
                    } else {
                        None
                    }
                }
            };
            return match wrong {
                Some(status) => {
                    self.refuse(status);
                    None
                }
                None => Some(true),
            };
        }
        if p.get(options_key).and_then(|o| o.get("uv")).and_then(Cbor::as_bool) != Some(true) {
            return Some(false);
        }
        if self.settings.fingerprints != Some(true) {
            self.refuse(status::UNSUPPORTED_OPTION);
            return None;
        }
        self.touch();
        if self.settings.fingerprint_fails_in_request {
            self.refuse(status::PUAT_REQUIRED);
            return None;
        }
        Some(true)
    }

    /// A touch, unless the token came with one.
    fn touch_once(&mut self) {
        let touched = self.token.as_mut().is_some_and(|token| std::mem::take(&mut token.touched));
        if !touched {
            self.touch();
        }
    }

    fn make_credential(&mut self, p: &Cbor) {
        // CTAP 2.0's way to wait for a touch: an empty proof, answered once there was one.
        if let (Some([]), Some(pin)) = (p.get(8).and_then(Cbor::as_bytes), self.settings.has_pin) {
            self.log.push("touch-request".into());
            self.touch();
            if self.settings.never_touched {
                self.waiting = Some(None);
                return;
            }
            if self.settings.touch_denials > 0 {
                self.settings.touch_denials -= 1;
                return self.refuse(status::OPERATION_DENIED);
            }
            return self.refuse(match pin {
                false => status::PIN_NOT_SET,
                true if self.settings.touch_says_auth_invalid => status::PIN_AUTH_INVALID,
                true => status::PIN_INVALID,
            });
        }
        let es256 = p.get(4).and_then(Cbor::as_array).is_some_and(|all| all.iter().any(|a| a.get("alg") == Some(&Cbor::Int(-7))));
        let (Some(hash), Some(rp_id), Some(user_id), true) = (
            p.get(1).and_then(Cbor::as_bytes),
            p.get(2).and_then(|rp| rp.get("id")).and_then(Cbor::as_text),
            p.get(3).and_then(|user| user.get("id")).and_then(Cbor::as_bytes),
            es256,
        ) else {
            return self.refuse(INVALID_PARAMETER);
        };
        let Some(verified) = self.verified(p, hash, ctap2::MAY_SAVE, rp_id, 8, 7) else { return };
        if !verified && self.settings.has_pin == Some(true) {
            return self.refuse(status::PUAT_REQUIRED);
        }
        self.touch_once();
        if self.settings.never_touched && !self.settings.answers_when_stopped {
            self.waiting = Some(None);
            return;
        }
        let extension = |name: &str| p.get(6).and_then(|e| e.get(name));
        let hmac_secret = self.settings.hmac_secret && extension("hmac-secret") == Some(&Cbor::Bool(true));
        let protect = extension("credProtect").and_then(Cbor::as_int).filter(|_| self.settings.cred_protect);
        let passkey = Passkey {
            id: random::<32>().to_vec(),
            rp_id: rp_id.into(),
            name: p.get(3).and_then(|user| user.get("name")).and_then(Cbor::as_text).unwrap_or_default().into(),
            cred_protect: protect.unwrap_or(1),
            user_id: user_id.to_vec(),
            with_uv: random(),
            without_uv: random(),
            hmac_secret,
        };
        let mut extensions = map! {};
        if hmac_secret {
            extensions.insert("hmac-secret", true);
        }
        if let Some(level) = protect {
            extensions.insert("credProtect", level);
        }
        let mut auth = self.auth_data(rp_id, verified, &extensions, 0x40);
        auth.extend_from_slice(&[0; 16]); // the key's model
        auth.extend_from_slice(&(passkey.id.len() as u16).to_be_bytes());
        auth.extend_from_slice(&passkey.id);
        auth.extend(public_key().encode());
        if !extensions.as_map().unwrap_or_default().is_empty() {
            auth.extend(extensions.encode());
        }
        self.passkeys.insert(0, passkey);
        let answer = map! {1 => "none", 2 => &auth[..], 3 => map! {}};
        if self.settings.never_touched {
            self.waiting = Some(Some(answer));
        } else {
            self.answer(&answer);
        }
    }

    /// The start of authenticator data: whose it is, what happened, and a counter.
    fn auth_data(&self, rp_id: &str, verified: bool, extensions: &Cbor, mut flags: u8) -> Vec<u8> {
        flags |= if self.settings.drops_present { 0 } else { 0x01 };
        flags |= if verified && !self.settings.drops_verified { 0x04 } else { 0 };
        flags |= if extensions.as_map().unwrap_or_default().is_empty() { 0 } else { 0x80 };
        [&sha256(rp_id.as_bytes())[..], &[flags, 0, 0, 0, 1]].concat()
    }

    fn get_assertion(&mut self, p: &Cbor) {
        let (Some(rp_id), Some(hash)) = (p.get(1).and_then(Cbor::as_text), p.get(2).and_then(Cbor::as_bytes)) else {
            return self.refuse(INVALID_PARAMETER);
        };
        // Without a touch it only says whether it has a passkey.
        let untouched = p.get(5).and_then(|o| o.get("up")).and_then(Cbor::as_bool) == Some(false);
        if untouched && p.get(4).is_some_and(|e| e.get("hmac-secret").is_some()) {
            return self.refuse(status::UNSUPPORTED_OPTION);
        }
        let Some(verified) = self.verified(p, hash, ctap2::MAY_SIGN_IN, rp_id, 6, 5) else { return };
        let allow = p.get(3).and_then(Cbor::as_array).unwrap_or_default();
        let allow: Vec<_> = allow.iter().filter_map(|c| c.get("id")?.as_bytes()).collect();
        let shows =
            |p: &&Passkey| p.rp_id == rp_id && if allow.is_empty() { verified || p.cred_protect < 2 } else { allow.contains(&&p.id[..]) };
        let found: Vec<Passkey> = self.passkeys.iter().filter(shows).cloned().collect();
        if found.is_empty() {
            return self.refuse(status::NO_CREDENTIALS);
        }
        self.touch_once();
        let (mut salt, mut shared) = (None, None);
        if let Some(asked) = p.get(4).and_then(|e| e.get("hmac-secret")) {
            let with = self.shared(asked.get(4).and_then(Cbor::as_int).unwrap_or(1), asked.get(1));
            let (Some(with), Some(sealed), Some(signature)) =
                (with, asked.get(2).and_then(Cbor::as_bytes), asked.get(3).and_then(Cbor::as_bytes))
            else {
                return self.refuse(INVALID_PARAMETER);
            };
            salt = with.decrypt(sealed).ok().filter(|s| [32, 64].contains(&s.len())).map(|s| s.to_vec());
            if signature != with.authenticate(sealed) || salt.is_none() {
                return self.refuse(INVALID_PARAMETER);
            }
            shared = Some(Arc::new(with));
        }
        let count = found.len() as i64;
        let answering = |passkey| Next { passkey, verified, salt: salt.clone(), shared: shared.clone() };
        self.next = found.into_iter().map(answering).collect();
        let first = self.next.pop_front().expect("there's one at least");
        let answer = self.assertion(&first, Some(count).filter(|n| *n > 1 && allow.is_empty()));
        if self.settings.never_touched {
            self.waiting = Some(Some(answer));
        } else {
            self.answer(&answer);
        }
    }

    fn assertion(&self, next: &Next, count: Option<i64>) -> Cbor {
        let passkey = &next.passkey;
        let mut extensions = map! {};
        if let (true, Some(salt), Some(shared)) = (passkey.hmac_secret, &next.salt, &next.shared) {
            let secret = if next.verified { &passkey.with_uv } else { &passkey.without_uv };
            let out: Vec<u8> = salt.chunks(32).flat_map(|salt| hmac(secret, salt)).collect();
            extensions.insert("hmac-secret", &shared.encrypt(&out).expect("whole blocks")[..]);
        }
        let mut auth = self.auth_data(&passkey.rp_id, next.verified, &extensions, 0);
        if !extensions.as_map().unwrap_or_default().is_empty() {
            auth.extend(extensions.encode());
        }
        let mut user = map! {"id" => &passkey.user_id[..]};
        if next.verified {
            user.insert("name", &passkey.name[..]);
        }
        let mut answer = map! {
            1 => map! {"id" => &passkey.id[..], "type" => "public-key"},
            2 => &auth[..],
            3 => &[0; 70][..],
            4 => user,
        };
        if let Some(count) = count {
            answer.insert(5, count);
        }
        answer
    }
}
