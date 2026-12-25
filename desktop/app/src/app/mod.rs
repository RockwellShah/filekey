//! What FileKey does. It follows the Mac app's controller (`mac/Sources/App/AppController.swift`), and says what that says.
//!
//! All of it runs on the event loop, where each thing under way is a future of its own. What takes long, or could, has a thread.

mod backup;
mod key;
mod line;
mod recovery;
mod requests;
mod setup;
mod updates;

pub use requests::{Request, Route};

use crate::computer::Computer;
use crate::ending::Ending;
use crate::errand::Errand;
use crate::job::Mode;
use crate::settings::Settings;
use crate::tasks;
use crate::ui::{Menus, Pick};
use crate::views::{Home, Logs, Panel, Progress, RecoveryCode, RecoveryEntry, Told, Updates};
use crate::wording::{self, StopReason, Stopped};
use filekey_core::files::{Files, Sweep};
use filekey_core::format::Namespace;
use key::{Asking, Holder};
use line::Line;
use recovery::Recovered;
use requests::{Job, State};
use setup::NEW_PASSKEY_NOTE;
use slint::{Timer, TimerMode};
use std::cell::{Cell, RefCell};
use std::rc::{Rc, Weak};
use std::time::{Duration, Instant};

/// How long things may take. The tests are in more of a hurry.
#[derive(Clone, Copy, Debug)]
pub struct Times {
    /// A passkey prompt with no answer.
    pub prompt: Duration,
    /// Work that shows no window at all: the prompt goes, the file appears, and that's all.
    pub quick_work: Duration,
    /// Between one look at how far the work has got and the next.
    pub tick: Duration,
    /// The progress window stays this long with nothing in it, for a request right behind the last one.
    pub linger: Duration,
    /// A recovery code on the clipboard.
    pub clipboard: Duration,
    /// Between one try to take it off and the next, while another program holds the clipboard.
    pub again: Duration,
    /// Quitting waits this long for work to remove what it was writing. The next launch removes anything that's left.
    pub quit: Duration,
    /// ...and this long for a passkey prompt to be gone.
    pub let_go: Duration,
}

impl Default for Times {
    fn default() -> Self {
        Self {
            prompt: Duration::from_secs(60),
            quick_work: Duration::from_secs(1),
            tick: Duration::from_millis(250),
            linger: Duration::from_millis(300),
            clipboard: Duration::from_secs(30),
            again: Duration::from_secs(1),
            quit: Duration::from_secs(5),
            let_go: Duration::from_millis(500),
        }
    }
}

/// A line of the progress window's report: something that didn't happen.
struct Reported {
    text: String,
    at_lock: AtLock,
}

/// What a screen lock leaves of a line in the report, which names no file from then on.
enum AtLock {
    /// Nothing.
    Goes,
    /// All of it, since it names none.
    Stays,
    /// These words in its place.
    Becomes(String),
    /// These, for as long as its request is at work. How the rest of that goes may need no word, so nothing else would say that this file
    /// is one that didn't make it.
    BecomesAtWork(Weak<Job>, String),
}

impl Reported {
    fn after_lock(self) -> Option<Self> {
        let text = match self.at_lock {
            AtLock::Goes => return None,
            AtLock::Stays => self.text,
            AtLock::Becomes(words) => words,
            AtLock::BecomesAtWork(job, words) => job.upgrade().filter(|job| job.is_at_work()).map(|_| words)?,
        };
        Some(Self { text, at_lock: AtLock::Stays })
    }
}

pub struct App {
    computer: Rc<dyn Computer>,
    files: &'static Files,
    settings: Settings,
    times: Times,
    namespace: Namespace,

    /// Everything that the menu has.
    pub home: Rc<Home>,
    pub logs: Rc<Logs>,
    /// How far slow work has got, and what didn't happen.
    pub progress: Rc<Progress>,
    /// The first lock here, and Create Passkey….
    pub setup: Rc<Panel>,
    /// Set Up a Backup Key….
    pub backup: Rc<Panel>,
    pub welcome: Rc<Panel>,
    pub recovery_code: Rc<RecoveryCode>,
    pub recovery_entry: Rc<RecoveryEntry>,
    pub updates: Rc<Updates>,

