//! Requests of files: a passkey prompt for each, one at a time, and what's said when something doesn't happen.

use crate::stand::{Asks, any, key};
use crate::wait::{a_moment, until};
use crate::{Setup, Test, has_buttons, key_press, press, shows, texts};
use filekey_app::app::Route;
use filekey_app::computer::Wanted;
use filekey_app::job::Mode;
use filekey_passkeys::Via;
use slint::platform::Key;
use std::cell::Cell;
use std::fs;
use std::path::Path;
use std::rc::Rc;
use std::time::Duration;

pub async fn a_lock_and_an_unlock_each_ask_for_the_passkey() {
    let t = Test::new();
    let file = t.file("report.txt", "Hello");
    t.lock(&[&file]);
    let prompt = t.prompt().await;
    assert_eq!((prompt.title.as_str(), &prompt.asks), ("Encrypt “report.txt”", &any()));
    // Only the prompt is up.
    let menus = t.app.menus();
    assert_eq!((menus.prompt.as_str(), menus.working, menus.shows_progress), ("Show Passkey Prompt", true, false));
    assert_eq!(t.app.icon_label(), "FileKey, waiting for your passkey");
    assert!(!t.app.progress.is_open() && !t.app.logs.is_open() && t.listing() == ["report.txt"]);
    prompt.answer(&key(1));
    t.idle().await;
    let locked = t.path("report.txt.filekey");
    assert_eq!(key(1).read(&locked), b"Hello");
    t.logged("Right-click: encrypt “report.txt”");
    t.logged(&format!("Passkey code {}, via this computer.", key(1).code()));
    t.logged("Encrypted report.txt → report.txt.filekey (0.");
    assert_eq!((t.app.icon_label(), t.app.menus().prompt.as_str()), ("FileKey", ""));

    // Nothing stays unlocked.
    fs::remove_file(&file).unwrap();
    t.unlock(&[&locked]);
    let prompt = t.prompt().await;
    assert_eq!(prompt.title, "Decrypt “report.txt.filekey”");
    prompt.answer(&key(1).via(Via::Phone));
    t.idle().await;
    assert_eq!(fs::read(&file).unwrap(), b"Hello");
    t.logged("Opened: decrypt “report.txt.filekey”");
    t.logged("via a phone.");
    t.logged("Decrypted report.txt.filekey → report.txt (0.");
    // No window came up for either.
    assert!(!t.app.progress.is_open() && !t.app.logs.is_open() && !t.app.setup.is_open());
    assert!(t.leaves_nothing() && t.computer.prompts.get() == 2);
}

pub async fn saying_no_writes_nothing_and_shows_nothing() {
    let t = Test::new();
    t.lock(&[&t.file("report.txt", "Hello")]);
    t.prompt().await.say_no();
    t.idle().await;
    a_moment().await;
    assert_eq!(t.listing(), ["report.txt"]);
    // Whoever said no knows.
    assert!(!t.app.progress.is_open());
    t.logged("Didn't encrypt “report.txt” because the passkey prompt was cancelled.");
}

pub async fn a_passkey_that_gives_no_key_is_reported() {
    let t = Test::new();
    let file = t.file("report.txt", "Hello");
    t.lock(&[&file]);
    t.prompt().await.fail("no_prf", "this passkey can't give FileKey a key. Use one that's saved somewhere else");
    let why = "This passkey can't give FileKey a key. Use one that's saved somewhere else.";
    t.report_is(&[&format!("Didn't encrypt “report.txt”. {why}")]).await;
    // An answer that's no key.
    t.unlock(&[&t.locked("notes.txt", "Hi", &key(1))]);
    t.prompt().await.fail("passkey_failed", "the passkey prompt couldn't finish (error 7). Try again");
    t.report_is(&["Didn't decrypt “notes.txt.filekey”. The passkey prompt couldn't finish (error 7). Try again."]).await;
    assert_eq!(t.listing(), ["notes.txt.filekey", "report.txt"]);
}

