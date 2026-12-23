//! What the menu does besides, the first launch, and opening at login.

use crate::stand::key;
use crate::wait::{a_moment, rest, until};
use crate::{Setup, Test, buttons, close, has_buttons, key_press, press, says, shows, texts};
use filekey_app::app::{Request, Route};
use filekey_app::computer::Choosing;
use filekey_app::errand::Errand;
use filekey_app::job::Mode;
use filekey_app::ui::Pick;
use filekey_app::updates::{BUILD, Failure, Found, Latest, PAGE, VERSION, WhatsNew, version_line};
use slint::platform::Key;
use std::fs;

pub async fn whats_chosen_is_decrypted() {
    let t = Test::new();
    let files = [t.locked("one.txt", "1", &key(1)), t.locked("two.txt", "2", &key(1))];
    t.app.pick(Pick::DecryptFiles);
    let chooser = t.computer.chooser().await;
    let words = (chooser.chooser.title, chooser.chooser.button, chooser.chooser.what);
    assert_eq!(words, ("Choose .filekey files to decrypt", "Decrypt", Choosing::LockedFiles));
    chooser.choose(&[&files[0], &files[1]]);
    t.prompt().await.answer(&key(1));
    t.idle().await;
    assert_eq!((t.listing().len(), t.computer.prompts.get()), (4, 1));
    t.logged("Menu: decrypt “one.txt.filekey”, “two.txt.filekey”");
}

pub async fn files_and_folders_are_chosen_apart() {
    let t = Test::new();
    t.app.pick(Pick::EncryptFiles);
    let chooser = t.computer.chooser().await;
    let words = (chooser.chooser.title, chooser.chooser.button, chooser.chooser.what);
    assert_eq!(words, ("Choose files to encrypt", "Encrypt", Choosing::Files));
    chooser.choose(&[&t.file("one.txt", "1")]);
    t.prompt().await.answer(&key(1));
    t.idle().await;
    t.app.pick(Pick::EncryptFolder);
    let chooser = t.computer.chooser().await;
    let words = (chooser.chooser.title, chooser.chooser.button, chooser.chooser.what);
    assert_eq!(words, ("Choose folders to encrypt", "Encrypt", Choosing::Folders));
    t.file("Folder/two.txt", "2");
    chooser.choose(&[&t.path("Folder")]);
    t.prompt_after(1).await.answer(&key(1));
    t.idle().await;
    assert_eq!(t.listing(), ["Folder", "Folder.zip.filekey", "one.txt", "one.txt.filekey"]);
    // Changing their mind asks for nothing.
    t.app.pick(Pick::EncryptFiles);
    t.computer.chooser().await.cancel();
    a_moment().await;
    assert!(!t.app.is_waiting() && !t.app.menus().working && t.computer.prompts.get() == 2);
}

pub async fn requests_go_on_while_a_chooser_is_open() {
    let t = Test::new();
    t.app.pick(Pick::EncryptFiles);
    let chooser = t.computer.chooser().await;
    t.lock(&[&t.file("one.txt", "1")]);
    t.prompt().await.answer(&key(1));
    t.idle().await;
    assert!(t.path("one.txt.filekey").exists() && t.computer.chooses());
    chooser.choose(&[&t.file("two.txt", "2")]);
    t.prompt_after(1).await.answer(&key(1));
    t.idle().await;
    assert!(t.path("two.txt.filekey").exists());
}

pub async fn one_chooser_at_a_time() {
    let t = Test::new();
    t.app.pick(Pick::EncryptFiles);
    let first = t.computer.chooser().await;
    t.app.pick(Pick::DecryptFiles);
    until("the other chooser", || t.computer.choosers.get() == 2 && t.computer.chooses()).await;
    first.choose(&[&t.file("one.txt", "1")]); // it's closed
    a_moment().await;
    assert!(t.computer.chooses() && !t.app.menus().working);
    assert_eq!(t.computer.chooser().await.chooser.button, "Decrypt");
}

pub async fn a_chooser_that_cant_open_is_reported() {
    let t = Test::new();
    t.app.pick(Pick::EncryptFiles);
    t.computer.chooser().await.fail();
    t.report_is(&["Couldn't open a window to choose files in. There's no file chooser on this desktop."]).await;
}

