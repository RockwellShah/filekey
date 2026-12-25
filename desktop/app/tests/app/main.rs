//! FileKey from end to end: its own windows, pressed as a person would, with real files. Only the computer is a stand-in: its passkey
//! prompts, its choosers, its clipboard and its browser. The scenarios are those of the Mac app's `services.sh`.
//!
//! They run one after another on one event loop, as Slint has it. A name, or part of one, runs only those: `cargo test --test app name`.

mod backup;
mod desktop;
mod menu;
#[cfg(target_os = "linux")]
mod passkeys;
mod progress;
mod recovery;
mod requests;
mod setup;
mod stand;
mod stops;
mod wait;

use filekey_app::app::{App, Request, Route, Times};
use filekey_app::job::Mode;
use filekey_app::settings::{Saved, Settings};
use filekey_app::views::Panel;
use filekey_app::{system, tasks};
use filekey_core::files::{CancelFlag, Files, Job, Switches};
use filekey_core::format::Namespace;
use filekey_core::{Error, Result};
use i_slint_backend_testing::{AccessibleRole, ElementHandle, ElementQuery, ElementRoot};
use slint::platform::WindowEvent;
use slint::{ComponentHandle, SharedString};
use stand::{Key, Open, Stand};
use std::cell::RefCell;
use std::fs;
use std::future::{Future, poll_fn};
use std::panic::{AssertUnwindSafe, catch_unwind};
use std::path::{Path, PathBuf};
use std::pin::Pin;
use std::process::{Command, ExitCode, Stdio};
use std::rc::{Rc, Weak};
use std::sync::{Arc, Condvar, Mutex};
use std::task::Poll;
use std::time::{Duration, Instant};
use tempfile::TempDir;
use wait::until;

type Scenario = Pin<Box<dyn Future<Output = ()>>>;

