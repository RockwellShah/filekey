//! A phone's passkeys, by QR code: FIDO's hybrid transport, which is "Use a phone or tablet" in Chrome. The phone scans the
//! code, shows over Bluetooth that it's near, and answers the same CTAP2 requests as a security key, through an encrypted tunnel
//! that its maker runs. The crate `pxp` does all of that but the requests.

use crate::cbor::{Cbor, malformed, map};
use crate::ctap2::{Assertion, AuthData, GET_ASSERTION, MAKE_CREDENTIAL, Proof, hmac_salt, save_request, sign_in_request, status};
use crate::ctaphid::cancelled;
use crate::{Answer, Created, Key, Via};
use filekey_core::files::CancelFlag;
use filekey_core::{Error, Result};
use pxp::error::PxpError;
use pxp::qr_code_device::{PxpQrCodeDevice, PxpTransports, QrCodeOperationHint};
use pxp::{PxpUpdate, TunnelHandle, UpdateSink};
use std::time::Duration;
use tokio::runtime::{Builder, Runtime};
use tokio::sync::mpsc::{UnboundedReceiver, UnboundedSender, unbounded_channel};
use tokio::time::{sleep, timeout};
use zeroize::Zeroizing;

/// What FileKey's window says about the phone.
#[derive(Clone, Debug, PartialEq)]
pub enum Step {
    /// The text of a QR code for the phone to scan.
    Scan(String),
    /// A phone scanned it.
    Connecting,
    /// The phone is asking the person.
    Waiting,
    /// No phone can be asked, and why. A security key still can.
    Unavailable(Error),
}

pub(crate) fn no_bluetooth() -> Error {
    Error::new("phone_no_bluetooth", "FileKey reaches a phone by Bluetooth, and this computer's isn't available")
}

fn not_connected() -> Error {
    Error::new("phone_connection", "FileKey couldn't connect to your phone. Check that both are online, then try again")
}

/// The phone answered, without FileKey's key.
fn no_prf() -> Error {
    Error::new("no_prf", "This passkey doesn't work with FileKey. Try one saved somewhere else")
}

fn unreadable() -> Error {
    Error::new("phone_reply", "Your phone sent an answer FileKey can't read")
}

/// How long a new passkey that a phone saved just as a stop came may take to get here.
const LAST_WORD: Duration = Duration::from_millis(500);

/// What the phone said no with.
fn refused(status: u8) -> Error {
    match status {
        status::OPERATION_DENIED | status::KEEPALIVE_CANCEL => Error::new("phone_denied", "It was turned down on your phone"),
        status::NO_CREDENTIALS => Error::new("phone_no_passkey", "There's no FileKey passkey on your phone"),
        status::USER_ACTION_TIMEOUT | status::ACTION_TIMEOUT => Error::new("phone_timeout", "Your phone wasn't used in time"),
        _ => Error::new("phone_failed", format!("Your phone couldn't do that (error {status})")),
    }
}

/// One time that a phone is asked.
pub struct Session<'a> {
    pub rp_id: &'a str,
    pub show: &'a dyn Fn(Step),
    pub cancel: &'a CancelFlag,
    /// Called once a phone has scanned the code. It says whether that came before anything else.
    pub chosen: &'a dyn Fn() -> bool,
    /// What happens, for FileKey's log. There are no keys, IDs or names in it.
    pub log: &'a dyn Fn(&str),
}

/// How `pxp` says what happens.
struct Updates(UnboundedSender<PxpUpdate>);

impl UpdateSink for Updates {
    fn send_update(&self, update: PxpUpdate) {
        let _ = self.0.send(update);
    }
}