    /// Everything that a stop ends.
    under_way: RefCell<Vec<Weak<Ending>>>,
    jobs: RefCell<Vec<Rc<Job>>>,
    line: Rc<Line>,
    /// What the passkey is being asked for, if it is.
    asking: RefCell<Option<Asking>>,
    /// That prompt has no time limit.
    prompt_stays: Cell<bool>,
    report: RefCell<Vec<Reported>>,
    last_stop: Cell<StopReason>,
    /// How many times the screen has locked. Each time clears every file's name that FileKey has shown, so what was begun before that
    /// ends without saying one.
    screen_locks: Cell<u32>,
    quitting: Cell<bool>,

    /// Whose the setup window is: every setup has a number, and it's nobody's (0) once it closes. So what an earlier one left behind
    /// never puts its screen over a later one's.
    setup_owner: Cell<u32>,
    setups: Cell<u32>,
    menu_setup: Cell<bool>,
    backup_under_way: Cell<bool>,

    showing_code: Cell<bool>,
    /// The passkey whose recovery code is on its way, if it's a certain one's, and the one whose code is up.
    code_wanted_for: RefCell<Option<Vec<u8>>>,
    code_shown_for: RefCell<Option<Vec<u8>>>,
    recovered: RefCell<Option<Recovered>>,
    entering_code: Cell<bool>,
    /// What a copied recovery code looks like, to tell it from what's copied after it.
    copied_code: Cell<Option<[u8; 32]>>,
    uncopier: Timer,

    /// The chooser that's open, or about to be.
    chooser: RefCell<Option<Rc<Ending>>>,
    choosers: Rc<Line>,
    update_check: RefCell<Option<Rc<Ending>>>,
    download_page: RefCell<String>,

    ticker: Timer,
    closer: Timer,
    changed: Told<()>,
    quit: Told<()>,
}

impl App {
    pub fn new(computer: Rc<dyn Computer>, files: &'static Files, settings: Settings, times: Times) -> Rc<Self> {
        let app = Rc::new(Self {
            computer,
            files,
            settings,
            times,
            namespace: Namespace::filekey_app(),
            home: Home::new(),
            logs: Logs::new(),
            progress: Progress::new(),
            setup: Panel::new(),
            backup: Panel::new(),
            welcome: Panel::new(),
            recovery_code: RecoveryCode::new(),
            recovery_entry: RecoveryEntry::new(files),
            updates: Updates::new(),
            under_way: RefCell::default(),
            jobs: RefCell::default(),
            line: Rc::default(),
            asking: RefCell::default(),
            prompt_stays: Cell::new(false),
            report: RefCell::default(),
            last_stop: Cell::new(StopReason::Stop),
            screen_locks: Cell::new(0),
            quitting: Cell::new(false),
            setup_owner: Cell::new(0),
            setups: Cell::new(0),
            menu_setup: Cell::new(false),
            backup_under_way: Cell::new(false),
            showing_code: Cell::new(false),
            code_wanted_for: RefCell::default(),
            code_shown_for: RefCell::default(),
            recovered: RefCell::default(),
            entering_code: Cell::new(false),
            copied_code: Cell::new(None),
            uncopier: Timer::default(),
            chooser: RefCell::default(),
            choosers: Rc::default(),
            update_check: RefCell::default(),
            download_page: RefCell::default(),
            ticker: Timer::default(),
            closer: Timer::default(),
            changed: Told::default(),
            quit: Told::default(),
        });
        app.listen();
        app
    }