pub async fn the_log_keeps_what_happened() {
    let t = Test::new();
    t.app.launch(Errand::Open, true);
    assert!(!t.app.logs.is_open());
    t.app.pick(Pick::Logs);
    let window = t.app.logs.window();
    assert!(t.app.logs.is_open());
    let shown = texts(window);
    let day = chrono::Local::now().format("%A, %B %-d, %Y").to_string();
    assert_eq!((shown[0].as_str(), shown[1].as_str(), shown[3].as_str()), (version_line().as_str(), day.as_str(), "FileKey started"));
    says(window, "Not saved to disk. Cleared when the screen locks or FileKey quits.");
    has_buttons(window, &["Copy All", "Clear"]);
    press(window, "Copy All");
    let copied = t.computer.clipboard.borrow().clone().unwrap();
    assert!(copied.starts_with(&format!("{}\n\n{day}\n", version_line())) && copied.ends_with("  FileKey started\n"), "{copied}");
    assert!(!t.computer.clipboard_is_private.get());
    press(window, "Clear");
    assert!(texts(window).len() == 2 && t.log().is_empty());
    t.app.pick(Pick::EncryptFiles);
    t.computer.chooser().await.choose(&[&t.file("one.txt", "1")]);
    t.prompt().await.say_no();
    t.idle().await;
    // Under the day again.
    assert_eq!(texts(window)[1], day);
    close(window);
    assert!(!t.app.logs.is_open());
}

/// Choose Check for Updates…, and answer it.
async fn check(t: &Test, found: Found) {
    t.app.pick(Pick::Updates);
    until("the check", || t.computer.update_check.borrow().is_some()).await;
    let _ = t.computer.update_check.take().unwrap().send(found);
    until("what it found", || !t.app.updates.window().get_busy()).await;
}

pub async fn a_check_for_updates_can_be_cancelled() {
    let t = Test::new();
    let window = t.app.updates.window();
    for closes in [false, true] {
        t.app.pick(Pick::Updates);
        assert!(t.app.updates.is_open() && window.get_busy());
        assert_eq!(texts(window), ["Checking for updates…"]);
        has_buttons(window, &["Cancel"]);
        until("the check", || t.computer.update_check.borrow().is_some()).await;
        let found = t.computer.update_check.take().unwrap();
        // Again starts no other.
        t.app.pick(Pick::Updates);
        a_moment().await;
        assert!(t.computer.update_check.borrow().is_none());
        if closes {
            close(window)
        } else {
            press(window, "Cancel")
        }
        let _ = found.send(Found::Current);
        a_moment().await;
        assert!(!t.app.updates.is_open() && !t.log().iter().any(|line| line.contains("up to date")));
    }
}

pub async fn a_check_for_updates_says_what_it_found() {
    let t = Test::new();
    let window = t.app.updates.window();
    check(&t, Found::Current).await;
    assert_eq!(texts(window), ["FileKey is up to date", &format!("You have version {VERSION} (build {BUILD}).")]);
    has_buttons(window, &["OK"]);
    press(window, "OK");
    assert!(!t.app.updates.is_open());
    t.logged(&format!("FileKey {VERSION} (build {BUILD}) is up to date."));

    let new = |version: &str, changes: &[&str]| WhatsNew {
        version: version.into(),
        changes: changes.iter().map(|change| (*change).to_owned()).collect(),
    };
    let latest = Latest {
        version: "9.1".into(),
        build: "20990101.0900".into(),
        page: PAGE.into(),
        whats_new: vec![new("9.1", &["Faster."]), new("9.0", &["Prettier."]), new(VERSION, &["Not new."])],
    };
    check(&t, Found::Newer(latest.clone())).await;
    says(window, "A new version is available");
    says(window, &format!("Version 9.1 is ready to download. You have {VERSION}."));
    says(window, "Faster.");
    says(window, "Prettier.");
    assert!(!texts(window).iter().any(|text| text.contains("Not new.")));
    t.logged(&format!("FileKey 9.1 (build 20990101.0900) is available. You have {VERSION} (build {BUILD})."));
    has_buttons(window, &["Not Now", "Download"]);
    press(window, "Not Now");
    a_moment().await;
    assert!(t.computer.opened.borrow().is_empty());
    check(&t, Found::Newer(latest)).await;
    press(window, "Download");
    until("the page", || *t.computer.opened.borrow() == [PAGE]).await;
    // Another build of this version.
    check(&t, Found::Newer(Latest { version: VERSION.into(), build: "20990101.0900".into(), page: PAGE.into(), whats_new: vec![] })).await;
    says(window, &format!("Build 20990101.0900 is ready to download. You have build {BUILD}."));

    check(&t, Found::Failed(Failure::Unreachable)).await;
    let why = "Couldn't reach filekey.app. Check your internet connection and try again.";
    assert_eq!(texts(window), ["Couldn't check for updates", why]);
    t.logged(&format!("Couldn't check for updates: {why}"));
    key_press(window, Key::Escape);
    assert!(!t.app.updates.is_open());
}

pub async fn a_copy_from_a_store_is_updated_there() {
    let t = Test::new();
    let page = "ms-windows-store://pdp/?PFN=FileKey_1";
    *t.computer.store_page.borrow_mut() = Some(page.into());
    t.app.pick(Pick::Updates);
    until("the store", || *t.computer.opened.borrow() == [page]).await;
    a_moment().await;
    assert!(!t.app.updates.is_open() && t.computer.update_check.borrow().is_none() && !t.app.logs.is_open());
    t.computer.opens_nothing.set(true);
    t.app.pick(Pick::Updates);
    until("the log", || t.app.logs.is_open()).await;
    t.logged("The Microsoft Store didn't open. That's where FileKey is updated.");
}

