//! Requests to encrypt or decrypt: from the menu, from a right-click, or by opening a file.

use super::key::Key;
use super::line::Place;
use super::recovery::Recovered;
use super::setup::How;
use super::{App, done, verb};
use crate::computer::{Chooser, Choosing};
use crate::ending::Ending;
use crate::job::{Mode, Tracker};
use crate::tasks;
use crate::wording::{self, KeySource};
use filekey_core::files::names::{display_name, display_os_name};
use filekey_core::files::{self, Decrypted, Files, RecoveryFileContents, Unlocked};
use filekey_core::format::{Identity, Namespace, fingerprint};
use filekey_core::{Error, Result};
use std::cell::Cell;
use std::path::{Path, PathBuf};
use std::rc::Rc;
use std::sync::Arc;
use std::time::Instant;

/// How a request was made.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Route {
    Menu,
    RightClick,
    Opened,
}

impl Route {
    fn label(self) -> &'static str {
        match self {
            Self::Menu => "Menu",
            Self::RightClick => "Right-click",
            Self::Opened => "Opened",
        }
    }

    /// After "started".
    pub(super) fn words(self) -> &'static str {
        match self {
            Self::Menu => "from the FileKey menu",
            Self::RightClick => "through the right-click menu",
            Self::Opened => "by opening the file",
        }
    }
}

/// Files or folders to encrypt or decrypt with the person's passkey.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Request {
    pub mode: Mode,
    pub paths: Vec<PathBuf>,
    pub route: Route,
}

/// Where a request gets its key.
pub(super) enum From {
    Passkey(Place),
    /// A recovery code, typed into a window of its own.
    TypedCode,
    /// The code that a recovery file held, whose window it was asked from.
    FileCode(Recovered),
    /// The backup key, which opens this recovery file, whose code opens the files.
    BackupKey(Place, PathBuf),
}

/// One request, until its work is over.
pub(super) struct Job {
    pub mode: Mode,
    pub ending: Rc<Ending>,
    pub state: Cell<State>,
    /// It has no prompt: its code is typed, or known.
    pub takes_code: bool,
    pub tracker: Tracker,
    /// When its work started, which orders the progress window's rows.
    pub working_since: Cell<Option<Instant>>,
    /// The screen locked while it was under way, so from then on nothing that FileKey says of it names a file.
    pub nameless: Cell<bool>,
    /// Its work had its one chance to bring the progress window up.
    pub shown: Cell<bool>,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(super) enum State {
    Checking,
    WaitingForKey,
    Working,
}

impl Job {
    pub fn is_waiting_for_code(&self) -> bool {
        self.takes_code && self.state.get() == State::WaitingForKey
    }
}

/// What one file's work gave.
enum Outcome {
    Locked(PathBuf),
    Unlocked(Box<Unlocked>),
    /// It was a recovery file. Its code shows in a window, and nothing was written.
    Code(RecoveryFileContents),
}

impl App {
    /// A request from the menu, the right-click menu, or a file that was opened.
    pub fn request(self: &Rc<Self>, request: Request) {
        if !self.quitting.get() {
            // Its place in line is taken now, so that one that comes later, with files that check faster, can't go first.
            let place = self.line.place();
            self.process(request, From::Passkey(place));
        }
    }

    pub(super) fn process(self: &Rc<Self>, request: Request, from: From) {
        let Request { mode, paths, route } = request;
        if paths.is_empty() || self.quitting.get() {
            return;
        }
        // Whoever encrypts or decrypts has found their way.
        self.welcome.close("request");
        self.skip_welcome();
        let with = match &from {
            From::Passkey(_) => "",
            From::TypedCode | From::FileCode(_) => " with a recovery code",
            From::BackupKey(..) => " with a backup key",
        };
        self.say(&format!("{}: {} {}{with}", route.label(), verb(mode), wording::names(&paths)));
        let job = Rc::new(Job {
            mode,
            ending: self.begin(),
            state: Cell::new(State::Checking),
            takes_code: matches!(from, From::TypedCode | From::FileCode(_)),
            tracker: Tracker::default(),
            working_since: Cell::new(None),
            nameless: Cell::new(false),
            shown: Cell::new(false),
        });
        self.jobs.borrow_mut().push(job.clone());
        self.refresh();
        let app = self.clone();
        tasks::start(async move {
            app.run(&job, paths, from, route).await;
            app.jobs.borrow_mut().retain(|other| !Rc::ptr_eq(other, &job));
            app.refresh();
            app.refresh_progress();
            app.show_waiting_report();
            app.close_progress_if_done();
        });
    }