    /// Have the windows tell of what's pressed in them.
    fn listen(self: &Rc<Self>) {
        fn tell<T>(app: &Rc<App>, act: impl Fn(&Rc<App>, T) + 'static) -> impl Fn(T) + 'static {
            let app = Rc::downgrade(app);
            move |what| {
                if let Some(app) = app.upgrade() {
                    act(&app, what);
                }
            }
        }
        self.home.on_picked(tell(self, Self::pick));
        self.progress.on_stopped(tell(self, |app, ()| app.stop_all(StopReason::Stop)));
        self.progress.on_dismissed(tell(self, |app, how| app.report_seen(how)));
        self.setup.on_closed(tell(self, |app, _| app.setup_owner.set(0)));
        self.recovery_code.on_closed(tell(self, |app, how| app.recovery_code_closed(how)));
        self.recovery_code.on_pressed(tell(self, Self::pressed_with_code));
        self.updates.on_pressed(tell(self, Self::pressed_for_update));
        self.logs.on_copied(tell(self, |app, text: String| {
            app.computer.copy(&text, false);
        }));
    }

    /// Told whenever the menu, or the icon that it hangs from, may have changed.
    pub fn on_changed(&self, tell: impl Fn(()) + 'static) {
        self.changed.set(tell);
    }

    /// Told once everything has stopped, and FileKey can go.
    pub fn on_quit(&self, tell: impl Fn(()) + 'static) {
        self.quit.set(tell);
    }

    /// FileKey starts, for this. `can_write` is whether it can keep its records.
    pub fn launch(self: &Rc<Self>, errand: Errand, can_write: bool) {
        self.say("FileKey started");
        if !can_write {
            self.say("FileKey can't write to its own folder, so it can't encrypt or decrypt files.");
        }
        self.open_at_login_by_default();
        self.refresh();
        match errand {
            Errand::Open if !self.settings.get(|saved| saved.welcomed) => self.show_welcome(),
            errand => self.take(errand),
        }
        // On a thread of its own: a disk that's gone quiet may hold it up. Work can start meanwhile, which it leaves alone.
        let (app, files) = (self.clone(), self.files);
        tasks::start(async move {
            if let Ok(sweep) = tasks::background(move || Ok(files.sweep())).await {
                app.swept(&sweep);
            }
        });
    }

    fn swept(&self, sweep: &Sweep) {
        let folders = |n: usize| format!("{n} leftover temporary {}", if n == 1 { "item" } else { "items" });
        if sweep.removed > 0 {
            self.say(&format!("Removed {}.", folders(sweep.removed)));
        }
        if sweep.kept > 0 {
            let left = folders(sweep.kept);
            self.say(&format!("Couldn't remove {left}. A disk may be disconnected. FileKey will try again next time it opens."));
        }
    }

    /// What FileKey, or another copy of it, was started for.
    pub fn take(self: &Rc<Self>, errand: Errand) {
        match errand {
            Errand::Open => self.show(),
            Errand::Login => {}
            Errand::Request(request) => self.request(request),
            Errand::Quit => self.quit(),
        }
    }

    /// The person opened FileKey, or clicked its icon: what's waiting for them comes forward, or else FileKey's main window.
    pub fn show(self: &Rc<Self>) {
        if self.is_waiting() {
            self.show_what_waits();
        } else if self.setup.is_open() {
            self.setup.bring_forward();
        } else if self.backup.is_open() {
            self.backup.bring_forward();
        } else if !self.is_progress_idle() {
            self.present_progress();
        } else if self.entering_code.get() {
            self.recovery_entry.bring_forward();
        } else if self.welcome.is_open() {
            self.welcome.bring_forward();
        } else {
            self.home.show();
        }
    }

    pub fn is_quitting(&self) -> bool {
        self.quitting.get()
    }

    /// Stop everything, and give what was writing a moment to remove that.
    pub fn quit(self: &Rc<Self>) {
        if self.quitting.replace(true) {
            return;
        }
        self.changed.tell(());
        self.home.close();
        self.recovery_code.close("quit");
        self.welcome.close("quit");
        self.clear_copied_code();
        self.stop_all(StopReason::Quit);
        let app = self.clone();
        tasks::start(async move {
            app.settle().await;
            app.quit.tell(());
        });
    }

    /// Wait until work that was stopped has removed what it was writing, and a recovery code is off the clipboard, or until that has taken
    /// too long. A security key gets a moment to hear that nothing's asked of it any more.
    pub async fn settle(self: &Rc<Self>) {
        let stopped = Instant::now();
        let is_working = || self.jobs.borrow().iter().any(|job| job.state.get() == State::Working);
        let is_asking = || self.line.is_busy() || self.computer.is_asking();
        loop {
            self.clear_copied_code();
            let is_busy = is_working() || self.copied_code.get().is_some();
            let waits = is_busy && stopped.elapsed() < self.times.quit || is_asking() && stopped.elapsed() < self.times.let_go;
            if !waits {
                return;
            }
            tasks::sleep(Duration::from_millis(20)).await;
        }
    }

    // The menu

    pub fn menus(&self) -> Menus {
        let asking = self.asking.borrow();
        let prompt = asking.as_ref().map(|asking| match asking.holder.get() {
            Holder::Prompt => "Show Passkey Prompt",
            Holder::Setup => "Show Passkey Setup",
            Holder::Backup => "Show Backup Key Setup",
        });
        Menus {
            prompt: prompt.unwrap_or_default().into(),
            enters_code: self.entering_code.get(),
            // Stop is the way out of two more things: setting up a backup key, which can wait for a slow disk with nothing to press, and a
            // passkey prompt without a time limit.
            working: !self.jobs.borrow().is_empty() || self.backup_under_way.get() || self.prompt_stays.get(),
            shows_progress: prompt.is_none() && self.is_progress_busy(),
            opens_at_login: self.computer.opens_at_login(),
        }
    }

    /// The passkey is being asked for, which the icon shows.
    pub fn is_waiting(&self) -> bool {
        self.asking.borrow().is_some()
    }

    pub fn icon_label(&self) -> &'static str {
        wording::icon_label(self.is_waiting(), !self.jobs.borrow().is_empty())
    }

