//! Whole ceremonies with a security key in software: the packets, verification by fingerprint and PIN, saving a passkey and
//! signing in, several passkeys, and what can go wrong for a person. They're the Mac app's cases (`mac/Tests/Unit`).

use super::*;
use crate::ctap2::MAKE_CREDENTIAL;
use crate::soft_key::{Settings, SoftKey};
use filekey_core::format::prf_input;
use filekey_core::hex;
use std::collections::VecDeque;
use std::sync::Mutex;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::time::Instant;

const SITE: &str = "filekey.app";

#[derive(Clone, Debug, PartialEq)]
enum Heard {
    Step(Step),
    Touched,
    Pin(PinAsk),
    Pick(Vec<String>),
}
use Heard::{Pick, Pin, Touched};

fn fingerprint(misses: u32, left: Option<i64>) -> Heard {
    Heard::Step(Step::Fingerprint { misses, left })
}

/// The questions that nobody answers.
#[derive(Default)]
struct Open {
    pins: Vec<Reply<Zeroizing<String>>>,
    picks: Vec<Reply<usize>>,
}

/// A person at FileKey's window, who types these PINs and picks this passkey, and then cancels.
#[derive(Default)]
struct Person {
    heard: Mutex<Vec<Heard>>,
    log: Mutex<Vec<String>>,
    pins: Mutex<VecDeque<&'static str>>,
    pick: Option<usize>,
    /// Never answers, so the questions stay open.
    silent: Mutex<Option<Open>>,
    /// Stops the session while typing the PIN.
    stops: Option<CancelFlag>,
}

impl Person {
    fn typing(pins: &[&'static str]) -> Self {
        Self { pins: Mutex::new(pins.iter().copied().collect()), ..Self::default() }
    }

    fn heard(&self) -> Vec<Heard> {
        self.heard.lock().unwrap().clone()
    }

    fn pins_asked(&self) -> Vec<PinAsk> {
        self.heard().into_iter().filter_map(|h| if let Pin(ask) = h { Some(ask) } else { None }).collect()
    }

    fn steps(&self) -> Vec<Step> {
        self.heard().into_iter().filter_map(|h| if let Heard::Step(step) = h { Some(step) } else { None }).collect()
    }

    fn hear(&self, heard: Heard) {
        self.heard.lock().unwrap().push(heard);
    }
}

impl Prompter for Person {
    fn show(&self, step: Step) {
        self.hear(Heard::Step(step));
    }

    fn ask_pin(&self, ask: PinAsk, reply: Reply<Zeroizing<String>>) {
        self.hear(Pin(ask));
        if let Some(open) = &mut *self.silent.lock().unwrap() {
            return open.pins.push(reply);
        }
        if let Some(cancel) = &self.stops {
            cancel.cancel();
        }
        if let Some(pin) = self.pins.lock().unwrap().pop_front() {
            reply.send(Zeroizing::new(pin.to_owned())).unwrap();
        }
    }

    fn pick(&self, passkeys: Vec<String>, reply: Reply<usize>) {
        self.hear(Pick(passkeys));
        if let Some(open) = &mut *self.silent.lock().unwrap() {
            return open.picks.push(reply);
        }
        if let Some(i) = self.pick {
            reply.send(i).unwrap();
        }
    }

    fn log(&self, line: &str) {
        self.log.lock().unwrap().push(line.to_owned());
    }
}

/// Keys plugged in, for as many looks as there are in the list, and the last for good.
struct Plugged {
    looks: Vec<Vec<SoftKey>>,
    look: AtomicUsize,
}

impl Plugged {
    fn just(key: &SoftKey) -> Self {
        Self::over_time(vec![vec![key.clone()]])
    }

    fn over_time(looks: Vec<Vec<SoftKey>>) -> Self {
        Self { looks, look: AtomicUsize::new(0) }
    }

    fn now(&self) -> &[SoftKey] {
        &self.looks[self.look.load(Ordering::Relaxed).clamp(1, self.looks.len()) - 1]
    }

    /// The same key has the same name for as long as it's plugged in.
    fn name(&self, key: &SoftKey) -> String {
        format!("{:p}", &raw const *key.state())
    }
}

impl Finder for Plugged {
    fn plugged_in(&self) -> Vec<String> {
        self.look.fetch_add(1, Ordering::Relaxed);
        self.now().iter().map(|key| self.name(key)).collect()
    }

