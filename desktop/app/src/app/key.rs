//! A turn at the passkey, for whatever needs one, and how a request of files gets its key.

use super::line::Place;
use super::requests::{Job, Route};
use super::setup::{self, First, Made};
use super::{App, AtLock, verb};
use crate::computer::{Later, Prompt, Wanted};
use crate::ending::Ending;
use crate::job::Mode;
use crate::system;
use crate::wording::{self, KeySource};
use filekey_core::files::names::display_name;
use filekey_core::format::Identity;
use filekey_core::{Error, Result};
use filekey_passkeys::{Answer, Created, Via};
use slint::{ComponentHandle, Timer};
use std::cell::{Cell, RefCell};
use std::path::PathBuf;
use std::rc::Rc;
use std::sync::Arc;
use std::time::Instant;

/// What the passkey is being asked for.
pub(super) struct Asking {
    /// It follows "This passkey prompt is for".
    what: String,
    title: String,
    pub holder: Cell<Holder>,
}

/// Which window has the turn.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(super) enum Holder {
    /// None but the prompt itself.
    Prompt,
    Setup,
    Backup,
}

/// One turn at the passkey, which can have several prompts, one after another.
pub(super) struct Step {
    pub ending: Rc<Ending>,
    /// Goes up with every time limit, and whenever there's none, so that an earlier one does nothing.
    round: Cell<u32>,
}

impl Step {
    /// Fail if a stop came, or the time ran out.
    pub fn check(&self) -> Result<()> {
        self.ending.check()
    }

    /// The person said no: it wasn't a stop, or the time running out, that ended the prompt.
    pub fn is_no(&self, error: &Error) -> bool {
        !self.ending.is_ended() && wording::is_no(error)
    }

    /// No time limit, while one of FileKey's windows waits for a press: reading it takes as long as it takes.
    fn rest(&self) {
        self.round.set(self.round.get() + 1);
    }
}

/// What opens a request's files. Only the request has it, so it goes when that ends.
pub(super) struct Key {
    pub identity: Arc<Identity>,
    pub source: KeySource,
    /// The setup that made its passkey, whose window has yet to say how the lock went.
    pub setup: Option<First>,
}

impl Key {
    pub fn new(identity: impl Into<Arc<Identity>>, source: KeySource) -> Self {
        Self { identity: identity.into(), source, setup: None }
    }
}

/// The most steps of one prompt that the log has: the last ones.
const MOST_STEPS: usize = 30;

/// Where a passkey answered from, after "via".
pub(super) fn place_of(via: Via) -> &'static str {
    match via {
        Via::ThisComputer => "this computer",
        Via::Phone => "a phone",
        Via::SecurityKey => "a security key",
    }
}

impl App {
    /// Wait in line, and then run `ask`. Everything that asks for a passkey goes through here. So nothing holds the prompt past its
    /// time, or opens one after a stop, and what waits behind it gets its turn. A stop ends it by way of `flow`.
    pub(super) async fn with_key_turn<T>(
        self: &Rc<Self>,
        flow: &Ending,
        place: Place,
        what: String,
        title: String,
        ask: impl AsyncFnOnce(&Rc<Step>) -> Result<T>,
    ) -> Result<T> {
        let turn = place.turn();
        self.show_asking(); // one more may be waiting now
        let result = async {
            let _turn = flow.or(async { Ok(turn.await) }).await?;
            let step = Rc::new(Step { ending: self.begin(), round: Cell::new(0) });
            *self.asking.borrow_mut() = Some(Asking { what, title, holder: Cell::new(Holder::Prompt) });
            self.show_asking();
            if self.progress.is_open() {
                self.present_progress();
            }
            let result = ask(&step).await;
            self.asking.take();
            result
        };
        let result = result.await;
        self.show_asking();
        self.show_waiting_report();
        self.close_progress_if_done();
        result
    }

