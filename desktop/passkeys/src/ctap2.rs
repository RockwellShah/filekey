//! The CTAP2 commands FileKey sends a security key (CTAP 2.1, section 6): what it can do (getInfo), the token that proves the
//! person was verified (clientPIN, by fingerprint or PIN), saving a passkey on it (makeCredential), and signing in with one
//! (getAssertion, getNextAssertion). A phone answers the last two in the same form.

use crate::cbor::{Cbor, malformed, map};
use crate::ctaphid::{Channel, cancelled};
use crate::pin_uv::{Shared, Version, authenticate};
use crate::random;
use filekey_core::files::CancelFlag;
use filekey_core::{Error, sha256};
use std::cell::RefCell;
use std::fmt;
use std::time::{Duration, Instant};
use unicode_normalization::UnicodeNormalization;
use zeroize::Zeroizing;

pub const MAKE_CREDENTIAL: u8 = 0x01;
pub const GET_ASSERTION: u8 = 0x02;
pub const GET_INFO: u8 = 0x04;
pub const CLIENT_PIN: u8 = 0x06;
pub const GET_NEXT_ASSERTION: u8 = 0x08;
pub const SELECTION: u8 = 0x0B;

/// What a token is asked for: saving a passkey, or signing in with one.
pub const MAY_SAVE: i64 = 0x01;
pub const MAY_SIGN_IN: i64 = 0x02;

/// How a key says no.
pub mod status {
    pub const UNSUPPORTED_ALGORITHM: u8 = 0x26;
    pub const OPERATION_DENIED: u8 = 0x27;
    pub const KEY_STORE_FULL: u8 = 0x28;
    pub const UNSUPPORTED_OPTION: u8 = 0x2B;
    pub const KEEPALIVE_CANCEL: u8 = 0x2D;
    pub const NO_CREDENTIALS: u8 = 0x2E;
    pub const USER_ACTION_TIMEOUT: u8 = 0x2F;
    pub const PIN_INVALID: u8 = 0x31;
    pub const PIN_BLOCKED: u8 = 0x32;
    pub const PIN_AUTH_INVALID: u8 = 0x33;
    pub const PIN_AUTH_BLOCKED: u8 = 0x34;
    pub const PIN_NOT_SET: u8 = 0x35;
    /// A token is needed.
    pub const PUAT_REQUIRED: u8 = 0x36;
    pub const PIN_POLICY_VIOLATION: u8 = 0x37;
    pub const ACTION_TIMEOUT: u8 = 0x3A;
    pub const UV_BLOCKED: u8 = 0x3C;
    pub const UV_INVALID: u8 = 0x3F;
}

/// The hmac-secret salt for a WebAuthn PRF input (WebAuthn, section 10.1.4), as every browser makes it.
pub fn hmac_salt(prf_input: &[u8; 32]) -> [u8; 32] {
    sha256(&[b"WebAuthn PRF\0", &prf_input[..]].concat())
}

/// Why a request didn't work out.
#[derive(Clone, Debug)]
pub enum Fault {
    /// The key answered with this status.
    Status(u8),
    Error(Error),
}

impl From<Error> for Fault {
    fn from(e: Error) -> Self {
        Self::Error(e)
    }
}

pub type Result<T, E = Fault> = std::result::Result<T, E>;

/// How long a request that waits for a touch may take in all. A key gives up by itself after about 30 seconds.
const TOUCH_TIMEOUT: Duration = Duration::from_secs(60);
const QUICK_TIMEOUT: Duration = Duration::from_secs(10);
/// A key that says no after it has waited this long for a touch has given up on one. Google's Titan v2 does, after 23 seconds.
pub const GAVE_UP_AFTER: Duration = Duration::from_secs(20);
/// The most passkeys of one site a sign-in goes through. Real keys hold a hundred or so.
const MOST_PASSKEYS: i64 = 256;

/// What a key says about itself.
#[derive(Clone, Debug)]
pub struct Info {
    versions: Vec<String>,
    extensions: Vec<String>,
    options: Vec<(String, bool)>,
    pub protocols: Vec<i64>,
    pub shortest_pin: usize,
    /// The PIN must be changed before it can be used again.
    pub must_change_pin: bool,
    /// How many times to ask for a fingerprint before the PIN.
    pub fingerprint_asks: Option<i64>,
}

