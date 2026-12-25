//! A stand-in for the computer. The scenarios see what FileKey asks of it, and answer for the person.

use crate::wait::until;
use filekey_app::computer::{Chooser, Computer, Later, Passkey, Prompt, Wanted};
use filekey_app::ending::Ending;
use filekey_app::updates::Found;
use filekey_core::files::Files;
use filekey_core::format::{Identity, Namespace};
use filekey_core::{Error, Result};
use filekey_passkeys::{Answer, Created, Via};
use std::any::Any;
use std::cell::{Cell, RefCell};
use std::path::{Path, PathBuf};
use std::rc::Rc;
use tokio::sync::oneshot;
use zeroize::Zeroizing;

/// A passkey of someone's.
#[derive(Clone, Debug)]
pub struct Key {
    pub id: Vec<u8>,
    secret: [u8; 32],
    pub via: Via,
}

/// One that's told from the others by its number.
pub fn key(number: u8) -> Key {
    Key { id: vec![number; 16], secret: [number; 32], via: Via::ThisComputer }
}

impl Key {
    pub fn via(self, via: Via) -> Self {
        Self { via, ..self }
    }

    /// The same passkey, if it gave another answer than it did before.
    pub fn answering_differently(&self) -> Self {
        Self { secret: self.secret.map(|byte| byte ^ 0xFF), ..self.clone() }
    }

    pub fn identity(&self) -> Identity {
        Identity::from_prf(&self.secret, &Namespace::filekey_app()).unwrap()
    }

    pub fn code(&self) -> String {
        self.identity().fingerprint().code()
    }

    pub fn words(&self) -> String {
        self.identity().recovery_words().to_string()
    }

    pub fn passkey(&self) -> Passkey {
        Passkey { id: self.id.clone(), via: self.via }
    }

    fn answer(&self) -> Answer {
        Answer { credential_id: self.id.clone(), key: Zeroizing::new(self.secret), name: None, via: self.via }
    }

    /// What's in a locked file, opened with this passkey.
    pub fn read(&self, file: &Path) -> Vec<u8> {
        let copy = tempfile::tempdir().unwrap();
        let locked = copy.path().join(file.file_name().unwrap());
        std::fs::copy(file, &locked).unwrap_or_else(|e| panic!("{}: {e}", file.display()));
        let stop = filekey_core::files::CancelFlag::new();
        let mut job = filekey_core::files::Job { cancel: &stop, progress: &mut |_| {} };
        let identity = self.identity();
        match Files::default().decrypt(&locked, &[Namespace::filekey_app()], &mut |_| Ok(&identity), &mut job) {
            Ok(filekey_core::files::Decrypted::File(unlocked)) => std::fs::read(&unlocked.output).unwrap(),
            Ok(_) => panic!("{} is a recovery file", file.display()),
            Err(e) => panic!("{}: {e:?}", file.display()),
        }
    }
}

/// What a passkey prompt asks for.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Asks {
    SignIn(Wanted),
    Create { name: String, with_key: bool },
}

pub fn any() -> Asks {
    Asks::SignIn(Wanted::Any { first: None })
}

pub fn only(key: &Key) -> Asks {
    Asks::SignIn(Wanted::Only(key.passkey()))
}

/// What a passkey that's saved gives.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Gives {
    /// It will give its key once it's used.
    KeyLater,
    KeyNow,
    /// It can't give FileKey a key.
    NoKey,
}

/// A passkey prompt.
pub struct Open {
    pub title: String,
    pub asks: Asks,
    moved: Rc<dyn Fn()>,
    log: Rc<dyn Fn(&str)>,
    stop: Rc<Ending>,
    answer: RefCell<Option<oneshot::Sender<Result<Reply>>>>,
}

enum Reply {
    Answer(Answer),
    Created(Created),
}

impl Open {
    fn give(&self, reply: Result<Reply>) {
        let answer = self.answer.borrow_mut().take().expect("a prompt gets one answer");
        let _ = answer.send(reply);
    }

    /// The person uses `key`, which has to be one that may answer.
    pub fn answer(&self, key: &Key) {
        match &self.asks {
            Asks::SignIn(Wanted::Any { .. }) => {}
            Asks::SignIn(Wanted::Only(passkey)) => assert_eq!(*passkey, key.passkey()),
            Asks::Create { .. } => panic!("it asks for a new passkey"),
        }
        self.answer_anyway(key);
    }

    /// `key` answers, whatever was asked for.
    pub fn answer_anyway(&self, key: &Key) {
        self.give(Ok(Reply::Answer(key.answer())));
    }

