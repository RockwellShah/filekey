//! Recovery codes: showing one, taking one for some files, and the one in a recovery file.

use super::key::Key;
use super::line::Place;
use super::requests::{From, Job, Request, Route, State, opens_any};
use super::{App, AtLock};
use crate::computer::{Chooser, Choosing, Passkey, Wanted};
use crate::ending::Ending;
use crate::job::Mode;
use crate::tasks;
use crate::views::RecoveryCodePress;
use crate::wording::{self, KeySource, StopReason};
use filekey_core::files::RecoveryFileContents;
use filekey_core::format::Identity;
use filekey_core::{Error, Result, sha256};
use slint::TimerMode;
use std::path::{Path, PathBuf};
use std::rc::Rc;
use std::sync::Arc;
use std::time::Duration;

/// The way in without FileKey: a page that works offline.
const TOOL: &str = "https://filekey.app/recover.html";

/// Why something ended that was asked for from a recovery code's window: that was closed.
pub(super) const CLOSED: &str = "closed";

/// The code that a recovery file held, for as long as the window that shows it is open. That closing ends whatever was asked for from it
/// and isn't at work yet.
#[derive(Clone)]
pub(super) struct Recovered {
    pub identity: Arc<Identity>,
    pub window: Rc<Ending>,
}

impl App {
    /// Show Recovery Code…: a touch of the passkey, like any request, and then its code in a window of its own, behind a warning. With
    /// `only` it's for the passkey that the setup window just made. FileKey never brings back another's then, or waits for one that may
    /// be: someone could keep that code for the wrong passkey.
    pub(super) fn show_recovery_code(self: &Rc<Self>, only: Option<Passkey>) {
        let wanted = only.as_ref().map(|passkey| passkey.id.clone());
        if self.recovery_code.is_open() {
            if wanted.is_none() || wanted == *self.code_shown_for.borrow() {
                return self.recovery_code.bring_forward();
            }
            self.recovery_code.close("another");
        }
        if self.showing_code.get() {
            if wanted.is_none() || wanted == *self.code_wanted_for.borrow() {
                return self.show_what_waits();
            }
            let line = "Didn't show the new passkey's recovery code, since another was waiting. Once that one's closed, choose Recovery > \
                        Show Recovery Code in the FileKey menu.";
            return self.report(line.into(), AtLock::Goes);
        }
        self.showing_code.set(true);
        *self.code_wanted_for.borrow_mut() = wanted;
        let (app, flow) = (self.clone(), self.begin());
        tasks::start(async move {
            let (what, title) = ("showing your recovery code".into(), "Show Recovery Code".into());
            let wanted = only.map_or_else(|| app.own_passkey(), Wanted::Only);
            let shown = app.with_key_turn(&flow, app.line.place(), what, title, async |step| {
                let answer = app.sign_in(step, wanted).await?;
                Ok((Identity::from_prf(&answer.key, &app.namespace)?, answer.credential_id))
            });
            match shown.await {
                // A stop since the touch, or a screen lock: the code isn't shown.
                _ if flow.is_ended() => app.say_stopped(match app.last_stop.get() {
                    StopReason::Sleep => "The computer went to sleep, so the recovery code wasn't shown.".into(),
                    StopReason::Screen => "The screen locked, so the recovery code wasn't shown.".into(),
                    StopReason::Stop | StopReason::Quit => "Stopped, so the recovery code wasn't shown.".into(),
                }),
                Ok((identity, id)) => {
                    app.settings.change(|saved| saved.passkey_ready = true);
                    // A recovery file's code may have come up meanwhile.
                    app.recovery_code.close("another");
                    let code = identity.fingerprint().code();
                    app.say(&format!("Opened the recovery code window for passkey code {code}."));
                    app.recovery_code.show(identity.recovery_words(), code, false);
                    *app.code_shown_for.borrow_mut() = Some(id);
                }
                Err(e) => {
                    let line = wording::key_failure(&e, "Didn't show the recovery code", app.times.prompt);
                    if wording::is_no(&e) { app.say(&line) } else { app.report(line, AtLock::Goes) }
                }
            }
            app.showing_code.set(false);
        });
    }

