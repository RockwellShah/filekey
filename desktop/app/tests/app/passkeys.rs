//! Linux's passkey window, with a security key in software. What the key itself does has its own tests, in filekey-passkeys.

use crate::wait::{rest, until};
use crate::{close, has_buttons, press, says, shows, type_into};
use filekey_app::computer::{Later, Passkey, Prompt, Wanted};
use filekey_app::ending::Ending;
use filekey_app::system::Passkeys;
use filekey_app::{tasks, wording};
use filekey_core::Result;
use filekey_core::format::{Identity, Namespace, prf_input};
use filekey_passkeys::security_key::{Finder, ReportLink};
use filekey_passkeys::soft_key::{Settings, SoftKey};
use filekey_passkeys::{Answer, Via};
use slint::Model;
use std::cell::{Cell, RefCell};
use std::rc::Rc;
use std::sync::Mutex;

/// A USB port, and the key that's plugged into it.
#[derive(Default)]
struct Port(Mutex<Option<SoftKey>>);

impl Finder for Port {
    fn plugged_in(&self) -> Vec<String> {
        self.0.lock().unwrap().iter().map(|_| "key".to_owned()).collect()
    }

    fn open(&self, _: &str) -> Result<Box<dyn ReportLink>> {
        Ok(self.0.lock().unwrap().as_ref().unwrap().link())
    }
}

struct Desk {
    port: &'static Port,
    passkeys: Rc<Passkeys>,
    /// How often the person got on with it.
    moved: Rc<Cell<u32>>,
    /// What happened behind it.
    log: Rc<RefCell<Vec<String>>>,
    /// Closes the prompt.
    stop: RefCell<Rc<Ending>>,
}

/// A prompt's answer, once it has one.
struct Asked<T>(Rc<RefCell<Option<Result<T>>>>);

impl<T: 'static> Asked<T> {
    fn new(prompt: Later<Result<T>>) -> Self {
        let answer = Rc::new(RefCell::new(None));
        let gives = answer.clone();
        tasks::start(async move {
            *gives.borrow_mut() = Some(prompt.await);
        });
        Self(answer)
    }

    async fn answer(&self) -> Result<T> {
        until("the prompt's answer", || self.0.borrow().is_some()).await;
        self.0.take().unwrap()
    }
}

impl Desk {
    fn new() -> Self {
        let port: &'static Port = Box::leak(Box::default());
        Self { port, passkeys: Rc::new(Passkeys::new(port)), moved: Rc::default(), log: Rc::default(), stop: RefCell::default() }
    }

    fn plug_in(&self, settings: Settings) -> SoftKey {
        let key = SoftKey::new(settings);
        *self.port.0.lock().unwrap() = Some(key.clone());
        key
    }

    fn prompt(&self) -> Prompt {
        let (moved, log, stop) = (self.moved.clone(), self.log.clone(), Rc::new(Ending::default()));
        *self.stop.borrow_mut() = stop.clone();
        Prompt {
            title: "Encrypt “a.txt”".into(),
            over: None,
            moved: Rc::new(move || moved.set(moved.get() + 1)),
            log: Rc::new(move |line| log.borrow_mut().push(line.to_owned())),
            stop,
        }
    }

    fn stop(&self) {
        self.stop.borrow().end(wording::stopped());
    }

    fn sign_in(&self, wanted: Wanted) -> Asked<Answer> {
        Asked::new(self.passkeys.sign_in(self.prompt(), wanted))
    }
}

/// The site's passkey with this ID, which is on a security key.
fn only(id: &[u8]) -> Wanted {
    Wanted::Only(Passkey { id: id.to_vec(), via: Via::SecurityKey })
}