    fn open(&self, key: &str) -> Result<Box<dyn ReportLink>> {
        Ok(self.now().iter().find(|k| self.name(k) == key).expect("it's plugged in").link())
    }
}

fn code<T>(result: Result<T>) -> &'static str {
    result.err().map_or("ok", |e| e.code)
}

fn create(key: &SoftKey, person: &Person, name: &str) -> Result<Created> {
    Session::new(SITE, &Plugged::just(key), person, &CancelFlag::new()).create(name)
}

fn sign_in(key: &SoftKey, person: &Person, allow: &[&[u8]]) -> Result<Answer> {
    let name = |answer: &Answer| answer.name.clone().unwrap_or_default();
    Session::new(SITE, &Plugged::just(key), person, &CancelFlag::new()).sign_in_one(&prf_input(), allow, None, &name)
}

/// The person signed in and got the passkey's key.
fn assert_key(key: &SoftKey, id: &[u8], answer: Result<Answer>) {
    let answer = answer.unwrap_or_else(|e| panic!("{e}"));
    assert_eq!((&answer.credential_id[..], answer.via), (id, Via::SecurityKey));
    assert_eq!(hex(&answer.key[..]), hex(&key.expected(id, &prf_input())));
}

/// Stop once `what` has come in at the key.
fn stop_at(key: &SoftKey, what: &'static str, cancel: &CancelFlag) -> std::thread::JoinHandle<()> {
    let (key, cancel) = (key.clone(), cancel.clone());
    std::thread::spawn(move || {
        while key.count(what) == 0 {
            sleep(Duration::from_millis(2));
        }
        cancel.cancel();
    })
}

#[test]
fn the_prf_input_becomes_the_salt_browsers_send() {
    // Worked out apart, with Python's hashlib.
    assert_eq!(hex(&hmac_salt(&prf_input())), "7241956391272851ecf3734a25f57eb405240cdbdae25f3ff9f6303a16be13b1");
}

#[test]
fn a_fingerprint_key_saves_a_passkey_and_signs_in() {
    let (key, person) = (SoftKey::new(Settings::default()), Person::default());
    let made = create(&key, &person, "FileKey · Dec 13, 2026").unwrap();
    assert!(made.prf && made.key.is_none() && made.via == Via::SecurityKey);
    let saved = key.state().passkeys[0].clone();
    assert_eq!((saved.id, &saved.name[..], saved.cred_protect), (made.credential_id.clone(), "FileKey · Dec 13, 2026", 2));
    assert_eq!(key.count("clientPIN 6"), 1, "a token by fingerprint");
    assert_eq!(person.heard(), [Heard::Step(Step::Working), fingerprint(0, None)], "and no PIN is asked for");

    let person = Person::default();
    assert_key(&key, &made.credential_id, sign_in(&key, &person, &[&made.credential_id]));
    assert_eq!(key.count("getAssertion allow=1"), 1);
    assert!(!person.steps().contains(&Step::Touch), "the fingerprint step stays up while the key waits for the finger");
    assert!(!key.state().open, "it's let go");
}

#[test]
fn an_old_key_asks_for_its_pin() {
    let (key, person) = (SoftKey::new(Settings::old()), Person::typing(&["0000", "1234"]));
    let made = create(&key, &person, "Old key").unwrap();
    assert!(made.prf);
    assert_eq!(person.pins_asked(), [PinAsk::Enter { left: Some(8) }, PinAsk::Wrong { left: Some(7) }]);
    assert_eq!(key.count("clientPIN 5"), 2, "CTAP 2.0's tokens");
    assert_eq!(person.steps().last(), Some(&Step::Touch), "after the PIN it wants a touch");

    let id = &made.credential_id[..];
    assert_key(&key, id, sign_in(&key, &Person::typing(&["1234"]), &[id]));

    let person = Person::typing(&["12"]);
    assert_eq!(code(sign_in(&key, &person, &[id])), "cancelled");
    assert_eq!(person.pins_asked(), [PinAsk::Enter { left: Some(8) }, PinAsk::TooShort { minimum: 4, left: Some(8) }]);
    assert_eq!(key.count("clientPIN 5"), 3, "a PIN that's too short isn't sent");
}