    /// The person saves the new passkey, which is `key` from then on.
    pub fn save(&self, key: &Key, gives: Gives) {
        assert!(matches!(self.asks, Asks::Create { .. }), "it asks for a passkey that's there");
        self.give(Ok(Reply::Created(Created {
            credential_id: key.id.clone(),
            via: key.via,
            prf: gives != Gives::NoKey,
            key: (gives == Gives::KeyNow).then(|| key.answer().key),
        })));
    }

    pub fn say_no(&self) {
        self.fail("declined", "Cancelled");
    }

    pub fn fail(&self, code: &'static str, message: &str) {
        self.give(Err(Error::new(code, message)));
    }

    /// The person got on with it: a touch, say.
    pub fn move_on(&self) {
        (self.moved)();
    }

    /// Something happens behind it.
    pub fn log(&self, line: &str) {
        (self.log)(line);
    }
}

/// A chooser that's open.
pub struct Choice {
    pub chooser: Chooser,
    answer: RefCell<Option<oneshot::Sender<Result<Vec<PathBuf>>>>>,
}

impl Choice {
    pub fn choose(&self, paths: &[&Path]) {
        self.give(Ok(paths.iter().map(|path| path.to_path_buf()).collect()));
    }

    pub fn cancel(&self) {
        self.give(Ok(Vec::new()));
    }

    pub fn fail(&self) {
        self.give(Err(Error::new("no_chooser", "there's no file chooser on this desktop")));
    }

    fn give(&self, answer: Result<Vec<PathBuf>>) {
        let _ = self.answer.borrow_mut().take().expect("a chooser gets one answer").send(answer);
    }
}

/// What's open just now. It isn't any more once FileKey lets go of it.
type Now<T> = Rc<RefCell<Option<Rc<T>>>>;

struct Closes<T>(Now<T>, Rc<T>);

impl<T> Drop for Closes<T> {
    fn drop(&mut self) {
        self.0.borrow_mut().take_if(|open| Rc::ptr_eq(open, &self.1));
    }
}

fn open<T: 'static>(now: &Now<T>, what: T) -> Closes<T> {
    let what = Rc::new(what);
    assert!(now.replace(Some(what.clone())).is_none(), "one at a time");
    Closes(now.clone(), what)
}

#[derive(Default)]
pub struct Stand {
    prompt: Now<Open>,
    /// How many there have been.
    pub prompts: Cell<usize>,
    /// The person saves a new passkey although its prompt was closed just then.
    pub saves_late: Cell<bool>,
    /// The window that a new passkey is saved in can't be closed.
    pub save_can_stay_open: Cell<bool>,
    /// A security key hasn't heard yet that its prompt was closed.
    pub still_asks: Cell<bool>,
    chooser: Now<Choice>,
    pub choosers: Cell<usize>,
    /// How many times the prompt was brought forward.
    pub brought_forward: Cell<usize>,
    /// Web pages and emails.
    pub opened: RefCell<Vec<String>>,
    pub opens_nothing: Cell<bool>,
    /// What was shown in the file manager.
    pub shown: RefCell<Vec<PathBuf>>,
    pub clipboard: RefCell<Option<String>>,
    /// What's on it was put there as a secret.
    pub clipboard_is_private: Cell<bool>,
    pub cannot_copy: Cell<bool>,
    /// Copying fails, but only once the text is on the clipboard.
    pub copies_halfway: Cell<bool>,
    /// Another program holds the clipboard.
    pub clipboard_is_held: Cell<bool>,
    /// Why the computer stays awake.
    pub awake: Rc<RefCell<Vec<&'static str>>>,
    pub at_login: Cell<bool>,
    pub refuses_login: Cell<bool>,
    pub in_a_temporary_place: Cell<bool>,
    pub needs_shift: Cell<bool>,
    /// The page that it's updated from, if it came from a store.
    pub store_page: RefCell<Option<String>>,
    /// Someone waits for what's the newest version.
    pub update_check: RefCell<Option<oneshot::Sender<Found>>>,
}

impl Stand {
    /// The passkey prompt that's open, once one is.
    pub async fn prompt(&self) -> Rc<Open> {
        until("a passkey prompt", || self.asks()).await;
        self.prompt.borrow().clone().unwrap()
    }

    pub fn asks(&self) -> bool {
        self.prompt.borrow().as_ref().is_some_and(|open| open.answer.borrow().is_some() && !open.stop.is_ended())
    }