    /// The code in a recovery file that was just opened, behind the same warning. FileKey has it only while the window is open.
    pub(super) fn show_recovered(self: &Rc<Self>, contents: RecoveryFileContents) {
        self.recovery_code.close("another");
        self.recovery_code.show(contents.words, contents.identity.fingerprint().code(), true);
        *self.recovered.borrow_mut() = Some(Recovered { identity: Arc::new(contents.identity), window: Rc::default() });
    }

    pub(super) fn recovery_code_closed(&self, how: &str) {
        self.code_shown_for.take();
        let Some(Recovered { window, .. }) = self.recovered.take() else { return };
        let closed = || Error::new(CLOSED, "the recovery code's window was closed");
        window.end(closed());
        // What closes it with everything else stops that right after, and says what it stopped.
        if matches!(how, "screen" | "sleep" | "quit") {
            return;
        }
        for job in self.jobs.borrow().iter().filter(|job| !job.is_at_work()) {
            if job.window.as_ref().is_some_and(|its| Rc::ptr_eq(its, &window)) {
                job.ending.end(closed());
            }
        }
    }

    /// That ended a request, which whoever closed it needn't be told.
    pub(super) fn say_code_closed(&self, files: &[PathBuf]) {
        self.say(&format!("Didn't decrypt {} because the recovery code's window was closed.", wording::names(files)));
    }

    pub(super) fn pressed_with_code(self: &Rc<Self>, press: RecoveryCodePress) {
        let app = self.clone();
        match press {
            RecoveryCodePress::Copy => self.copy_code(),
            RecoveryCodePress::OpenTool => self.open_page(TOOL.into()),
            // Decrypt Files with This Code…
            RecoveryCodePress::DecryptWithCode => {
                let Some(recovered) = self.recovered.borrow().clone() else { return };
                tasks::start(async move {
                    let title = "Choose .filekey files to decrypt with this recovery code";
                    let chooser = Chooser { title, button: "Decrypt", what: Choosing::LockedFiles, start: None, over: None };
                    if let Ok(paths) = recovered.window.or(async { Ok(app.choose(chooser).await) }).await {
                        app.process(Request { mode: Mode::Unlock, paths, route: Route::Menu }, From::FileCode(recovered));
                    }
                });
            }
        }
    }

    /// The words, on the clipboard for a while, and only for as long as nothing else is copied.
    fn copy_code(self: &Rc<Self>) {
        let Some(words) = self.recovery_code.words() else { return };
        let is_copied = self.computer.copy(&words, true);
        self.copied_code.set(Some(sha256(words.as_bytes())));
        if is_copied {
            self.recovery_code.note_copied(Some(self.times.clipboard.as_secs()));
            self.clear_copied_code_in(self.times.clipboard);
        } else {
            // They may be on it all the same, without what keeps them out of its history: that goes on it after them.
            self.recovery_code.note_copy_failed();
            self.clear_copied_code();
        }
    }

    fn clear_copied_code_in(self: &Rc<Self>, time: Duration) {
        let app = Rc::downgrade(self);
        self.uncopier.start(TimerMode::SingleShot, time, move || {
            if let Some(app) = app.upgrade() {
                app.clear_copied_code();
            }
        });
    }

    /// Take the words off the clipboard, if they're what's on it. While another program holds it there's no telling, nor any clearing it,
    /// so that's tried again until it's done, and only then said to be.
    pub(super) fn clear_copied_code(self: &Rc<Self>) {
        self.uncopier.stop();
        let Some(copied) = self.copied_code.get() else { return };
        if self.computer.clear_copied(&|text| sha256(text.as_bytes()) == copied) {
            self.copied_code.set(None);
            self.recovery_code.note_copied(None);
        } else {
            self.clear_copied_code_in(self.times.again);
        }
    }