#[test]
fn a_pin_key_gives_a_token_for_the_site() {
    let key = SoftKey::new(Settings::pin_only());
    let id = key.add_passkey(SITE, "Work", true);
    assert_key(&key, &id, sign_in(&key, &Person::typing(&["1234"]), &[&id]));
    assert_eq!(key.count("clientPIN 9"), 1);
}

#[test]
fn a_pins_length_is_counted_as_the_key_does() {
    // Four code points, and two characters on screen.
    let pin = "a\u{338}b\u{338}";
    let key = SoftKey::new(Settings { pin: pin.into(), ..Settings::pin_only() });
    let id = key.add_passkey(SITE, "x", true);
    assert_key(&key, &id, sign_in(&key, &Person::typing(&[pin]), &[&id]));
    // One that's typed apart is sent composed. One of more than 63 bytes isn't sent.
    let key = SoftKey::new(Settings { pin: "caf\u{e9}".into(), ..Settings::pin_only() });
    let id = key.add_passkey(SITE, "x", true);
    let person = Person::typing(&["1234567890123456789012345678901234567890123456789012345678901234", "cafe\u{301}"]);
    assert_key(&key, &id, sign_in(&key, &person, &[&id]));
    assert_eq!(person.pins_asked(), [PinAsk::Enter { left: Some(8) }, PinAsk::Wrong { left: Some(8) }]);
}

#[test]
fn a_wrong_fingerprint_is_asked_for_again() {
    let key = SoftKey::new(Settings { fingerprint_misses: 1, ..Settings::default() });
    let id = key.add_passkey(SITE, "Bio", true);
    let person = Person::default();
    assert_key(&key, &id, sign_in(&key, &person, &[&id]));
    assert_eq!(person.heard(), [Heard::Step(Step::Working), fingerprint(0, None), fingerprint(1, Some(2))]);
}

#[test]
fn the_pin_works_once_fingerprints_dont() {
    // The key itself stops taking them after three, or suggests fewer.
    for (misses, asks) in [(3, None), (2, Some(2)), (1, Some(1))] {
        let key = SoftKey::new(Settings { fingerprint_misses: misses, fingerprint_asks: asks, ..Settings::default() });
        let id = key.add_passkey(SITE, "Bio", true);
        let person = Person::typing(&["1234"]);
        assert_key(&key, &id, sign_in(&key, &person, &[&id]));
        assert_eq!((person.pins_asked().len(), key.count("clientPIN 6")), (1, misses as usize));
    }
    // One that takes no PIN for passkeys doesn't ask for one.
    let key = SoftKey::new(Settings { fingerprint_misses: 3, no_pin_for_passkeys: true, ..Settings::default() });
    let id = key.add_passkey(SITE, "Bio", true);
    let person = Person::typing(&["1234"]);
    assert_eq!(code(sign_in(&key, &person, &[&id])), "security_key_needs_fingerprint");
    assert!(person.pins_asked().is_empty());
}

#[test]
fn nobody_there_isnt_asked_for_a_pin() {
    let key = SoftKey::new(Settings { fingerprint_asks: Some(1), timeouts: 1, ..Settings::default() });
    let id = key.add_passkey(SITE, "x", true);
    let person = Person::typing(&["1234"]);
    assert_eq!(code(sign_in(&key, &person, &[&id])), "security_key_timeout");
    assert_eq!((key.count("clientPIN 6"), person.pins_asked().len()), (1, 0));
}

#[test]
fn a_key_without_tokens_checks_the_finger_in_the_request() {
    let old_bio = Settings { fingerprints: Some(true), versions: vec!["FIDO_2_0"], ..Settings::old() };
    let (key, person) = (SoftKey::new(old_bio), Person::default());
    let made = create(&key, &person, "Old bio").unwrap();
    let id = &made.credential_id[..];
    assert_key(&key, id, sign_in(&key, &person, &[id]));
    assert!(person.pins_asked().is_empty());
    // When that fails, it's its PIN, and the request once more.
    key.state().settings.fingerprint_fails_in_request = true;
    let person = Person::typing(&["1234", "1234"]);
    assert_key(&key, id, sign_in(&key, &person, &[id]));
    assert_eq!((person.pins_asked().len(), key.count("clientPIN 5")), (1, 1));
    assert!(create(&key, &person, "Old bio 2").unwrap().prf);
    assert_eq!(person.pins_asked().len(), 2);
}