pub async fn what_happened_behind_a_prompt_is_logged_if_it_came_to_nothing() {
    let t = Test::new();
    let file = t.file("report.txt", "Hello");
    t.lock(&[&file]);
    let prompt = t.prompt().await;
    prompt.log("touched");
    prompt.answer(&key(1));
    t.idle().await;
    assert!(!t.log().iter().any(|line| line.contains("touched")));
    t.unlock(&[&t.path("report.txt.filekey")]);
    let prompt = t.prompt().await;
    (0..40).for_each(|n| prompt.log(&format!("step {n}")));
    prompt.log("key \"\u{202E}Someone's\"");
    prompt.fail("security_key_failed", "The security key couldn't do that (error 51)");
    t.report_is(&["Didn't decrypt “report.txt.filekey”. The security key couldn't do that (error 51)."]).await;
    let log = t.log();
    let details = log.iter().find(|line| line.starts_with("Details: ")).unwrap();
    assert!(details.contains(" s step 39; ") && details.ends_with(" s key \"Someone's\".") && !details.contains("step 10;"), "{details}");
}

pub async fn a_prompt_with_no_answer_closes_when_its_time_is_up() {
    let mut setup = Setup::default();
    setup.times.prompt = Duration::from_millis(150);
    let t = setup.start();
    let (one, two) = (t.file("one.txt", "1"), t.file("two.txt", "2"));
    t.lock(&[&one]);
    t.lock(&[&two]);
    let first = t.prompt().await;
    let started = std::time::Instant::now();
    // Getting on with it gives the whole time again.
    until("some of its time to pass", || started.elapsed() > Duration::from_millis(100)).await;
    first.move_on();
    until("its time to be up, if nothing had been done", || started.elapsed() > Duration::from_millis(180)).await;
    assert!(first.title.contains("one.txt") && t.computer.asks());
    // The next in line gets its turn once it's up, and the report waits for that.
    until("the next prompt", || t.computer.prompts.get() == 2).await;
    let second = t.prompt().await;
    assert!(second.title.contains("two.txt") && !t.app.progress.is_open());
    second.answer(&key(1));
    t.report_is(&["Didn't encrypt “one.txt” because the passkey prompt closed after 0.15 seconds with no answer."]).await;
    assert_eq!(t.listing(), ["one.txt", "two.txt", "two.txt.filekey"]);
}

pub async fn requests_take_turns() {
    let t = Test::new();
    for name in ["one.txt", "two.txt", "three.txt"] {
        t.lock(&[&t.file(name, name)]);
    }
    until("the others to be in line", || t.app.progress.window().get_request().contains("2 others are waiting")).await;
    for (name, line) in [("one.txt", " 2 others are waiting."), ("two.txt", " Another one is waiting."), ("three.txt", "")] {
        let prompt = t.prompt().await;
        assert_eq!(prompt.title, format!("Encrypt “{name}”"));
        let window = t.app.progress.window();
        let wanted = format!("This passkey prompt is for encrypting “{name}”, started through the right-click menu.{line}");
        assert_eq!(window.get_request(), wanted.as_str());
        assert_eq!(window.get_window_title(), prompt.title.as_str());
        prompt.answer(&key(1));
        until("it to be locked", || t.path(&format!("{name}.filekey")).exists()).await;
    }
    t.idle().await;
    assert_eq!((t.app.progress.window().get_request().as_str(), t.computer.prompts.get()), ("", 3));
    assert_eq!(t.app.progress.window().get_window_title(), "FileKey");
}

