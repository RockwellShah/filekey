//! Set Up a Backup Key…: the recovery code of the person's passkey, in a file that only a second passkey opens. If they lose the
//! passkey, the backup key opens the file, and its code opens everything that the passkey did.

use super::key::{Holder, Step, place_of};
use super::requests::{UNCHECKED, opens_any};
use super::{App, AtLock};
use crate::computer::{Chooser, Choosing, Passkey, Wanted};
use crate::ending::Ending;
use crate::tasks;
use crate::ui::Symbol;
use crate::views::{Button, Choice, Role, Row, Screen, clean_name};
use crate::{system, wording};
use chrono::{DateTime, Local};
use filekey_core::files::names::display_os_name;
use filekey_core::files::{CancelFlag, Files, RECOVERY_FILE_NAME, RecoveryFolder, StagedRecoveryFile};
use filekey_core::format::{Identity, Namespace};
use filekey_core::{Error, Result};
use filekey_passkeys::{Answer, Created};
use slint::ComponentHandle;
use std::path::{Path, PathBuf};
use std::rc::Rc;
use std::sync::{Arc, mpsc};
use std::thread;
use tokio::sync::oneshot;

/// The recovery file, checked with the backup key's own answer, and ready to be named.
struct Checked {
    /// The passkey code of the passkey that it's for.
    code: String,
    /// A passkey that was there already. It counts as a backup key once the file is saved.
    adopted: Option<Vec<u8>>,
}

/// A passkey that answered as the backup key.
struct Spare {
    passkey: Passkey,
    /// It was there already.
    adopted: bool,
}

/// The backup key that this setup saved, for as long as it isn't one yet. If that never comes, the Logs window says that it can go.
struct Leftover {
    app: Rc<App>,
    name: Option<String>,
}

impl Leftover {
    /// It's set up, or was never saved.
    fn settle(&mut self) {
        self.name = None;
    }

    fn set(&mut self, name: &str) {
        self.say();
        self.name = Some(name.to_owned());
    }

    fn say(&mut self) {
        if let Some(name) = self.name.take() {
            self.app.say(&format!(
                "Set Up a Backup Key didn't use “{name}”. If it was saved, it isn't a backup key, and you can delete it where it was saved."
            ));
        }
    }
}

impl Drop for Leftover {
    fn drop(&mut self) {
        self.say();
    }
}

fn cancelled() -> Error {
    Error::new("cancelled", "Cancelled")
}

impl App {
    /// `first_lock` is the passkey that the setup window just made, and a file that it encrypted, which the passkey used here first has to
    /// open then. While it's under way, choosing it again brings its window forward.
    pub(super) fn set_up_backup_key(self: &Rc<Self>, first_lock: Option<(Passkey, Option<PathBuf>)>) {
        if self.backup.is_open() {
            return self.backup.bring_forward();
        }
        if self.backup_under_way.replace(true) {
            return;
        }
        self.refresh();
        let (app, flow) = (self.clone(), self.begin());
        tasks::start(async move {
            let (main, file) = first_lock.map_or((None, None), |(passkey, file)| (Some(passkey), file));
            match app.back_up(&flow, main, file.as_deref()).await {
                Err(_) if flow.is_ended() => app.say_stopped(app.last_stop.get().stopped("setting up a backup key")),
                Err(e) if !wording::is_no(&e) => {
                    let line = wording::key_failure(&e, "Didn't set up a backup key", app.times.prompt);
                    app.say(&line);
                    app.backup.ask(&failed_screen(&line)).await;
                }
                // It's done, or whoever said no, or closed the window, knows.
                _ => {}
            }
            app.backup.close("done");
            app.backup_under_way.set(false);
            app.refresh();
        });
    }

    /// Show `screen`, and go on only with a press of `choice`.
    async fn need(&self, flow: &Ending, screen: &Screen, choice: Choice) -> Result<()> {
        flow.check()?;
        let pressed = self.backup.ask(screen).await;
        flow.check()?;
        if pressed == choice { Ok(()) } else { Err(cancelled()) }
    }