impl Session<'_> {
    /// Save a new passkey called `name` on the phone. Some phones give its key right then, when it's asked for with `prf_input`.
    pub fn create(&self, name: &str, prf_input: Option<&[u8; 32]>) -> Result<Created> {
        let request = save_request(self.rp_id, name, prf(prf_input), Proof::InRequest)?;
        self.ask(QrCodeOperationHint::MakeCredential, MAKE_CREDENTIAL, &request, |answer| created(answer, self.rp_id))
    }

    /// Sign in with one of the passkeys `allow`, or with any of the site's when that's empty. The person picks it on the phone.
    pub fn sign_in(&self, prf_input: &[u8; 32], allow: &[&[u8]]) -> Result<Answer> {
        let request = sign_in_request(self.rp_id, allow, prf(Some(prf_input)), Proof::InRequest)?;
        self.ask(QrCodeOperationHint::GetAssertionRequest, GET_ASSERTION, &request, |answer| signed_in(answer, self.rp_id, allow))
    }

    fn ask<T>(&self, hint: QrCodeOperationHint, command: u8, request: &Cbor, read: impl FnOnce(&Cbor) -> Result<T>) -> Result<T> {
        let failed = || Error::new("phone_failed", "FileKey couldn't start looking for your phone");
        let runtime = Builder::new_current_thread().enable_all().build().map_err(|_| failed())?;
        // A phone from before CTAP 2.3 may refuse a code that offers to use Bluetooth alone.
        let device = PxpQrCodeDevice::new_transient(hint, PxpTransports::CloudAssistedOnly).map_err(|_| failed())?;
        let code = device.qr_code.to_string();
        let (updates, mut heard) = unbounded_channel();
        let mut phone = {
            let _in = runtime.enter();
            pxp::connect(device, Updates(updates))
        };
        let message = [&[command][..], &request.encode()].concat();
        let saves = command == MAKE_CREDENTIAL;
        let answer = runtime.block_on(self.exchange(&mut phone, &mut heard, code, message, saves));
        say_goodbye(runtime, phone);
        understand(&answer?, self.log, read)
    }

    /// Show the code, wait for a phone, send it the request, and give its answer. When the request `saves` a passkey, one that's on
    /// its way as a stop comes is waited for a moment longer: the passkey is on the phone by then.
    async fn exchange(
        &self,
        phone: &mut TunnelHandle,
        heard: &mut UnboundedReceiver<PxpUpdate>,
        code: String,
        message: Vec<u8>,
        saves: bool,
    ) -> Result<Zeroizing<Vec<u8>>> {
        // A computer that has no Bluetooth says so at once. Then there's no code to show.
        let mut shown = false;
        loop {
            let update = tokio::select! {
                update = heard.recv() => update,
                () = sleep(Duration::from_millis(300)), if !shown => {
                    (self.log)("phone: code shown");
                    (self.show)(Step::Scan(code.clone()));
                    shown = true;
                    continue;
                }
                e = self.cancelled() => return Err(e),
            };
            match update {
                Some(PxpUpdate::ProximityCheck) => {}
                Some(PxpUpdate::Authenticating) => (self.log)("phone: tunnel open"),
                Some(PxpUpdate::Connecting) => {
                    (self.log)("phone: near, connecting");
                    if !(self.chosen)() {
                        return Err(cancelled());
                    }
                    shown = true;
                    (self.show)(Step::Connecting);
                }
                Some(PxpUpdate::Connected) => break,
                Some(PxpUpdate::Error(PxpError::TransportUnavailable)) => return Err(no_bluetooth()),
                Some(PxpUpdate::Error(why)) => return Err(self.lost(Some(&why))),
                None => return Err(self.lost(None)),
            }
        }
        (self.log)("phone: connected");
        (self.show)(Step::Waiting);
        let answer = async {
            if phone.ctap_sender.send(message).await.is_ok()
                && let Some(answer) = phone.ctap_receiver.recv().await
            {
                return Ok(Zeroizing::new(answer));
            }
            // Why comes right after.
            let why = timeout(Duration::from_millis(200), heard.recv()).await;
            Err(self.lost(if let Ok(Some(PxpUpdate::Error(why))) = &why { Some(why) } else { None }))
        };
        let stopped = async {
            let stopped = self.cancelled().await;
            if saves {
                sleep(LAST_WORD).await;
            }
            stopped
        };
        tokio::select! {
            answer = answer => answer,
            e = stopped => Err(e),
        }
    }

    /// There's no connection, or no longer. Only the log says what the library knows of it.
    fn lost(&self, why: Option<&PxpError>) -> Error {
        (self.log)(&why.map_or("phone: gone".into(), |why| format!("phone: {why}")));
        not_connected()
    }

    /// Ends once something stops the session.
    async fn cancelled(&self) -> Error {
        while !self.cancel.is_cancelled() {
            sleep(Duration::from_millis(50)).await;
        }
        cancelled()
    }
}