pub async fn a_stop_ends_every_request_that_waits() {
    let t = Test::new();
    for name in ["one.txt", "two.txt", "three.txt"] {
        t.lock(&[&t.file(name, name)]);
    }
    let prompt = t.prompt().await;
    until("the others to be in line", || t.app.progress.window().get_request().contains("2 others are waiting")).await;
    t.app.pick(filekey_app::ui::Pick::Stop);
    until("the prompt to close", || !t.computer.asks()).await;
    prompt.answer(&key(1)); // too late
    t.idle().await;
    a_moment().await;
    assert_eq!((t.listing().len(), t.computer.prompts.get()), (3, 1));
    t.logged("Stopped 3 jobs waiting for your passkey.");
    assert!(!t.app.progress.is_open() && t.report().is_empty());
}

pub async fn a_later_request_that_checks_faster_waits_its_turn() {
    let mut setup = Setup::default();
    setup.switches.slow_list = Duration::from_millis(60);
    let t = setup.start();
    let folder = t.file("Folder/one.txt", "1").parent().unwrap().to_owned();
    t.lock(&[&folder]);
    t.lock(&[&t.file("two.txt", "2")]);
    let first = t.prompt().await;
    assert_eq!(first.title, "Encrypt “Folder”");
    first.answer(&key(1));
    let second = t.prompt().await;
    assert_eq!(second.title, "Encrypt “two.txt”");
    second.answer(&key(1));
    t.idle().await;
    assert_eq!(t.listing(), ["Folder", "Folder.zip.filekey", "two.txt", "two.txt.filekey"]);
}

pub async fn a_stop_ends_the_checks_too() {
    let mut setup = Setup::default();
    setup.switches.slow_list = Duration::from_millis(100);
    let t = setup.start();
    for n in 0..20 {
        t.file(&format!("Folder/{n}.txt"), "1");
    }
    t.lock(&[&t.path("Folder")]);
    a_moment().await;
    assert!(t.app.menus().working && !t.app.is_waiting());
    t.app.pick(filekey_app::ui::Pick::Stop);
    t.idle().await;
    a_moment().await;
    assert_eq!((t.listing().len(), t.computer.prompts.get()), (1, 0));
    t.logged("Stopped 1 job in progress.");
    assert!(!t.app.progress.is_open());

    // Of many files, the one that it's at is the last.
    let t = Test::new();
    let files: Vec<_> = (1..=3).map(|n| t.locked(&format!("{n}.txt"), "x", &key(1))).collect();
    t.gate.close("look");
    t.unlock(&files.iter().map(|file| &**file).collect::<Vec<_>>());
    t.gate.is_reached().await;
    t.app.pick(filekey_app::ui::Pick::Stop);
    t.gate.open();
    t.idle().await;
    a_moment().await;
    assert_eq!((t.gate.times("look"), t.computer.prompts.get()), (1, 0));
}

pub async fn four_files_are_named_by_three() {
    let t = Test::new();
    let files: Vec<_> = (1..=5).map(|n| t.file(&format!("{n}.txt"), "x")).collect();
    let files: Vec<&Path> = files.iter().map(|file| &**file).collect();
    t.request(Mode::Lock, Route::Menu, &files);
    let prompt = t.prompt().await;
    assert_eq!(prompt.title, "Encrypt “1.txt”, “2.txt”, “3.txt” and 2 more");
    t.logged("Menu: encrypt “1.txt”, “2.txt”, “3.txt” and 2 more");
    prompt.answer(&key(1));
    t.idle().await;
    assert_eq!(t.listing().len(), 10);
}

pub async fn a_file_thats_locked_already_is_refused_before_the_passkey() {
    let t = Test::new();
    t.lock(&[&t.locked("report.txt", "Hello", &key(1))]);
    until("the report", || t.app.progress.is_open()).await;
    assert_eq!(texts(t.app.progress.window()), ["Not encrypted: report.txt.filekey is already encrypted."]);
    t.report_is(&["Not encrypted: report.txt.filekey is already encrypted."]).await;
    assert_eq!((t.listing(), t.computer.prompts.get()), (vec!["report.txt.filekey".to_owned()], 0));
}