#[test]
fn the_person_picks_from_several_passkeys() {
    let key = SoftKey::new(Settings::default());
    let older = key.add_passkey(SITE, "Older", true);
    key.add_passkey("example.com", "Not FileKey's", true);
    let newer = key.add_passkey(SITE, "Newer", true);
    let (finder, cancel) = (Plugged::just(&key), CancelFlag::new());

    let person = Person::default();
    let all = Session::new(SITE, &finder, &person, &cancel).sign_in(&prf_input(), &[]).unwrap();
    let all: Vec<_> = all.iter().map(|a| (&a.credential_id, a.name.as_deref(), a.key.to_vec())).collect();
    let key_of = |id| key.expected(id, &prf_input());
    assert_eq!(all, [(&newer, Some("Newer"), key_of(&newer)), (&older, Some("Older"), key_of(&older))], "in one touch");
    assert_eq!(key.count("getNextAssertion"), 1);

    let second = Person { pick: Some(1), ..Person::default() };
    assert_key(&key, &older, sign_in(&key, &second, &[]));
    assert_eq!(second.heard().last(), Some(&Pick(vec!["Newer".into(), "Older".into()])));
    // The one that was used last goes first.
    let name = |answer: &Answer| format!("{} passkey", answer.name.as_ref().unwrap());
    let first = Person { pick: Some(0), ..Person::default() };
    assert_key(&key, &older, Session::new(SITE, &finder, &first, &cancel).sign_in_one(&prf_input(), &[], Some(&older), &name));
    assert_eq!(first.heard().last(), Some(&Pick(vec!["Older passkey".into(), "Newer passkey".into()])));
    assert_eq!(code(sign_in(&key, &Person::default(), &[])), "cancelled");

    // One that gives no key is left out.
    key.state().settings.no_hmac_secret_on_next = true;
    assert_key(&key, &newer, sign_in(&key, &Person::default(), &[]));
}

#[test]
fn keys_that_cant_be_used_say_why() {
    let make = |settings| {
        let (key, person) = (SoftKey::new(settings), Person::typing(&["1234"]));
        let code = code(create(&key, &person, "x"));
        assert!(person.pins_asked().is_empty() && key.state().passkeys.is_empty(), "{code}");
        code
    };
    assert_eq!(make(Settings { has_pin: Some(false), ..Settings::pin_only() }), "security_key_no_pin");
    assert_eq!(make(Settings { has_pin: None, ..Settings::pin_only() }), "security_key_no_uv");
    assert_eq!(make(Settings { hmac_secret: false, ..Settings::default() }), "security_key_no_prf");
    assert_eq!(make(Settings { versions: vec!["U2F_V2"], ..Settings::default() }), "security_key_too_old");
    assert_eq!(make(Settings { must_change_pin: true, ..Settings::pin_only() }), "security_key_change_pin");
}

#[test]
fn passkeys_that_cant_be_used_say_why() {
    let key = SoftKey::new(Settings::default());
    key.add_passkey("example.com", "Not FileKey's", true);
    assert_eq!(code(sign_in(&key, &Person::default(), &[])), "security_key_no_passkey");
    let id = key.add_passkey(SITE, "No key", false);
    assert_eq!(code(sign_in(&key, &Person::default(), &[&id])), "no_prf");
}

#[test]
fn an_answer_without_verification_is_never_used() {
    for settings in [Settings { drops_verified: true, ..Settings::default() }, Settings { drops_present: true, ..Settings::default() }] {
        let key = SoftKey::new(settings);
        let id = key.add_passkey(SITE, "Broken", true);
        assert_eq!(code(sign_in(&key, &Person::default(), &[&id])), "security_key_not_verified");
        assert_eq!(code(create(&key, &Person::default(), "x")), "security_key_not_verified");
    }
}