/// Tell the phone that it's over, or it says that something went wrong. Before it's connected, stop looking for one. Nobody has
/// to wait for either.
fn say_goodbye(runtime: Runtime, mut phone: TunnelHandle) {
    std::thread::spawn(move || {
        runtime.block_on(async {
            phone.close().await;
            drop(phone);
            sleep(Duration::from_millis(500)).await;
        });
    });
}

/// The phone's answer: a status, and then what `read` makes of the rest.
fn understand<T>(answer: &[u8], log: &dyn Fn(&str), read: impl FnOnce(&Cbor) -> Result<T>) -> Result<T> {
    let (status, body) = answer.split_first().ok_or_else(unreadable)?;
    log(&format!("phone: status 0x{status:02X}"));
    if *status != 0 {
        return Err(refused(*status));
    }
    let mut body = Cbor::decode(body).map_err(|_| unreadable())?;
    let auth = body.get(2).and_then(Cbor::as_bytes).and_then(|auth| AuthData::new(auth).ok());
    log(&format!("phone: {}, {}", body.outline(), auth.map_or("no authenticator data".into(), |auth| auth.outline())));
    let result = read(&body);
    body.wipe();
    // What isn't as it should be is said to come from a security key, as most of it does.
    result.map_err(|e| if e == malformed() { unreadable() } else { e })
}

/// WebAuthn's PRF, as phones take it: with the salt that a security key would get.
fn prf(input: Option<&[u8; 32]>) -> Cbor {
    let ask = match input {
        Some(input) => map! {"eval" => map! {"first" => &hmac_salt(input)[..]}},
        None => map! {},
    };
    map! {"prf" => ask}
}

/// The key in an answer's outputs of `prf`.
fn key(prf: Option<&Cbor>) -> Option<Key> {
    let first = prf?.get("results")?.get("first")?.as_bytes()?;
    let mut key = Key::default();
    if first.len() != key.len() {
        return None;
    }
    key.copy_from_slice(first);
    Some(key)
}

/// The person was there, and was verified, for this site. Without that the key would be another one.
fn check(auth: &AuthData, rp_id: &str) -> Result<()> {
    if !auth.is_for(rp_id) {
        return Err(malformed());
    }
    if !auth.is_verified() {
        return Err(Error::new("phone_not_verified", "Your phone didn't check that it's you"));
    }
    Ok(())
}

fn created(answer: &Cbor, rp_id: &str) -> Result<Created> {
    let auth = AuthData::new(answer.get(2).and_then(Cbor::as_bytes).ok_or_else(malformed)?)?;
    check(&auth, rp_id)?;
    let outputs = answer.get(6).and_then(|o| o.get("prf"));
    let key = key(outputs);
    let prf = key.is_some() || outputs.and_then(|o| o.get("enabled")).and_then(Cbor::as_bool) == Some(true);
    Ok(Created { credential_id: auth.credential_id.ok_or_else(malformed)?, via: Via::Phone, prf, key })
}

fn signed_in(answer: &Cbor, rp_id: &str, allow: &[&[u8]]) -> Result<Answer> {
    let assertion = Assertion::new(answer, allow)?;
    check(&assertion.auth, rp_id)?;
    let key = key(answer.get(8).and_then(|o| o.get("prf"))).ok_or_else(no_prf)?;
    Ok(Answer { credential_id: assertion.credential_id, key, name: assertion.name, via: Via::Phone })
}

#[cfg(test)]
mod tests {
    use super::*;
    use filekey_core::sha256;
    use std::cell::RefCell;

    const SITE: &str = "filekey.app";