impl Info {
    fn new(answer: &Cbor) -> Result<Self> {
        let texts = |key: i64| {
            let items = answer.get(key).and_then(Cbor::as_array).unwrap_or_default();
            items.iter().filter_map(Cbor::as_text).map(str::to_owned).collect::<Vec<_>>()
        };
        if answer.get(1).and_then(Cbor::as_array).is_none() {
            return Err(malformed().into());
        }
        let options = answer.get(4).and_then(Cbor::as_map).unwrap_or_default().iter();
        let protocols = answer.get(6).and_then(Cbor::as_array).unwrap_or_default().iter();
        let number = |key: i64| answer.get(key).and_then(Cbor::as_int);
        Ok(Self {
            versions: texts(1),
            extensions: texts(2),
            options: options.filter_map(|(name, on)| Some((name.as_text()?.to_owned(), on.as_bool()?))).collect(),
            protocols: protocols.filter_map(Cbor::as_int).collect(),
            shortest_pin: number(0x0D).and_then(|n| usize::try_from(n).ok()).map_or(4, |n| n.max(4)),
            must_change_pin: answer.get(0x0C).and_then(Cbor::as_bool) == Some(true),
            fingerprint_asks: number(0x11).filter(|n| *n > 0),
        })
    }

    fn option(&self, name: &str) -> Option<bool> {
        self.options.iter().find_map(|(option, on)| (option == name).then_some(*on))
    }

    fn has(&self, extension: &str) -> bool {
        self.extensions.iter().any(|e| e == extension)
    }

    pub fn speaks_ctap2(&self) -> bool {
        self.versions.iter().any(|v| v.starts_with("FIDO_2_"))
    }

    pub fn speaks_ctap21(&self) -> bool {
        self.versions.iter().any(|v| v == "FIDO_2_1")
    }

    pub fn hmac_secret(&self) -> bool {
        self.has("hmac-secret")
    }

    pub fn cred_protect(&self) -> bool {
        self.has("credProtect")
    }

    /// It can keep passkeys.
    pub fn keeps_passkeys(&self) -> bool {
        self.option("rk") == Some(true)
    }

    /// A PIN is set, or could be. `None`: it has no PIN at all.
    pub fn pin(&self) -> Option<bool> {
        self.option("clientPin")
    }

    /// Verification of its own, such as a fingerprint, is set up, or could be. `None`: it has none.
    pub fn verifies(&self) -> Option<bool> {
        self.option("uv")
    }

    /// CTAP 2.1's tokens with permissions, by its own verification or by PIN.
    pub fn tokens(&self) -> bool {
        self.option("pinUvAuthToken") == Some(true)
    }

    /// Its PIN does nothing for passkeys. Only its own verification does.
    pub fn no_pin_for_passkeys(&self) -> bool {
        self.option("noMcGaPermissionsWithClientPin") == Some(true)
    }

    /// The PIN/UV auth protocol to speak. A CTAP 2.0 key with a PIN may name none, and speaks the first.
    pub fn protocol(&self) -> Option<Version> {
        if self.protocols.contains(&2) {
            Some(Version::Two)
        } else if self.protocols.contains(&1) || self.protocols.is_empty() && (self.pin().is_some() || self.verifies().is_some()) {
            Some(Version::One)
        } else {
            None
        }
    }
}

/// For the log.
impl fmt::Display for Info {
    fn fmt(&self, f: &mut fmt::Formatter) -> fmt::Result {
        let option = |on: Option<bool>| on.map_or("none".to_owned(), |on| on.to_string());
        write!(
            f,
            "key versions={} protocols={:?} uv={} pin={} tokens={} hmac-secret={}",
            self.versions.join(","),
            self.protocols,
            option(self.verifies()),
            option(self.pin()),
            self.tokens(),
            self.hmac_secret()
        )
    }
}

/// Authenticator data (WebAuthn, section 6.1): what the key signs.
pub struct AuthData {
    rp_hash: [u8; 32],
    flags: u8,
    /// Of a new passkey.
    pub credential_id: Option<Vec<u8>>,
    pub extensions: Option<Cbor>,
}

impl AuthData {
    /// What it's made of, for the log.
    pub fn outline(&self) -> String {
        format!("flags 0x{:02X}, extensions {}", self.flags, self.extensions.as_ref().map_or("none".into(), Cbor::outline))
    }