#[test]
fn the_last_wrong_pin_locks_the_key() {
    let key = SoftKey::new(Settings::pin_only());
    let id = key.add_passkey(SITE, "x", true);
    let person = Person::typing(&["9999"; 8]);
    assert_eq!(code(sign_in(&key, &person, &[&id])), "security_key_pin_blocked");
    assert_eq!(person.pins_asked().last(), Some(&PinAsk::Wrong { left: Some(1) }));
    // From then on no PIN is asked for, as none would do. Nor is one that the key takes only once it's plugged in again.
    let person = Person::typing(&["1234"]);
    assert_eq!(code(sign_in(&key, &person, &[&id])), "security_key_pin_blocked");
    let key = SoftKey::new(Settings { pin_tries: 5, unplug_first: true, ..Settings::pin_only() });
    let id = key.add_passkey(SITE, "x", true);
    assert_eq!(code(sign_in(&key, &person, &[&id])), "security_key_pin_auth_blocked");
    assert!(person.pins_asked().is_empty());
}

#[test]
fn a_last_try_is_always_told() {
    // After a PIN that's too short to send, and while another program holds the key for a moment.
    for (busy_pin_tries, pins) in [(0, &["12", "1234"][..]), (1, &["1234"])] {
        let key = SoftKey::new(Settings { pin_tries: 1, busy_pin_tries, ..Settings::pin_only() });
        let id = key.add_passkey(SITE, "x", true);
        let person = Person::typing(pins);
        assert_key(&key, &id, sign_in(&key, &person, &[&id]));
        let asked = [PinAsk::Enter { left: Some(1) }, PinAsk::TooShort { minimum: 4, left: Some(1) }];
        assert_eq!(person.pins_asked(), asked[..pins.len()]);
    }
}

#[test]
fn a_stop_ends_a_touch_the_key_waits_for() {
    for answers_when_stopped in [false, true] {
        // With a PIN, so that it's the sign-in that waits.
        let key = SoftKey::new(Settings { never_touched: true, answers_when_stopped, ..Settings::pin_only() });
        let id = key.add_passkey(SITE, "x", true);
        let (finder, person, cancel) = (Plugged::just(&key), Person::typing(&["1234"]), CancelFlag::new());
        let stop = stop_at(&key, "getAssertion", &cancel);
        let result = Session::new(SITE, &finder, &person, &cancel).sign_in(&prf_input(), &[&id]);
        assert_eq!(code(result), "cancelled", "whatever the key still answers");
        stop.join().unwrap();
        assert_eq!((key.count("cancel"), key.state().open), (1, false));
    }
}

#[test]
fn a_passkey_saved_as_a_stop_comes_counts() {
    let key = SoftKey::new(Settings { never_touched: true, answers_when_stopped: true, ..Settings::pin_only() });
    let (finder, person, cancel) = (Plugged::just(&key), Person::typing(&["1234"]), CancelFlag::new());
    let stop = stop_at(&key, "makeCredential", &cancel);
    let made = Session::new(SITE, &finder, &person, &cancel).create("x").unwrap();
    stop.join().unwrap();
    // It's on the key now.
    assert_eq!((key.count("cancel"), &key.state().passkeys[0].id), (1, &made.credential_id));
}

#[test]
fn a_stop_closes_a_question_that_nobody_answers() {
    let silent = || Person { silent: Mutex::new(Some(Open::default())), ..Person::default() };
    let stop_soon = |cancel: &CancelFlag| {
        let cancel = cancel.clone();
        std::thread::spawn(move || {
            sleep(Duration::from_millis(300));
            cancel.cancel();
        });
    };
    let key = SoftKey::new(Settings::pin_only());
    let id = key.add_passkey(SITE, "x", true);
    let (finder, person, cancel) = (Plugged::just(&key), silent(), CancelFlag::new());
    stop_soon(&cancel);
    assert_eq!(code(Session::new(SITE, &finder, &person, &cancel).sign_in(&prf_input(), &[&id])), "cancelled");
    assert_eq!((person.pins_asked().len(), key.count("clientPIN 9")), (1, 0));

    let key = SoftKey::new(Settings::default());
    key.add_passkey(SITE, "One", true);
    key.add_passkey(SITE, "Two", true);
    let (finder, person, cancel) = (Plugged::just(&key), silent(), CancelFlag::new());
    stop_soon(&cancel);
    let result = Session::new(SITE, &finder, &person, &cancel).sign_in_one(&prf_input(), &[], None, &|_| String::new());
    assert_eq!(code(result), "cancelled");
    assert!(matches!(person.heard().last(), Some(Pick(_))));
}

