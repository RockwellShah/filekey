//! A person's first steps: the welcome window, and creating a passkey, at the first lock or from the menu.
//!
//! These windows are the first that someone new to FileKey reads, so their words are plain.

use super::key::{Holder, Step, place_of};
use super::{App, AtLock};
use crate::computer::Passkey;
use crate::tasks;
use crate::ui::Symbol;
use crate::views::{Button, Choice, Role, Row, Screen};
use crate::wording;
use filekey_core::{Error, Result};
use filekey_passkeys::{Answer, Via};
use std::path::PathBuf;
use std::rc::Rc;

/// What the setup window gave.
pub(super) enum Made {
    /// A passkey that it created, which has yet to give its key, and what it's called.
    New { passkey: Passkey, name: String },
    /// The answer of one that the person had already.
    Existing(Answer),
}

/// A setup that created the passkey of the first lock.
pub(super) struct First {
    /// Its number (see `App::setup_owner`).
    pub setup: u32,
    pub passkey: Passkey,
}

/// How the first lock went, for the setup window's last screen.
pub(super) enum How<'a> {
    /// The new passkey was saved, and then gave no key.
    NoKey(&'a Error),
    /// These were locked: the names of the copies, and where the first of them is.
    Locked { names: &'a [String], first: Option<PathBuf> },
}

/// A passkey's usual name, and the number in it. FileKey counts the passkeys that it saves here: "FileKey" (filekey.app names its first
/// one so too), and then "FileKey 2" and so on. There's no date in it: the name shows in lists of passkeys and on security keys, where
/// that would tell anyone when it was made.
#[derive(Clone, PartialEq, Eq)]
struct UsualName(String, u32);

impl App {
    // Welcome

    pub(super) fn skip_welcome(&self) {
        self.settings.change(|saved| saved.welcomed = true);
    }

    /// Once, the first time that FileKey is opened: how to encrypt and decrypt, and where FileKey is.
    pub(super) fn show_welcome(self: &Rc<Self>) {
        self.skip_welcome();
        let app = self.clone();
        tasks::start(async move {
            if app.welcome.ask(&welcome_screen(app.computer.right_click_needs_shift())).await == Choice::Ok {
                app.welcome.close("done");
                app.home.show();
            }
        });
    }

    // Creating a passkey

    /// A setup starts, and the setup window is its own from now on.
    pub(super) fn take_setup_window(&self) -> u32 {
        let number = self.setups.get() + 1;
        self.setups.set(number);
        self.setup_owner.set(number);
        self.hold(Holder::Setup);
        number
    }

    fn usual_name(&self) -> UsualName {
        self.settings.get(|saved| match saved.passkey_number {
            last @ 1..99_999 => UsualName(format!("FileKey {}", last + 1), last + 1),
            // None was saved here, but one from filekey.app or another computer works.
            _ if saved.passkey_ready => UsualName("FileKey 2".into(), 2),
            _ => UsualName("FileKey".into(), 1),
        })
    }

    /// The setup window: its first screen, and then whatever each press leads to, until a passkey is created or (for the first lock,
    /// of `files`) one that the person has already answers. A no to the prompt comes back to the first screen.
    pub(super) async fn run_setup(self: &Rc<Self>, files: Option<&[PathBuf]>, step: &Rc<Step>) -> Result<Made> {
        let first_lock = files.is_some();
        let first = if first_lock { choose_screen() } else { offer_screen(self.settings.get(|saved| saved.passkey_ready)) };
        let mut usual = self.usual_name();
        self.setup.start_name(&usual.0);
        let mut screen = first.clone();
        loop {
            step.check()?;
            // One that was saved took its number, even one that can't be used, so the usual name moves on.
            let next = self.usual_name();
            if next != usual {
                self.setup.move_name(&usual.0, &next.0);
                usual = next;
            }
            let choice = self.setup.ask(&screen).await;
            step.check()?;
            match choice {
                Choice::Existing if first_lock => {
                    self.setup.show(&existing_screen());
                    match self.sign_in(step, self.own_passkey()).await {
                        Err(e) if step.is_no(&e) => screen = first.clone(),
                        answer => return answer.map(Made::Existing),
                    }
                }
                Choice::Create | Choice::Again => {
                    let name = Some(self.setup.name()).filter(|name| !name.is_empty()).unwrap_or_else(|| usual.0.clone());
                    self.setup.show(&saving_screen(first_lock));
                    match self.create(step, &name, usual.1).await {
                        Ok(passkey) => return Ok(Made::New { passkey, name }),
                        Err(e) if step.is_no(&e) => screen = first.clone(),
                        Err(e) => {
                            let (why, is_saved) = (wording::error_sentence(&e), e.code == "no_prf");
                            if is_saved {
                                self.say(&why);
                            }
                            step.check()?;
                            if !is_saved {
                                self.say(&format!("Couldn't create a passkey. {why}"));
                            }
                            screen = failed_screen(&e, first_lock);
                        }
                    }
                }
                _ => return Err(wording::setup_cancelled()),
            }
        }
    }

    /// Save a new passkey. `number` is the one in its usual name, which is taken as soon as it's saved, whatever it was called in the
    /// end, so that the next one's name goes on from it. It gives one that was saved just as `step` ended, too.
    async fn create(self: &Rc<Self>, step: &Rc<Step>, name: &str, number: u32) -> Result<Passkey> {
        let made = self.save_passkey(step, name, false).await?;
        self.settings.change(|saved| saved.passkey_number = number);
        if !made.prf {
            let place = if made.via == Via::Phone { " on that phone or tablet" } else { "" };
            return Err(Error::new("no_prf", format!("Your passkey was saved{place}, but it doesn't work with FileKey")));
        }
        self.settings.change(|saved| saved.passkey_ready = true);
        self.say(&format!("Created a passkey, via {}.", place_of(made.via)));
        // The system closed the window whose last screen would have said this.
        if step.ending.is_ended() && !self.setup.is_open() && self.last_stop.get().is_systems() {
            self.report(NEW_PASSKEY_NOTE.into(), AtLock::Stays);
        }
        Ok(Passkey { id: made.credential_id, via: made.via })
    }

    /// The first lock is over: the setup window says how it went, and offers a backup key and the new passkey's recovery code. It stays
    /// until something's pressed.
    pub(super) fn finish_setup(self: &Rc<Self>, first: First, how: How, wanted: &[PathBuf]) {
        let screen = ready_screen(wanted, &how, self.times.prompt);
        let check_file = if let How::Locked { first, .. } = how { first } else { None };
        let app = self.clone();
        tasks::start(async move { app.offer_recovery(first, &screen, check_file).await });
    }

    /// The last screen of a setup that created a passkey. A stop may have closed the window meanwhile, or another setup may have it.
    async fn offer_recovery(self: &Rc<Self>, made: First, screen: &Screen, check_file: Option<PathBuf>) {
        let is_ours = || self.setup.is_open() && self.setup_owner.get() == made.setup;
        if !is_ours() {
            return;
        }
        let choice = self.setup.ask(screen).await;
        if !is_ours() {
            return;
        }
        self.setup.close("done");
        match choice {
            Choice::Recovery => self.show_recovery_code(Some(made.passkey)),
            Choice::Backup => self.set_up_backup_key(Some((made.passkey, check_file))),
            _ => {}
        }
    }

    /// The setup window is at a passkey that it created. Its last screen says what losing that means.
    pub(super) fn shows_new_passkey(&self) -> bool {
        matches!(self.setup.state(), "using" | "locking" | "ready")
    }

    /// Create Passkey… in the menu. While its window is open this brings it forward, and while it waits for its turn, it does nothing
    /// more.
    pub(super) fn create_passkey(self: &Rc<Self>) {
        if self.setup.is_open() {
            return self.setup.bring_forward();
        }
        if self.menu_setup.replace(true) {
            return;
        }
        let (app, flow) = (self.clone(), self.begin());
        tasks::start(async move {
            let mut setup = 0;
            let (what, title) = ("creating a passkey".into(), CREATE.into());
            let made = app.with_key_turn(&flow, app.line.place(), what, title, async |step| {
                setup = app.take_setup_window();
                app.run_setup(None, step).await
            });
            match made.await {
                Ok(Made::New { passkey, name }) => app.offer_recovery(First { setup, passkey }, &made_screen(&name), None).await,
                Ok(Made::Existing(_)) => {}
                Err(_) if flow.is_ended() => app.say_stopped(app.last_stop.get().stopped("creating a passkey")),
                Err(e) => {
                    if app.setup_owner.get() == setup {
                        app.setup.close("done");
                    }
                    let line = wording::key_failure(&e, "Didn't create a passkey", app.times.prompt);
                    if wording::is_no(&e) { app.say(&line) } else { app.report(line, AtLock::Goes) }
                }
            }
            app.menu_setup.set(false);
        });
    }
}

// The screens

/// What the last screen says, in the progress window's words: that says it if the system closes the setup window before then.
pub(super) const NEW_PASSKEY_NOTE: &str = "If you lose your new passkey, you'll need a backup key or its recovery code to open your files. \
                                           Both are under Recovery in the FileKey menu.";

const SET_UP: &str = "Set Up FileKey";
const CREATE: &str = "Create Passkey";

fn create_button() -> Button<Choice> {
    Button::preferred("Create Passkey", Choice::Create)
}

fn cancel() -> Button<Choice> {
    Button::cancel(Choice::Cancel)
}

fn choose_buttons() -> Vec<Button<Choice>> {
    vec![Button::new("Use Existing Passkey", Choice::Existing, Role::Leading), cancel(), create_button()]
}

fn done_buttons() -> Vec<Button<Choice>> {
    vec![Button::new("Show Recovery Code…", Choice::Recovery, Role::Plain), Button::preferred("Done", Choice::Done)]
}

/// FileKey in three lines. The words are Rockwell's, for the Mac app, with this system's own places in them.
pub fn welcome_screen(right_click_needs_shift: bool) -> Screen {
    let row = |symbol, title: &str, text: &str| Row { symbol, title: title.into(), text: text.into() };
    let (files, up) = if cfg!(windows) {
        ("File Explorer", row(Symbol::Lock, "Find us by the clock", "Look for the little lock in your taskbar, behind the ^ arrow."))
    } else {
        // Some desktops show no such icon.
        ("your file manager", row(Symbol::Lock, "Find us in your panel", "Look for the little lock, or open FileKey from your apps."))
    };
    let encrypt = match right_click_needs_shift {
        true => "Hold Shift as you do, and choose “Encrypt with FileKey”.".into(),
        false => format!("In {files}, choose “Encrypt with FileKey”."),
    };
    Screen {
        state: "welcome",
        title: "Welcome to FileKey".into(),
        headline: "Welcome to FileKey".into(),
        buttons: vec![Button::preferred("Let's Go", Choice::Ok)],
        centered: true,
        rows: vec![
            row(Symbol::Document, "Right-click any file or folder to encrypt", &encrypt),
            row(Symbol::Click, "Double-click to decrypt", "Only you can open it."),
            up,
        ],
        ..Screen::default()
    }
}

/// The first lock's.
pub fn choose_screen() -> Screen {
    Screen {
        state: "choose",
        title: SET_UP.into(),
        headline: "Create a passkey to encrypt files".into(),
        note: "If you've used FileKey before, use that passkey instead. A new one won't open your old files.".into(),
        buttons: choose_buttons(),
        shows_name: true,
        ..Screen::default()
    }
}

/// Create Passkey…'s.
pub fn offer_screen(has_passkey: bool) -> Screen {
    let screen = Screen { title: CREATE.into(), buttons: vec![cancel(), create_button()], shows_name: true, ..Screen::default() };
    if has_passkey {
        return Screen {
            state: "another",
            headline: "Create another passkey?".into(),
            detail: "Most people need just one. A new passkey won't open files you've already encrypted.".into(),
            ..screen
        };
    }
    Screen {
        state: "offer",
        headline: "Create a passkey".into(),
        note: "If you've used FileKey before, you don't need a new one. Pick that passkey when you encrypt.".into(),
        ..screen
    }
}

pub fn existing_screen() -> Screen {
    let detail =
        if cfg!(windows) { "Choose it in the passkey window. One on your phone works too." } else { "Use it as the passkey window says." };
    Screen {
        state: "existing",
        title: SET_UP.into(),
        headline: "Use your passkey".into(),
        detail: detail.into(),
        buttons: choose_buttons(),
        waiting: true,
        ..Screen::default()
    }
}

pub fn saving_screen(first_lock: bool) -> Screen {
    Screen {
        state: "saving",
        title: if first_lock { SET_UP } else { CREATE }.into(),
        headline: "Save your new passkey".into(),
        detail: if cfg!(windows) { "Save it in the passkey window." } else { "Save it as the passkey window says." }.into(),
        buttons: if first_lock { choose_buttons() } else { vec![cancel(), create_button()] },
        waiting: true,
        shows_name: true,
        ..Screen::default()
    }
}

pub fn failed_screen(error: &Error, first_lock: bool) -> Screen {
    let why = wording::error_sentence(error);
    // It was saved, but gives FileKey no key.
    let (headline, detail) = if error.code == "no_prf" {
        ("This passkey can't be used", format!("{why} Try again and save it somewhere else. You can delete the one you just saved."))
    } else {
        ("Couldn't create a passkey", format!("The passkey wasn't saved. {why}"))
    };
    let mut buttons = vec![cancel(), Button::preferred("Try Again", Choice::Again)];
    if first_lock {
        buttons.insert(0, Button::new("Use Existing Passkey", Choice::Existing, Role::Leading));
    }
    Screen {
        state: "failed",
        title: if first_lock { SET_UP } else { CREATE }.into(),
        headline: headline.into(),
        detail,
        buttons,
        shows_name: true,
        ..Screen::default()
    }
}

/// The first lock's passkey was created. Its own prompt comes next, for its key.
pub fn using_screen(files: &[PathBuf]) -> Screen {
    created_screen("using", format!("Now use it to encrypt {}.", wording::names(files)))
}

pub fn locking_screen(files: &[PathBuf]) -> Screen {
    created_screen("locking", format!("Encrypting {}…", wording::names(files)))
}

fn created_screen(state: &'static str, detail: String) -> Screen {
    let headline = "Passkey created".into();
    Screen { state, title: SET_UP.into(), headline, detail, buttons: done_buttons(), waiting: true, ..Screen::default() }
}

/// How the first lock went. The count is of everything that was asked for, so this never says that it's all locked when some of it was
/// turned down.
pub fn ready_screen(wanted: &[PathBuf], how: &How, limit: std::time::Duration) -> Screen {
    let weren_t = format!("{} {} encrypted", wording::names(wanted), if wanted.len() == 1 { "wasn't" } else { "weren't" });
    let ready = "Your passkey is ready";
    let (headline, detail) = match how {
        How::NoKey(e) => (ready, wording::key_failure(e, &format!("Your new passkey is saved, but {weren_t}"), limit)),
        How::Locked { names: [], .. } => (ready, format!("Your new passkey is saved, but {weren_t}. The other FileKey window says why.")),
        // Not a word about deleting the originals: one that wasn't locked may be the only copy of what's in it.
        How::Locked { names, .. } if names.len() < wanted.len() => {
            (ready, format!("Encrypted {} of {} items. The other FileKey window says why the rest weren't.", names.len(), wanted.len()))
        }
        How::Locked { names: [copy], .. } => ("Encrypted with your new passkey", format!("“{copy}” is next to the original.")),
        How::Locked { .. } => {
            ("Encrypted with your new passkey", "Each encrypted copy ends in .filekey and is next to its original.".into())
        }
    };
    let mut buttons = vec![Button::new("Set Up a Backup Key…", Choice::Backup, Role::Leading)];
    buttons.append(&mut done_buttons());
    Screen {
        state: "ready",
        title: SET_UP.into(),
        headline: headline.into(),
        detail,
        note: "If you lose this passkey, you'll need a backup key or its recovery code to open your files.".into(),
        buttons,
        ..Screen::default()
    }
}

/// Create Passkey… is done.
pub fn made_screen(name: &str) -> Screen {
    Screen {
        state: "ready",
        title: CREATE.into(),
        headline: "Your passkey is ready".into(),
        detail: format!("It's called “{name}”."),
        note: "If you lose this passkey, you'll need its recovery code to open your files.".into(),
        buttons: done_buttons(),
        ..Screen::default()
    }
}