pub async fn links_go_to_the_browser_and_the_mail_app() {
    let t = Test::new();
    t.app.pick(Pick::Website);
    t.app.pick(Pick::Contact);
    until("both", || t.computer.opened.borrow().len() == 2).await;
    let opened = t.computer.opened.take();
    let system = if cfg!(windows) { "Windows" } else { "Linux" };
    assert_eq!(opened[0], "https://filekey.app");
    let start =
        format!("mailto:contact@filekey.app?subject=FileKey%20for%20{system}&body=%0D%0A%0D%0A%0D%0AFileKey%20for%20{system}%20{VERSION}");
    assert!(opened[1].starts_with(&start) && opened[1].ends_with("%29%2C%20Test%20OS%201"), "{}", opened[1]);
    assert!(!t.app.logs.is_open());
    // With nothing to open them, the Logs window says where to go.
    t.computer.opens_nothing.set(true);
    t.app.pick(Pick::Contact);
    until("the log", || t.app.logs.is_open()).await;
    t.logged("No email app opened. You can write to contact@filekey.app.");
    t.app.pick(Pick::Website);
    until("both", || t.log().iter().any(|line| line.contains("No browser opened. The page is https://filekey.app"))).await;
}

pub async fn it_opens_at_login_unless_told_not_to() {
    let mut setup = Setup::default();
    setup.saved.open_at_login_set = false;
    let t = setup.start();
    t.app.launch(Errand::Open, true);
    assert!(t.computer.at_login.get() && t.app.menus().opens_at_login && t.saved().open_at_login_set);
    t.app.pick(Pick::OpenAtLogin);
    assert!(!t.computer.at_login.get() && !t.app.menus().opens_at_login);
    // The next launch leaves it as it is.
    t.app.launch(Errand::Open, true);
    assert!(!t.computer.at_login.get());
    t.app.pick(Pick::OpenAtLogin);
    assert!(t.computer.at_login.get() && t.app.menus().opens_at_login && !t.app.logs.is_open());

    // Not from somewhere that's gone after a restart, or if it couldn't be. The next launch tries again.
    let mut setup = Setup::default();
    setup.saved.open_at_login_set = false;
    let t = setup.start();
    t.computer.in_a_temporary_place.set(true);
    t.app.launch(Errand::Open, true);
    t.computer.in_a_temporary_place.set(false);
    t.computer.refuses_login.set(true);
    t.app.launch(Errand::Open, true);
    assert!(!t.computer.at_login.get() && !t.saved().open_at_login_set && !t.app.logs.is_open());
    t.computer.refuses_login.set(false);
    t.app.launch(Errand::Open, true);
    assert!(t.computer.at_login.get());
}

pub async fn a_login_item_that_cant_be_changed_is_explained() {
    let t = Test::new();
    t.computer.refuses_login.set(true);
    t.app.pick(Pick::OpenAtLogin);
    assert!(!t.app.menus().opens_at_login && t.app.logs.is_open());
    t.logged("Couldn't turn on Open at Login. The list of what opens at login can't be changed here.");
    t.computer.at_login.set(true);
    t.app.pick(Pick::OpenAtLogin);
    assert!(t.app.menus().opens_at_login);
    t.logged("Couldn't turn off Open at Login.");
}

/// A computer that FileKey was never on.
fn never_welcomed() -> Test {
    let mut setup = Setup::new();
    setup.saved.welcomed = false;
    setup.start()
}

pub async fn the_first_launch_welcomes_once() {
    let t = never_welcomed();
    t.app.launch(Errand::Open, true);
    shows(&t.app.welcome, "welcome").await;
    let window = t.app.welcome.window();
    assert_eq!(texts(window)[0], "Welcome to FileKey");
    says(window, "Right-click any file or folder to encrypt");
    says(window, if cfg!(windows) { "In File Explorer, choose “Encrypt" } else { "In your file manager, choose “Encrypt" });
    says(window, "Double-click to decrypt");
    has_buttons(window, &["Let's Go"]);
    // Opening it again brings that forward.
    t.app.take(Errand::Open);
    assert!(!t.app.home.is_open());
    // Then comes the main window, and from then on it's always that one.
    press(window, "Let's Go");
    until("the main window", || t.app.home.is_open()).await;
    assert!(!t.app.welcome.is_open() && t.saved().welcomed);
    t.app.home.close();
    t.app.launch(Errand::Open, true);
    a_moment().await;
    assert!(!t.app.welcome.is_open() && t.app.home.is_open());

    let t = never_welcomed();
    t.computer.needs_shift.set(true);
    t.app.launch(Errand::Open, true);
    shows(&t.app.welcome, "welcome").await;
    says(t.app.welcome.window(), "Hold Shift as you do, and choose “Encrypt with FileKey”.");
}