macro_rules! scenarios {
    ($($file:ident $(if $on:literal)? { $($name:ident,)* })*) => {
        const SCENARIOS: &[&[(&str, fn() -> Scenario)]] = &[$(
            $(#[cfg(target_os = $on)])?
            &[$((concat!(stringify!($file), "::", stringify!($name)), || Box::pin($file::$name())),)*],
        )*];
    };
}

scenarios! {
    desktop if "linux" {
        files_are_chosen_in_the_desktops_own_window,
        a_chooser_closes_once_its_let_go,
        a_desktop_without_a_chooser_says_what_to_install,
        the_computer_stays_awake_for_as_long_as_its_told,
        sleep_waits_until_whats_being_written_is_gone,
        a_screen_lock_is_told_of_once,
        a_screensaver_stops_filekey_only_if_it_locks,
        another_copy_hands_over_what_it_was_started_for,
        quit_leaves_nothing_behind,
        the_icon_waits_for_a_place_to_be,
        a_file_is_shown_in_its_folder,
        an_address_opens_with_what_the_person_uses,
        it_opens_at_login_by_an_entry_of_its_own,
        a_screen_reader_is_noticed,
        nothing_that_helped_with_the_bus_stays,
        what_a_large_folder_took_goes_back,
    }
    desktop if "windows" {
        files_are_chosen_in_windows_own_window,
        a_chooser_closes_once_its_let_go,
        the_computer_stays_awake_for_as_long_as_its_told,
        sleep_waits_until_whats_being_written_is_gone,
        a_screen_lock_is_told_of_once,
        another_copy_hands_over_what_it_was_started_for,
        files_that_are_opened_together_are_one_errand,
        a_copy_thats_quitting_leaves_the_rest_to_the_next,
        signing_out_quits,
        a_file_is_shown_in_its_folder,
        an_address_opens_with_what_the_person_uses,
        it_opens_at_login_unless_windows_says_not_to,
        a_screen_reader_is_noticed,
        windows_open_in_the_middle_of_the_screen,
    }
    passkeys if "linux" {
        a_security_keys_pin_is_asked_for,
        a_keys_last_tries_are_counted,
        one_of_a_keys_passkeys_is_picked,
        a_no_closes_the_passkey_window,
        a_phone_and_a_security_key_are_asked_at_once,
        a_key_that_cant_be_used_says_why,
        a_new_passkey_is_saved_on_a_security_key,
        one_thats_saved_just_as_its_stopped_counts,
        only_what_the_person_does_gives_them_more_time,
    }
    requests {
        a_lock_and_an_unlock_each_ask_for_the_passkey,
        saying_no_writes_nothing_and_shows_nothing,
        a_passkey_that_gives_no_key_is_reported,
        what_happened_behind_a_prompt_is_logged_if_it_came_to_nothing,
        a_prompt_with_no_answer_closes_when_its_time_is_up,
        requests_take_turns,
        a_stop_ends_every_request_that_waits,
        a_later_request_that_checks_faster_waits_its_turn,
        a_stop_ends_the_checks_too,
        four_files_are_named_by_three,
        a_file_thats_locked_already_is_refused_before_the_passkey,
        what_can_be_locked_of_a_selection_is,
        nothing_chosen_asks_nothing,
        what_isnt_for_filekey_is_refused_with_its_reason,
        a_file_that_fails_doesnt_stop_the_rest,
        a_no_leaves_what_was_refused_in_the_report,
        a_long_report_is_cut_short,
        whats_refused_is_shown_all_at_once,
        an_answer_that_comes_too_late_goes_nowhere,
        the_security_key_passkey_used_last_is_offered_first,
        return_and_escape_press_the_buttons,
    }
    progress {
        slow_work_shows_how_far_it_has_got,
        each_request_has_a_row,
        a_row_says_which_of_the_files_its_on,
        a_folder_comes_back_as_it_was,
        a_folder_that_cant_be_unpacked_comes_back_as_its_zip,
        a_stop_ends_work_at_its_next_piece,
        a_stop_while_a_folder_is_unpacked_removes_it,
        a_window_thats_closed_stays_closed,
        the_window_waits_for_the_next_request,
    }
    setup {
        the_first_lock_opens_the_setup_window,
        a_new_passkey_is_saved_and_then_locks,
        its_recovery_code_is_one_press_away,
        a_no_comes_back_to_the_first_screen,
        a_passkey_that_doesnt_work_isnt_used,
        a_save_that_fails_says_why,
        an_existing_passkey_locks_and_the_window_goes,
        only_prompts_have_a_time_limit,
        saving_has_none_where_its_window_cant_be_closed,
        such_a_save_can_be_stopped_from_the_menu,
        a_new_passkey_that_isnt_used_leaves_the_file,
        a_first_lock_of_which_only_some_is_done,
        an_unlock_never_opens_the_setup_window,
        a_passkey_from_the_menu_locks_nothing,
        a_name_of_the_persons_own,
        a_box_cant_undo,
        the_usual_name_counts_what_was_saved,
        a_recovery_code_thats_open_goes_for_the_new_passkeys,
        a_recovery_code_thats_on_its_way_doesnt,
        create_passkey_waits_its_turn_once,
        a_screen_lock_closes_the_setup_window,
        a_setup_cut_short_says_what_losing_the_passkey_means,
        a_passkey_thats_saved_just_as_its_stopped_counts,
        one_that_doesnt_work_is_told_of_even_then,
        one_thats_saved_just_as_its_time_is_up_counts,
    }
    recovery {
        a_code_shows_behind_a_warning,
        a_copied_code_leaves_the_clipboard,
        a_copied_code_leaves_what_was_copied_since,
        a_copied_code_is_followed_until_its_gone,
        a_copy_that_fails_halfway_leaves_nothing,
        what_was_erased_never_comes_back,
        saying_no_shows_nothing,
        a_typed_code_decrypts,
        a_code_only_some_files_need,
        a_code_is_tried_as_its_typed,
        a_trial_thats_overtaken_changes_nothing,
        a_file_that_cant_be_read_is_told_from_a_wrong_code,
        cancelling_the_code_writes_nothing,
        one_code_is_typed_at_a_time,
        a_stop_leaves_a_code_that_shows,
        a_screen_lock_takes_the_codes_away,
        a_screen_lock_keeps_a_code_from_showing,
        no_code_is_ever_logged,
    }
    backup {
        a_backup_key_and_its_recovery_file,
        a_phones_backup_key_gives_its_key_later,
        a_second_recovery_file_leaves_the_first,
        a_recovery_file_opens_to_its_code,
        a_screen_lock_keeps_a_recovery_files_code_from_showing,
        a_recovery_files_code_decrypts,
        a_recovery_files_window_ends_what_it_started,
        a_backup_key_decrypts,
        a_passkey_that_opens_nothing_is_no_backup_key,
        a_file_thats_gone_is_no_fault_of_the_keys,
        the_same_passkey_is_no_backup_key,
        a_new_passkey_that_answers_as_the_main_one_is_refused,
        only_the_passkey_that_locked_the_file_is_backed_up,
        a_locked_file_thats_gone_doesnt_hold_up_the_backup,
        a_passkey_thats_backed_up_is_set_up,
        a_backup_key_is_never_backed_up,
        a_backup_key_has_to_answer_the_same_twice,
        another_passkey_doesnt_pass_the_check,
        an_existing_passkey_can_be_the_backup_key,
        a_no_at_the_save_asks_again,
        a_backup_key_that_doesnt_work_is_refused,
        a_folder_that_wont_do_is_refused_first,
        a_file_that_cant_be_saved_can_be_tried_again,
        a_disk_that_fails_isnt_blamed_on_the_backup_key,
        a_stop_closes_it_and_saves_nothing,
        a_stop_before_its_window_opens_leaves_that_closed,
        a_stop_just_as_its_saved_says_so,
        a_screen_lock_and_sleep_say_that_they_ended_it,
        a_backup_key_thats_saved_just_as_its_stopped_is_remembered,
        closing_it_ends_it,
        its_window_comes_forward,
    }
    menu {
        whats_chosen_is_decrypted,
        files_and_folders_are_chosen_apart,
        requests_go_on_while_a_chooser_is_open,
        one_chooser_at_a_time,
        a_chooser_that_cant_open_is_reported,
        the_log_keeps_what_happened,
        a_check_for_updates_can_be_cancelled,
        a_check_for_updates_says_what_it_found,
        a_copy_from_a_store_is_updated_there,
        links_go_to_the_browser_and_the_mail_app,
        it_opens_at_login_unless_told_not_to,
        a_login_item_that_cant_be_changed_is_explained,
        the_first_launch_welcomes_once,
        a_first_launch_with_something_to_do_does_that,
        opening_filekey_again_shows_what_waits,
        an_idle_filekey_never_wakes_up,
        the_main_window_has_everything_that_the_menu_has,
    }
    stops {
        a_screen_lock_clears_what_named_files,
        a_screen_lock_leaves_word_of_what_failed,
        sleep_stops_work_and_says_so,
        sleep_and_a_screen_lock_stop_what_waits_for_the_person,
        work_goes_on_when_the_screen_locks,
        sleep_and_then_a_screen_lock_keep_the_note,
        a_stop_too_late_to_stop_a_file_says_so,
        a_stop_lets_the_computer_sleep,
        stopped_work_that_ends_after_a_screen_lock_names_nothing,
        quitting_waits_for_what_was_written_to_go,
        quitting_doesnt_wait_forever,
        quitting_waits_for_a_security_key_to_hear_of_it,
        quitting_waits_until_a_code_is_off_the_clipboard,
        a_launch_removes_what_a_crash_left,
        a_launch_without_its_folder_says_so,
        nothing_names_files_between_launches,
    }
}

fn main() -> ExitCode {
    let wanted: Vec<String> = std::env::args().skip(1).filter(|word| !word.starts_with('-')).collect();
    if let [CRASH, folder] = wanted.iter().map(String::as_str).collect::<Vec<_>>()[..] {
        crash_in(Path::new(folder));
    }
    system::keep_memory_low();
    #[cfg(target_os = "linux")]
    let _bare = desktop::Bare::new();
    i_slint_backend_testing::init_integration_test_with_system_time();
    let failed = Rc::new(RefCell::new(Vec::new()));
    let fails = failed.clone();
    let run = async move {
        for (name, scenario) in SCENARIOS.concat() {
            if !wanted.is_empty() && !wanted.iter().any(|part| name.contains(part)) {
                continue;
            }
            let started = Instant::now();
            let passed = passes(Box::pin(async move {
                scenario().await;
                until("its FileKey to quit", || LAST.with_borrow(|folder| folder.strong_count() == 0)).await;
            }))
            .await;
            println!("{} {name} ({:.2}s)", if passed { "PASS" } else { "FAIL" }, started.elapsed().as_secs_f64());
            if !passed {
                fails.borrow_mut().push(name);
            }
        }
        slint::quit_event_loop().unwrap();
    };
    slint::spawn_local(run).unwrap();
    slint::run_event_loop_until_quit().unwrap();
    let failed = failed.borrow();
    if !failed.is_empty() {
        println!("\n{} failed:\n  {}", failed.len(), failed.join("\n  "));
        return ExitCode::FAILURE;
    }
    ExitCode::SUCCESS
}

/// Run a scenario to its end, or to the first thing in it that isn't so.
async fn passes(mut scenario: Scenario) -> bool {
    poll_fn(|context| match catch_unwind(AssertUnwindSafe(|| scenario.as_mut().poll(context))) {
        Ok(Poll::Pending) => Poll::Pending,
        Ok(Poll::Ready(())) => Poll::Ready(true),
        Err(_) => Poll::Ready(false),
    })
    .await
}

/// FileKey, on a computer and in a folder of its own.
pub struct Test {
    pub app: Rc<App>,
    pub computer: Rc<Stand>,
    pub gate: Arc<Gate>,
    folder: Rc<TempDir>,
}

thread_local! {
    /// The folder of the scenario that ended last, for as long as its FileKey takes to quit.
    static LAST: RefCell<Weak<TempDir>> = RefCell::default();
}

/// How a scenario's FileKey differs from the usual one.
pub struct Setup {
    pub saved: Saved,
    pub times: Times,
    pub switches: Switches,
}

impl Default for Setup {
    /// One that was used here before.
    fn default() -> Self {
        let long = Duration::from_secs(60);
        let mut saved = Saved::default();
        (saved.passkey_ready, saved.passkey_number, saved.welcomed, saved.open_at_login_set) = (true, 1, true, true);
        Self {
            saved,
            times: Times {
                prompt: long,
                quick_work: long,
                tick: Duration::from_millis(5),
                linger: Duration::from_millis(20),
                clipboard: long,
                again: Duration::from_millis(20),
                quit: long,
                let_go: long,
            },
            switches: Switches::default(),
        }
    }
}

impl Setup {
    /// One that was never used here.
    pub fn new() -> Self {
        let mut setup = Self::default();
        (setup.saved.passkey_ready, setup.saved.passkey_number) = (false, 0);
        setup
    }

    pub fn start(self) -> Test {
        let folder = Rc::new(tempfile::tempdir().unwrap());
        for name in ["files", "settings", "ledger"] {
            fs::create_dir(folder.path().join(name)).unwrap();
        }
        let gate = Arc::new(Gate::default());
        let passes = gate.clone();
        let checkpoint = move |moment: &str, _: &Path| passes.pass(moment);
        let switches = Switches { checkpoint: Some(Box::new(checkpoint)), ..self.switches };
        let files = Box::leak(Box::new(Files::with_switches(Some(folder.path().join("ledger")), switches)));
        let settings = Settings::load(Some(&folder.path().join("settings")));
        settings.change(|saved| *saved = self.saved);
        let computer = Rc::new(Stand::default());
        let app = App::new(computer.clone(), files, settings, self.times);
        Test { app, computer, gate, folder }
    }
}

const CRASH: &str = "crash-in";

/// Another FileKey, which is gone while it takes a folder's files out. A single file would go with it.
fn crash_in(folder: &Path) -> ! {
    let crash = |moment: &str, _: &Path| if moment == "unpack" { std::process::abort() } else { Ok(()) };
    let switches = Switches { checkpoint: Some(Box::new(crash)), ..Switches::default() };
    let files = Files::with_switches(Some(folder.join("ledger")), switches);
    let (identity, locked) = (stand::key(1).identity(), folder.join("files/photos.zip.filekey"));
    let mut job = Job { cancel: &CancelFlag::new(), progress: &mut |_| {} };
    let _ = files.decrypt(&locked, &[Namespace::filekey_app()], &mut |_| Ok(&identity), &mut job);
    unreachable!("it goes before it's done")
}

impl Drop for Test {
    /// FileKey quits wherever the scenario left it, and only then its folder goes, since it may have something in there open.
    fn drop(&mut self) {
        self.gate.open();
        LAST.set(Rc::downgrade(&self.folder));
        let (app, folder) = (self.app.clone(), self.folder.clone());
        tasks::start(async move {
            app.quit();
            while app.menus().working {
                tasks::sleep(Duration::from_millis(1)).await;
            }
            drop(folder);
        });
    }
}

impl Test {
    fn new() -> Self {
        Setup::default().start()
    }

    pub fn path(&self, name: &str) -> PathBuf {
        self.folder.path().join("files").join(name)
    }

    pub fn file(&self, name: &str, text: &str) -> PathBuf {
        let path = self.path(name);
        fs::create_dir_all(path.parent().unwrap()).unwrap();
        fs::write(&path, text).unwrap();
        path
    }

    /// `name`.filekey, which only `key` opens.
    pub fn locked(&self, name: &str, text: &str, key: &Key) -> PathBuf {
        let path = self.file(name, text);
        let locked = lock(&path, key);
        fs::remove_file(path).unwrap();
        locked
    }

    /// What's in the folder that everything here is in.
    pub fn listing(&self) -> Vec<String> {
        let mut names: Vec<_> = fs::read_dir(self.path("")).unwrap().map(|item| item.unwrap().file_name().into_string().unwrap()).collect();
        names.sort();
        names
    }

    /// A FileKey that's gone in the middle of unlocking `photos.zip.filekey`.
    pub fn crash(&self) {
        self.file("photos/one.jpg", "Hello");
        lock(&self.path("photos"), &stand::key(1));
        fs::remove_dir_all(self.path("photos")).unwrap();
        let crash = Command::new(std::env::current_exe().unwrap()).arg(CRASH).arg(self.folder.path()).stderr(Stdio::null()).status();
        assert!(!crash.unwrap().success());
    }

    /// Nothing is written down as being worked in, so nothing would be left if FileKey went now.
    pub fn leaves_nothing(&self) -> bool {
        fs::read_dir(self.folder.path().join("ledger")).unwrap().next().is_none()
    }

    /// The folder that its settings are in.
    pub fn settings(&self) -> PathBuf {
        self.folder.path().join("settings")
    }

    pub fn saved(&self) -> Saved {
        Settings::load(Some(&self.settings())).get(Clone::clone)
    }

    pub fn lock(&self, paths: &[&Path]) {
        self.request(Mode::Lock, Route::RightClick, paths);
    }

    pub fn unlock(&self, paths: &[&Path]) {
        self.request(Mode::Unlock, Route::Opened, paths);
    }

    pub fn request(&self, mode: Mode, route: Route, paths: &[&Path]) {
        self.app.request(Request { mode, route, paths: paths.iter().map(|path| path.to_path_buf()).collect() });
    }

    pub async fn prompt(&self) -> Rc<Open> {
        self.computer.prompt().await
    }

    /// The prompt that comes after this many others.
    pub async fn prompt_after(&self, others: usize) -> Rc<Open> {
        until("the next passkey prompt", || self.computer.prompts.get() == others + 1 && self.computer.asks()).await;
        self.prompt().await
    }

    /// Nothing is under way any more.
    pub async fn idle(&self) {
        until("everything to be done", || !self.app.menus().working && !self.app.is_waiting() && !self.computer.asks()).await;
    }

    /// The lines of the Logs window, without their times.
    pub fn log(&self) -> Vec<String> {
        let text = self.app.logs.text();
        text.lines().skip(3).map(|line| line.split_once("  ").map_or(line, |(_, line)| line).to_owned()).collect()
    }

    #[track_caller]
    pub fn logged(&self, wanted: &str) {
        let log = self.log();
        assert!(log.iter().any(|line| line.contains(wanted)), "the log has no {wanted:?}: {log:#?}");
    }

    /// The progress window's report: a line for each thing that didn't happen.
    pub fn report(&self) -> Vec<String> {
        let model = self.app.progress.window().get_report();
        slint::Model::iter(&model).map(String::from).collect()
    }

    pub fn rows(&self) -> Vec<String> {
        let model = self.app.progress.window().get_rows();
        slint::Model::iter(&model).map(|row| row.text.to_string()).collect()
    }

    /// The report has just this, and it's in the log too. OK puts it away.
    pub async fn report_is(&self, wanted: &[&str]) {
        until("the report", || self.app.progress.is_open()).await;
        self.idle().await;
        assert_eq!(self.report(), wanted);
        wanted.iter().for_each(|line| self.logged(line));
        has_buttons(self.app.progress.window(), &["OK"]);
        press(self.app.progress.window(), "OK");
        assert!(!self.app.progress.is_open() && self.report().is_empty());
    }
}

/// Lock a file or a folder with `key`, with no FileKey around.
pub fn lock(path: &Path, key: &Key) -> PathBuf {
    Files::default().lock(path, &key.identity(), &mut Job { cancel: &CancelFlag::new(), progress: &mut |_| {} }).unwrap()
}

/// A panel's screen, once it shows.
pub async fn shows(panel: &Panel, state: &str) {
    let what = format!("the {state} screen");
    until(&what, || panel.state() == state).await;
}

#[track_caller]
pub fn says(window: &impl ElementRoot, wanted: &str) {
    let texts = texts(window);
    assert!(texts.iter().any(|text| text.contains(wanted)), "no {wanted:?} in {texts:#?}");
}

/// Holds up FileKey's work at one of its moments, until it's opened, or has it fail there.
#[derive(Default)]
pub struct Gate {
    /// Where, and how many have come there.
    now: Mutex<(Option<&'static str>, usize)>,
    changed: Condvar,
    fails: Mutex<Option<&'static str>>,
    /// Every moment that there was.
    all: Mutex<Vec<String>>,
}

impl Gate {
    /// Work stops at `moment` from now on, and goes on from any other that it was held at.
    pub fn close(&self, moment: &'static str) {
        *self.now.lock().unwrap() = (Some(moment), 0);
        self.changed.notify_all();
    }

    pub fn fail(&self, moment: &'static str) {
        *self.fails.lock().unwrap() = Some(moment);
    }

    pub fn open(&self) {
        *self.fails.lock().unwrap() = None;
        self.now.lock().unwrap().0 = None;
        self.changed.notify_all();
    }

    pub async fn is_reached(&self) {
        until("the work to get there", || self.now.lock().unwrap().1 > 0).await;
    }

    /// How many times `moment` has come.
    pub fn times(&self, moment: &str) -> usize {
        self.all.lock().unwrap().iter().filter(|other| *other == moment).count()
    }

    fn pass(&self, moment: &str) -> Result<()> {
        self.all.lock().unwrap().push(moment.to_owned());
        if *self.fails.lock().unwrap() == Some(moment) {
            return Err(Error::new("write_failed", "the disk is full"));
        }
        let mut now = self.now.lock().unwrap();
        if now.0 == Some(moment) {
            now.1 += 1;
            while now.0 == Some(moment) {
                now = self.changed.wait(now).unwrap();
            }
        }
        Ok(())
    }
}

// Windows, as someone who can't see them has them read out

/// What a window says, from top to bottom, without its buttons.
pub fn texts(window: &impl ElementRoot) -> Vec<String> {
    let texts = ElementQuery::from_root(window).match_accessible_role(AccessibleRole::Text).find_all();
    texts.iter().filter_map(ElementHandle::accessible_label).map(String::from).filter(|text| !text.is_empty()).collect()
}

fn find_buttons(window: &impl ElementRoot) -> Vec<ElementHandle> {
    ElementQuery::from_root(window).match_accessible_role(AccessibleRole::Button).find_all()
}

/// A window's buttons that can be pressed.
pub fn buttons(window: &impl ElementRoot) -> Vec<String> {
    let enabled = find_buttons(window).into_iter().filter(|button| button.accessible_enabled() != Some(false));
    enabled.filter_map(|button| button.accessible_label()).map(String::from).collect()
}

/// Whether these are the buttons that can be pressed. Windows has them in another order.
#[track_caller]
pub fn has_buttons(window: &impl ElementRoot, wanted: &[&str]) {
    let (mut buttons, mut wanted) = (buttons(window), wanted.to_vec());
    buttons.sort();
    wanted.sort_unstable();
    assert_eq!(buttons, wanted, "under {:?}", texts(window));
}

/// Press a window's close button.
pub fn close(window: &impl ComponentHandle) {
    window.window().dispatch_event(WindowEvent::CloseRequested);
}

/// Press a key in a window.
pub fn key_press(window: &impl ComponentHandle, key: impl Into<SharedString>) {
    let text = key.into();
    window.window().dispatch_event(WindowEvent::KeyPressed { text: text.clone() });
    window.window().dispatch_event(WindowEvent::KeyReleased { text });
}

/// The same with the Ctrl key down.
pub fn control(window: &impl ComponentHandle, key: impl Into<SharedString>) {
    let control = SharedString::from(slint::platform::Key::Control);
    window.window().dispatch_event(WindowEvent::KeyPressed { text: control.clone() });
    key_press(window, key);
    window.window().dispatch_event(WindowEvent::KeyReleased { text: control });
}

/// Type `abc` into the box that has the keyboard, erase it, and try all that a box can do to get it back. `text` is what's in the box.
pub fn cant_undo(window: &impl ComponentHandle, text: impl Fn() -> SharedString) {
    let erase = || {
        control(window, "a");
        key_press(window, slint::platform::Key::Backspace);
        assert_eq!(text(), "");
    };
    "abc".chars().for_each(|letter| key_press(window, letter));
    assert_eq!(text(), "abc");
    erase();
    // Undo, and then what Redo can't stand.
    control(window, "z");
    erase();
    for keys in ["y", "Y", "z", "Z"] {
        control(window, keys);
        assert_eq!(text(), "");
    }
    key_press(window, "d");
    assert_eq!(text(), "d");
    erase();
}

/// Type into the box that's read out as `label`, in place of what's in it.
#[track_caller]
pub fn type_into(window: &impl ElementRoot, label: &str, text: &str) {
    let found = ElementHandle::find_by_accessible_label(window, label).next();
    found.unwrap_or_else(|| panic!("no {label:?} in {:?}", texts(window))).set_accessible_value(text);
}

#[track_caller]
pub fn press(window: &impl ElementRoot, title: &str) {
    let found = find_buttons(window).into_iter().find(|button| button.accessible_label().is_some_and(|label| label == title));
    let Some(button) = found.filter(|button| button.accessible_enabled() != Some(false)) else {
        panic!("{title:?} can't be pressed, of {:?} under {:?}", buttons(window), texts(window));
    };
    // A window is as large as the element that hears its keys, but these windows here keep the size that they start with.
    let keys = ElementQuery::from_root(window).match_predicate(|element| element.id().is_some_and(|id| id.ends_with("::keys")));
    let whole = keys.find_first().unwrap_or_else(|| window.root_element());
    let (from, room, at, size) = (whole.absolute_position(), whole.size(), button.absolute_position(), button.size());
    let is_whole =
        at.x >= from.x && at.y >= from.y && at.x + size.width <= from.x + room.width && at.y + size.height <= from.y + room.height;
    assert!(is_whole, "{title:?} is cut off: {size:?} at {at:?} in {room:?} at {from:?}");
    button.invoke_accessible_default_action();
}