pub async fn a_security_keys_pin_is_asked_for() {
    let desk = Desk::new();
    let key = desk.plug_in(Settings::pin_only());
    let id = key.add_passkey("filekey.app", "FileKey", true);
    let asked = desk.sign_in(only(&id));
    let (panel, window) = (desk.passkeys.panel(), desk.passkeys.window());
    shows(panel, "pin").await;
    assert_eq!(window.get_panel_title(), "Encrypt “a.txt”");
    says(window, "Enter your security key's PIN");
    has_buttons(window, &["Cancel", "Continue"]);
    for (typed, state, says_so) in
        [("9999", "pin-wrong", "Try again."), ("12", "pin-short", "Your security key's PIN has at least 4 characters.")]
    {
        type_into(window, "Security key PIN", typed);
        press(window, "Continue");
        shows(panel, state).await;
        says(window, says_so);
        assert_eq!(window.get_pin(), "");
    }
    type_into(window, "Security key PIN", "1234");
    let before = desk.moved.get();
    press(window, "Continue");
    let answer = asked.answer().await.unwrap();
    assert_eq!((&answer.credential_id, answer.via), (&id, Via::SecurityKey));
    assert_eq!(answer.key[..], key.expected(&id, &prf_input())[..]);
    assert!(!panel.is_open() && desk.moved.get() > before);
    rest().await;
}

pub async fn a_keys_last_tries_are_counted() {
    let desk = Desk::new();
    let key = desk.plug_in(Settings::pin_only());
    let asked = desk.sign_in(only(&key.add_passkey("filekey.app", "FileKey", true)));
    let (panel, window) = (desk.passkeys.panel(), desk.passkeys.window());
    shows(panel, "pin").await;
    let mut said = Vec::new();
    while panel.is_open() {
        type_into(window, "Security key PIN", "9999");
        let before = desk.moved.get();
        press(window, "Continue");
        // It says to wait, and then asks again or gives up.
        until("what comes of the PIN", || desk.moved.get() == before + 2 || !panel.is_open()).await;
        said.push(window.get_detail().to_string());
    }
    let left = |n| format!("Try again. {n} left before the key locks.");
    let few = [left("3 tries"), left("2 tries"), left("1 try")];
    assert!(said.windows(3).any(|three| three == few) && said[0] == "Try again.", "{said:?}");
    assert_eq!(asked.answer().await.err().unwrap().code, "security_key_pin_blocked");
}

pub async fn one_of_a_keys_passkeys_is_picked() {
    let desk = Desk::new();
    let key = desk.plug_in(Settings::default());
    let ids = [key.add_passkey("filekey.app", "FileKey", true), key.add_passkey("filekey.app", "FileKey 2", true)];
    let codes = ids.each_ref().map(|id| {
        let secret = key.expected(id, &prf_input()).try_into().unwrap();
        Identity::from_prf(&secret, &Namespace::filekey_app()).unwrap().fingerprint().code()
    });
    // The one that was used last is on top.
    let asked = desk.sign_in(Wanted::Any { first: Some(ids[1].clone()) });
    let (panel, window) = (desk.passkeys.panel(), desk.passkeys.window());
    shows(panel, "pick").await;
    says(window, "Choose a passkey");
    let choices: Vec<_> = window.get_choices().iter().map(String::from).collect();
    assert_eq!(choices, [format!("FileKey 2 · {}", codes[1]), format!("FileKey · {}", codes[0])]);
    window.set_choice(1);
    press(window, "Continue");
    assert_eq!(asked.answer().await.unwrap().credential_id, ids[0]);
}

pub async fn a_no_closes_the_passkey_window() {
    let desk = Desk::new();
    let (panel, window) = (desk.passkeys.panel(), desk.passkeys.window());
    for how in ["Cancel", "close", "stop"] {
        let asked = desk.sign_in(only(b"some passkey"));
        shows(panel, "plug-in").await;
        assert!(desk.passkeys.is_asking());
        says(window, "Plug in your security key");
        has_buttons(window, &["Cancel"]);
        let code = match how {
            "Cancel" => {
                press(window, "Cancel");
                "declined"
            }
            "close" => {
                close(window);
                "declined"
            }
            _ => {
                desk.stop();
                "cancelled"
            }
        };
        assert_eq!(asked.answer().await.err().unwrap().code, code);
        assert!(!panel.is_open());
        until("it to be over", || !desk.passkeys.is_asking()).await;
        assert!(!panel.is_open(), "it's back after {how}");
    }
}

