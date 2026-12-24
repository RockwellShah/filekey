//! A person's first passkey: the setup window at the first lock, and Create Passkey… in the menu.

use crate::stand::{Asks, Gives, any, key, only};
use crate::wait::{a_moment, until};
use crate::{Setup, Test, cant_undo, close, has_buttons, press, says, shows, texts, type_into};
use filekey_app::ui::Pick;
use filekey_app::wording::StopReason;
use filekey_passkeys::Via;
use i_slint_backend_testing::ElementHandle;
use slint::platform::{PointerEventButton, WindowEvent};
use slint::{ComponentHandle, LogicalPosition};
use std::time::Duration;

fn create(name: &str) -> Asks {
    Asks::Create { name: name.into(), with_key: false }
}

/// The first lock here, with its setup window up.
async fn first_lock(setup: Setup) -> Test {
    let t = setup.start();
    t.lock(&[&t.file("report.txt", "Hello")]);
    shows(&t.app.setup, "choose").await;
    t
}

pub async fn the_first_lock_opens_the_setup_window() {
    let t = first_lock(Setup::new()).await;
    a_moment().await;
    let window = t.app.setup.window();
    assert_eq!(window.get_panel_title(), "Set Up FileKey");
    let note = "If you've used FileKey before, use that passkey instead. A new one won't open your old files.";
    assert_eq!(texts(window), ["Create a passkey to encrypt files", note, "Passkey name:"]);
    has_buttons(window, &["Use Existing Passkey", "Cancel", "Create Passkey"]);
    // No prompt before anyone chose.
    assert_eq!((t.computer.prompts.get(), t.app.menus().prompt.as_str()), (0, "Show Passkey Setup"));
    press(window, "Cancel");
    t.idle().await;
    assert!(!t.app.setup.is_open());
    t.logged("Didn't encrypt “report.txt” because passkey setup was cancelled.");
    // Closing the window is Cancel.
    t.lock(&[&t.path("report.txt")]);
    shows(&t.app.setup, "choose").await;
    close(window);
    t.idle().await;
    a_moment().await;
    assert!(!t.app.setup.is_open() && !t.app.progress.is_open() && t.listing() == ["report.txt"]);
}

pub async fn a_new_passkey_is_saved_and_then_locks() {
    let t = first_lock(Setup::new()).await;
    let window = t.app.setup.window();
    press(window, "Create Passkey");
    let save = t.prompt().await;
    assert_eq!((t.app.setup.state(), &save.asks), ("saving", &create("FileKey")));
    says(window, "Save your new passkey");
    // The prompt has the turn: nothing in the window can be pressed, and it stays.
    has_buttons(window, &[]);
    close(window);
    assert!(t.app.setup.is_open());
    save.save(&key(5), Gives::KeyLater);
    let prompt = t.prompt_after(1).await;
    assert_eq!((t.app.setup.state(), &prompt.asks), ("using", &only(&key(5))));
    says(window, "Now use it to encrypt “report.txt”.");
    prompt.answer(&key(5));
    shows(&t.app.setup, "ready").await;
    says(window, "Encrypted with your new passkey");
    says(window, "“report.txt.filekey” is next to the original.");
    has_buttons(window, &["Set Up a Backup Key…", "Show Recovery Code…", "Done"]);
    assert_eq!(key(5).read(&t.path("report.txt.filekey")), b"Hello");
    t.logged("Created a passkey, via this computer.");
    assert!(!t.app.progress.is_open());
    press(window, "Done");
    until("the window to go", || !t.app.setup.is_open()).await;
    assert!(t.saved().passkey_ready && t.saved().passkey_number == 1);
    // From now on a lock goes straight to the prompt.
    t.lock(&[&t.file("notes.txt", "Hi")]);
    assert_eq!(t.prompt_after(2).await.asks, any());
    assert!(!t.app.setup.is_open());
}

pub async fn its_recovery_code_is_one_press_away() {
    let t = first_lock(Setup::new()).await;
    press(t.app.setup.window(), "Create Passkey");
    t.prompt().await.save(&key(5).via(Via::Phone), Gives::KeyLater);
    t.prompt_after(1).await.answer(&key(5).via(Via::Phone));
    shows(&t.app.setup, "ready").await;
    press(t.app.setup.window(), "Show Recovery Code…");
    let prompt = t.prompt_after(2).await;
    assert_eq!((prompt.title.as_str(), &prompt.asks), ("Show Recovery Code", &only(&key(5).via(Via::Phone))));
    assert!(!t.app.setup.is_open());
    prompt.answer(&key(5).via(Via::Phone));
    until("the code's window", || t.app.recovery_code.is_open()).await;
    assert_eq!(t.app.recovery_code.window().get_passkey_code(), key(5).code().as_str());
}

