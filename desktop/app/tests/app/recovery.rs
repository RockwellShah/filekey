//! Recovery codes: showing one, and decrypting with one.

use crate::stand::{any, key};
use crate::wait::{a_moment, until};
use crate::{Setup, Test, cant_undo, close, control, has_buttons, press, says, texts};
use filekey_app::ui::{Pick, Tone};
use filekey_app::wording::StopReason;
use i_slint_backend_testing::ElementHandle;
use std::fs;
use std::path::{Path, PathBuf};
use std::time::Duration;

/// The recovery code of `key(1)` is up, behind its warning.
async fn shown(setup: Setup) -> Test {
    let t = setup.start();
    t.app.pick(Pick::ShowRecoveryCode);
    t.prompt().await.answer(&key(1));
    until("the code's window", || t.app.recovery_code.is_open()).await;
    t
}

/// The words in the code's window.
fn words(t: &Test) -> Vec<String> {
    slint::Model::iter(&t.app.recovery_code.window().get_words()).map(String::from).collect()
}

/// The window that takes a code is up, for these files.
async fn entering(t: &Test, files: &[&Path]) {
    t.app.pick(Pick::DecryptWithCode);
    let chooser = t.computer.chooser().await;
    assert_eq!((chooser.chooser.button, t.app.recovery_entry.is_open()), ("Continue", false));
    chooser.choose(files);
    until("the window for the code", || t.app.recovery_entry.is_open()).await;
}

fn type_code(t: &Test, code: &str) {
    t.app.recovery_entry.window().set_code(code.into());
    t.app.recovery_entry.window().invoke_edited();
}

fn status(t: &Test) -> String {
    t.app.recovery_entry.window().get_status().into()
}

fn can_decrypt(t: &Test) -> bool {
    crate::buttons(t.app.recovery_entry.window()).contains(&"Decrypt".into())
}

pub async fn a_code_shows_behind_a_warning() {
    let t = Test::new();
    t.app.pick(Pick::ShowRecoveryCode);
    let prompt = t.prompt().await;
    assert_eq!((prompt.title.as_str(), &prompt.asks), ("Show Recovery Code", &any()));
    let request = t.app.progress.window().get_request();
    assert_eq!(request, "This passkey prompt is for showing your recovery code.");
    // Again brings the prompt forward.
    t.app.pick(Pick::ShowRecoveryCode);
    assert_eq!(t.computer.brought_forward.get(), 1);
    prompt.answer(&key(1));
    until("the code's window", || t.app.recovery_code.is_open()).await;
    let window = t.app.recovery_code.window();
    says(window, "Show your recovery code?");
    says(window, &format!("For passkey code {}.", key(1).code()));
    has_buttons(window, &["Cancel", "Show Recovery Code"]);
    let tool = ElementHandle::find_by_accessible_label(window, &texts(window)[26]).next().unwrap();
    tool.invoke_accessible_default_action();
    until("the recovery tool", || *t.computer.opened.borrow() == ["https://filekey.app/recover.html"]).await;
    assert_eq!(words(&t), vec!["••••••••"; 24]);
    assert!(t.app.recovery_code.words().is_none());
    // And now its window.
    t.app.pick(Pick::ShowRecoveryCode);
    a_moment().await;
    assert_eq!(t.computer.prompts.get(), 1);
    press(window, "Show Recovery Code");
    assert_eq!(words(&t).join(" "), key(1).words());
    says(window, "Write down these 24 words in order");
    has_buttons(window, &["Copy", "Done"]);
    // It's read out only with a screen reader on.
    assert!(!texts(window).iter().any(|text| text.contains(key(1).words().split(' ').next().unwrap())));
    press(window, "Done");
    assert!(!t.app.recovery_code.is_open() && words(&t).is_empty() && window.get_passkey_code().is_empty());
    assert!(!t.app.progress.is_open());

    let t = shown(Setup::default()).await;
    press(t.app.recovery_code.window(), "Cancel");
    assert!(!t.app.recovery_code.is_open() && words(&t).is_empty());
}

pub async fn a_copied_code_leaves_the_clipboard() {
    let mut setup = Setup::default();
    setup.times.clipboard = Duration::from_millis(100);
    let t = shown(setup).await;
    let window = t.app.recovery_code.window();
    press(window, "Show Recovery Code");
    t.computer.cannot_copy.set(true);
    press(window, "Copy");
    assert_eq!(window.get_copied(), "Couldn't copy. Try again.");
    t.computer.cannot_copy.set(false);
    press(window, "Copy");
    assert_eq!(*t.computer.clipboard.borrow(), Some(key(1).words()));
    assert!(t.computer.clipboard_is_private.get() && window.get_copied().starts_with("Copied. Cleared from the clipboard in "));
    until("the clipboard to be cleared", || t.computer.clipboard.borrow().is_none()).await;
    assert_eq!(window.get_copied(), "No longer on the clipboard.");
    assert!(t.app.recovery_code.is_open());
}