    pub fn new(bytes: &[u8]) -> Result<Self, Error> {
        let (rp_hash, rest) = bytes.split_first_chunk::<32>().ok_or_else(malformed)?;
        let (&[flags, _, _, _, _], mut rest) = rest.split_first_chunk::<5>().ok_or_else(malformed)?;
        let mut credential_id = None;
        if flags & 0x40 != 0 {
            // The key's model, the ID's length, the ID, and the public key.
            let (model, after) = rest.split_first_chunk::<18>().ok_or_else(malformed)?;
            let len = usize::from(u16::from_be_bytes([model[16], model[17]]));
            let (id, after) = after.split_at_checked(len).filter(|(id, _)| !id.is_empty()).ok_or_else(malformed)?;
            credential_id = Some(id.to_vec());
            rest = &after[Cbor::decode_first(after)?.1..];
        }
        let mut extensions = None;
        if flags & 0x80 != 0 {
            let (item, used) = Cbor::decode_first(rest)?;
            item.as_map().ok_or_else(malformed)?;
            extensions = Some(item);
            rest = &rest[used..];
        }
        if rest.is_empty() { Ok(Self { rp_hash: *rp_hash, flags, credential_id, extensions }) } else { Err(malformed()) }
    }

    pub fn is_for(&self, rp_id: &str) -> bool {
        self.rp_hash == sha256(rp_id.as_bytes())
    }

    /// The person was there, and was verified.
    pub fn is_verified(&self) -> bool {
        self.flags & 0x05 == 0x05
    }
}

/// One passkey's answer to a sign-in.
pub struct Assertion {
    pub credential_id: Vec<u8>,
    pub auth: AuthData,
    /// What the passkey was saved as.
    pub name: Option<String>,
    /// How many passkeys answer in all.
    count: i64,
}

impl Assertion {
    /// `allow`: the passkeys that were asked for, or none for any. A key may leave out which one answered when it was asked for
    /// just one.
    pub fn new(answer: &Cbor, allow: &[&[u8]]) -> Result<Self, Error> {
        let auth = AuthData::new(answer.get(2).and_then(Cbor::as_bytes).ok_or_else(malformed)?)?;
        let id = match (answer.get(1), allow) {
            (Some(passkey), _) => passkey.get("id").and_then(Cbor::as_bytes),
            (None, [only]) => Some(*only),
            (None, _) => None,
        };
        let id = id.filter(|id| allow.is_empty() || allow.contains(id)).ok_or_else(malformed)?;
        let user = |key: &str| answer.get(4)?.get(key)?.as_text().map(str::to_owned);
        Ok(Self {
            credential_id: id.to_vec(),
            auth,
            name: user("name").or_else(|| user("displayName")),
            count: answer.get(5).and_then(Cbor::as_int).unwrap_or(1),
        })
    }
}

/// Proves, in a request, that the person was verified.
pub struct Token {
    pub version: Version,
    bytes: Zeroizing<Vec<u8>>,
}

/// How a request shows that the person was verified.
#[derive(Clone, Copy)]
pub enum Proof<'a> {
    Token(&'a Token),
    /// The key checks it while it answers: a CTAP 2.0 key with a fingerprint reader, which has no tokens.
    InRequest,
}

impl Proof<'_> {
    /// Add it to a request, for its `client_data_hash`: as the token's signature and its version, or as an option.
    fn add_to(self, request: &mut Cbor, client_data_hash: &[u8], signature_key: i64) {
        if let Self::Token(token) = self {
            request.insert(signature_key, Cbor::Bytes(authenticate(token.version, &token.bytes, client_data_hash)));
            request.insert(signature_key + 1, token.version as i64);
        }
    }

    fn is_option(self) -> bool {
        matches!(self, Self::InRequest)
    }
}

/// The passkey a request asks a key or a phone to save: ES256, as security keys all have.
fn new_passkey(client_data_hash: &[u8], rp_id: &str, name: &str) -> Result<Cbor, Error> {
    // A random user ID, so it never replaces another passkey.
    let user = random::<16>()?;
    Ok(map! {
        1 => client_data_hash,
        2 => map! {"id" => rp_id, "name" => "FileKey"},
        3 => map! {"id" => &user[..], "name" => name, "displayName" => name},
        4 => Cbor::Array(vec![map! {"alg" => -7, "type" => "public-key"}]),
    })
}