pub async fn a_no_comes_back_to_the_first_screen() {
    let t = first_lock(Setup::new()).await;
    let window = t.app.setup.window();
    press(window, "Create Passkey");
    t.prompt().await.say_no();
    shows(&t.app.setup, "choose").await;
    press(window, "Use Existing Passkey");
    t.prompt_after(1).await.say_no();
    shows(&t.app.setup, "choose").await;
    press(window, "Cancel");
    t.idle().await;
    assert!(!t.app.setup.is_open() && !t.app.progress.is_open() && t.listing() == ["report.txt"]);
    assert!(!t.saved().passkey_ready && t.saved().passkey_number == 0);
}

pub async fn a_passkey_that_doesnt_work_isnt_used() {
    let t = first_lock(Setup::new()).await;
    let window = t.app.setup.window();
    press(window, "Create Passkey");
    t.prompt().await.save(&key(5).via(Via::Phone), Gives::NoKey);
    shows(&t.app.setup, "failed").await;
    says(window, "This passkey can't be used");
    let why = "Your passkey was saved on that phone or tablet, but it doesn't work with FileKey.";
    says(window, &format!("{why} Try again and save it somewhere else. You can delete the one you just saved."));
    has_buttons(window, &["Use Existing Passkey", "Cancel", "Try Again"]);
    // It took its number, though.
    assert_eq!((window.get_name().as_str(), t.saved().passkey_number, t.saved().passkey_ready), ("FileKey 2", 1, false));
    press(window, "Try Again");
    let save = t.prompt_after(1).await;
    assert_eq!(save.asks, create("FileKey 2"));
    save.save(&key(6), Gives::KeyLater);
    t.prompt_after(2).await.answer(&key(6));
    shows(&t.app.setup, "ready").await;
    assert_eq!(key(6).read(&t.path("report.txt.filekey")), b"Hello");
}

pub async fn a_save_that_fails_says_why() {
    let t = first_lock(Setup::new()).await;
    let window = t.app.setup.window();
    press(window, "Create Passkey");
    t.prompt().await.fail("passkey_failed", "the security key is full");
    shows(&t.app.setup, "failed").await;
    assert_eq!(texts(window)[..2], ["Couldn't create a passkey", "The passkey wasn't saved. The security key is full."]);
    t.logged("Couldn't create a passkey. The security key is full.");
    assert_eq!((window.get_name().as_str(), t.saved().passkey_number), ("FileKey", 0));
    // Use Existing Passkey is there still.
    press(window, "Use Existing Passkey");
    t.prompt_after(1).await.answer(&key(1));
    t.idle().await;
    assert!(!t.app.setup.is_open() && t.path("report.txt.filekey").exists());
}

pub async fn an_existing_passkey_locks_and_the_window_goes() {
    let t = first_lock(Setup::new()).await;
    let window = t.app.setup.window();
    press(window, "Use Existing Passkey");
    let prompt = t.prompt().await;
    assert_eq!((t.app.setup.state(), &prompt.asks), ("existing", &any()));
    has_buttons(window, &[]);
    prompt.answer(&key(1).via(Via::SecurityKey));
    t.idle().await;
    assert!(!t.app.setup.is_open() && !t.app.progress.is_open());
    assert_eq!(key(1).read(&t.path("report.txt.filekey")), b"Hello");
    let saved = t.saved();
    // It isn't one of FileKey's own, so it took no number.
    assert_eq!((saved.passkey_ready, saved.passkey_number, saved.last_key_passkey()), (true, 0, Some(key(1).id)));
}

pub async fn only_prompts_have_a_time_limit() {
    let mut setup = Setup::new();
    setup.times.prompt = Duration::from_millis(60);
    let t = first_lock(setup).await;
    a_moment().await;
    a_moment().await;
    a_moment().await;
    assert_eq!(t.app.setup.state(), "choose");
    press(t.app.setup.window(), "Create Passkey");
    t.prompt().await;
    until("its time to be up", || !t.computer.asks()).await;
    let why = "because the passkey prompt closed after 0.06 seconds with no answer.";
    t.report_is(&[&format!("Didn't encrypt “report.txt” {why}")]).await;
    assert!(!t.app.setup.is_open() && t.listing() == ["report.txt"]);
}