    async fn run(self: &Rc<Self>, job: &Rc<Job>, paths: Vec<PathBuf>, from: From, route: Route) {
        // Every item is checked before the passkey is asked for, so that a wrong file never gets that far.
        let Ok(checked) = self.check(job, &paths).await else { return };
        let mut files = Vec::new();
        for (path, refused) in checked {
            match refused {
                None => files.push(path),
                Some(e) => {
                    let line = format!("Not {}ed: {}", verb(job.mode), wording::sentence(&wording::refusal(&e, &path)));
                    self.add_to_report(line, false);
                }
            }
        }
        // With a prompt still to come, that goes first, on its own, and what was refused is told once it's done.
        if files.is_empty() || job.takes_code {
            self.show_waiting_report();
        }
        if files.is_empty() {
            return;
        }
        job.state.set(State::WaitingForKey);
        self.refresh();
        let key = match from {
            From::Passkey(place) => self.passkey_key(job, &files, place, route, false).await,
            From::TypedCode => self.typed_key(job, &files).await,
            From::FileCode(recovered) => self.file_code_key(job, &files, &recovered).await,
            From::BackupKey(place, recovery_file) => self.backup_key(job, &files, place, route, &recovery_file).await,
        };
        if let Ok(key) = key
            && !job.ending.is_ended()
        {
            self.work(job, files, &paths, key).await;
        }
    }

    /// Look at every item: what's wrong with it, if anything. A disk that's slow to answer doesn't hold up a stop.
    async fn check(self: &Rc<Self>, job: &Job, paths: &[PathBuf]) -> Result<Vec<(PathBuf, Option<Error>)>> {
        let (files, mode, stop) = (self.files, job.mode, job.ending.flag().clone());
        let (paths, namespaces) = (paths.to_vec(), [self.namespace.clone()]);
        let look = move |path: &Path| match mode {
            Mode::Lock => files.preflight_lock(path, &stop),
            Mode::Unlock => files.preflight_unlock(path, &namespaces),
        };
        let look_at_all = move || {
            let checked = paths.into_iter().map(|path| {
                let refused = look(&path).err();
                (path, refused)
            });
            Ok(checked.collect())
        };
        let checked = job.ending.or(tasks::background(look_at_all)).await;
        if let Err(e) = &checked
            && !job.ending.is_ended()
        {
            self.report(format!("Couldn't {}: {}", verb(job.mode), wording::sentence(&wording::message(e, KeySource::Passkey))), false);
        }
        checked
    }

    /// Encrypt or decrypt `files`, one after another. `wanted` is everything that was asked for.
    async fn work(self: &Rc<Self>, job: &Rc<Job>, files: Vec<PathBuf>, wanted: &[PathBuf], key: Key) {
        job.state.set(State::Working);
        job.working_since.set(Some(Instant::now()));
        let _awake = self.computer.keep_awake(if job.mode == Mode::Lock { "Encrypting files" } else { "Decrypting files" });
        let count = files.len();
        // Its row shows from now on, so it has the first file's name already.
        files.iter().take(1).for_each(|path| job.tracker.start(wording::display(path), 1, count));
        self.refresh();
        self.follow_work();
        let locks = self.screen_locks.get();
        let mut copies = Vec::new();
        let mut first = None;
        for (i, path) in files.into_iter().enumerate() {
            if job.ending.is_ended() {
                break;
            }
            let name = wording::display(&path);
            job.tracker.start(name.clone(), i + 1, count);
            let started = Instant::now();
            let outcome = self.work_on(job, path, &key.identity).await;
            let took = started.elapsed().as_secs_f64();
            // A screen lock cleared every name that FileKey had shown, so what became of this one is told without it.
            let name = (locks == self.screen_locks.get()).then_some(name.as_str());
            match outcome {
                Ok(Outcome::Locked(copy)) => {
                    let copy_name = file_name(&copy);
                    self.tell_done(job, name, &copy_name, took);
                    copies.push(copy_name);
                    first.get_or_insert(copy);
                }
                Ok(Outcome::Unlocked(unlocked)) => self.tell_unlocked(job, name, &unlocked, took),
                Ok(Outcome::Code(contents)) => self.tell_code(job, name, contents),
                Err(e) if e.code == "cancelled" => {}
                Err(e) => {
                    let line = match name {
                        Some(name) => {
                            let why = wording::sentence(&wording::message(&e, key.source));
                            format!("Couldn't {} {name}: {why}", verb(job.mode))
                        }
                        None => format!("Couldn't {} a file ({}).", verb(job.mode), e.code),
                    };
                    self.report(line, name.is_none());
                }
            }
        }
        if let Some(setup) = key.setup
            && !job.ending.is_ended()
        {
            self.finish_setup(setup, How::Locked { names: &copies, first }, wanted);
        }
    }