pub async fn a_copied_code_leaves_what_was_copied_since() {
    let mut setup = Setup::default();
    setup.times.clipboard = Duration::from_millis(60);
    let t = shown(setup).await;
    let window = t.app.recovery_code.window();
    press(window, "Show Recovery Code");
    press(window, "Copy");
    *t.computer.clipboard.borrow_mut() = Some("Something else".into());
    until("its time to be up", || window.get_copied() == "No longer on the clipboard.").await;
    assert_eq!(t.computer.clipboard.borrow().as_deref(), Some("Something else"));
}

pub async fn a_copied_code_is_followed_until_its_gone() {
    let mut setup = Setup::default();
    setup.times.clipboard = Duration::from_millis(20);
    let t = shown(setup).await;
    let window = t.app.recovery_code.window();
    press(window, "Show Recovery Code");
    press(window, "Copy");
    // Its time is up, but another program has the clipboard. So it's still there, and nothing says that it isn't.
    t.computer.clipboard_is_held.set(true);
    a_moment().await;
    a_moment().await;
    assert!(t.computer.clipboard.borrow().is_some() && window.get_copied().starts_with("Copied. "), "{}", window.get_copied());
    t.computer.clipboard_is_held.set(false);
    until("the clipboard to be cleared", || t.computer.clipboard.borrow().is_none()).await;
    assert_eq!(window.get_copied(), "No longer on the clipboard.");
    // The same when the screen locks just then.
    press(window, "Copy");
    t.computer.clipboard_is_held.set(true);
    t.app.system_stopped(StopReason::Screen);
    assert!(t.computer.clipboard.borrow().is_some() && !t.app.recovery_code.is_open());
    t.computer.clipboard_is_held.set(false);
    until("the clipboard to be cleared", || t.computer.clipboard.borrow().is_none()).await;
}

pub async fn a_copy_that_fails_halfway_leaves_nothing() {
    let t = shown(Setup::default()).await;
    let window = t.app.recovery_code.window();
    press(window, "Show Recovery Code");
    t.computer.copies_halfway.set(true);
    press(window, "Copy");
    assert_eq!((t.computer.clipboard.borrow().as_deref(), window.get_copied().as_str()), (None, "Couldn't copy. Try again."));
    // Another program took the clipboard in the middle of it, as a rule.
    t.computer.clipboard_is_held.set(true);
    press(window, "Copy");
    assert!(t.computer.clipboard.borrow().is_some());
    t.computer.clipboard_is_held.set(false);
    until("the clipboard to be cleared", || t.computer.clipboard.borrow().is_none()).await;
    assert_eq!(window.get_copied(), "Couldn't copy. Try again.");
}

pub async fn what_was_erased_never_comes_back() {
    let t = Test::new();
    let locked = t.locked("report.txt", "Hello", &key(1));
    entering(&t, &[&locked]).await;
    let window = t.app.recovery_entry.window();
    cant_undo(window, || window.get_code());
    // Not even in the next one's window.
    press(window, "Cancel");
    t.idle().await;
    entering(&t, &[&locked]).await;
    control(window, "z");
    assert_eq!(window.get_code(), "");
}

pub async fn saying_no_shows_nothing() {
    let t = Test::new();
    t.app.pick(Pick::ShowRecoveryCode);
    t.prompt().await.say_no();
    t.idle().await;
    a_moment().await;
    assert!(!t.app.recovery_code.is_open() && !t.app.progress.is_open());
    t.logged("Didn't show the recovery code because the passkey prompt was cancelled.");
    // It can be asked for again.
    t.app.pick(Pick::ShowRecoveryCode);
    t.prompt_after(1).await.fail("no_passkey", "no passkey for filekey.app was found there");
    t.report_is(&["Didn't show the recovery code. No passkey for filekey.app was found there."]).await;
}

pub async fn a_typed_code_decrypts() {
    let t = Test::new();
    let locked = t.locked("report.txt", "Hello", &key(1));
    entering(&t, &[&locked]).await;
    let window = t.app.recovery_entry.window();
    says(window, "Type or paste the 24 words, or the code that starts with fkeyrec1, to decrypt “report.txt.filekey”.");
    has_buttons(window, &["Cancel"]);
    let menus = t.app.menus();
    assert!(menus.enters_code && menus.working && !menus.shows_progress && menus.prompt.is_empty() && !t.app.progress.is_open());
    // The words in any case, with any spaces, or on lines of their own.
    type_code(&t, &key(1).words().to_uppercase().replace(' ', "\n  "));
    until("it to be tried", || can_decrypt(&t)).await;
    assert_eq!(window.get_tone(), Tone::Good);
    press(window, "Decrypt");
    t.idle().await;
    assert!(!t.app.recovery_entry.is_open() && window.get_code().is_empty());
    assert_eq!(fs::read(t.path("report.txt")).unwrap(), b"Hello");
    t.logged("Menu: decrypt “report.txt.filekey” with a recovery code");
    t.logged(&format!("Recovery code for passkey code {}.", key(1).code()));
    assert!(t.computer.prompts.get() == 0 && !t.app.progress.is_open() && !t.app.menus().enters_code);
}