pub async fn what_can_be_locked_of_a_selection_is() {
    let t = Test::new();
    t.lock(&[&t.locked("a.txt", "A", &key(1)), &t.file("b.txt", "B"), &t.path("gone.txt")]);
    let prompt = t.prompt().await;
    // The prompt goes first, on its own.
    assert!(prompt.title == "Encrypt “b.txt”" && !t.app.progress.is_open() && t.report().len() == 2);
    prompt.answer(&key(1));
    t.idle().await;
    assert_eq!(t.listing(), ["a.txt.filekey", "b.txt", "b.txt.filekey"]);
    until("the report", || t.app.progress.is_open()).await;
    assert!(t.report()[1].starts_with("Not encrypted: gone.txt"), "{:?}", t.report());
    press(t.app.progress.window(), "OK");
}

pub async fn nothing_chosen_asks_nothing() {
    let t = Test::new();
    t.lock(&[]);
    a_moment().await;
    assert!(!t.app.menus().working && t.computer.prompts.get() == 0 && !t.app.progress.is_open());
    // And holds up nobody.
    t.lock(&[&t.file("report.txt", "Hello")]);
    t.prompt().await.answer(&key(1));
    t.idle().await;
}

pub async fn what_isnt_for_filekey_is_refused_with_its_reason() {
    let t = Test::new();
    let mut other_version = fs::read(t.locked("newer.txt", "N", &key(1))).unwrap();
    other_version[4] = 9;
    fs::write(t.path("newer.txt.filekey"), other_version).unwrap();
    let plain = t.file("plain.txt", "Not a FileKey file");
    t.unlock(&[&plain, &t.path("newer.txt.filekey")]);
    until("the report", || t.app.progress.is_open()).await;
    let report = t.report();
    assert!(report[0].starts_with("Not decrypted: plain.txt") && report[1].starts_with("Not decrypted: newer.txt.filekey"), "{report:?}");
    assert_eq!((t.computer.prompts.get(), t.listing().len()), (0, 2));
}

pub async fn a_file_that_fails_doesnt_stop_the_rest() {
    let t = Test::new();
    let (mine, other) = (t.locked("mine.txt", "Mine", &key(1)), t.locked("other.txt", "Other", &key(2)));
    let changed = t.locked("changed.txt", "Changed", &key(1));
    let mut bytes = fs::read(&changed).unwrap();
    *bytes.last_mut().unwrap() ^= 1;
    fs::write(&changed, bytes).unwrap();
    t.unlock(&[&other, &t.file("plain.txt", "Plain"), &changed, &mine]);
    t.prompt().await.answer(&key(1));
    t.idle().await;
    let wrong = "it was encrypted with a different passkey, or it has been changed.";
    until("the report", || t.report().len() == 3).await;
    let report = t.report();
    assert!(report[0].starts_with("Not decrypted: plain.txt"), "{report:?}");
    assert_eq!(
        report[1..],
        [format!("Couldn't decrypt other.txt.filekey: {wrong}"), format!("Couldn't decrypt changed.txt.filekey: {wrong}")]
    );
    assert_eq!(fs::read(t.path("mine.txt")).unwrap(), b"Mine");
    assert_eq!((t.listing().len(), t.computer.prompts.get(), t.leaves_nothing()), (5, 1, true));
}

pub async fn a_no_leaves_what_was_refused_in_the_report() {
    let t = Test::new();
    t.unlock(&[&t.file("plain.txt", "Plain"), &t.locked("mine.txt", "Mine", &key(1))]);
    t.prompt().await.say_no();
    until("the report", || t.app.progress.is_open()).await;
    assert_eq!(t.report().len(), 1);
    t.logged("Didn't decrypt “mine.txt.filekey” because the passkey prompt was cancelled.");
    assert_eq!(t.listing(), ["mine.txt.filekey", "plain.txt"]);
}

