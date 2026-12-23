//! What Windows does for FileKey: its file chooser, its messages, and its settings. It's Windows' own here, and no stand-in.

use super::{Chosen, Stops};
use crate::wait::{a_moment, until};
use filekey_app::app::{Request, Route};
use filekey_app::computer::{Choosing, Computer};
use filekey_app::errand::Errand;
use filekey_app::job::Mode;
use filekey_app::system::{self, Desktop, OnlyCopy, claim};
use filekey_app::tasks::{self, within};
use filekey_app::wording::StopReason;
use std::ffi::{OsStr, OsString, c_void};
use std::os::windows::ffi::{OsStrExt, OsStringExt};
use std::path::{Path, PathBuf};
use std::process::Command;
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::Duration;
use std::{env, fs, thread};
use windows::Win32::Foundation::{HWND, LPARAM, RECT, WPARAM};
use windows::Win32::UI::WindowsAndMessaging::*;
use windows::core::{BOOL, PCWSTR, w};
use windows_registry::{CURRENT_USER, Type};

/// The one copy, with what it was started for taken.
async fn this_copy() -> OnlyCopy {
    // The one before it closes its window once it gets to it.
    until("the last copy's window to go", || hidden_window().is_none()).await;
    let mut copy = claim(&Errand::Open).expect("no other copy");
    assert_eq!(copy.next().await, Some(Errand::Open));
    copy
}

/// Start another copy, on a thread of its own. It gives whether that runs, and didn't hand its errand over.
async fn runs(errand: Errand) -> bool {
    tasks::background(move || Ok(claim(&errand).is_some())).await.unwrap()
}

fn opened(paths: &[&str]) -> Errand {
    Errand::Request(Request { mode: Mode::Unlock, route: Route::Opened, paths: paths.iter().map(PathBuf::from).collect() })
}

fn find(class: PCWSTR, title: PCWSTR) -> Option<HWND> {
    // SAFETY: Both are strings of the test's own.
    unsafe { FindWindowW(class, title) }.ok()
}

fn hidden_window() -> Option<HWND> {
    find(w!("app.filekey.FileKey"), PCWSTR::null())
}

/// Tell the hidden window something, as Windows would.
fn tell(message: u32, what: u32) {
    // SAFETY: What it's told has nothing more to it.
    unsafe { PostMessageW(hidden_window(), message, WPARAM(what as usize), LPARAM(0)) }.unwrap();
}

unsafe extern "system" fn note(window: HWND, all: LPARAM) -> BOOL {
    // SAFETY: It's a list of whoever asks for the windows, and nobody else has it meanwhile.
    unsafe { &mut *(all.0 as *mut Vec<HWND>) }.push(window);
    true.into()
}

fn top_windows() -> Vec<HWND> {
    let mut all: Vec<HWND> = Vec::new();
    // SAFETY: The list is there until the call returns.
    let _ = unsafe { EnumWindows(Some(note), LPARAM(&raw mut all as isize)) };
    all
}

fn class_of(window: HWND) -> String {
    let mut name = [0; 64];
    // SAFETY: It writes no more than there's room for.
    let len = unsafe { GetClassNameW(window, &mut name) } as usize;
    String::from_utf16_lossy(&name[..len])
}

fn place_of(window: HWND) -> RECT {
    let mut place = RECT::default();
    // SAFETY: It writes where it's told to, which is there.
    let _ = unsafe { GetWindowRect(window, &mut place) };
    place
}

/// The windows in `window` that show, from the top down.
fn children(window: HWND) -> Vec<HWND> {
    let mut all: Vec<HWND> = Vec::new();
    // SAFETY: As above.
    unsafe {
        let _ = EnumChildWindows(Some(window), Some(note), LPARAM(&raw mut all as isize));
        all.retain(|child| IsWindowVisible(*child).as_bool());
    }
    all.sort_by_key(|child| place_of(*child).top);
    all
}

// Choosing files

/// Windows' file chooser, once it's up.
struct Dialog(HWND);

impl Dialog {
    async fn new() -> Self {
        let find = || find(w!("#32770"), w!("Choose files")).map(Self).filter(|dialog| dialog.names().is_some());
        until("Windows' chooser", || find().is_some()).await;
        a_moment().await;
        find().unwrap()
    }

    /// The box for names is below the ones for a search and for the folder.
    fn names(&self) -> Option<HWND> {
        children(self.0).into_iter().rfind(|child| class_of(*child) == "Edit")
    }