pub async fn a_code_only_some_files_need() {
    let t = Test::new();
    let files = [t.locked("mine.txt", "Mine", &key(1)), t.locked("other.txt", "Other", &key(2))];
    entering(&t, &[&files[1], &files[0]]).await;
    // The code that's one long word, in capitals and in two parts.
    let code = key(1).identity().recovery_code().to_uppercase();
    type_code(&t, &format!("{}\n{}", &code[..40], &code[40..]));
    until("it to be tried", || can_decrypt(&t)).await;
    assert_eq!(status(&t), format!("Recovery code for passkey code {}. It opens 1 of the 2 files.", key(1).code()));
    press(t.app.recovery_entry.window(), "Decrypt");
    let why = "this recovery code is for a different passkey, or the file has been changed.";
    t.report_is(&[&format!("Couldn't decrypt other.txt.filekey: {why}")]).await;
    assert_eq!(fs::read(t.path("mine.txt")).unwrap(), b"Mine");
}

pub async fn a_code_is_tried_as_its_typed() {
    let t = Test::new();
    entering(&t, &[&t.locked("report.txt", "Hello", &key(1))]).await;
    let words = key(1).words();
    type_code(&t, words.rsplit_once(' ').unwrap().0);
    assert_eq!((status(&t).as_str(), can_decrypt(&t)), ("23 of 24 words.", false));
    // A whole code of another passkey's.
    type_code(&t, &key(2).words());
    until("it to be tried", || t.app.recovery_entry.window().get_tone() == Tone::Bad).await;
    assert!(status(&t).contains(&key(2).code()) && !can_decrypt(&t), "{}", status(&t));
    type_code(&t, &words);
    until("it to be tried", || can_decrypt(&t)).await;
    type_code(&t, &words[..words.len() - 3]);
    assert!(!can_decrypt(&t));
}

pub async fn a_trial_thats_overtaken_changes_nothing() {
    let t = Test::new();
    let locked = t.locked("report.txt", "Hello", &key(1));
    entering(&t, &[&locked]).await;
    let words = key(1).words();
    // The code is changed before its trial is over.
    type_code(&t, &words);
    type_code(&t, words.rsplit_once(' ').unwrap().0);
    a_moment().await;
    assert_eq!((status(&t).as_str(), can_decrypt(&t)), ("23 of 24 words.", false));
    // The window closes before its trial is over, and another opens.
    type_code(&t, &words);
    press(t.app.recovery_entry.window(), "Cancel");
    t.idle().await;
    entering(&t, &[&locked]).await;
    a_moment().await;
    assert_eq!((status(&t).as_str(), can_decrypt(&t)), ("", false));
}

pub async fn a_file_that_cant_be_read_is_told_from_a_wrong_code() {
    let t = Test::new();
    let files: Vec<PathBuf> = ["one.txt", "two.txt"].iter().map(|name| t.locked(name, "x", &key(1))).collect();
    entering(&t, &[&files[0]]).await;
    fs::remove_file(&files[0]).unwrap();
    type_code(&t, &key(1).words());
    until("it to be tried", || !status(&t).contains("Checking it")).await;
    assert_eq!(status(&t), "This file couldn't be checked. It may have been moved, or be damaged.");
    assert!(!can_decrypt(&t));
    close(t.app.recovery_entry.window());
    t.idle().await;
    let files = [t.locked("one.txt", "x", &key(1)), files[1].clone()];
    entering(&t, &[&files[0], &files[1]]).await;
    files.iter().for_each(|file| fs::remove_file(file).unwrap());
    type_code(&t, &key(1).words());
    until("it to be tried", || !status(&t).contains("Checking it")).await;
    assert_eq!(status(&t), "These files couldn't be checked. They may have been moved, or be damaged.");
    assert!(!can_decrypt(&t));
}

pub async fn cancelling_the_code_writes_nothing() {
    let t = Test::new();
    let locked = t.locked("report.txt", "Hello", &key(1));
    for closes in [false, true] {
        entering(&t, &[&locked]).await;
        type_code(&t, &key(1).words());
        if closes {
            close(t.app.recovery_entry.window());
        } else {
            press(t.app.recovery_entry.window(), "Cancel");
        }
        t.idle().await;
        a_moment().await;
        assert!(!t.app.recovery_entry.is_open() && !t.app.progress.is_open() && t.listing() == ["report.txt.filekey"]);
        assert!(t.app.recovery_entry.window().get_code().is_empty());
    }
    t.logged("Didn't decrypt “report.txt.filekey” because the recovery code window was closed.");
}