/// A request to save a passkey called `name` where it's kept, with `extensions`.
pub fn save_request(rp_id: &str, name: &str, extensions: Cbor, proof: Proof) -> Result<Cbor, Error> {
    // Nobody checks a signature, as on filekey.app: there's no server. So this is only random.
    let hash = random::<32>()?;
    let mut request = new_passkey(&hash, rp_id, name)?;
    request.insert(6, extensions);
    request.insert(
        7,
        if proof.is_option() {
            map! {"rk" => true, "uv" => true}
        } else {
            map! {"rk" => true}
        },
    );
    proof.add_to(&mut request, &hash, 8);
    Ok(request)
}

/// A request to sign in with one of the passkeys `allow`, or any that's kept there when that's empty, with `extensions`.
pub fn sign_in_request(rp_id: &str, allow: &[&[u8]], extensions: Cbor, proof: Proof) -> Result<Cbor, Error> {
    let hash = random::<32>()?;
    let mut request = map! {1 => rp_id, 2 => &hash[..], 4 => extensions};
    if !allow.is_empty() {
        request.insert(3, Cbor::Array(allow.iter().map(|id| map! {"id" => *id, "type" => "public-key"}).collect()));
    }
    if proof.is_option() {
        request.insert(5, map! {"uv" => true});
    }
    proof.add_to(&mut request, &hash, 6);
    Ok(request)
}

/// The CTAP2 commands, on one channel.
pub struct Client<'a> {
    pub channel: RefCell<Channel>,
    pub cancel: &'a CancelFlag,
    /// Called while the key waits for a touch.
    pub touch_needed: &'a dyn Fn(),
    /// See `GAVE_UP_AFTER`.
    pub gave_up_after: Duration,
}