    fn is_open(&self) -> bool {
        // SAFETY: It only looks.
        unsafe { IsWindow(Some(self.0)) }.as_bool()
    }

    fn press(&self, button: MESSAGEBOX_RESULT) {
        // SAFETY: As pressing it does.
        unsafe {
            let its = GetDlgItem(Some(self.0), button.0).unwrap_or_default();
            PostMessageW(Some(self.0), WM_COMMAND, WPARAM(button.0 as usize), LPARAM(its.0 as isize)).unwrap();
        }
    }

    /// Type names, and press the button that takes them. A folder that's typed is one to look into first, and pressing the button
    /// again takes it.
    async fn take(&self, names: &str) {
        let text: Vec<u16> = names.encode_utf16().chain([0]).collect();
        // SAFETY: The text is there until the box has it.
        unsafe { SendMessageW(self.names().unwrap(), WM_SETTEXT, None, Some(LPARAM(text.as_ptr() as isize))) };
        for _ in 0..5 {
            self.press(IDOK);
            if within(Duration::from_secs(2), until("the chooser to close", || !self.is_open())).await.is_some() {
                return;
            }
        }
        let what: Vec<_> = children(self.0).into_iter().map(|child| (class_of(child), text_of(child), place_of(child).top)).collect();
        panic!("it doesn't take {names}: {what:#?}");
    }
}

fn text_of(window: HWND) -> String {
    let mut text = [0_u16; 128];
    // SAFETY: It writes no more than it's told that there's room for.
    let len = unsafe { SendMessageW(window, WM_GETTEXT, Some(WPARAM(text.len())), Some(LPARAM(text.as_mut_ptr() as isize))) };
    String::from_utf16_lossy(&text[..len.0 as usize])
}