pub async fn a_first_launch_with_something_to_do_does_that() {
    let t = never_welcomed();
    let locked = t.locked("report.txt", "Hello", &key(1));
    t.app.launch(Errand::Request(Request { mode: Mode::Unlock, paths: vec![locked], route: Route::Opened }), true);
    t.prompt().await.answer(&key(1));
    t.idle().await;
    assert!(!t.app.welcome.is_open() && !t.app.home.is_open() && t.saved().welcomed && t.path("report.txt").exists());

    // At login nothing shows.
    let t = never_welcomed();
    t.app.launch(Errand::Login, true);
    a_moment().await;
    assert!(!t.app.welcome.is_open() && !t.app.home.is_open() && !t.saved().welcomed);

    // A request while the window is up closes it.
    let t = never_welcomed();
    t.app.launch(Errand::Open, true);
    shows(&t.app.welcome, "welcome").await;
    t.unlock(&[&t.locked("report.txt", "Hello", &key(1))]);
    assert!(!t.app.welcome.is_open());
    t.prompt().await.answer(&key(1));
    t.idle().await;
}

pub async fn opening_filekey_again_shows_what_waits() {
    let t = Test::new();
    t.app.take(Errand::Open);
    assert!(t.app.home.is_open());
    t.app.home.close();
    t.gate.close("destination");
    t.lock(&[&t.file("report.txt", "Hello")]);
    let prompt = t.prompt().await;
    t.app.take(Errand::Open);
    assert_eq!((t.computer.brought_forward.get(), t.app.home.is_open()), (1, false));
    prompt.answer(&key(1));
    t.gate.is_reached().await;
    t.app.take(Errand::Open);
    assert!(t.app.progress.is_open() && !t.app.home.is_open());
    t.gate.open();
    t.idle().await;
    until("the window to go", || !t.app.progress.is_open()).await;
    // A code that's asked for.
    t.app.pick(Pick::DecryptWithCode);
    t.computer.chooser().await.choose(&[&t.path("report.txt.filekey")]);
    until("its window", || t.app.recovery_entry.is_open()).await;
    t.app.take(Errand::Open);
    assert!(!t.app.home.is_open());
    fs::remove_file(t.path("report.txt")).unwrap();
}

pub async fn an_idle_filekey_never_wakes_up() {
    let t = Test::new();
    rest().await;
    t.app.take(Errand::Open);
    t.app.home.close();
    rest().await;
    let locked = t.locked("report.txt", "Hello", &key(1));
    t.app.pick(Pick::DecryptWithCode);
    t.computer.chooser().await.choose(&[&locked]);
    until("the window for a code", || t.app.recovery_entry.is_open()).await;
    press(t.app.recovery_entry.window(), "Cancel");
    t.idle().await;
    rest().await;
}

pub async fn the_main_window_has_everything_that_the_menu_has() {
    let t = Test::new();
    t.app.launch(Errand::Open, true);
    let window = t.app.home.window();
    let always = [
        "Encrypt Files…",
        "Encrypt Folder…",
        "Decrypt Files…",
        "Create Passkey…",
        "Recovery",
        "Logs",
        "Open filekey.app",
        "Check for Updates…",
        "Contact Us",
        "Quit FileKey",
    ];
    assert_eq!(buttons(window), always);
    press(window, "Recovery");
    until("its page", || buttons(window).contains(&"Back".into())).await;
    let recovery = ["Back", "Set Up a Backup Key…", "Show Recovery Code…", "Decrypt with Recovery Code…", "Decrypt with Backup Key…"];
    assert_eq!(buttons(window), recovery);
    key_press(window, Key::Escape);
    until("the first page", || buttons(window) == always).await;

    press(window, "Encrypt Files…");
    let file = t.file("report.txt", "Hello");
    t.computer.chooser().await.choose(&[&file]);
    let prompt = t.prompt().await;
    assert_eq!(buttons(window)[..2], ["Show Passkey Prompt", "Stop"]);
    press(window, "Show Passkey Prompt");
    until("the prompt to come forward", || t.computer.brought_forward.get() == 1).await;
    t.gate.close("destination");
    prompt.answer(&key(1));
    t.gate.is_reached().await;
    until("the work to start", || buttons(window)[..2] == ["Show Progress", "Stop"]).await;
    says(window, "Working…");
    press(window, "Stop");
    t.gate.open();
    t.idle().await;
    until("the first page", || buttons(window) == always).await;
    assert_eq!(t.listing(), ["report.txt"]);

    close(window);
    assert!(!t.app.home.is_open());
}