    fn auth_data(site: &str, flags: u8, id: &[u8]) -> Vec<u8> {
        let mut auth = [&sha256(site.as_bytes())[..], &[flags, 0, 0, 0, 0]].concat();
        if !id.is_empty() {
            auth.extend([0; 16]);
            auth.extend((id.len() as u16).to_be_bytes());
            auth.extend(id);
            auth.extend(map! {1 => 2}.encode());
        }
        auth
    }

    fn results(key: &[u8]) -> Cbor {
        map! {"results" => map! {"first" => key}}
    }

    fn answer(auth: &[u8], prf: Cbor) -> Cbor {
        map! {
            1 => map! {"id" => &[1, 2, 3][..], "type" => "public-key"},
            2 => auth,
            3 => &[0; 70][..],
            4 => map! {"id" => &[9][..], "name" => "FileKey"},
            8 => map! {"prf" => prf},
        }
    }

    fn code<T>(result: Result<T>) -> &'static str {
        result.err().map_or("ok", |e| e.code)
    }

    #[test]
    fn a_sign_in_asks_for_the_key_and_verification() {
        let input = filekey_core::format::prf_input();
        let request = sign_in_request(SITE, &[], prf(Some(&input)), Proof::InRequest).unwrap();
        let request = Cbor::decode(&request.encode()).unwrap();
        assert_eq!((request.get(1), request.get(3)), (Some(&Cbor::from(SITE)), None));
        assert_eq!(request.get(2).and_then(Cbor::as_bytes).map(<[u8]>::len), Some(32));
        assert_eq!(request.get(4), Some(&map! {"prf" => map! {"eval" => map! {"first" => &hmac_salt(&input)[..]}}}));
        assert_eq!(request.get(5), Some(&map! {"uv" => true}));
        let one = sign_in_request(SITE, &[&[7, 7]], prf(Some(&input)), Proof::InRequest).unwrap();
        assert_eq!(one.get(3), Some(&Cbor::Array(vec![map! {"id" => &[7, 7][..], "type" => "public-key"}])));
    }

    #[test]
    fn saving_asks_for_a_passkey_thats_kept_and_verified() {
        let request = save_request(SITE, "FileKey · Dec 13, 2026", prf(None), Proof::InRequest).unwrap();
        let request = Cbor::decode(&request.encode()).unwrap();
        assert_eq!(request.get(2), Some(&map! {"id" => SITE, "name" => "FileKey"}));
        let user = request.get(3).unwrap();
        assert_eq!(user.get("id").and_then(Cbor::as_bytes).map(<[u8]>::len), Some(16));
        assert_eq!((user.get("name"), user.get("displayName")), (user.get("displayName"), Some(&Cbor::from("FileKey · Dec 13, 2026"))));
        assert_eq!(request.get(6), Some(&map! {"prf" => map! {}}));
        assert_eq!(request.get(7), Some(&map! {"rk" => true, "uv" => true}));
        let other = save_request(SITE, "x", prf(None), Proof::InRequest).unwrap();
        assert_ne!(other.get(3).unwrap().get("id"), user.get("id"), "it never replaces another passkey");
    }

    #[test]
    fn an_answer_gives_the_key() {
        let auth = auth_data(SITE, 0x05, &[]);
        let got = signed_in(&answer(&auth, results(&[5; 32])), SITE, &[]).unwrap();
        assert_eq!((&got.credential_id[..], got.key[..].to_vec(), got.name.as_deref()), (&[1, 2, 3][..], vec![5; 32], Some("FileKey")));
        assert_eq!(got.via, Via::Phone);
    }

    #[test]
    fn an_answer_that_isnt_right_gives_none() {
        let ok = auth_data(SITE, 0x05, &[]);
        let read = |auth: &[u8], prf| code(signed_in(&answer(auth, prf), SITE, &[]));
        assert_eq!(read(&ok, map! {}), "no_prf");
        assert_eq!(read(&ok, results(&[5; 31])), "no_prf");
        assert_eq!(read(&auth_data(SITE, 0x01, &[]), results(&[5; 32])), "phone_not_verified");
        assert_eq!(read(&auth_data(SITE, 0x04, &[]), results(&[5; 32])), "phone_not_verified");
        assert_eq!(read(&auth_data("example.com", 0x05, &[]), results(&[5; 32])), "security_key_reply");
        // Another passkey than the one that was asked for.
        assert_eq!(code(signed_in(&answer(&ok, results(&[5; 32])), SITE, &[&[4, 4]])), "security_key_reply");
        assert_eq!(code(signed_in(&answer(&ok, results(&[5; 32])), SITE, &[&[1, 2, 3]])), "ok");
        // One that was asked for alone needn't say which it is. But if it does, it says it right.
        let nameless = |passkey: Option<Cbor>| {
            let mut answer = map! {2 => &ok[..], 8 => map! {"prf" => results(&[5; 32])}};
            passkey.into_iter().for_each(|passkey| answer.insert(1, passkey));
            answer
        };
        assert_eq!(code(signed_in(&nameless(None), SITE, &[&[1, 2, 3]])), "ok");
        assert_eq!(code(signed_in(&nameless(None), SITE, &[])), "security_key_reply");
        assert_eq!(code(signed_in(&nameless(Some(map! {"type" => "public-key"})), SITE, &[&[1, 2, 3]])), "security_key_reply");
    }

    #[test]
    fn what_a_phone_sends_is_said_to_come_from_it() {
        let ok = answer(&auth_data(SITE, 0x05, &[]), results(&[5; 32])).encode();
        let log = RefCell::new(Vec::new());
        let understood = |status: u8, body: &[u8], allow: &[&[u8]]| {
            let sent = [&[status], body].concat();
            log.borrow_mut().clear();
            let log = |line: &str| log.borrow_mut().push(line.to_owned());
            understand(&sent, &log, |answer| signed_in(answer, SITE, allow)).err().map_or("ok".into(), |e| e.message)
        };
        assert_eq!(understood(0, &ok, &[]), "ok");
        // What it's made of is all that the log gets.
        let made_of = "{1: {id: 3 bytes, type: text of 10}, 2: 37 bytes, 3: 70 bytes, 4: {id: 1 bytes, name: text of 7}, \
                       8: {prf: {results: {first: 32 bytes}}}}, flags 0x05, extensions none";
        assert_eq!(*log.borrow(), ["phone: status 0x00".to_owned(), format!("phone: {made_of}")]);
        assert_eq!(understood(0x2E, &[], &[]), "There's no FileKey passkey on your phone");
        assert_eq!(*log.borrow(), ["phone: status 0x2E"]);
        for (body, allow) in [(&ok[..], &[&[4, 4][..]][..]), (&ok[1..], &[]), (&[], &[]), (&map! {}.encode(), &[])] {
            assert_eq!(understood(0, body, allow), "Your phone sent an answer FileKey can't read");
        }
        assert_eq!(code(understand(&[], &|_| {}, |_| Ok(()))), "phone_reply");
    }

    #[test]
    fn a_saved_passkey_says_whether_it_can_give_a_key() {
        let made = |outputs: Cbor| {
            let answer = map! {1 => "none", 2 => &auth_data(SITE, 0x45, &[8; 20])[..], 3 => map! {}, 6 => map! {"prf" => outputs}};
            let made = created(&answer, SITE).unwrap();
            assert_eq!((made.credential_id, made.via), (vec![8; 20], Via::Phone));
            (made.prf, made.key.map(|k| k.to_vec()))
        };
        assert_eq!(made(map! {"enabled" => true}), (true, None));
        assert_eq!(made(map! {"enabled" => true, "results" => map! {"first" => &[6; 32][..]}}), (true, Some(vec![6; 32])));
        assert_eq!(made(map! {"enabled" => false}), (false, None));
        assert_eq!(made(map! {}), (false, None));
        let unverified = map! {1 => "none", 2 => &auth_data(SITE, 0x41, &[8; 20])[..], 3 => map! {}};
        assert_eq!(code(created(&unverified, SITE)), "phone_not_verified");
    }
}