pub async fn a_long_report_is_cut_short() {
    let t = Test::new();
    let files: Vec<_> = (1..=8).map(|n| t.file(&format!("{n}.txt"), "x")).collect();
    t.unlock(&files.iter().map(|file| &**file).collect::<Vec<_>>());
    until("the report", || t.app.progress.is_open()).await;
    let report = t.report();
    assert_eq!((report.len(), report[6].as_str()), (7, "…and 2 more. See Logs in the FileKey menu for all of them."));
    (1..=8).for_each(|n| t.logged(&format!("Not decrypted: {n}.txt")));
}

/// Otherwise thousands of them would hold up the windows.
pub async fn whats_refused_is_shown_all_at_once() {
    let times_shown = async |count: usize| {
        let (t, shown) = (Test::new(), Rc::new(Cell::new(0)));
        let files: Vec<_> = (0..count).map(|n| t.file(&format!("{n}.txt"), "x")).collect();
        t.app.on_changed({
            let shown = shown.clone();
            move |()| shown.set(shown.get() + 1)
        });
        t.unlock(&files.iter().map(|file| &**file).collect::<Vec<_>>());
        t.idle().await;
        assert!(t.app.progress.is_open());
        shown.get()
    };
    assert_eq!(times_shown(100).await, times_shown(1).await);
}

pub async fn an_answer_that_comes_too_late_goes_nowhere() {
    let t = Test::new();
    t.lock(&[&t.file("one.txt", "1")]);
    let old = t.prompt().await;
    t.app.pick(filekey_app::ui::Pick::Stop);
    t.lock(&[&t.file("two.txt", "2")]);
    until("the next prompt", || t.computer.prompts.get() == 2).await;
    old.answer(&key(1));
    a_moment().await;
    let new = t.prompt().await;
    assert!(new.title == "Encrypt “two.txt”" && t.listing() == ["one.txt", "two.txt"]);
    new.answer(&key(1));
    t.idle().await;
    assert_eq!(t.listing(), ["one.txt", "two.txt", "two.txt.filekey"]);
    has_buttons(t.app.progress.window(), &[]);
}

pub async fn the_security_key_passkey_used_last_is_offered_first() {
    let t = Test::new();
    let (file, mine) = (t.file("report.txt", "Hello"), key(1).via(Via::SecurityKey));
    t.lock(&[&file]);
    t.prompt().await.answer(&mine);
    t.idle().await;
    // An unlock can be of a recovery file, which a backup key opens, so it counts for nothing here.
    t.unlock(&[&t.locked("other.txt", "Other", &key(2))]);
    let prompt = t.prompt_after(1).await;
    let first = Asks::SignIn(Wanted::Any { first: Some(mine.id.clone()) });
    assert_eq!(prompt.asks, first);
    prompt.answer(&key(2).via(Via::SecurityKey));
    t.idle().await;
    t.lock(&[&file]);
    assert_eq!(t.prompt_after(2).await.asks, first);
}

pub async fn return_and_escape_press_the_buttons() {
    let t = Test::new();
    t.lock(&[&t.locked("report.txt", "Hello", &key(1))]);
    until("the report", || t.app.progress.is_open()).await;
    key_press(t.app.progress.window(), Key::Escape);
    assert!(t.app.progress.is_open());
    key_press(t.app.progress.window(), Key::Return);
    assert!(!t.app.progress.is_open());

    let t = Setup::new().start();
    let window = t.app.setup.window();
    t.lock(&[&t.file("report.txt", "Hello")]);
    shows(&t.app.setup, "choose").await;
    key_press(window, Key::Return);
    let save = t.prompt().await;
    // Nothing can be pressed while the prompt is up.
    key_press(window, Key::Return);
    key_press(window, Key::Escape);
    assert_eq!(t.app.setup.state(), "saving");
    save.say_no();
    shows(&t.app.setup, "choose").await;
    key_press(window, Key::Escape);
    t.idle().await;
    assert!(!t.app.setup.is_open() && t.computer.prompts.get() == 1);
}