    /// What it does, where the recovery file goes, the passkeys, and how it went. Nothing is saved until the very last step.
    async fn back_up(self: &Rc<Self>, flow: &Rc<Ending>, main: Option<Passkey>, file: Option<&Path>) -> Result<()> {
        let mut leftover = Leftover { app: self.clone(), name: None };
        self.need(flow, &intro_screen(), Choice::Ok).await?;
        // The folder is checked before any passkey is asked for.
        let writer = self.choose_recovery_folder(flow).await?;
        // Its prompt may have to wait its turn behind another request's, so what it's for is said first.
        self.need(flow, &main_ask_screen(file.is_some()), Choice::Ok).await?;
        self.backup.show(&main_screen(file));
        let (what, title) = ("setting up a backup key".into(), TITLE.into());
        let checked = self.with_key_turn(flow, self.line.place(), what, title, async |step| {
            self.hold(Holder::Backup);
            self.use_passkeys(step, &writer, main, file, &mut leftover).await
        });
        let checked = checked.await?;
        // It's named once the passkey is free again, so that a slow disk holds up nobody else's prompt. It has been checked, so trying
        // this again needs no passkey.
        let saved = loop {
            flow.check()?;
            self.backup.show(&saving_screen());
            match writer.name(flow.flag()).await {
                Ok(path) => break path,
                Err(e) => {
                    flow.check()?;
                    self.need(flow, &save_failed_screen(&e), Choice::Again).await?;
                }
            }
        };
        drop(writer);
        leftover.settle();
        self.settings.change(|saved_here| {
            saved_here.recovery_folder = saved.parent().map(Path::to_owned);
            if let Some(id) = &checked.adopted {
                saved_here.add_backup_key(id);
            }
        });
        if flow.is_ended() {
            let line = "Saved a recovery file anyway, since it was almost done when FileKey stopped.";
            self.report(line.into(), AtLock::Stays);
            return Ok(());
        }
        let name = saved.file_name().map(display_os_name).unwrap_or_default();
        self.say(&format!("Saved {name}. Your backup key opens the recovery code for passkey code {}.", checked.code));
        if self.backup.ask(&done_screen(&name)).await == Choice::Show {
            self.computer.show_in_folder(&saved);
        }
        Ok(())
    }

    /// Only a folder will do where FileKey can write a file that vanishes if it isn't finished.
    async fn choose_recovery_folder(self: &Rc<Self>, flow: &Rc<Ending>) -> Result<Writer> {
        loop {
            self.backup.show(&folder_screen());
            let chooser = Chooser {
                title: "Choose where to save the recovery file",
                button: "Save Here",
                what: Choosing::Folder,
                start: system::documents(),
                over: system::handle(self.backup.window().window()),
            };
            let chosen = flow.or(self.computer.choose(chooser)).await?;
            let folder = chosen.into_iter().next().ok_or_else(cancelled)?;
            match flow.or(Writer::open(self.files, self.namespace.clone(), folder)).await {
                Ok(writer) => return Ok(writer),
                Err(e) => {
                    flow.check()?;
                    self.need(flow, &folder_refused_screen(&e), Choice::Again).await?;
                }
            }
        }
    }