pub async fn saving_has_none_where_its_window_cant_be_closed() {
    let mut setup = Setup::new();
    setup.times.prompt = Duration::from_millis(60);
    let t = first_lock(setup).await;
    t.computer.save_can_stay_open.set(true);
    press(t.app.setup.window(), "Create Passkey");
    let save = t.prompt().await;
    a_moment().await;
    save.move_on();
    a_moment().await;
    a_moment().await;
    a_moment().await;
    assert!(t.computer.asks() && t.app.setup.state() == "saving");
    save.save(&key(5), Gives::KeyLater);
    // The prompt after it can be closed, so that has one.
    t.prompt_after(1).await;
    shows(&t.app.setup, "ready").await;
    assert!(t.saved().passkey_ready && t.listing() == ["report.txt"]);
}

pub async fn such_a_save_can_be_stopped_from_the_menu() {
    let t = Setup::new().start();
    t.computer.save_can_stay_open.set(true);
    t.app.pick(Pick::CreatePasskey);
    shows(&t.app.setup, "offer").await;
    press(t.app.setup.window(), "Create Passkey");
    let save = t.prompt().await;
    assert!(t.app.menus().working);
    // Only for as long as that window is up: FileKey's own has Cancel.
    save.say_no();
    shows(&t.app.setup, "offer").await;
    assert!(!t.app.menus().working);
    press(t.app.setup.window(), "Create Passkey");
    t.prompt_after(1).await;
    assert!(t.app.menus().working);
    t.app.pick(Pick::Stop);
    t.idle().await;
    assert!(!t.app.setup.is_open());
    t.logged("Creating a passkey stopped.");
}

pub async fn a_new_passkey_that_isnt_used_leaves_the_file() {
    for says_no in [true, false] {
        let mut setup = Setup::new();
        setup.times.prompt = Duration::from_millis(if says_no { 60_000 } else { 60 });
        let t = first_lock(setup).await;
        press(t.app.setup.window(), "Create Passkey");
        t.prompt().await.save(&key(5), Gives::KeyLater);
        let prompt = t.prompt_after(1).await;
        if says_no {
            prompt.say_no();
        }
        shows(&t.app.setup, "ready").await;
        let why = if says_no { "was cancelled." } else { "closed after 0.06 seconds with no answer." };
        let why = format!("Your new passkey is saved, but “report.txt” wasn't encrypted because the passkey prompt {why}");
        assert_eq!(texts(t.app.setup.window())[..2], ["Your passkey is ready", &why]);
        t.idle().await;
        // The setup window says it all.
        a_moment().await;
        assert!(!t.app.progress.is_open() && t.listing() == ["report.txt"] && t.saved().passkey_ready);
        press(t.app.setup.window(), "Done");
        until("the window to go", || !t.app.setup.is_open()).await;
    }
}

pub async fn a_first_lock_of_which_only_some_is_done() {
    let t = Setup::new().start();
    let (one, two) = (t.file("one.txt", "1"), t.file("two.txt", "2"));
    t.lock(&[&one, &two, &t.locked("three.txt", "3", &key(1))]);
    shows(&t.app.setup, "choose").await;
    press(t.app.setup.window(), "Create Passkey");
    t.prompt().await.save(&key(5), Gives::KeyLater);
    let prompt = t.prompt_after(1).await;
    std::fs::remove_file(&two).unwrap();
    prompt.answer(&key(5));
    shows(&t.app.setup, "ready").await;
    // Not a word about deleting the originals.
    let detail = "Encrypted 1 of 3 items. The other FileKey window says why the rest weren't.";
    assert_eq!(texts(t.app.setup.window())[..2], ["Your passkey is ready", detail]);
    t.idle().await;
    until("the report", || t.app.progress.is_open()).await;
    let report = t.report();
    assert!(report.len() == 2 && report[1].starts_with("Couldn't encrypt two.txt: "), "{report:?}");
}

pub async fn an_unlock_never_opens_the_setup_window() {
    let t = Setup::new().start();
    t.unlock(&[&t.locked("report.txt", "Hello", &key(1))]);
    let prompt = t.prompt().await;
    assert!(prompt.asks == any() && !t.app.setup.is_open());
    prompt.answer(&key(1));
    t.idle().await;
    assert!(t.path("report.txt").exists() && t.saved().passkey_ready);
    // And neither does a lock, now that one has answered.
    t.lock(&[&t.file("notes.txt", "Hi")]);
    t.prompt_after(1).await.answer(&key(1));
    t.idle().await;
    assert!(!t.app.setup.is_open());
}