#[test]
fn a_pin_typed_as_its_stopped_goes_nowhere() {
    let key = SoftKey::new(Settings::pin_only());
    let id = key.add_passkey(SITE, "x", true);
    let cancel = CancelFlag::new();
    let person = Person { stops: Some(cancel.clone()), ..Person::typing(&["1234"]) };
    assert_eq!(code(Session::new(SITE, &Plugged::just(&key), &person, &cancel).sign_in(&prf_input(), &[&id])), "cancelled");
    assert_eq!((key.count("clientPIN 9"), key.count("getAssertion")), (0, 0));
}

#[test]
fn a_stop_while_a_request_goes_out_ends_it_there() {
    let (key, person, cancel) = (SoftKey::new(Settings::default()), Person::default(), CancelFlag::new());
    let stop = cancel.clone();
    key.state().on_long_request = Some(Box::new(move || stop.cancel()));
    let result = Session::new(SITE, &Plugged::just(&key), &person, &cancel).create("A passkey name that needs several packets");
    assert_eq!(code(result), "cancelled");
    assert_eq!((key.count("makeCredential"), key.state().passkeys.len()), (0, 0));
}

#[test]
fn a_request_that_failed_on_its_way_is_ended_at_the_key() {
    // The whole request reached it, but sending the last packet is said to have failed.
    let settings = Settings { last_packet_fails: Some(MAKE_CREDENTIAL), never_touched: true, ..Settings::pin_only() };
    let key = SoftKey::new(settings);
    assert_eq!(code(create(&key, &Person::typing(&["1234"]), "x")), "security_key_no_answer");
    assert_eq!((key.count("makeCredential"), key.count("cancel"), key.state().passkeys.len()), (1, 1, 0));
}

#[test]
fn other_programs_packets_dont_keep_it_waiting() {
    let key = SoftKey::new(Settings { floods: true, ..Settings::default() });
    let started = Instant::now();
    assert_eq!(code(create(&key, &Person::default(), "x")), "security_key_no_answer");
    assert!(started.elapsed() < Duration::from_secs(5));
}

#[test]
fn a_busy_key_is_asked_again() {
    let key = SoftKey::new(Settings { busy: 1, ..Settings::default() });
    assert!(create(&key, &Person::default(), "x").is_ok());
    assert_eq!(key.count("init"), 2);
    key.state().settings.busy = 4;
    assert_eq!(code(create(&key, &Person::default(), "x")), "security_key_busy");
}

#[test]
fn one_key_is_waited_for() {
    let key = SoftKey::new(Settings::default());
    let id = key.add_passkey(SITE, "x", true);
    let finder = Plugged::over_time(vec![vec![], vec![key.clone(), SoftKey::new(Settings::default())], vec![key.clone()]]);
    let (person, cancel) = (Person::default(), CancelFlag::new());
    assert_key(&key, &id, Session::new(SITE, &finder, &person, &cancel).sign_in_one(&prf_input(), &[&id], None, &|_| String::new()));
    assert_eq!(person.steps()[..3], [Step::PlugIn, Step::Several, Step::Working]);

    let none = Plugged::over_time(vec![vec![]]);
    let (person, cancel) = (Person::default(), CancelFlag::new());
    let stop = cancel.clone();
    std::thread::spawn(move || {
        sleep(Duration::from_millis(100));
        stop.cancel();
    });
    assert_eq!(code(Session::new(SITE, &none, &person, &cancel).create("x")), "cancelled");
}

/// A key that Linux doesn't let FileKey open the first few times.
struct Guarded(Plugged, AtomicUsize);

impl Finder for Guarded {
    fn plugged_in(&self) -> Vec<String> {
        self.0.plugged_in()
    }

    fn open(&self, key: &str) -> Result<Box<dyn ReportLink>> {
        match self.1.fetch_update(Ordering::Relaxed, Ordering::Relaxed, |refusals| refusals.checked_sub(1)) {
            Ok(_) => Err(not_allowed()),
            Err(_) => self.0.open(key),
        }
    }
}

