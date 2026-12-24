//! The screen locking, the computer going to sleep, FileKey quitting, and what a crash left behind.

use crate::stand::key;
use crate::wait::{a_moment, until};
use crate::{Setup, Test, has_buttons, press, texts};
use filekey_app::errand::Errand;
use filekey_app::ui::Pick;
use filekey_app::wording::StopReason;
use std::cell::Cell;
use std::fs;
use std::rc::Rc;
use std::time::{Duration, Instant};

pub async fn a_screen_lock_clears_what_named_files() {
    let t = Test::new();
    t.lock(&[&t.locked("secret plans.txt", "x", &key(1))]);
    until("the report", || t.app.progress.is_open()).await;
    t.app.system_stopped(StopReason::Screen);
    until("the window to go", || !t.app.progress.is_open()).await;
    assert!(t.report().is_empty() && t.log().is_empty());
}

pub async fn a_screen_lock_leaves_word_of_what_failed() {
    let t = Test::new();
    let files = [t.locked("secret plans.txt", "x", &key(1)), t.file("moved.txt", "1"), t.file("two.txt", "2")];
    t.lock(&[&files[0], &files[1], &files[2]]);
    let prompt = t.prompt().await;
    fs::remove_file(&files[1]).unwrap();
    t.gate.close("publish");
    prompt.answer(&key(1));
    t.gate.is_reached().await;
    let said = t.report();
    assert!(said.len() == 2 && said[0].contains("secret plans.txt") && said[1].contains("moved.txt"), "{said:?}");
    // How the rest goes may need no word, so these two would be all that's ever said of them.
    t.app.system_stopped(StopReason::Screen);
    let left = ["Couldn't encrypt a file (already_locked).", "Couldn't encrypt a file (not_found)."];
    assert_eq!((t.report(), t.log()), (left.map(String::from).to_vec(), left.map(String::from).to_vec()));
    t.gate.open();
    t.idle().await;
    // They stay through the next one too.
    t.app.system_stopped(StopReason::Screen);
    t.report_is(&left).await;
    assert!(t.path("two.txt.filekey").exists());
}

pub async fn sleep_stops_work_and_says_so() {
    let t = Test::new();
    t.gate.close("destination");
    t.lock(&[&t.file("report.txt", "Hello")]);
    t.prompt().await.answer(&key(1));
    t.gate.is_reached().await;
    t.app.system_stopped(StopReason::Sleep);
    t.gate.open();
    t.report_is(&["The computer went to sleep, so FileKey stopped 1 job in progress."]).await;
    assert!(t.listing() == ["report.txt"] && t.leaves_nothing());
}

pub async fn sleep_and_a_screen_lock_stop_what_waits_for_the_person() {
    for (reason, why) in [(StopReason::Screen, "The screen locked"), (StopReason::Sleep, "The computer went to sleep")] {
        let t = Test::new();
        t.lock(&[&t.file("report.txt", "Hello")]);
        t.prompt().await;
        t.app.system_stopped(reason);
        t.report_is(&[&format!("{why}, so FileKey stopped 1 job waiting for your passkey.")]).await;
        assert!(t.listing() == ["report.txt"] && !t.computer.asks());
    }
}

pub async fn work_goes_on_when_the_screen_locks() {
    for locks in [true, false] {
        let t = Test::new();
        t.gate.close("publish");
        if locks {
            t.lock(&[&t.file("one.txt", "1"), &t.file("two.txt", "2")]);
        } else {
            t.unlock(&[&t.locked("one.txt", "1", &key(1)), &t.locked("two.txt", "2", &key(1))]);
        }
        t.prompt().await.answer(&key(1));
        t.gate.is_reached().await;
        // One that has no key yet stops, and nothing else.
        t.lock(&[&t.file("later.txt", "3")]);
        t.prompt_after(1).await;
        t.app.system_stopped(StopReason::Screen);
        assert_eq!(t.rows(), ["Saving a file (1 of 2)…"]);
        t.gate.open();
        let stopped = "The screen locked, so FileKey stopped 1 job waiting for your passkey.";
        t.report_is(&[stopped]).await;
        assert_eq!((t.listing().len(), t.path("later.txt.filekey").exists(), t.leaves_nothing()), (5, false, true));
        let log = t.log();
        let done = if locks { "Encrypted a file (" } else { "Decrypted a file (" };
        assert!(log.len() == 3 && log[0] == stopped && log[1..].iter().all(|line| line.starts_with(done)), "{log:?}");
        // Whatever comes next has its names again.
        if locks {
            fs::remove_file(t.path("two.txt")).unwrap();
            t.unlock(&[&t.path("two.txt.filekey")]);
            t.prompt_after(2).await.answer(&key(1));
            t.idle().await;
            t.logged("Decrypted two.txt.filekey → two.txt");
        }
        assert_eq!(fs::read_to_string(t.path("two.txt")).unwrap(), "2");
    }
}