    /// The progress window says what the passkey is asked for, and how many wait behind that.
    fn show_asking(&self) {
        let asking = self.asking.borrow();
        let line = asking.as_ref().map(|asking| wording::request_line(&asking.what, self.line.waiting()));
        self.progress.set_title(asking.as_ref().map(|asking| &*asking.title));
        self.progress.show_request(line.as_deref());
        drop(asking);
        self.refresh();
    }

    /// One of FileKey's windows has the turn.
    pub(super) fn hold(&self, holder: Holder) {
        if let Some(asking) = &*self.asking.borrow() {
            asking.holder.set(holder);
        }
        self.refresh();
    }

    pub(super) async fn sign_in(self: &Rc<Self>, step: &Rc<Step>, wanted: Wanted) -> Result<Answer> {
        self.prompt(step, false, |prompt| self.computer.sign_in(prompt, wanted)).await
    }

    /// `with_key` asks for the new passkey's key right away, which only some give. One that was saved just as its step ended counts, since
    /// it's there now. Only `step` says then that it ended.
    pub(super) async fn save_passkey(self: &Rc<Self>, step: &Rc<Step>, name: &str, with_key: bool) -> Result<Created> {
        self.prompt(step, true, |prompt| self.computer.create_passkey(prompt, name.to_owned(), with_key)).await
    }

    /// One passkey prompt. A stop or its time running out closes it, and wins over any answer that comes later, unless it `saves` a
    /// passkey.
    async fn prompt<T>(self: &Rc<Self>, step: &Rc<Step>, saves: bool, open: impl FnOnce(Prompt) -> Later<Result<T>>) -> Result<T> {
        step.check()?;
        let (title, holder) = match &*self.asking.borrow() {
            Some(asking) => (asking.title.clone(), asking.holder.get()),
            None => (String::new(), Holder::Prompt),
        };
        let over = match holder {
            Holder::Setup => system::handle(self.setup.window().window()),
            Holder::Backup => system::handle(self.backup.window().window()),
            Holder::Prompt if self.progress.is_open() => system::handle(self.progress.window().window()),
            Holder::Prompt => None,
        };
        let is_limited = !(saves && self.computer.save_can_stay_open());
        self.set_prompt_stays(!is_limited);
        let (app, asked) = (Rc::downgrade(self), Rc::downgrade(step));
        let moved = Rc::new(move || {
            if is_limited && let (Some(app), Some(step)) = (app.upgrade(), asked.upgrade()) {
                app.limit_time(&step);
            }
        });
        moved();
        let (opened, steps) = (Instant::now(), Rc::new(RefCell::new(Vec::new())));
        let log = {
            let steps = steps.clone();
            Rc::new(move |line: &str| {
                let mut steps = steps.borrow_mut();
                if steps.len() == MOST_STEPS {
                    steps.remove(0);
                }
                steps.push(format!("{:.1} s {}", opened.elapsed().as_secs_f32(), display_name(line)));
            })
        };
        let mut asked = open(Prompt { title, over, moved, log, stop: step.ending.clone() });
        let mut answer = step.ending.or(&mut asked).await;
        self.set_prompt_stays(false);
        step.rest();
        if saves && step.ending.is_ended() {
            // The prompt has closed, so nothing says any more what it was for.
            self.asking.take();
            self.show_asking();
            answer = asked.await;
        }
        let steps = steps.take();
        if answer.is_err() && !steps.is_empty() {
            self.say(&format!("Details: {}.", steps.join("; ")));
        }
        answer
    }

    /// Whether a prompt is up that has no time limit. The menu has Stop for as long.
    fn set_prompt_stays(&self, stays: bool) {
        if self.prompt_stays.replace(stays) != stays {
            self.refresh();
        }
    }

    /// The person has a whole time limit from now on.
    fn limit_time(&self, step: &Rc<Step>) {
        step.rest();
        let (round, step) = (step.round.get(), Rc::downgrade(step));
        Timer::single_shot(self.times.prompt, move || {
            if let Some(step) = step.upgrade().filter(|step| step.round.get() == round) {
                step.ending.end(Error::new("timeout", "No answer in time"));
            }
        });
    }