/// A folder with something to choose, by the name that Windows gives it.
fn folder() -> (tempfile::TempDir, PathBuf) {
    let folder = tempfile::tempdir().unwrap();
    for name in ["Übung 100%.txt", "b", "a.txt.filekey"] {
        fs::write(folder.path().join(name), "").unwrap();
    }
    for name in ["one", "two"] {
        fs::create_dir(folder.path().join(name)).unwrap();
    }
    let path = fs::canonicalize(folder.path()).unwrap();
    (folder, path.to_str().unwrap().trim_start_matches(r"\\?\").into())
}

pub async fn files_are_chosen_in_windows_own_window() {
    let (copy, (_folder, path)) = (this_copy().await, folder());
    let desktop = Desktop::new(&copy);
    for (what, names, chosen) in [
        (Choosing::Files, r#""Übung 100%.txt" "b""#, &["Übung 100%.txt", "b"][..]),
        (Choosing::LockedFiles, "a.txt.filekey", &["a.txt.filekey"]),
        (Choosing::LockedFile, "a.txt.filekey", &["a.txt.filekey"]),
        (Choosing::Folders, "two", &["two"]),
        (Choosing::Folder, "one", &["one"]),
    ] {
        let chooser = Chosen::new(&desktop, what, Some(&path));
        let dialog = Dialog::new().await;
        let place = place_of(dialog.0);
        assert_ne!((place.left, place.top), (0, 0), "it's in the corner");
        dialog.take(names).await;
        let mut paths = chooser.paths().await.unwrap();
        paths.sort_by_key(|path| chosen.iter().position(|name| path.ends_with(name)));
        assert_eq!(paths, chosen.iter().map(|name| path.join(name)).collect::<Vec<_>>(), "{what:?}");
        // The person changes their mind.
        let chooser = Chosen::new(&desktop, what, Some(&path));
        Dialog::new().await.press(IDCANCEL);
        assert!(chooser.paths().await.unwrap().is_empty(), "{what:?}");
    }
}

pub async fn a_chooser_closes_once_its_let_go() {
    let copy = this_copy().await;
    let desktop = Desktop::new(&copy);
    let chosen = Chosen::new(&desktop, Choosing::Files, None);
    let dialog = Dialog::new().await;
    a_moment().await;
    assert!(dialog.is_open());
    chosen.let_go();
    until("the chooser to close", || !dialog.is_open()).await;
    // Even one that hasn't come up yet.
    Chosen::new(&desktop, Choosing::Files, None).let_go();
    tasks::sleep(Duration::from_millis(500)).await;
    until("the chooser to close", || find(w!("#32770"), w!("Choose files")).is_none()).await;
}

// Not going to sleep

/// What keeps this computer awake, as Windows tells its administrators.
fn requests() -> Option<String> {
    let told = Command::new("powercfg").arg("/requests").output().ok().filter(|told| told.status.success())?;
    Some(String::from_utf8_lossy(&told.stdout).into_owned())
}

pub async fn the_computer_stays_awake_for_as_long_as_its_told() {
    let copy = this_copy().await;
    let desktop = Desktop::new(&copy);
    let awake = desktop.keep_awake("FileKey is encrypting");
    match requests() {
        Some(told) => assert!(told.contains("FileKey is encrypting"), "{told}"),
        None => println!("     (only an administrator can check this)"),
    }
    drop(awake);
    assert!(!requests().unwrap_or_default().contains("FileKey is encrypting"));
}

// Sleep and screen locks

pub async fn sleep_waits_until_whats_being_written_is_gone() {
    let copy = this_copy().await;
    let stops = Stops::watch(&Desktop::new(&copy));
    stops.has_none().await;
    let went_on = Arc::new(AtomicBool::new(false));
    let (window, goes_on) = (hidden_window().unwrap().0 as isize, went_on.clone());
    thread::spawn(move || {
        // SAFETY: What it's told has nothing more to it.
        unsafe { SendMessageW(HWND(window as *mut c_void), WM_POWERBROADCAST, Some(WPARAM(PBT_APMSUSPEND as usize)), None) };
        goes_on.store(true, Ordering::Relaxed);
    });
    assert_eq!(stops.next().await, StopReason::Sleep);
    a_moment().await;
    assert!(!went_on.load(Ordering::Relaxed), "sleep has to wait until the stop is done");
    stops.over.take().unwrap().send(()).unwrap();
    until("sleep to go on", || went_on.load(Ordering::Relaxed)).await;
}

pub async fn a_screen_lock_is_told_of_once() {
    let copy = this_copy().await;
    let stops = Stops::watch(&Desktop::new(&copy));
    tell(WM_WTSSESSION_CHANGE, WTS_SESSION_UNLOCK);
    stops.has_none().await;
    // Switching to another person's account is both of these.
    tell(WM_WTSSESSION_CHANGE, WTS_SESSION_LOCK);
    tell(WM_WTSSESSION_CHANGE, WTS_CONSOLE_DISCONNECT);
    assert_eq!(stops.next().await, StopReason::Screen);
    stops.has_none().await;
    // The next one is another, however soon it comes.
    tell(WM_WTSSESSION_CHANGE, WTS_SESSION_UNLOCK);
    tell(WM_WTSSESSION_CHANGE, WTS_SESSION_LOCK);
    assert_eq!(stops.next().await, StopReason::Screen);
}

// One copy

pub async fn another_copy_hands_over_what_it_was_started_for() {
    let mut copy = this_copy().await;
    // Windows' names can have half a letter in them.
    let odd = [OsStr::new(r"C:\Users\me\").encode_wide().collect(), vec![0xD83D, 0x20, 0xDC]].concat();
    let paths = vec![PathBuf::from(OsString::from_wide(&odd)), r"\\server\share\b".into()];
    let request = Errand::Request(Request { mode: Mode::Lock, route: Route::RightClick, paths });
    for errand in [request, Errand::Open, Errand::Login] {
        assert!(!runs(errand.clone()).await, "{errand:?} is the first copy's");
        assert_eq!(copy.next().await, Some(errand));
    }
}

pub async fn files_that_are_opened_together_are_one_errand() {
    let mut copy = this_copy().await;
    for file in [r"C:\a.filekey", r"C:\b.filekey", r"C:\a.filekey", r"C:\c.filekey"] {
        assert!(!runs(opened(&[file])).await);
    }
    assert!(!runs(Errand::Open).await);
    assert!(!runs(opened(&[r"C:\d.filekey"])).await);
    assert_eq!(copy.next().await, Some(opened(&[r"C:\a.filekey", r"C:\b.filekey", r"C:\c.filekey"])));
    assert_eq!(copy.next().await, Some(Errand::Open));
    assert_eq!(copy.next().await, Some(opened(&[r"C:\d.filekey"])));
}

pub async fn a_copy_thats_quitting_leaves_the_rest_to_the_next() {
    let mut copy = this_copy().await;
    assert!(!runs(Errand::Quit).await);
    assert_eq!(copy.next().await, Some(Errand::Quit));
    let is_running = Arc::new(AtomicBool::new(false));
    let runs_now = is_running.clone();
    tasks::start(async move { runs_now.store(runs(Errand::Open).await, Ordering::Relaxed) });
    a_moment().await;
    assert!(!is_running.load(Ordering::Relaxed), "one at a time");
    copy.name().release();
    until("the next copy to run", || is_running.load(Ordering::Relaxed)).await;
}

pub async fn signing_out_quits() {
    let mut copy = this_copy().await;
    tell(WM_ENDSESSION, 1);
    assert_eq!(copy.next().await, Some(Errand::Quit));
}

// The rest

pub async fn a_file_is_shown_in_its_folder() {
    let (copy, (_folder, path)) = (this_copy().await, folder());
    let name = path.file_name().unwrap().to_str().unwrap();
    let explorer = || top_windows().into_iter().find(|window| title(*window).contains(name));
    Desktop::new(&copy).show_in_folder(&path.join("one"));
    until("the folder's window", || explorer().is_some()).await;
    // SAFETY: It's the window that this test opened.
    unsafe { PostMessageW(explorer(), WM_CLOSE, WPARAM(0), LPARAM(0)) }.unwrap();
}

fn title(window: HWND) -> String {
    let mut title = [0; 512];
    // SAFETY: It writes no more than there's room for.
    let len = unsafe { GetWindowTextW(window, &mut title) } as usize;
    String::from_utf16_lossy(&title[..len])
}

pub async fn an_address_opens_with_what_the_person_uses() {
    let (copy, (_folder, path)) = (this_copy().await, folder());
    // An app of the person's own for such addresses.
    let (kind, note) = (r"Software\Classes\filekey-test", path.join("opened"));
    let key = CURRENT_USER.create(kind).unwrap();
    key.set_string("URL Protocol", "").unwrap();
    let command = format!(r#"cmd /c echo %1> "{}""#, note.display());
    key.create(r"shell\open\command").unwrap().set_string("", command).unwrap();
    let opened = Desktop::new(&copy).open("filekey-test:an-address").await;
    let said = || fs::read_to_string(&note).is_ok_and(|text| text.trim() == "filekey-test:an-address");
    until("the address to open", said).await;
    CURRENT_USER.remove_tree(kind).unwrap();
    assert!(opened);
}

pub async fn it_opens_at_login_unless_windows_says_not_to() {
    const ENTRIES: &str = r"Software\Microsoft\Windows\CurrentVersion\Run";
    const SWITCHES: &str = r"Software\Microsoft\Windows\CurrentVersion\Explorer\StartupApproved\Run";
    let copy = this_copy().await;
    let desktop = Desktop::new(&copy);
    desktop.set_open_at_login(false).unwrap();
    assert!(!desktop.opens_at_login());
    desktop.set_open_at_login(true).unwrap();
    assert!(desktop.opens_at_login());
    let entry = || CURRENT_USER.open(ENTRIES).unwrap().get_string("FileKey");
    assert_eq!(entry().unwrap(), format!(r#""{}" --at-login"#, env::current_exe().unwrap().display()));
    // Turned off in Windows' own settings, it stays in the list.
    let off = [3, 0, 0, 0, 0xA0, 0x12, 0x5C, 0x1B, 0x0E, 0x4D, 0xDB, 1];
    CURRENT_USER.create(SWITCHES).unwrap().set_bytes("FileKey", Type::Bytes, &off).unwrap();
    assert!(!desktop.opens_at_login());
    desktop.set_open_at_login(true).unwrap();
    assert!(desktop.opens_at_login());
    desktop.set_open_at_login(false).unwrap();
    assert!(!desktop.opens_at_login() && entry().is_err());
}

pub async fn a_screen_reader_is_noticed() {
    let set = |on: bool| {
        // SAFETY: It only changes that setting, for as long as the person is signed in.
        unsafe { SystemParametersInfoW(SPI_SETSCREENREADER, on.into(), None, SPIF_SENDCHANGE) }.unwrap();
    };
    let before = system::has_screen_reader();
    for on in [true, false] {
        set(on);
        assert_eq!(system::has_screen_reader(), on);
    }
    set(before);
}

pub async fn windows_open_in_the_middle_of_the_screen() {
    let place = system::middle_of_screen(200.0, 100.0).unwrap();
    let tallest = system::screen_height().unwrap();
    assert!(place.x > 0 && place.y > 0 && tallest > 100.0, "{place:?} {tallest}");
    // One that's too large starts where the screen does.
    let place = system::middle_of_screen(100_000.0, 100_000.0).unwrap();
    assert!(place.x <= 0 && place.y <= 0, "{place:?}");
    assert!(Path::new(&system::settings_folder().unwrap()).ends_with("FileKey"));
}