    /// The passkey to back up, the backup key, and the backup key once more, whose fresh answer has to open the file as it was written.
    /// Whatever goes wrong says what it was, and Try Again goes back to that.
    async fn use_passkeys(
        self: &Rc<Self>,
        step: &Rc<Step>,
        writer: &Writer,
        only: Option<Passkey>,
        file: Option<&Path>,
        leftover: &mut Leftover,
    ) -> Result<Checked> {
        let (main_id, main) = self.use_main(step, only, file).await?;
        let mut known: Option<Spare> = None;
        loop {
            let (spare, answer) = match known.take() {
                // It's saved already: trying again uses it again, and saves no other.
                Some(spare) => {
                    let answer = self.use_spare(step, &spare.passkey).await?;
                    (spare, answer)
                }
                None => match self.get_spare(step, &main_id, leftover).await? {
                    Some(got) => got,
                    None => continue,
                },
            };
            if answer.credential_id != spare.passkey.id {
                self.need(&step.ending, &other_passkey_screen(), Choice::Again).await?;
                known = Some(spare);
                continue;
            }
            let backup = Arc::new(Identity::from_prf(&answer.key, &self.namespace)?);
            drop(answer);
            // Never the passkey that's backed up. A new one can't be, unless a password manager answers with another.
            let is_same = main.is(&backup);
            if is_same || spare.passkey.id == main_id {
                let screen = if is_same { same_screen() } else { inconsistent_screen() };
                self.need(&step.ending, &screen, Choice::Again).await?;
                continue;
            }
            if let Err(e) = step.ending.or(writer.write(&main, &backup)).await {
                step.check()?;
                self.need(&step.ending, &save_failed_screen(&e), Choice::Again).await?;
                known = Some(spare);
                continue;
            }
            drop(backup); // the next answer has to be a fresh one, and the person may take their time
            self.need(&step.ending, &check_ask_screen(), Choice::Ok).await?;
            let again = self.touch(step, &check_screen(), Wanted::Only(spare.passkey.clone())).await?;
            let screen = if again.credential_id == spare.passkey.id {
                let fresh = Arc::new(Identity::from_prf(&again.key, &self.namespace)?);
                match step.ending.or(writer.check(&main, &fresh)).await {
                    Ok(()) => {
                        let adopted = spare.adopted.then_some(spare.passkey.id);
                        return Ok(Checked { code: main.fingerprint().code(), adopted });
                    }
                    Err(e) => {
                        step.check()?;
                        // A disk that can't read the file back isn't the backup key's fault.
                        if e.code == "recovery_check" { answered_differently_screen() } else { save_failed_screen(&e) }
                    }
                }
            } else {
                other_passkey_screen()
            };
            self.need(&step.ending, &screen, Choice::Again).await?;
            known = Some(spare);
        }
    }

    /// One prompt, with the window saying what it's for. After a no, the person can try again.
    async fn touch(self: &Rc<Self>, step: &Rc<Step>, screen: &Screen, wanted: Wanted) -> Result<Answer> {
        loop {
            self.backup.show(screen);
            match self.sign_in(step, wanted.clone()).await {
                Err(e) if step.is_no(&e) => self.need(&step.ending, &said_no_screen(false), Choice::Again).await?,
                answer => return answer,
            }
        }
    }

    /// The passkey to back up. It's never a backup key that FileKey knows of, and after a first lock it has to open the file that was
    /// just encrypted.
    async fn use_main(self: &Rc<Self>, step: &Rc<Step>, only: Option<Passkey>, file: Option<&Path>) -> Result<(Vec<u8>, Arc<Identity>)> {
        loop {
            let wanted = only.clone().map_or_else(|| self.own_passkey(), Wanted::Only);
            let answer = self.touch(step, &main_screen(file), wanted).await?;
            if self.settings.get(|saved| saved.is_backup_key(&answer.credential_id)) {
                self.need(&step.ending, &main_is_backup_screen(), Choice::Again).await?;
                continue;
            }
            let main = Arc::new(Identity::from_prf(&answer.key, &self.namespace)?);
            let mut which = String::new();
            if let Some(file) = file {
                match opens_any(self.files, &[file.to_owned()], &main, &self.namespace, &step.ending).await {
                    Ok(true) => which = format!(", which opens {}", wording::display(file)),
                    Ok(false) => {
                        self.need(&step.ending, &main_wrong_screen(file), Choice::Again).await?;
                        continue;
                    }
                    // It was moved since, say. Then this goes as it does from the menu.
                    Err(e) if e.code == UNCHECKED => {}
                    Err(e) => return Err(e),
                }
            }
            self.note_own_passkey(&answer);
            self.settings.change(|saved| saved.passkey_ready = true);
            self.say(&format!("Set Up a Backup Key: backing up passkey code {}{which}.", main.fingerprint().code()));
            return Ok((answer.credential_id, main));
        }
    }