impl Client<'_> {
    /// Send a command and read its answer.
    fn request(&self, command: u8, parameters: Option<&Cbor>, timeout: Duration) -> Result<Cbor> {
        let asked = Instant::now();
        let saves = command == MAKE_CREDENTIAL;
        let (status, body) = self.channel.borrow_mut().cbor(command, parameters, timeout, self.cancel, saves, self.touch_needed)?;
        match status {
            0 if body.is_empty() => Ok(Cbor::Null),
            0 => Ok(Cbor::decode(&body)?),
            status::KEEPALIVE_CANCEL if self.cancel.is_cancelled() => Err(cancelled().into()),
            status::OPERATION_DENIED if asked.elapsed() >= self.gave_up_after => Err(Fault::Status(status::USER_ACTION_TIMEOUT)),
            status => Err(Fault::Status(status)),
        }
    }

    /// Get a channel of FileKey's own, and ask the key what it can do.
    pub fn hello(&self) -> Result<Info> {
        self.channel.borrow_mut().open()?;
        Info::new(&self.request(GET_INFO, None, QUICK_TIMEOUT)?)
    }

    // clientPIN

    fn client_pin(&self, version: Version, sub: i64, more: Cbor, timeout: Duration) -> Result<Cbor> {
        let mut parameters = more;
        parameters.insert(1, version as i64);
        parameters.insert(2, sub);
        self.request(CLIENT_PIN, Some(&parameters), timeout)
    }

    /// A fresh key agreement with the key: FileKey's half, to send, and the shared secret.
    pub fn agree(&self, version: Version) -> Result<(Cbor, Shared)> {
        let answer = self.client_pin(version, 0x02, map! {}, QUICK_TIMEOUT)?;
        Ok(Shared::agree(version, answer.get(1).ok_or_else(malformed)?)?)
    }

    /// How many tries its PIN has left before it locks for good, and whether it takes none at all, right or wrong, until it's
    /// plugged in again. That's so after a few wrong ones in a row.
    pub fn pin_tries(&self, version: Version) -> Result<(i64, bool)> {
        let answer = self.client_pin(version, 0x01, map! {}, QUICK_TIMEOUT)?;
        let left = answer.get(3).and_then(Cbor::as_int).ok_or_else(malformed)?;
        Ok((left, answer.get(4).and_then(Cbor::as_bool) == Some(true)))
    }

    /// How many tries a fingerprint has left before it takes only its PIN.
    pub fn fingerprint_tries(&self, version: Version) -> Result<i64> {
        let answer = self.client_pin(version, 0x07, map! {}, QUICK_TIMEOUT)?;
        Ok(answer.get(5).and_then(Cbor::as_int).ok_or_else(malformed)?)
    }

    /// A token by the key's own verification, a fingerprint, for `rp_id`. It waits for that.
    pub fn token_by_fingerprint(&self, version: Version, may: i64, rp_id: &str) -> Result<Token> {
        let (mine, shared) = self.agree(version)?;
        let answer = self.client_pin(version, 0x06, map! {3 => mine, 9 => may, 0x0A => rp_id}, TOUCH_TIMEOUT)?;
        token(&answer, &shared)
    }

    /// A token by PIN: CTAP 2.1's, for `rp_id`, when the key has those (`permissions`), else CTAP 2.0's. The first 16 bytes of the
    /// PIN's SHA-256 go, encrypted.
    pub fn token_by_pin(&self, version: Version, pin: &str, may: i64, rp_id: &str, permissions: bool) -> Result<Token> {
        let (mine, shared) = self.agree(version)?;
        let hash = Zeroizing::new(sha256(pin.as_bytes()));
        let mut more = map! {3 => mine, 6 => Cbor::Bytes(shared.encrypt(&hash[..16])?)};
        if permissions {
            more.insert(9, may);
            more.insert(0x0A, rp_id);
        }
        token(&self.client_pin(version, if permissions { 0x09 } else { 0x05 }, more, QUICK_TIMEOUT)?, &shared)
    }

    /// Wait for a touch that picks this key. A CTAP 2.0 key has no command for that. One asked to save a passkey with an empty
    /// proof waits for a touch and then says no, which is as good. It should say that the PIN is wrong, or not set. But many keys
    /// with a PIN (older YubiKey 5s, SoloKeys, Nitrokeys, Feitian's) say that the proof is, and Chrome takes that for the touch
    /// too. Nothing is saved either way.
    pub fn select(&self, rp_id: &str, ctap21: bool) -> Result<()> {
        if ctap21 {
            return self.request(SELECTION, None, TOUCH_TIMEOUT).map(drop);
        }
        let mut request = new_passkey(&random::<32>()?, rp_id, "FileKey")?;
        request.insert(8, &[][..]);
        request.insert(9, 1);
        match self.request(MAKE_CREDENTIAL, Some(&request), TOUCH_TIMEOUT) {
            Err(Fault::Status(status::PIN_INVALID | status::PIN_AUTH_INVALID | status::PIN_NOT_SET)) => Ok(()),
            Err(e) => Err(e),
            Ok(_) => Err(malformed().into()), // one that saves something here isn't right
        }
    }

    // Passkeys. Both wait for a touch.

    /// It gives a passkey that was saved just as a stop came too.
    pub fn save(&self, request: &Cbor) -> Result<AuthData> {
        let answer = self.request(MAKE_CREDENTIAL, Some(request), TOUCH_TIMEOUT)?;
        Ok(AuthData::new(answer.get(2).and_then(Cbor::as_bytes).ok_or_else(malformed)?)?)
    }

    /// Every passkey that answers: one after the other when any would do.
    pub fn sign_in(&self, request: &Cbor, allow: &[&[u8]]) -> Result<Vec<Assertion>> {
        let first = Assertion::new(&self.request(GET_ASSERTION, Some(request), TOUCH_TIMEOUT)?, allow)?;
        // A count past that is a broken key's, and a list cut short would hide one.
        if !(1..=MOST_PASSKEYS).contains(&first.count) {
            return Err(malformed().into());
        }
        let more = first.count - 1;
        let mut answers = vec![first];
        for _ in 0..more {
            answers.push(Assertion::new(&self.request(GET_NEXT_ASSERTION, None, QUICK_TIMEOUT)?, allow)?);
        }
        Ok(answers)
    }
}

/// The token in clientPIN's answer: 32 bytes in version 2, 16 or 32 in version 1.
fn token(answer: &Cbor, shared: &Shared) -> Result<Token> {
    let bytes = shared.decrypt(answer.get(2).and_then(Cbor::as_bytes).ok_or_else(malformed)?)?;
    let fits = if shared.version == Version::Two { bytes.len() == 32 } else { [16, 32].contains(&bytes.len()) };
    if fits { Ok(Token { version: shared.version, bytes }) } else { Err(malformed().into()) }
}

/// A PIN as a key takes it: composed, at most 63 bytes. Keys count its length in code points.
pub fn normal_pin(pin: &str) -> Zeroizing<String> {
    Zeroizing::new(pin.nfc().collect())
}