#[test]
fn a_key_that_was_just_plugged_in_gets_a_moment() {
    let key = SoftKey::new(Settings::default());
    let id = key.add_passkey(SITE, "x", true);
    let (person, cancel) = (Person::default(), CancelFlag::new());
    let finder = Guarded(Plugged::just(&key), AtomicUsize::new(2));
    assert_key(&key, &id, Session::new(SITE, &finder, &person, &cancel).sign_in_one(&prf_input(), &[&id], None, &|_| String::new()));
    // Beside a phone it isn't said to be of no use, either.
    let finder = Guarded(Plugged::just(&key), AtomicUsize::new(2));
    let session = Session::new(SITE, &finder, &person, &cancel).beside_phone(&|| true);
    assert_key(&key, &id, session.sign_in_one(&prf_input(), &[&id], None, &|_| String::new()));
    assert!(!person.steps().iter().any(|step| matches!(step, Step::Unusable(_))));
    // One that Linux never lets it open is.
    let finder = Guarded(Plugged::just(&key), AtomicUsize::new(100));
    let mut session = Session::new(SITE, &finder, &person, &cancel);
    session.let_in_within = Duration::from_millis(500);
    assert_eq!(code(session.sign_in(&prf_input(), &[&id])), "security_key_open");
    assert_eq!(finder.1.load(Ordering::Relaxed), 97, "it was tried again until then");
}

// While a phone is asked too

/// Sign in with a phone asked at the same time. `first`: whether the key is used before the phone.
fn sign_in_beside_phone(finder: &Plugged, person: &Person, cancel: &CancelFlag, first: bool) -> Result<Answer> {
    let chosen = || {
        person.hear(Touched);
        first
    };
    Session::new(SITE, finder, person, cancel).beside_phone(&chosen).sign_in_one(&prf_input(), &[], None, &|_| String::new())
}

#[test]
fn a_finger_on_the_key_chooses_it() {
    let key = SoftKey::new(Settings::default());
    let id = key.add_passkey(SITE, "Bio", true);
    let person = Person::default();
    assert_key(&key, &id, sign_in_beside_phone(&Plugged::just(&key), &person, &CancelFlag::new(), true));
    let heard = [Heard::Step(Step::Working), fingerprint(0, None), Touched, Heard::Step(Step::Working)];
    assert_eq!(person.heard()[..4], heard);
    assert_eq!(key.count("selection"), 0, "one finger is the choice and the sign-in");

    // It saves a passkey the same way.
    let (person, cancel, finder) = (Person::default(), CancelFlag::new(), Plugged::just(&key));
    let chosen = || {
        person.hear(Touched);
        true
    };
    assert!(Session::new(SITE, &finder, &person, &cancel).beside_phone(&chosen).create("New on the key").unwrap().prf);
    assert!(person.heard().contains(&Touched));
}

#[test]
fn a_touch_chooses_a_pin_key_before_its_pin() {
    let says_so_another_way = Settings { touch_says_auth_invalid: true, ..Settings::old() };
    for (settings, how) in [(Settings::pin_only(), "selection"), (Settings::old(), "touch-request"), (says_so_another_way, "touch-request")]
    {
        let key = SoftKey::new(settings);
        let id = key.add_passkey(SITE, "PIN", true);
        let person = Person::typing(&["1234"]);
        assert_key(&key, &id, sign_in_beside_phone(&Plugged::just(&key), &person, &CancelFlag::new(), true));
        let heard = [
            Heard::Step(Step::Working),
            Heard::Step(Step::Touch),
            Touched,
            Heard::Step(Step::Working),
            Pin(PinAsk::Enter { left: Some(8) }),
        ];
        assert_eq!(person.heard()[..5], heard, "{how}");
        assert_eq!((key.count(how), key.state().passkeys.len()), (1, 1), "nothing is saved by the touch");
    }
}

#[test]
fn a_key_used_after_the_phone_is_let_go() {
    let key = SoftKey::new(Settings::pin_only());
    key.add_passkey(SITE, "x", true);
    let person = Person::typing(&["1234"]);
    assert_eq!(code(sign_in_beside_phone(&Plugged::just(&key), &person, &CancelFlag::new(), false)), "cancelled");
    assert!(person.pins_asked().is_empty());
    assert_eq!((key.count("getAssertion"), key.state().open), (0, false));
}