    /// A backup key: a new passkey, saved wherever the person picks, or one that's there already. It gives none if the new one can't be
    /// used, and they want to try again.
    async fn get_spare(self: &Rc<Self>, step: &Rc<Step>, main_id: &[u8], leftover: &mut Leftover) -> Result<Option<(Spare, Answer)>> {
        let usual = usual_name(Local::now());
        self.backup.start_name(&usual);
        match self.backup.ask(&name_screen()).await {
            Choice::Ok => {}
            Choice::Existing => {
                step.check()?;
                leftover.say();
                let answer = self.touch(step, &existing_screen(), Wanted::Any { first: None }).await?;
                let passkey = Passkey { id: answer.credential_id.clone(), via: answer.via };
                return Ok(Some((Spare { passkey, adopted: true }, answer)));
            }
            _ => {
                step.check()?;
                return Err(cancelled());
            }
        }
        step.check()?;
        let name = Some(self.backup.name()).filter(|name| !name.is_empty()).unwrap_or(usual);
        let made = self.save_spare(step, &name, leftover).await?;
        self.say(&format!("Set Up a Backup Key: saved “{name}”, via {}.", place_of(made.via)));
        // It's remembered from now on, so that it's never taken for the passkey to back up. That goes for one that was saved just as this
        // was stopped, too.
        if made.credential_id != main_id {
            self.settings.change(|saved| saved.add_backup_key(&made.credential_id));
        }
        step.check()?;
        if !made.prf {
            self.say(&format!("Set Up a Backup Key: “{name}” was saved but doesn't work with FileKey. You can delete it."));
            self.need(&step.ending, &no_key_screen(&name), Choice::Again).await?;
            return Ok(None);
        }
        let passkey = Passkey { id: made.credential_id, via: made.via };
        let answer = match made.key {
            Some(key) => Answer { credential_id: passkey.id.clone(), key, name: None, via: passkey.via },
            None => self.use_spare(step, &passkey).await?,
        };
        Ok(Some((Spare { passkey, adopted: false }, answer)))
    }

    async fn save_spare(self: &Rc<Self>, step: &Rc<Step>, name: &str, leftover: &mut Leftover) -> Result<Created> {
        loop {
            leftover.set(name);
            self.backup.show(&save_screen(name));
            match self.save_passkey(step, name, true).await {
                Err(e) if step.is_no(&e) => {
                    leftover.settle();
                    self.need(&step.ending, &said_no_screen(true), Choice::Again).await?;
                }
                made => return made,
            }
        }
    }

    async fn use_spare(self: &Rc<Self>, step: &Rc<Step>, passkey: &Passkey) -> Result<Answer> {
        self.need(&step.ending, &spare_ask_screen(), Choice::Ok).await?;
        self.touch(step, &spare_screen(), Wanted::Only(passkey.clone())).await
    }
}

/// Writes the recovery file, on a thread of its own that keeps the folder and the file open from one step to the next, and lets go of both
/// once this is let go. A slow disk holds up nothing else then. The file has no name until it's given one, so it vanishes if it never is.
struct Writer(mpsc::Sender<Task>);

enum Task {
    Write { main: Arc<Identity>, backup: Arc<Identity>, done: oneshot::Sender<Result<()>> },
    Check { main: Arc<Identity>, backup: Arc<Identity>, done: oneshot::Sender<Result<()>> },
    Name { stop: CancelFlag, done: oneshot::Sender<Result<PathBuf>> },
}

fn broke<T>(_: T) -> Error {
    Error::new("broke", "something went wrong in FileKey")
}

impl Writer {
    async fn open(files: &'static Files, namespace: Namespace, folder: PathBuf) -> Result<Self> {
        let (tasks, todo) = mpsc::channel();
        let (opened, is_open) = oneshot::channel();
        let work = move || match files.recovery_folder(&folder) {
            Ok(folder) => {
                let _ = opened.send(Ok(()));
                follow(&folder, &[namespace], &todo);
            }
            Err(e) => {
                let _ = opened.send(Err(e));
            }
        };
        thread::Builder::new().name("filekey-recovery-file".into()).spawn(work).map_err(broke)?;
        is_open.await.map_err(broke)??;
        Ok(Self(tasks))
    }

    async fn write(&self, main: &Arc<Identity>, backup: &Arc<Identity>) -> Result<()> {
        self.run(|done| Task::Write { main: main.clone(), backup: backup.clone(), done }).await
    }

    async fn check(&self, main: &Arc<Identity>, backup: &Arc<Identity>) -> Result<()> {
        self.run(|done| Task::Check { main: main.clone(), backup: backup.clone(), done }).await
    }