    pub fn pick(self: &Rc<Self>, pick: Pick) {
        if self.quitting.get() {
            return;
        }
        match pick {
            Pick::Prompt | Pick::Progress => self.show_what_waits(),
            Pick::EnterCode => self.recovery_entry.bring_forward(),
            Pick::Stop => self.stop_all(StopReason::Stop),
            Pick::EncryptFiles => self.choose_to_lock(false),
            Pick::EncryptFolder => self.choose_to_lock(true),
            Pick::DecryptFiles => self.choose_to_unlock(),
            Pick::CreatePasskey => self.create_passkey(),
            Pick::Logs => self.logs.show(),
            Pick::SetUpBackupKey => self.set_up_backup_key(None),
            Pick::ShowRecoveryCode => self.show_recovery_code(None),
            Pick::DecryptWithCode => self.choose_for_code(),
            Pick::DecryptWithBackupKey => self.choose_for_backup_key(),
            Pick::Website => self.open_website(),
            Pick::Updates => self.check_for_updates(),
            Pick::Contact => self.contact_us(),
            Pick::OpenAtLogin => self.toggle_open_at_login(),
            Pick::Quit => self.quit(),
        }
    }

    /// Bring forward what the person is asked for, or else how the work is going. It may all be done since the menu opened.
    fn show_what_waits(self: &Rc<Self>) {
        let holder = self.asking.borrow().as_ref().map(|asking| asking.holder.get());
        match holder {
            // A prompt goes over the window that it came from.
            Some(Holder::Setup) => self.setup.bring_forward(),
            Some(Holder::Backup) => self.backup.bring_forward(),
            _ => {}
        }
        if holder.is_some() {
            self.computer.show_prompt();
        } else if !self.is_progress_idle() {
            self.present_progress();
        }
    }

    // Stopping

    /// Something new that a stop ends.
    fn begin(&self) -> Rc<Ending> {
        let ending = Rc::new(Ending::default());
        let mut all = self.under_way.borrow_mut();
        all.retain(|ending| ending.strong_count() > 0);
        all.push(Rc::downgrade(&ending));
        ending
    }