pub async fn one_code_is_typed_at_a_time() {
    let t = Test::new();
    let files = [t.locked("one.txt", "1", &key(1)), t.locked("two.txt", "2", &key(1))];
    // A second chooser was open when the first request's window came up.
    entering(&t, &[&files[0]]).await;
    type_code(&t, "abandon");
    t.app.pick(Pick::DecryptWithCode);
    t.app.pick(Pick::EnterCode);
    a_moment().await;
    assert!(!t.computer.chooses() && t.app.recovery_entry.window().get_code() == "abandon");
    t.app.pick(Pick::Stop);
    t.idle().await;
    assert!(!t.app.recovery_entry.is_open() && t.listing().len() == 2);
    t.logged("Stopped 1 job waiting for a recovery code.");

    // Two choices whose files are still being checked when the first gets its window: whichever that is.
    let mut setup = Setup::default();
    setup.switches.slow_list = Duration::from_millis(1);
    let t = setup.start();
    let files = [t.locked("one.txt", "1", &key(1)), t.locked("two.txt", "2", &key(1))];
    for file in &files {
        t.app.pick(Pick::DecryptWithCode);
        t.computer.chooser().await.choose(&[file]);
        until("the chooser to close", || !t.computer.chooses()).await;
    }
    until("the window for the code", || t.app.recovery_entry.is_open()).await;
    until("the other to be turned away", || t.app.progress.is_open()).await;
    let report = t.report().join("\n");
    let line = "” because the recovery code window is open for other files. Finish or cancel it first.";
    assert!(["one", "two"].iter().any(|name| report == format!("Didn't decrypt “{name}.txt.filekey{line}")), "{report}");
    press(t.app.progress.window(), "OK");
    assert!(t.app.recovery_entry.is_open());
    press(t.app.recovery_entry.window(), "Cancel");
    t.idle().await;
}

pub async fn a_stop_leaves_a_code_that_shows() {
    let t = shown(Setup::default()).await;
    let window = t.app.recovery_code.window();
    press(window, "Show Recovery Code");
    press(window, "Copy");
    t.app.pick(Pick::Stop);
    a_moment().await;
    // Whoever pressed it is at the computer.
    assert!(t.app.recovery_code.is_open() && words(&t).join(" ") == key(1).words() && t.computer.clipboard.borrow().is_some());
}

pub async fn a_screen_lock_takes_the_codes_away() {
    let t = shown(Setup::default()).await;
    press(t.app.recovery_code.window(), "Show Recovery Code");
    press(t.app.recovery_code.window(), "Copy");
    let locked = t.locked("report.txt", "Hello", &key(1));
    entering(&t, &[&locked]).await;
    type_code(&t, &key(1).words());
    t.app.system_stopped(StopReason::Screen);
    assert!(!t.app.recovery_code.is_open() && words(&t).is_empty() && t.computer.clipboard.borrow().is_none());
    assert!(!t.app.recovery_entry.is_open() && t.app.recovery_entry.window().get_code().is_empty());
    t.report_is(&["The screen locked, so FileKey stopped 1 job waiting for a recovery code."]).await;
    assert_eq!(t.listing(), ["report.txt.filekey"]);
}

pub async fn a_screen_lock_keeps_a_code_from_showing() {
    for (reason, why) in [(StopReason::Screen, "The screen locked"), (StopReason::Sleep, "The computer went to sleep")] {
        let t = Test::new();
        t.app.pick(Pick::ShowRecoveryCode);
        let prompt = t.prompt().await;
        t.app.system_stopped(reason);
        until("the prompt to close", || !t.computer.asks()).await;
        prompt.answer(&key(1));
        t.report_is(&[&format!("{why}, so the recovery code wasn't shown.")]).await;
        assert!(!t.app.recovery_code.is_open());
    }
}

pub async fn no_code_is_ever_logged() {
    let t = shown(Setup::default()).await;
    let window = t.app.recovery_code.window();
    press(window, "Show Recovery Code");
    press(window, "Copy");
    press(window, "Done");
    entering(&t, &[&t.locked("report.txt", "Hello", &key(1))]).await;
    type_code(&t, &key(1).words());
    until("it to be tried", || can_decrypt(&t)).await;
    press(t.app.recovery_entry.window(), "Decrypt");
    t.idle().await;
    let (log, words) = (t.app.logs.text(), key(1).words());
    let words: Vec<_> = words.split(' ').collect();
    assert!(!words.windows(2).any(|two| log.contains(&two.join(" "))) && !log.contains("fkeyrec1"), "{log}");
}