    async fn name(&self, stop: &CancelFlag) -> Result<PathBuf> {
        self.run(|done| Task::Name { stop: stop.clone(), done }).await
    }

    async fn run<T>(&self, task: impl FnOnce(oneshot::Sender<Result<T>>) -> Task) -> Result<T> {
        let (done, result) = oneshot::channel();
        self.0.send(task(done)).map_err(broke)?;
        result.await.map_err(broke)?
    }
}

fn follow(folder: &RecoveryFolder, namespaces: &[Namespace], todo: &mpsc::Receiver<Task>) {
    let mut file: Option<StagedRecoveryFile> = None;
    for task in todo {
        match task {
            Task::Write { main, backup, done } => {
                file = None; // the one before goes first
                let _ = done.send(folder.stage(&main, &backup).map(|staged| file = Some(staged)));
            }
            Task::Check { main, backup, done } => {
                let _ = done.send(file.as_ref().ok_or(()).map_err(broke).and_then(|file| file.check(&backup, &main, namespaces)));
            }
            Task::Name { stop, done } => {
                let _ = done.send(file.as_mut().ok_or(()).map_err(broke).and_then(|file| file.publish(&stop)));
            }
        }
    }
}

// The screens

const TITLE: &str = "Set Up a Backup Key";

/// The name that a backup key gets. It tells it from the person's own passkey in a list, and one from another.
fn usual_name(now: DateTime<Local>) -> String {
    clean_name(&format!("FileKey Backup · {}", now.format("%b %-d, %Y %-I:%M %p")))
}

fn screen(state: &'static str, headline: &str, detail: impl Into<String>, buttons: Vec<Button<Choice>>) -> Screen {
    Screen { state, title: TITLE.into(), headline: headline.into(), detail: detail.into(), buttons, ..Screen::default() }
}

/// The window says what the prompt is for, and there's nothing to press in it.
fn waiting(state: &'static str, headline: &str, detail: impl Into<String>) -> Screen {
    Screen { waiting: true, ..screen(state, headline, detail, Vec::new()) }
}

fn cancel() -> Button<Choice> {
    Button::cancel(Choice::Cancel)
}

fn go_on() -> Vec<Button<Choice>> {
    vec![cancel(), Button::preferred("Continue", Choice::Ok)]
}

fn try_again() -> Vec<Button<Choice>> {
    vec![cancel(), Button::preferred("Try Again", Choice::Again)]
}

/// The two things that it makes. The words are Rockwell's, for the Mac app.
pub fn intro_screen() -> Screen {
    let row = |symbol, title: &str, text: &str| Row { symbol, title: title.into(), text: text.into() };
    Screen {
        centered: true,
        rows: vec![
            row(
                Symbol::Key,
                "Backup key",
                "A second passkey. Save it somewhere other than your main one, like another password manager or security key.",
            ),
            row(
                Symbol::Document,
                "Encrypted recovery file",
                "Save a copy of this file somewhere you can always access. It contains your recovery code, encrypted with your backup key.",
            ),
        ],
        ..screen("intro", "Set up a backup", "If you lose your passkey, these two get you back in.", go_on())
    }
}

fn folder_screen() -> Screen {
    waiting("choose-folder", "Choose where to save the recovery file", "You can copy it somewhere else after.")
}

fn folder_refused_screen(error: &Error) -> Screen {
    let buttons = vec![cancel(), Button::preferred("Choose Another Folder…", Choice::Again)];
    if error.code == "recovery_folder" {
        let detail = "FileKey can't save the recovery file on that disk. Save it on this computer, then copy it to the drive.";
        return screen("folder-refused", "Choose a folder on this computer", detail, buttons);
    }
    screen("folder-refused", "Choose another folder", wording::error_sentence(error), buttons)
}

fn main_ask_screen(first_lock: bool) -> Screen {
    let which = if first_lock { "Use the passkey you just encrypted with." } else { "Use the passkey you encrypt your files with." };
    screen("main-ask", "First, your passkey", format!("{which} It's the one you're backing up."), go_on())
}