pub async fn sleep_and_then_a_screen_lock_keep_the_note() {
    let t = Test::new();
    t.lock(&[&t.file("report.txt", "Hello"), &t.locked("other.txt", "x", &key(1))]);
    t.prompt().await;
    t.app.system_stopped(StopReason::Sleep);
    t.app.system_stopped(StopReason::Screen);
    t.report_is(&["The computer went to sleep, so FileKey stopped 1 job waiting for your passkey."]).await;
    assert_eq!(t.log().len(), 1, "{:?}", t.log());
}

pub async fn a_stop_too_late_to_stop_a_file_says_so() {
    // The screen locks before the stop, once that's been told of, or not at all.
    for (has_locked, will_lock) in [(false, false), (true, false), (false, true)] {
        for locks in [true, false] {
            let t = Test::new();
            t.gate.close("published");
            if locks {
                t.lock(&[&t.file("one.txt", "1"), &t.file("two.txt", "2")]);
            } else {
                t.unlock(&[&t.locked("one.txt", "1", &key(1)), &t.locked("two.txt", "2", &key(1))]);
            }
            t.prompt().await.answer(&key(1));
            t.gate.is_reached().await;
            if has_locked {
                t.app.system_stopped(StopReason::Screen);
            }
            t.app.pick(Pick::Stop);
            t.gate.open();
            let (done, name) = if locks { ("Encrypted", "one.txt") } else { ("Decrypted", "one.txt.filekey") };
            if will_lock {
                until("the report", || !t.report().is_empty()).await;
                assert!(t.report()[0].contains(name));
                t.app.system_stopped(StopReason::Screen);
            }
            let is_nameless = has_locked || will_lock;
            let name = if is_nameless { "a file" } else { name };
            t.report_is(&[&format!("{done} {name} anyway, since it was almost done.")]).await;
            let names_it = t.log().iter().any(|line| line.contains("one.txt"));
            assert_eq!(names_it, !is_nameless, "{:?}", t.log());
            // The one that was done stays, and the next never starts.
            assert_eq!((t.listing().len(), t.leaves_nothing()), (3, true));
        }
    }
}

pub async fn a_stop_lets_the_computer_sleep() {
    let t = Test::new();
    t.gate.close("publish");
    t.lock(&[&t.file("report.txt", "Hello")]);
    t.prompt().await.answer(&key(1));
    t.gate.is_reached().await;
    // Not only once the disk has answered, which may never be.
    assert_eq!(t.computer.awake.borrow().len(), 1);
    t.app.pick(Pick::Stop);
    assert!(t.computer.awake.borrow().is_empty() && t.app.menus().working);
}

pub async fn stopped_work_that_ends_after_a_screen_lock_names_nothing() {
    let mut setup = Setup::default();
    setup.times.quick_work = Duration::from_millis(20);
    let t = setup.start();
    t.gate.close("publish");
    t.lock(&[&t.file("report.txt", "Hello")]);
    t.prompt().await.answer(&key(1));
    until("the window", || t.app.progress.is_open()).await;
    t.app.pick(Pick::Stop);
    t.app.system_stopped(StopReason::Screen);
    a_moment().await;
    assert_eq!(texts(t.app.progress.window()), ["Stopping…"]);
    has_buttons(t.app.progress.window(), &["Stop"]);
    t.gate.open();
    until("the window to go", || !t.app.progress.is_open()).await;
    assert!(t.listing() == ["report.txt"] && t.report().is_empty() && t.log().is_empty());
}

/// Tells once FileKey can go.
fn quits(t: &Test) -> Rc<Cell<bool>> {
    let quit = Rc::new(Cell::new(false));
    let told = quit.clone();
    t.app.on_quit(move |()| told.set(true));
    quit
}