    /// The computer goes to sleep, or its screen locks. Sleep stops everything, as Stop does. A screen lock stops what still needs the
    /// person: work that has its key goes on, since a big job is mostly left alone, and so is a screen that locks. It also clears what
    /// FileKey has shown, since that names files: the Logs window, and the report but for what each line leaves.
    pub fn system_stopped(self: &Rc<Self>, reason: StopReason) {
        // A recovery code on the screen or the clipboard goes first, as one on an unattended computer would.
        let how = if reason == StopReason::Screen { "screen" } else { "sleep" };
        self.recovery_code.close(how);
        self.clear_copied_code();
        if reason == StopReason::Screen {
            self.screen_locks.set(self.screen_locks.get() + 1);
            self.jobs.borrow().iter().for_each(|job| job.nameless.set(true));
            self.logs.clear();
            let left: Vec<_> = self.report.take().into_iter().filter_map(Reported::after_lock).collect();
            left.iter().for_each(|line| self.say(&line.text));
            *self.report.borrow_mut() = left;
            self.show_report();
        }
        self.stop_all(reason);
        // The rows lose their names now, and not at the next look.
        self.refresh_progress();
        self.close_progress_if_done();
    }

    /// Stop everything: close the passkey prompt, drop the requests that wait for theirs, and stop work at its next piece, whose
    /// result goes. Only a screen lock leaves work going. There's no key to forget, since each request's own goes when its work ends.
    /// The computer may go to sleep from now on, however long a disk that hangs holds up the work.
    fn stop_all(self: &Rc<Self>, reason: StopReason) {
        self.last_stop.set(reason);
        let mut stopped = Stopped::default();
        let mut going_on = Vec::new();
        for job in self.jobs.borrow().iter().filter(|job| !job.ending.is_ended()) {
            if job.is_at_work() && reason == StopReason::Screen {
                going_on.push(job.ending.clone());
                continue;
            }
            job.awake.take();
            match job.state.get() {
                // One that's still checking its files is in progress too, as far as anyone can tell.
                State::Checking | State::Working => stopped.in_progress += 1,
                State::WaitingForKey if job.takes_code => stopped.waiting_for_code += 1,
                State::WaitingForKey => stopped.waiting += 1,
            }
        }
        for ending in self.under_way.take().iter().filter_map(Weak::upgrade) {
            if going_on.iter().any(|other| Rc::ptr_eq(other, &ending)) {
                self.under_way.borrow_mut().push(Rc::downgrade(&ending));
            } else {
                ending.end(wording::stopped());
            }
        }
        self.recovery_entry.cancel(wording::stopped(), "stop");
        if let Some(line) = stopped.line(reason) {
            self.say_stopped(line);
        }
        if reason.is_systems() && self.shows_new_passkey() {
            self.report(NEW_PASSKEY_NOTE.into(), AtLock::Stays);
        }
        // What they show names files. They go once everything's said, so that FileKey stays in front with it.
        self.setup.close("stop");
        self.backup.close("stop");
    }

    /// Say what a stop stopped. Whoever pressed Stop knows, so only the system's own stops are reported: those can come with FileKey
    /// out of sight.
    fn say_stopped(self: &Rc<Self>, line: String) {
        if self.last_stop.get().is_systems() {
            self.report(line, AtLock::Stays);
        } else {
            self.say(&line);
        }
    }

    // What FileKey says

    fn say(&self, line: &str) {
        self.logs.log(line);
    }

    /// Something didn't happen: say so in the Logs window, and in the progress window's report, which comes forward with it. While a
    /// passkey prompt is up, that waits until it's done.
    fn report(self: &Rc<Self>, line: String, at_lock: AtLock) {
        self.add_to_report(line, at_lock);
        self.show_report();
        self.show_waiting_report();
    }

    /// `show_report` comes after it, once for however many lines there are.
    fn add_to_report(&self, line: String, at_lock: AtLock) {
        self.say(&line);
        self.report.borrow_mut().push(Reported { text: line, at_lock });
    }

    fn show_report(&self) {
        self.progress.show_report(self.report.borrow().iter().map(|line| line.text.as_str()));
        self.refresh();
    }

    /// The report comes forward, unless a passkey prompt is up, which goes first.
    fn show_waiting_report(self: &Rc<Self>) {
        if !self.line.is_busy() && !self.report.borrow().is_empty() {
            self.present_progress();
        }
    }