    async fn work_on(&self, job: &Job, path: PathBuf, identity: &Arc<Identity>) -> Result<Outcome> {
        let (files, mode, identity) = (self.files, job.mode, identity.clone());
        let (stop, tracker, namespaces) = (job.ending.flag().clone(), job.tracker.clone(), [self.namespace.clone()]);
        tasks::background(move || {
            let mut job = files::Job { cancel: &stop, progress: &mut |progress| tracker.update(progress) };
            match mode {
                Mode::Lock => files.lock(&path, &identity, &mut job).map(Outcome::Locked),
                Mode::Unlock => match files.decrypt(&path, &namespaces, &mut |_| Ok(&identity), &mut job)? {
                    Decrypted::File(unlocked) => Ok(Outcome::Unlocked(unlocked)),
                    Decrypted::RecoveryFile(contents) => Ok(Outcome::Code(contents)),
                },
            }
        })
        .await
    }

    /// A file is done. FileKey looks for a stop right up to the moment that the result gets its name, so one that comes just then is too
    /// late. Whoever stopped it expects nothing, and is told.
    fn tell_done(self: &Rc<Self>, job: &Job, name: Option<&str>, result: &str, took: f64) {
        let (done, late) = (done(job.mode), job.ending.is_ended());
        if late {
            self.report(format!("{done} {} anyway, since it was almost done.", name.unwrap_or("a file")), name.is_none());
        }
        match name {
            Some(name) => self.say(&format!("{done} {name} → {result} ({took:.1}s)")),
            None if late => {}
            None => self.say(&format!("{done} a file ({took:.1}s)")),
        }
    }

    fn tell_unlocked(self: &Rc<Self>, job: &Job, name: Option<&str>, unlocked: &Unlocked, took: f64) {
        let file = &unlocked.file;
        let from = if file.self_encrypted { String::new() } else { format!(", shared by {}", fingerprint(&file.sender_pk).code()) };
        self.tell_done(job, name, &format!("{}{from}", file_name(&unlocked.output)), took);
        if let Some(reason) = &unlocked.zip_reason {
            // It's called what the folder was.
            let held = &file.metadata.filename;
            let folder = match name {
                Some(_) => format!("“{}”", display_name(held.strip_suffix(".zip").unwrap_or(held))),
                None => "A folder".into(),
            };
            self.report(format!("{folder} came back as a zip because {}.", reason.message), name.is_none());
        }
        if !unlocked.marked {
            // USB sticks can't, as a rule, so this isn't worth a window every time.
            let what = if unlocked.is_folder { "the files in it" } else { "it" };
            self.say(&format!("Its disk can't mark {what} as downloaded, so Windows won't check before {what} opens."));
        }
    }

    /// It was a recovery file: its code shows, unless a stop or a screen lock came meanwhile.
    fn tell_code(self: &Rc<Self>, job: &Job, name: Option<&str>, contents: RecoveryFileContents) {
        match name {
            _ if job.ending.is_ended() => self.say("A recovery file was opened just as FileKey stopped, so its code isn't shown."),
            None => {
                let line = "A recovery file's code wasn't shown, since the screen locked. Decrypt the file again to see it.";
                self.report(line.into(), true);
            }
            Some(name) => {
                let code = contents.identity.fingerprint().code();
                self.say(&format!("{name} is a recovery file. It holds the recovery code for passkey code {code}."));
                self.show_recovered(contents);
            }
        }
    }

    // Choosers