pub async fn quitting_waits_for_what_was_written_to_go() {
    let t = Test::new();
    let quit = quits(&t);
    t.gate.close("publish");
    t.unlock(&[&t.locked("report.txt", "Hello", &key(1))]);
    t.prompt().await.answer(&key(1));
    t.gate.is_reached().await;
    t.app.pick(Pick::Quit);
    a_moment().await;
    assert!(!quit.get());
    // Nothing new starts.
    t.app.pick(Pick::Logs);
    t.lock(&[&t.file("late.txt", "x")]);
    assert!(!t.app.logs.is_open() && !t.computer.asks());
    t.gate.open();
    until("it to quit", || quit.get()).await;
    assert!(t.listing() == ["late.txt", "report.txt.filekey"] && t.leaves_nothing());
    t.logged("Stopped 1 job in progress.");

    // With nothing to do, at once.
    let t = Test::new();
    let quit = quits(&t);
    t.app.pick(Pick::ShowRecoveryCode);
    t.prompt().await.answer(&key(1));
    until("a code", || t.app.recovery_code.is_open()).await;
    press(t.app.recovery_code.window(), "Show Recovery Code");
    press(t.app.recovery_code.window(), "Copy");
    t.app.quit();
    until("it to quit", || quit.get()).await;
    assert!(t.computer.clipboard.borrow().is_none() && !t.app.recovery_code.is_open());
}

pub async fn quitting_doesnt_wait_forever() {
    let mut setup = Setup::default();
    setup.times.quit = Duration::from_millis(80);
    let t = setup.start();
    let quit = quits(&t);
    t.gate.close("publish");
    t.unlock(&[&t.locked("report.txt", "Hello", &key(1))]);
    t.prompt().await.answer(&key(1));
    t.gate.is_reached().await;
    let asked = Instant::now();
    t.app.quit();
    until("it to quit", || quit.get()).await;
    assert!(asked.elapsed() >= Duration::from_millis(80) && !t.path("report.txt").exists());
}

pub async fn quitting_waits_for_a_security_key_to_hear_of_it() {
    for hears in [true, false] {
        let mut setup = Setup::default();
        setup.times.let_go = Duration::from_millis(if hears { 60_000 } else { 80 });
        let t = setup.start();
        let quit = quits(&t);
        t.lock(&[&t.file("report.txt", "Hello")]);
        t.prompt().await;
        t.computer.still_asks.set(true);
        let asked = Instant::now();
        t.app.quit();
        if hears {
            a_moment().await;
            assert!(!quit.get());
            t.computer.still_asks.set(false);
        }
        until("it to quit", || quit.get()).await;
        assert!(hears || asked.elapsed() >= Duration::from_millis(80));
    }
}

pub async fn quitting_waits_until_a_code_is_off_the_clipboard() {
    for goes in [true, false] {
        let mut setup = Setup::default();
        setup.times.quit = Duration::from_millis(if goes { 60_000 } else { 80 });
        let t = setup.start();
        let quit = quits(&t);
        t.app.pick(Pick::ShowRecoveryCode);
        t.prompt().await.answer(&key(1));
        until("a code", || t.app.recovery_code.is_open()).await;
        press(t.app.recovery_code.window(), "Show Recovery Code");
        press(t.app.recovery_code.window(), "Copy");
        t.computer.clipboard_is_held.set(true);
        t.app.quit();
        if goes {
            a_moment().await;
            assert!(!quit.get());
            t.computer.clipboard_is_held.set(false);
        }
        until("it to quit", || quit.get()).await;
        assert_eq!(t.computer.clipboard.borrow().is_none(), goes);
    }
}

pub async fn a_launch_removes_what_a_crash_left() {
    let t = Test::new();
    t.crash();
    assert!(!t.leaves_nothing() && t.listing().len() == 2);
    t.app.launch(Errand::Login, true);
    until("the leftover to go", || t.leaves_nothing()).await;
    until("it to say so", || t.log().iter().any(|line| line == "Removed 1 leftover temporary item.")).await;
    assert_eq!(t.listing(), ["photos.zip.filekey"]);
}

pub async fn a_launch_without_its_folder_says_so() {
    let t = Test::new();
    t.app.launch(Errand::Login, false);
    t.logged("FileKey can't write to its own folder, so it can't encrypt or decrypt files.");
}

pub async fn nothing_names_files_between_launches() {
    let t = Test::new();
    t.lock(&[&t.file("secret plans.txt", "Hello")]);
    t.prompt().await.answer(&key(1));
    t.idle().await;
    for file in fs::read_dir(t.settings()).unwrap() {
        let text = fs::read_to_string(file.unwrap().path()).unwrap();
        assert!(!text.contains("secret") && !text.contains(&key(1).code()), "{text}");
    }
}