pub async fn a_phone_and_a_security_key_are_asked_at_once() {
    let desk = Desk::new();
    let asked = desk.sign_in(Wanted::Any { first: None });
    let (panel, window) = (desk.passkeys.panel(), desk.passkeys.window());
    // Without Bluetooth, no phone can be asked.
    until("the passkey window", || matches!(panel.state(), "scan" | "plug-in")).await;
    if panel.state() == "scan" {
        says(window, "Or plug in your security key.");
    } else {
        says(window, "To use a phone instead, turn on this computer's Bluetooth.");
    }
    let key = desk.plug_in(Settings::pin_only());
    let id = key.add_passkey("filekey.app", "FileKey", true);
    // Its touch says that it's the key that's used. Then it's about nothing else.
    shows(panel, "pin").await;
    assert_eq!(window.get_note(), "");
    type_into(window, "Security key PIN", "1234");
    press(window, "Continue");
    assert_eq!(asked.answer().await.unwrap().credential_id, id);
}

pub async fn a_key_that_cant_be_used_says_why() {
    let desk = Desk::new();
    desk.plug_in(Settings { hmac_secret: false, ..Settings::default() });
    let asked = desk.sign_in(Wanted::Any { first: None });
    let (panel, window) = (desk.passkeys.panel(), desk.passkeys.window());
    until("the passkey window", || matches!(panel.state(), "scan" | "unusable")).await;
    says(window, "This security key can't make FileKey's key. It needs one that supports hmac-secret, such as a YubiKey 5 or Bio.");
    let logged = |start: &str| desk.log.borrow().iter().any(|line| line.starts_with(start));
    assert!(logged("key \"") && logged("not used: security_key_no_prf"), "{:?}", desk.log.borrow());
    // Another one can still be plugged in, and then it's as if the first never was.
    *desk.port.0.lock().unwrap() = None;
    until("the key to be gone", || !crate::texts(window).iter().any(|text| text.contains("hmac-secret"))).await;
    press(window, "Cancel");
    assert_eq!(asked.answer().await.err().unwrap().code, "declined");
}

pub async fn a_new_passkey_is_saved_on_a_security_key() {
    let desk = Desk::new();
    let port = desk.plug_in(Settings::default());
    let asked = Asked::new(desk.passkeys.create(desk.prompt(), "FileKey 3".into(), true));
    let made = asked.answer().await.unwrap();
    assert!((made.via, made.prf, made.key.is_none()) == (Via::SecurityKey, true, true));
    let saved = port.state().passkeys[0].clone();
    assert_eq!((saved.name.as_str(), saved.id), ("FileKey 3", made.credential_id));
    assert!(!desk.passkeys.panel().is_open());
}

pub async fn one_thats_saved_just_as_its_stopped_counts() {
    for how in ["stop", "Cancel", "a key that saved nothing"] {
        let desk = Desk::new();
        let key = desk.plug_in(Settings::pin_only());
        let asked = Asked::new(desk.passkeys.create(desk.prompt(), "FileKey 3".into(), true));
        let (panel, window) = (desk.passkeys.panel(), desk.passkeys.window());
        shows(panel, "pin").await;
        // The touch that saves it comes just as the key is told to stop, or never.
        let answers_when_stopped = how != "a key that saved nothing";
        (key.state().settings.never_touched, key.state().settings.answers_when_stopped) = (true, answers_when_stopped);
        type_into(window, "Security key PIN", "1234");
        press(window, "Continue");
        until("the key to be asked", || key.count("makeCredential") == 1).await;
        if how == "Cancel" {
            press(window, "Cancel")
        } else {
            desk.stop()
        }
        until("the window to go", || !panel.is_open()).await;
        let made = asked.answer().await;
        assert_eq!(key.state().passkeys.len(), usize::from(answers_when_stopped), "{how}");
        match key.state().passkeys.first() {
            Some(saved) => assert_eq!(made.unwrap().credential_id, saved.id),
            None => assert_eq!(made.err().unwrap().code, "cancelled"),
        }
    }
}

pub async fn only_what_the_person_does_gives_them_more_time() {
    let desk = Desk::new();
    // Nobody touches its reader for a while, so it asks again and again by itself. Then a finger isn't the one, and another is.
    let key = desk.plug_in(Settings { timeouts: 4, fingerprint_misses: 1, ..Settings::default() });
    key.add_passkey("filekey.app", "FileKey", true);
    desk.sign_in(Wanted::Any { first: None }).answer().await.unwrap();
    assert_eq!(desk.moved.get(), 2);
}