pub async fn a_passkey_from_the_menu_locks_nothing() {
    // With one already, it asks whether another is wanted.
    let t = Test::new();
    t.app.pick(Pick::CreatePasskey);
    shows(&t.app.setup, "another").await;
    let window = t.app.setup.window();
    assert_eq!(window.get_panel_title(), "Create Passkey");
    assert_eq!(texts(window)[0], "Create another passkey?");
    has_buttons(window, &["Cancel", "Create Passkey"]);
    press(window, "Cancel");
    until("the window to go", || !t.app.setup.is_open()).await;
    assert_eq!(t.computer.prompts.get(), 0);
    t.logged("Didn't create a passkey because passkey setup was cancelled.");

    let t = Setup::new().start();
    t.app.pick(Pick::CreatePasskey);
    shows(&t.app.setup, "offer").await;
    let window = t.app.setup.window();
    press(window, "Create Passkey");
    t.prompt().await.save(&key(5), Gives::KeyLater);
    shows(&t.app.setup, "ready").await;
    assert_eq!(texts(window)[..2], ["Your passkey is ready", "It's called “FileKey”."]);
    has_buttons(window, &["Show Recovery Code…", "Done"]);
    // It's done with the passkey: others get their turn while the window is up.
    assert!(!t.app.is_waiting());
    press(window, "Done");
    until("the window to go", || !t.app.setup.is_open()).await;
    assert!(t.computer.prompts.get() == 1 && t.saved().passkey_ready && !t.app.progress.is_open());
}

pub async fn a_name_of_the_persons_own() {
    let t = first_lock(Setup::new()).await;
    let window = t.app.setup.window();
    assert_eq!(window.get_name(), "FileKey");
    type_into(window, "Passkey name", "  My\nlaptop's key, with a name that goes on and on and on ");
    let name = window.get_name();
    assert!(name.chars().count() == 40 && !name.contains('\n'), "{name:?}");
    type_into(window, "Passkey name", "  My laptop ");
    press(window, "Create Passkey");
    let save = t.prompt().await;
    assert_eq!(save.asks, create("My laptop"));
    // It stays through a save that FileKey can't use, which takes its number all the same.
    save.save(&key(5), Gives::NoKey);
    shows(&t.app.setup, "failed").await;
    assert_eq!((window.get_name().as_str(), window.get_usual_name().as_str()), ("  My laptop ", "FileKey 2"));
    // An empty box is the usual name.
    type_into(window, "Passkey name", "   ");
    press(window, "Try Again");
    assert_eq!(t.prompt_after(1).await.asks, create("FileKey 2"));
}

pub async fn a_box_cant_undo() {
    let t = Setup::new().start();
    t.app.pick(Pick::CreatePasskey);
    shows(&t.app.setup, "offer").await;
    let window = t.app.setup.window();
    type_into(window, "Passkey name", "");
    let name = ElementHandle::find_by_accessible_label(window, "Passkey name").next().unwrap();
    let (at, size) = (name.absolute_position(), name.size());
    let position = LogicalPosition::new(at.x + size.width / 2.0, at.y + size.height / 2.0);
    let button = PointerEventButton::Left;
    window.window().dispatch_event(WindowEvent::PointerPressed { position, button });
    window.window().dispatch_event(WindowEvent::PointerReleased { position, button });
    cant_undo(window, || window.get_name());
}

pub async fn the_usual_name_counts_what_was_saved() {
    let t = Setup::new().start();
    for (number, name) in [(1, "FileKey"), (2, "FileKey 2"), (3, "FileKey 3")] {
        t.app.pick(Pick::CreatePasskey);
        shows(&t.app.setup, if number == 1 { "offer" } else { "another" }).await;
        assert_eq!(t.app.setup.window().get_name(), name);
        press(t.app.setup.window(), "Create Passkey");
        let save = t.prompt_after(number - 1).await;
        assert_eq!(save.asks, create(name));
        save.save(&key(number as u8), Gives::KeyLater);
        shows(&t.app.setup, "ready").await;
        press(t.app.setup.window(), "Done");
        until("the window to go", || !t.app.setup.is_open()).await;
    }
}

/// A passkey is made from the menu, and its last screen is up.
async fn made(t: &Test, prompts: usize) {
    t.app.pick(Pick::CreatePasskey);
    until("its window", || t.app.setup.is_open()).await;
    press(t.app.setup.window(), "Create Passkey");
    t.prompt_after(prompts).await.save(&key(5), Gives::KeyLater);
    shows(&t.app.setup, "ready").await;
}