    pub async fn chooser(&self) -> Rc<Choice> {
        until("a chooser", || self.chooses()).await;
        self.chooser.borrow().clone().unwrap()
    }

    pub fn chooses(&self) -> bool {
        self.chooser.borrow().as_ref().is_some_and(|open| open.answer.borrow().is_some())
    }

    fn ask(&self, prompt: Prompt, asks: Asks) -> Later<Result<Reply>> {
        let (answer, answered) = oneshot::channel();
        let Prompt { title, moved, log, stop, .. } = prompt;
        let open = open(&self.prompt, Open { title, asks, moved, log, stop: stop.clone(), answer: RefCell::new(Some(answer)) });
        self.prompts.set(self.prompts.get() + 1);
        let saves_late = self.saves_late.get();
        Box::pin(async move {
            let _open = open;
            let mut answered = Box::pin(async { answered.await.expect("an answer") });
            let answer = stop.or(&mut answered).await;
            if stop.is_ended() && saves_late { answered.await } else { answer }
        })
    }
}

impl Computer for Stand {
    fn sign_in(&self, prompt: Prompt, wanted: Wanted) -> Later<Result<Answer>> {
        let asked = self.ask(prompt, Asks::SignIn(wanted));
        Box::pin(async move {
            match asked.await? {
                Reply::Answer(answer) => Ok(answer),
                Reply::Created(_) => unreachable!(),
            }
        })
    }

    fn create_passkey(&self, prompt: Prompt, name: String, with_key: bool) -> Later<Result<Created>> {
        let asked = self.ask(prompt, Asks::Create { name, with_key });
        Box::pin(async move {
            match asked.await? {
                Reply::Created(created) => Ok(created),
                Reply::Answer(_) => unreachable!(),
            }
        })
    }

    fn save_can_stay_open(&self) -> bool {
        self.save_can_stay_open.get()
    }

    fn show_prompt(&self) {
        if self.asks() {
            self.brought_forward.set(self.brought_forward.get() + 1);
        }
    }

    fn is_asking(&self) -> bool {
        self.still_asks.get()
    }

    fn choose(&self, chooser: Chooser) -> Later<Result<Vec<PathBuf>>> {
        let (answer, answered) = oneshot::channel();
        let open = open(&self.chooser, Choice { chooser, answer: RefCell::new(Some(answer)) });
        self.choosers.set(self.choosers.get() + 1);
        Box::pin(async move {
            let _open = open;
            answered.await.expect("an answer")
        })
    }

    fn open(&self, address: &str) -> Later<bool> {
        self.opened.borrow_mut().push(address.to_owned());
        let opens = !self.opens_nothing.get();
        Box::pin(async move { opens })
    }

    fn show_in_folder(&self, path: &Path) {
        self.shown.borrow_mut().push(path.to_owned());
    }

    fn copy(&self, text: &str, private: bool) -> bool {
        if self.cannot_copy.get() {
            return false;
        }
        *self.clipboard.borrow_mut() = Some(text.to_owned());
        self.clipboard_is_private.set(private);
        !self.copies_halfway.get()
    }

    fn clear_copied(&self, is_it: &dyn Fn(&str) -> bool) -> bool {
        if self.clipboard_is_held.get() {
            return false;
        }
        self.clipboard.borrow_mut().take_if(|text| is_it(text));
        true
    }

    fn keep_awake(&self, why: &'static str) -> Box<dyn Any> {
        struct Awake(Rc<RefCell<Vec<&'static str>>>);
        impl Drop for Awake {
            fn drop(&mut self) {
                self.0.borrow_mut().pop();
            }
        }
        self.awake.borrow_mut().push(why);
        Box::new(Awake(self.awake.clone()))
    }

    fn is_installed(&self) -> bool {
        !self.in_a_temporary_place.get()
    }

    fn right_click_needs_shift(&self) -> bool {
        self.needs_shift.get()
    }

    fn opens_at_login(&self) -> bool {
        self.at_login.get()
    }

    fn set_open_at_login(&self, on: bool) -> Result<()> {
        if self.refuses_login.get() {
            return Err(Error::new("login", "the list of what opens at login can't be changed here"));
        }
        self.at_login.set(on);
        Ok(())
    }

    fn store_page(&self) -> Option<String> {
        self.store_page.borrow().clone()
    }

    fn find_newest(&self) -> Later<Found> {
        let (found, answered) = oneshot::channel();
        *self.update_check.borrow_mut() = Some(found);
        Box::pin(async move { answered.await.expect("an answer") })
    }

    fn system_version(&self) -> String {
        "Test OS 1".into()
    }
}