    /// Any of the person's passkeys. On a security key that has several, the one used last for a lock is offered first.
    pub(super) fn own_passkey(&self) -> Wanted {
        Wanted::Any { first: self.settings.get(|saved| saved.last_key_passkey()) }
    }

    /// It was used for a lock, or is the one to back up. (An unlock may be of a recovery file, which a backup key opens.)
    pub(super) fn note_own_passkey(&self, answer: &Answer) {
        if answer.via == Via::SecurityKey {
            self.settings.change(|saved| saved.set_last_key_passkey(&answer.credential_id));
        }
    }

    /// The key of a request of files, from the passkey: each request asks, whichever program it came from, since the touch is the
    /// consent. `with_backup_key` is for Decrypt with Backup Key….
    ///
    /// The first lock here goes through the setup window: Create Passkey, and then the new passkey's own prompt for this lock, or Use
    /// Existing Passkey. An unlock never does, since only the passkey that locked a file opens it.
    pub(super) async fn passkey_key(
        self: &Rc<Self>,
        job: &Job,
        files: &[PathBuf],
        place: Place,
        route: Route,
        with_backup_key: bool,
    ) -> Result<Key> {
        let (mode, names) = (job.mode, wording::names(files));
        let (doing, title) = if mode == Mode::Lock { ("encrypting", "Encrypt") } else { ("decrypting", "Decrypt") };
        let what = format!("{doing} {names}, started {}", route.words());
        let mut owner = None;
        let mut first = None;
        let answer = self.with_key_turn(&job.ending, place, what, format!("{title} {names}"), async |step| {
            if with_backup_key {
                return self.sign_in(step, Wanted::Any { first: None }).await;
            }
            if mode == Mode::Unlock || self.settings.get(|saved| saved.passkey_ready) {
                return self.sign_in(step, self.own_passkey()).await;
            }
            let setup = *owner.insert(self.take_setup_window());
            match self.run_setup(Some(files), step).await? {
                Made::Existing(answer) => Ok(answer),
                Made::New { passkey, .. } => {
                    first = Some(First { setup, passkey: passkey.clone() });
                    step.check()?; // the stop that it was saved in spite of closed the window
                    self.setup.show(&setup::using_screen(files));
                    self.sign_in(step, Wanted::Only(passkey)).await
                }
            }
        });
        let answer = answer.await.and_then(|answer| Ok((Identity::from_prf(&answer.key, &self.namespace)?, answer)));
        let has_window = owner.is_some_and(|owner| self.setup_owner.get() == owner);
        match answer {
            Ok((identity, answer)) => {
                if mode == Mode::Lock {
                    self.note_own_passkey(&answer);
                }
                if !with_backup_key {
                    self.settings.change(|saved| saved.passkey_ready = true);
                }
                self.say(&format!("Passkey code {}, via {}.", identity.fingerprint().code(), place_of(answer.via)));
                match first {
                    // The window stays, to say how it went.
                    Some(_) if has_window => self.setup.show(&setup::locking_screen(files)),
                    None if has_window => self.setup.close("done"),
                    _ => {}
                }
                Ok(Key { setup: first, ..Key::new(identity, KeySource::Passkey) })
            }
            // The stop said so.
            Err(e) if job.ending.is_ended() => Err(e),
            Err(e) => {
                let line = wording::key_failure(&e, &format!("Didn't {} {names}", verb(mode)), self.times.prompt);
                if let Some(first) = first {
                    self.say(&line);
                    self.finish_setup(first, setup::How::NoKey(&e), files);
                    return Err(e);
                }
                if has_window {
                    self.setup.close("done");
                }
                // Whoever said no knows.
                if wording::is_no(&e) {
                    self.say(&line)
                } else {
                    self.report(line, AtLock::Goes)
                }
                Err(e)
            }
        }
    }
}