#[test]
fn a_blocked_reader_isnt_a_touch() {
    let key = SoftKey::new(Settings { fingerprints_blocked: true, never_touched: true, ..Settings::default() });
    let id = key.add_passkey(SITE, "x", true);
    let (person, cancel) = (Person::typing(&["1234"]), CancelFlag::new());
    let stop = stop_at(&key, "selection", &cancel); // nobody touched it: the phone answered
    assert_eq!(code(sign_in_beside_phone(&Plugged::just(&key), &person, &cancel, true)), "cancelled");
    stop.join().unwrap();
    assert!(!person.heard().contains(&Touched) && person.pins_asked().is_empty());
    assert_eq!(key.count("cancel"), 1);
    key.state().settings.never_touched = false;
    let person = Person::typing(&["1234"]);
    assert_key(&key, &id, sign_in_beside_phone(&Plugged::just(&key), &person, &CancelFlag::new(), true));
    assert_eq!(person.pins_asked().len(), 1);
}

#[test]
fn a_key_nobody_touches_is_asked_until_someone_does() {
    // Longer than the key's own number of asks.
    for settings in [Settings { timeouts: 7, ..Settings::default() }, Settings { timeouts: 7, ..Settings::pin_only() }] {
        let key = SoftKey::new(settings);
        let id = key.add_passkey(SITE, "x", true);
        let person = Person::typing(&["1234"]);
        assert_key(&key, &id, sign_in_beside_phone(&Plugged::just(&key), &person, &CancelFlag::new(), true));
        assert!(!person.steps().iter().any(|step| matches!(step, Step::Unusable(_))));
    }
}

#[test]
fn a_no_after_a_long_wait_isnt_the_persons() {
    let key = SoftKey::new(Settings { touch_denials: 2, ..Settings::old() });
    let id = key.add_passkey(SITE, "x", true);
    // At once it's a no, from a key with a screen of its own. Then the phone's still there.
    let (finder, person, cancel) = (Plugged::just(&key), Person::typing(&["1234"]), CancelFlag::new());
    let stop = stop_at(&key, "touch-request", &cancel);
    assert_eq!(code(sign_in_beside_phone(&finder, &person, &cancel, true)), "cancelled");
    stop.join().unwrap();
    // After the time that the key waits for a touch, it's asked again until someone's there.
    let (person, cancel) = (Person::typing(&["1234"]), CancelFlag::new());
    let chosen = || true;
    let mut session = Session::new(SITE, &finder, &person, &cancel).beside_phone(&chosen);
    session.gave_up_after = Duration::ZERO;
    key.state().settings.touch_denials = 2;
    let before = key.count("touch-request");
    assert_key(&key, &id, session.sign_in_one(&prf_input(), &[], None, &|_| String::new()));
    assert_eq!(key.count("touch-request"), before + 3);
    assert!(!person.steps().iter().any(|step| matches!(step, Step::Unusable(_))));
}

#[test]
fn another_key_can_take_the_place_of_one_that_cant_be_used() {
    let (bad, good) = (SoftKey::new(Settings { hmac_secret: false, ..Settings::default() }), SoftKey::new(Settings::default()));
    let id = good.add_passkey(SITE, "x", true);
    let bad_now = || vec![bad.clone()];
    let finder = Plugged::over_time(vec![bad_now(), bad_now(), bad_now(), vec![], vec![good.clone()]]);
    let person = Person::default();
    assert_key(&good, &id, sign_in_beside_phone(&finder, &person, &CancelFlag::new(), true));
    let steps = [Step::Working, Step::Unusable(say::no_hmac_secret()), Step::PlugIn, Step::Working];
    assert_eq!(person.steps()[..4], steps, "the first is asked once, and never touched");
    assert_eq!(bad.count("init"), 1);

    // One that's busy is asked again.
    let busy_key = SoftKey::new(Settings { busy: 5, ..Settings::default() });
    let id = busy_key.add_passkey(SITE, "x", true);
    let person = Person::default();
    assert_key(&busy_key, &id, sign_in_beside_phone(&Plugged::just(&busy_key), &person, &CancelFlag::new(), true));
    assert!(person.steps().contains(&Step::Unusable(busy())));
}