    /// The person pressed OK, or closed the progress window: what it reported has been seen.
    fn report_seen(self: &Rc<Self>, how: &'static str) {
        self.report.borrow_mut().clear();
        self.show_report();
        if how == "close" {
            // Closed while work goes on, it stays closed for the requests that there are now, however long they take. Show Progress
            // brings it back.
            self.jobs.borrow().iter().for_each(|job| job.shown.set(true));
        } else if self.is_progress_idle() {
            self.closer.stop();
            self.progress.put_away();
        }
    }

    // The progress window

    /// A request that the progress window speaks for is under way: any but one that waits for its recovery code, which has a window of
    /// its own.
    fn is_progress_busy(&self) -> bool {
        self.jobs.borrow().iter().any(|job| !job.is_waiting_for_code())
    }

    /// There's nothing for the progress window to show.
    fn is_progress_idle(&self) -> bool {
        self.asking.borrow().is_none() && !self.is_progress_busy() && self.report.borrow().is_empty()
    }

    fn present_progress(self: &Rc<Self>) {
        self.closer.stop();
        self.progress.present();
        self.close_progress_if_done();
    }

    /// The progress window closes by itself a moment after nothing's left in it.
    fn close_progress_if_done(self: &Rc<Self>) {
        if !self.is_progress_idle() || !self.progress.is_open() || self.closer.running() {
            return;
        }
        let app = Rc::downgrade(self);
        self.closer.start(TimerMode::SingleShot, self.times.linger, move || {
            if let Some(app) = app.upgrade().filter(|app| app.is_progress_idle()) {
                app.progress.put_away();
            }
        });
    }

    /// What can be pressed, in the progress window and the menu, goes by what's under way.
    fn refresh(&self) {
        let busy = self.is_progress_busy() || self.is_waiting();
        self.progress.set_buttons(busy, !busy && !self.report.borrow().is_empty());
        self.home.set_menus(self.menus());
        self.changed.tell(());
    }

    /// Keep the progress window's rows current for as long as there's work.
    fn follow_work(self: &Rc<Self>) {
        if !self.ticker.running() {
            let app = Rc::downgrade(self);
            self.ticker.start(TimerMode::Repeated, self.times.tick, move || {
                if let Some(app) = app.upgrade() {
                    app.refresh_progress();
                }
            });
        }
        self.refresh_progress();
    }

    /// Show how far each request at work has got, the oldest first, whether the window is up or not. Work that isn't quick brings it
    /// up, once for each request, so that it stays closed if the person closes it; and not while a passkey prompt is up.
    fn refresh_progress(self: &Rc<Self>) {
        let mut working: Vec<_> = self.jobs.borrow().iter().filter(|job| job.state.get() == State::Working).cloned().collect();
        working.sort_by_key(|job| job.working_since.get());
        let row = |job: &Rc<Job>| match job.nameless.get() {
            // It's stopping, which a slow disk can hold up, and there's no more to say of it.
            true if job.ending.is_ended() => ("Stopping…".to_owned(), None),
            nameless => wording::progress_row(&job.tracker.shown(), job.mode, !nameless),
        };
        self.progress.show_rows(&working.iter().map(row).collect::<Vec<_>>());
        if working.is_empty() {
            self.ticker.stop();
        }
        let is_slow = |job: &&Rc<Job>| job.working_since.get().is_some_and(|since| since.elapsed() >= self.times.quick_work);
        let due: Vec<_> = working.iter().filter(is_slow).filter(|job| !job.shown.get()).collect();
        if !due.is_empty() && (self.progress.is_open() || !self.line.is_busy()) {
            due.iter().for_each(|job| job.shown.set(true));
            if !self.progress.is_open() {
                self.present_progress();
            }
        }
    }
}

/// "encrypt" or "decrypt", and "Encrypted" or "Decrypted".
fn verb(mode: Mode) -> &'static str {
    if mode == Mode::Lock { "encrypt" } else { "decrypt" }
}

fn done(mode: Mode) -> &'static str {
    if mode == Mode::Lock { "Encrypted" } else { "Decrypted" }
}