    /// Let the person choose, in the one chooser that there is: another that's open closes. It gives nothing if they change their mind.
    pub(super) async fn choose(self: &Rc<Self>, chooser: Chooser) -> Vec<PathBuf> {
        let ending = Rc::new(Ending::default());
        if let Some(open) = self.chooser.replace(Some(ending.clone())) {
            open.end(wording::stopped());
        }
        let turn = self.choosers.place().turn(); // once the one before has closed
        let choose = async {
            let _turn = turn.await;
            self.computer.choose(chooser).await
        };
        let chosen = ending.or(choose).await;
        if ending.is_ended() {
            return Vec::new();
        }
        self.chooser.take();
        chosen.unwrap_or_else(|e| {
            self.report(format!("Couldn't open a window to choose files in. {}", wording::error_sentence(&e)), false);
            Vec::new()
        })
    }

    fn choose_then(self: &Rc<Self>, mode: Mode, chooser: Chooser) {
        let app = self.clone();
        tasks::start(async move {
            let paths = app.choose(chooser).await;
            app.request(Request { mode, paths, route: Route::Menu });
        });
    }

    /// No chooser on either system takes files and folders at once.
    pub(super) fn choose_to_lock(self: &Rc<Self>, folders: bool) {
        let (title, what) =
            if folders { ("Choose folders to encrypt", Choosing::Folders) } else { ("Choose files to encrypt", Choosing::Files) };
        self.choose_then(Mode::Lock, Chooser { title, button: "Encrypt", what, start: None, over: self.home.in_use() });
    }

    pub(super) fn choose_to_unlock(self: &Rc<Self>) {
        let (title, over) = ("Choose .filekey files to decrypt", self.home.in_use());
        self.choose_then(Mode::Unlock, Chooser { title, button: "Decrypt", what: Choosing::LockedFiles, start: None, over });
    }

    /// Decrypt with Recovery Code…: the files, and then the window that takes the code. While that waits for one, this brings it
    /// forward.
    pub(super) fn choose_for_code(self: &Rc<Self>) {
        if self.entering_code.get() {
            return self.recovery_entry.bring_forward();
        }
        let (app, over) = (self.clone(), self.home.in_use());
        tasks::start(async move {
            let title = "Choose .filekey files to decrypt with your recovery code";
            let paths = app.choose(Chooser { title, button: "Continue", what: Choosing::LockedFiles, start: None, over }).await;
            app.process(Request { mode: Mode::Unlock, paths, route: Route::Menu }, From::TypedCode);
        });
    }

    /// Decrypt with Backup Key…: the files, then the recovery file, and then the prompt for the backup key.
    pub(super) fn choose_for_backup_key(self: &Rc<Self>) {
        let (app, over) = (self.clone(), self.home.in_use());
        tasks::start(async move {
            let title = "Choose .filekey files to decrypt with your backup key";
            let paths = app.choose(Chooser { title, button: "Continue", what: Choosing::LockedFiles, start: None, over }).await;
            if paths.is_empty() {
                return;
            }
            let title = "Now choose your recovery file";
            // Where the last one was saved from here, if one was.
            let start = app.settings.get(|saved| saved.recovery_folder.clone());
            let recovery_file = app.choose(Chooser { title, button: "Choose", what: Choosing::LockedFile, start, over }).await;
            if let Some(file) = recovery_file.into_iter().next() {
                let from = From::BackupKey(app.line.place(), file);
                app.process(Request { mode: Mode::Unlock, paths, route: Route::Menu }, from);
            }
        });
    }
}

/// Whether `identity` opens any of `paths`: only the start of each is read, and nothing is written.
pub(super) async fn opens_any(
    files: &'static Files,
    paths: &[PathBuf],
    identity: &Arc<Identity>,
    namespace: &Namespace,
    flow: &Ending,
) -> Result<bool> {
    let (paths, identity, namespaces, stop) = (paths.to_vec(), identity.clone(), [namespace.clone()], flow.flag().clone());
    let look = move || Ok(paths.iter().any(|path| !stop.is_cancelled() && files.trial_open(path, &namespaces, &identity).is_ok()));
    flow.or(tasks::background(look)).await
}

fn file_name(path: &Path) -> String {
    path.file_name().map(display_os_name).unwrap_or_default()
}