pub async fn a_recovery_code_thats_open_goes_for_the_new_passkeys() {
    let t = Test::new();
    t.app.pick(Pick::ShowRecoveryCode);
    t.prompt().await.answer(&key(1));
    until("a code", || t.app.recovery_code.is_open()).await;
    made(&t, 1).await;
    press(t.app.setup.window(), "Show Recovery Code…");
    let prompt = t.prompt_after(2).await;
    assert!(prompt.asks == only(&key(5)) && !t.app.recovery_code.is_open());
    prompt.answer(&key(5));
    until("the new one's code", || t.app.recovery_code.is_open()).await;
    assert_eq!(t.app.recovery_code.window().get_passkey_code(), key(5).code().as_str());
}

pub async fn a_recovery_code_thats_on_its_way_doesnt() {
    let t = Test::new();
    made(&t, 0).await;
    t.app.pick(Pick::ShowRecoveryCode);
    t.prompt_after(1).await;
    press(t.app.setup.window(), "Show Recovery Code…");
    until("the window to go", || !t.app.setup.is_open()).await;
    t.prompt().await.answer(&key(1));
    until("a code", || t.app.recovery_code.is_open()).await;
    t.report_is(&[
        "Didn't show the new passkey's recovery code, since another was waiting. Once that one's closed, choose Recovery > Show \
                   Recovery Code in the FileKey menu.",
    ])
    .await;
    assert_eq!((t.computer.prompts.get(), t.app.recovery_code.window().get_passkey_code().as_str()), (2, key(1).code().as_str()));
}

pub async fn create_passkey_waits_its_turn_once() {
    let t = Test::new();
    t.lock(&[&t.file("report.txt", "Hello")]);
    let prompt = t.prompt().await;
    t.app.pick(Pick::CreatePasskey);
    t.app.pick(Pick::CreatePasskey);
    a_moment().await;
    assert!(!t.app.setup.is_open());
    prompt.answer(&key(1));
    until("the setup window", || t.app.setup.is_open()).await;
    // Again brings it forward.
    t.app.pick(Pick::CreatePasskey);
    press(t.app.setup.window(), "Cancel");
    until("the window to go", || !t.app.setup.is_open()).await;
    a_moment().await;
    assert!(!t.app.setup.is_open() && !t.app.is_waiting());
}

pub async fn a_screen_lock_closes_the_setup_window() {
    let t = first_lock(Setup::new()).await;
    t.app.system_stopped(StopReason::Screen);
    t.idle().await;
    assert!(!t.app.setup.is_open() && t.listing() == ["report.txt"]);
    t.report_is(&["The screen locked, so FileKey stopped 1 job waiting for your passkey."]).await;
    // Create Passkey… too, which is no job.
    t.app.pick(Pick::CreatePasskey);
    until("the setup window", || t.app.setup.is_open()).await;
    t.app.system_stopped(StopReason::Sleep);
    t.report_is(&["The computer went to sleep, so creating a passkey stopped."]).await;
    assert!(!t.app.setup.is_open() && !t.app.is_waiting());
}

const NOTE: &str = "If you lose your new passkey, you'll need a backup key or its recovery code to open your files. Both are under Recovery \
                    in the FileKey menu.";

pub async fn a_setup_cut_short_says_what_losing_the_passkey_means() {
    // The lock itself goes on when the screen locks, but its window goes.
    let t = first_lock(Setup::new()).await;
    t.gate.close("publish");
    press(t.app.setup.window(), "Create Passkey");
    t.prompt().await.save(&key(5), Gives::KeyLater);
    t.prompt_after(1).await.answer(&key(5));
    t.gate.is_reached().await;
    assert_eq!(t.app.setup.state(), "locking");
    t.app.system_stopped(StopReason::Screen);
    assert!(!t.app.setup.is_open());
    t.gate.open();
    t.report_is(&[NOTE]).await;
    a_moment().await;
    assert!(!t.app.setup.is_open() && t.path("report.txt.filekey").exists());
    assert!(t.log().iter().all(|line| !line.contains("report")), "{:?}", t.log());
    // It isn't locked yet.
    let t = first_lock(Setup::new()).await;
    press(t.app.setup.window(), "Create Passkey");
    t.prompt().await.save(&key(5), Gives::KeyLater);
    t.prompt_after(1).await;
    t.app.system_stopped(StopReason::Screen);
    t.report_is(&["The screen locked, so FileKey stopped 1 job waiting for your passkey.", NOTE]).await;
    assert_eq!(t.listing(), ["report.txt"]);
    // Nobody has pressed anything on the last screen, after a first lock and after Create Passkey….
    let t = first_lock(Setup::new()).await;
    press(t.app.setup.window(), "Create Passkey");
    t.prompt().await.save(&key(5), Gives::KeyLater);
    t.prompt_after(1).await.answer(&key(5));
    shows(&t.app.setup, "ready").await;
    let other = Setup::new().start();
    made(&other, 0).await;
    for t in [t, other] {
        t.app.system_stopped(StopReason::Sleep);
        assert!(!t.app.setup.is_open());
        t.report_is(&[NOTE]).await;
    }
}