fn main_screen(file: Option<&Path>) -> Screen {
    let what = file.map_or("your files".into(), wording::display);
    let encrypted = if file.is_some() { "encrypted" } else { "encrypt" };
    waiting("main", "Use your passkey", format!("Use the passkey you {encrypted} {what} with."))
}

fn main_is_backup_screen() -> Screen {
    screen("main-is-backup", "That's a backup key", "Use the passkey you encrypt your files with.", try_again())
}

fn main_wrong_screen(file: &Path) -> Screen {
    let headline = format!("That passkey doesn't open {}", wording::display(file));
    screen("main-wrong", &headline, "Try again with the passkey you encrypted it with.", try_again())
}

fn name_screen() -> Screen {
    let detail = "It's a new passkey. Name it, then save it somewhere other than your main passkey, like another password manager or a \
                  security key.";
    let buttons = vec![
        Button::new("Use Existing Passkey", Choice::Existing, Role::Leading),
        cancel(),
        Button::preferred("Create Backup Key", Choice::Ok),
    ];
    Screen { shows_name: true, ..screen("name", "Next, create your backup key", detail, buttons) }
}

fn save_screen(name: &str) -> Screen {
    waiting("save", "Save your backup key", format!("Save “{name}” in the passkey window."))
}

fn no_key_screen(name: &str) -> Screen {
    let detail =
        format!("“{name}” was saved, but it doesn't work with FileKey. Try again and save it somewhere else. You can delete that one.");
    screen("no-key", "That passkey can't be a backup key", detail, try_again())
}

fn existing_screen() -> Screen {
    waiting("existing", "Use your backup key", "Use it in the passkey window. It can't be your main passkey.")
}

fn spare_ask_screen() -> Screen {
    screen("spare-ask", "Now use your backup key", "Use it in the passkey window.", go_on())
}

fn spare_screen() -> Screen {
    waiting("spare", "Now use your backup key", "Use it in the passkey window.")
}

fn other_passkey_screen() -> Screen {
    screen("other-passkey", "That was a different passkey", "Use the same backup key as a moment ago.", try_again())
}

fn same_screen() -> Screen {
    let detail = "Your backup key has to be a different passkey. Try again with another one.";
    screen("same", "That's the same passkey", detail, try_again())
}

/// The same passkey gave another key.
fn inconsistent_screen() -> Screen {
    let detail = "It also answered differently than a moment ago. Try again with another one.";
    screen("inconsistent", "That's the same passkey", detail, try_again())
}

fn check_ask_screen() -> Screen {
    screen("check-ask", "Last, check your backup key", "Use your backup key once more, so FileKey knows it works.", go_on())
}

fn check_screen() -> Screen {
    waiting("check", "Use your backup key once more", "FileKey checks it opens the recovery file before saving it.")
}

fn answered_differently_screen() -> Screen {
    let detail = "It gave a different answer the second time, so FileKey didn't save the recovery file. Try again.";
    screen("answered-differently", "Your backup key answered differently", detail, try_again())
}

fn saving_screen() -> Screen {
    waiting("saving", "Saving the recovery file", "FileKey is saving it in the folder you chose.")
}

fn save_failed_screen(error: &Error) -> Screen {
    screen("save-failed", "Couldn't save the recovery file", wording::error_sentence(error), try_again())
}

fn said_no_screen(saving: bool) -> Screen {
    let headline = if saving { "Your backup key wasn't saved" } else { "No passkey was used" };
    screen("said-no", headline, "Try again when you're ready.", try_again())
}

fn done_screen(name: &str) -> Screen {
    let detail = format!("Keep a copy of “{name}” somewhere off this computer, like your email.");
    let buttons = vec![Button::new("Show in Folder", Choice::Show, Role::Leading), Button::preferred("Done", Choice::Done)];
    // It has a number when the folder had one already.
    let is_first = name == format!("{RECOVERY_FILE_NAME}.filekey");
    let note = if is_first { "" } else { "Keep your older recovery file too, as long as you have files from its passkey." };
    Screen { note: note.into(), ..screen("done", "Your backup key is set up", detail, buttons) }
}

fn failed_screen(line: &str) -> Screen {
    screen("failed", "Couldn't set up a backup key", line, vec![Button::preferred("OK", Choice::Done)])
}