    /// The key of a Decrypt with Recovery Code… request: the code that the person types in its window, which has to open one of the
    /// files. There's no time limit: typing 24 words takes a while, and there's no key until they're all in.
    pub(super) async fn typed_key(self: &Rc<Self>, job: &Job, files: &[PathBuf]) -> Result<Key> {
        let names = wording::names(files);
        if self.entering_code.get() {
            let line =
                format!("Didn't decrypt {names} because the recovery code window is open for other files. Finish or cancel it first.");
            self.report(line, AtLock::Goes);
            return Err(Error::new("busy", ""));
        }
        self.entering_code.set(true);
        self.refresh();
        self.close_progress_if_done(); // it has nothing more to show of this one for now
        let entered = self.recovery_entry.ask(files.to_vec(), &names, vec![self.namespace.clone()]).await;
        self.entering_code.set(false);
        self.refresh();
        match entered {
            Ok(identity) => {
                job.ending.check()?;
                self.say(&format!("Recovery code for passkey code {}.", identity.fingerprint().code()));
                Ok(Key::new(identity, KeySource::RecoveryCode))
            }
            Err(e) => {
                if !job.ending.is_ended() {
                    self.say(&format!("Didn't decrypt {names} because the recovery code window was closed."));
                }
                Err(e)
            }
        }
    }

    /// The key of a Decrypt Files with This Code… request: the code in the window that it was asked from. As with one that's typed, it
    /// has to open one of the files.
    pub(super) async fn file_code_key(self: &Rc<Self>, job: &Job, files: &[PathBuf], identity: Arc<Identity>) -> Result<Key> {
        let opens = opens_any(self.files, files, &identity, &self.namespace, &job.ending).await.and_then(|opens| {
            opens
                .then_some(())
                .ok_or_else(|| Error::new("recovery_no_match", "the recovery code from your recovery file doesn't open them"))
        });
        match opens {
            Ok(()) => {
                self.say(&format!("Recovery code for passkey code {}, from a recovery file.", identity.fingerprint().code()));
                Ok(Key::new(identity, KeySource::RecoveryCode))
            }
            Err(e) => {
                if e.code == CLOSED {
                    self.say_code_closed(files);
                } else if !job.ending.is_ended() {
                    self.report(format!("Didn't decrypt {} because {}.", wording::names(files), e.message), AtLock::Goes);
                }
                Err(e)
            }
        }
    }

    /// The key of a Decrypt with Backup Key… request. The backup key's answer opens the recovery file, in memory, and the code in that
    /// has to open one of the files. A passkey that opens them itself, the person's own that was picked after all, is used as it is.
    pub(super) async fn backup_key(
        self: &Rc<Self>,
        job: &Job,
        files: &[PathBuf],
        place: Place,
        route: Route,
        recovery_file: &Path,
    ) -> Result<Key> {
        let picked = self.passkey_key(job, files, place, route, true).await?;
        // From here on it's FileKey that looks at the files again.
        job.state.set(State::Checking);
        self.refresh();
        let opened = async {
            if opens_any(self.files, files, &picked.identity, &self.namespace, &job.ending).await? {
                self.settings.change(|saved| saved.passkey_ready = true);
                return Ok(None);
            }
            let name = wording::display(recovery_file);
            let (core, path, identity) = (self.files, recovery_file.to_owned(), picked.identity.clone());
            let (namespaces, stop) = ([self.namespace.clone()], job.ending.flag().clone());
            let open = move || core.open_recovery_file(&path, &namespaces, &identity, &stop);
            let contents = job.ending.or(tasks::background(open)).await.map_err(|e| match e.code {
                "auth_failed" | "hpke_setup_failed" => {
                    Error::new("backup_wrong_key", format!("that passkey doesn't open {name}. Use your backup key"))
                }
                _ => e,
            })?;
            let main = Arc::new(contents.identity);
            if !opens_any(self.files, files, &main, &self.namespace, &job.ending).await? {
                return Err(Error::new("recovery_no_match", format!("the recovery code in {name} doesn't open them")));
            }
            let code = main.fingerprint().code();
            self.say(&format!("Backup key: {name} holds the recovery code for passkey code {code}."));
            Ok(Some(Key::new(main, KeySource::BackupKey)))
        };
        match opened.await {
            Ok(key) => Ok(key.unwrap_or(picked)),
            Err(e) => {
                if !job.ending.is_ended() {
                    let why = wording::message(&e, KeySource::BackupKey);
                    self.report(format!("Didn't decrypt {} because {why}.", wording::names(files)), AtLock::Goes);
                }
                Err(e)
            }
        }
    }
}