/// Create Passkey… from the menu, or the first lock, is at its prompt, whose passkey is saved although it's stopped.
async fn saving_late(from_menu: bool, setup: Setup) -> Test {
    let t = if from_menu { setup.start() } else { first_lock(setup).await };
    if from_menu {
        t.app.pick(Pick::CreatePasskey);
        shows(&t.app.setup, "offer").await;
    }
    t.computer.saves_late.set(true);
    press(t.app.setup.window(), "Create Passkey");
    t.prompt().await;
    t
}

pub async fn a_passkey_thats_saved_just_as_its_stopped_counts() {
    for (from_menu, reason) in [(true, StopReason::Screen), (true, StopReason::Stop), (false, StopReason::Sleep), (false, StopReason::Stop)]
    {
        let t = saving_late(from_menu, Setup::new()).await;
        let save = t.prompt().await;
        if reason == StopReason::Stop {
            t.app.pick(Pick::Stop)
        } else {
            t.app.system_stopped(reason)
        }
        a_moment().await;
        // Whoever stopped it sees nothing of it any more.
        assert!(!t.app.setup.is_open() && !t.app.is_waiting());
        save.save(&key(5), Gives::KeyLater);
        until("it to be known", || t.saved().passkey_ready).await;
        let mut report = Vec::new();
        if reason != StopReason::Stop {
            if !from_menu {
                report.push("The computer went to sleep, so FileKey stopped 1 job waiting for your passkey.");
            }
            report.push(NOTE);
            t.report_is(&report).await;
        }
        t.idle().await;
        a_moment().await;
        t.logged("Created a passkey, via this computer.");
        let log = t.log();
        assert!(!log.iter().any(|line| line.contains("creating a passkey stopped") || line.starts_with("Creating")), "{log:?}");
        assert!(!t.app.setup.is_open() && !t.app.progress.is_open() && t.saved().passkey_number == 1);
        // The next lock asks for it, and doesn't offer another.
        t.lock(&[&t.file("notes.txt", "Hi")]);
        assert_eq!(t.prompt_after(1).await.asks, any());
        assert!(!t.app.setup.is_open());
    }
}

pub async fn one_that_doesnt_work_is_told_of_even_then() {
    let t = saving_late(true, Setup::new()).await;
    let save = t.prompt().await;
    t.app.system_stopped(StopReason::Screen);
    save.save(&key(5), Gives::NoKey);
    t.report_is(&["The screen locked, so creating a passkey stopped."]).await;
    t.logged("Your passkey was saved, but it doesn't work with FileKey.");
    assert_eq!((t.app.setup.is_open(), t.saved().passkey_ready, t.saved().passkey_number), (false, false, 1));
}

pub async fn one_thats_saved_just_as_its_time_is_up_counts() {
    for from_menu in [true, false] {
        let mut setup = Setup::new();
        setup.times.prompt = Duration::from_millis(60);
        let t = saving_late(from_menu, setup).await;
        let save = t.prompt().await;
        until("its time to be up", || !t.computer.asks()).await;
        save.save(&key(5), Gives::KeyLater);
        shows(&t.app.setup, "ready").await;
        let detail = match from_menu {
            true => "It's called “FileKey”.",
            false => {
                "Your new passkey is saved, but “report.txt” wasn't encrypted because the passkey prompt closed after 0.06 seconds with no \
                 answer."
            }
        };
        assert_eq!(texts(t.app.setup.window())[..2], ["Your passkey is ready", detail]);
        t.idle().await;
        assert!(t.saved().passkey_ready && !t.app.progress.is_open() && t.computer.prompts.get() == 1);
    }
}
