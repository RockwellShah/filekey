//! Set Up a Backup Key…, and what its recovery file opens.

use crate::stand::{Asks, Gives, Key, any, key, only};
use crate::wait::{a_moment, until};
use crate::{Test, close, has_buttons, press, says, shows, texts, type_into};
use filekey_app::computer::Choosing;
use filekey_app::ui::Pick;
use filekey_app::wording::StopReason;
use filekey_passkeys::Via;
use std::fs;
use std::path::PathBuf;

const FILE: &str = "FileKey recovery code.txt.filekey";

/// The setup is under way, and its folder is chosen.
async fn begun(t: &Test) {
    t.app.pick(Pick::SetUpBackupKey);
    shows(&t.app.backup, "intro").await;
    press(t.app.backup.window(), "Continue");
    fs::create_dir_all(t.path("Safe")).unwrap();
    t.computer.chooser().await.choose(&[&t.path("Safe")]);
    shows(&t.app.backup, "main-ask").await;
    press(t.app.backup.window(), "Continue");
}

/// `main` is the passkey to back up, and the window asks for the backup key.
async fn named(t: &Test, main: &Key) {
    begun(t).await;
    let prompt = t.prompt_after(0).await;
    assert_eq!((t.app.backup.state(), &prompt.asks), ("main", &any()));
    prompt.answer(main);
    shows(&t.app.backup, "name").await;
}

/// `backup` is saved, and gives its key. The window asks for the check.
async fn saved(t: &Test, main: &Key, backup: &Key) {
    named(t, main).await;
    press(t.app.backup.window(), "Create Backup Key");
    t.prompt_after(1).await.save(backup, Gives::KeyNow);
    shows(&t.app.backup, "check-ask").await;
}

/// It's all set up, with `backup` for `main`.
async fn done(t: &Test, main: &Key, backup: &Key) -> PathBuf {
    saved(t, main, backup).await;
    press(t.app.backup.window(), "Continue");
    t.prompt_after(2).await.answer(backup);
    shows(&t.app.backup, "done").await;
    press(t.app.backup.window(), "Done");
    until("the window to go", || !t.app.backup.is_open()).await;
    t.path("Safe").join(FILE)
}

/// What the person sees in the folder that they chose. On Windows, the file is there before it has its name, but hidden.
fn safe(t: &Test) -> Vec<String> {
    let mut names = everything_in_safe(t);
    names.retain(|name| !name.starts_with("~filekey-"));
    names
}

fn everything_in_safe(t: &Test) -> Vec<String> {
    let mut names: Vec<_> = fs::read_dir(t.path("Safe")).unwrap().map(|item| item.unwrap().file_name().into_string().unwrap()).collect();
    names.sort();
    names
}

pub async fn a_backup_key_and_its_recovery_file() {
    let t = Test::new();
    t.app.pick(Pick::SetUpBackupKey);
    shows(&t.app.backup, "intro").await;
    let window = t.app.backup.window();
    assert_eq!(texts(window)[..2], ["Set up a backup", "If you lose your passkey, these two get you back in."]);
    says(window, "It contains your recovery code, encrypted with your backup key.");
    has_buttons(window, &["Cancel", "Continue"]);
    // Its windows can wait for a disk with nothing to press, so Stop is there.
    assert!(t.app.menus().working && !t.app.menus().shows_progress);
    press(window, "Continue");
    let chooser = t.computer.chooser().await;
    assert_eq!((chooser.chooser.what, chooser.chooser.button), (Choosing::Folder, "Save Here"));
    assert_eq!(t.app.backup.state(), "choose-folder");
    fs::create_dir(t.path("Safe")).unwrap();
    chooser.choose(&[&t.path("Safe")]);
    shows(&t.app.backup, "main-ask").await;
    says(window, "Use the passkey you encrypt your files with. It's the one you're backing up.");
    // Each prompt has a window first, which says what it's for.
    assert_eq!(t.computer.prompts.get(), 0);
    press(window, "Continue");
    let prompt = t.prompt().await;
    assert_eq!((prompt.title.as_str(), t.app.menus().prompt.as_str()), ("Set Up a Backup Key", "Show Backup Key Setup"));
    has_buttons(window, &[]);
    prompt.answer(&key(1).via(Via::SecurityKey));
    shows(&t.app.backup, "name").await;
    let name = window.get_name();
    assert!(name.starts_with("FileKey Backup · ") && name.chars().count() <= 40, "{name}");
    has_buttons(window, &["Use Existing Passkey", "Cancel", "Create Backup Key"]);
    type_into(window, "Passkey name", "My spare");
    press(window, "Create Backup Key");
    let save = t.prompt_after(1).await;
    assert_eq!(save.asks, Asks::Create { name: "My spare".into(), with_key: true });
    says(window, "Save “My spare” in the passkey window.");
    save.save(&key(9), Gives::KeyNow);
    shows(&t.app.backup, "check-ask").await;
    // Nothing is saved before the check.
    assert!(safe(&t).is_empty());
    press(window, "Continue");
    let check = t.prompt_after(2).await;
    assert_eq!((t.app.backup.state(), &check.asks), ("check", &only(&key(9))));
    check.answer(&key(9));
    shows(&t.app.backup, "done").await;
    assert_eq!(
        texts(window)[..2],
        ["Your backup key is set up", &format!("Keep a copy of “{FILE}” somewhere off this computer, like your email.")]
    );
    assert_eq!((safe(&t), t.listing()), (vec![FILE.to_owned()], vec!["Safe".to_owned()]));
    press(window, "Show in Folder");
    until("the window to go", || !t.app.backup.is_open()).await;
    assert_eq!(*t.computer.shown.borrow(), [t.path("Safe").join(FILE)]);
    t.logged(&format!("Set Up a Backup Key: backing up passkey code {}.", key(1).code()));
    t.logged("Set Up a Backup Key: saved “My spare”, via this computer.");
    t.logged(&format!("Saved {FILE}. Your backup key opens the recovery code for passkey code {}.", key(1).code()));
    let saved = t.saved();
    assert!(saved.is_backup_key(&key(9).id) && !saved.is_backup_key(&key(1).id));
    assert_eq!((saved.recovery_folder.clone(), saved.last_key_passkey()), (Some(t.path("Safe")), Some(key(1).id)));
    assert!(!t.log().iter().any(|line| line.contains("didn't use")) && t.leaves_nothing() && !t.app.menus().working);
    assert!(!t.app.progress.is_open());
}

pub async fn a_phones_backup_key_gives_its_key_later() {
    let t = Test::new();
    named(&t, &key(1)).await;
    let window = t.app.backup.window();
    let spare = key(9).via(Via::Phone);
    press(window, "Create Backup Key");
    t.prompt_after(1).await.save(&spare, Gives::KeyLater);
    shows(&t.app.backup, "spare-ask").await;
    press(window, "Continue");
    let prompt = t.prompt_after(2).await;
    assert_eq!(prompt.asks, only(&spare));
    // A no asks again, with the one that's saved.
    prompt.say_no();
    shows(&t.app.backup, "said-no").await;
    says(window, "No passkey was used");
    press(window, "Try Again");
    t.prompt_after(3).await.answer(&spare);
    shows(&t.app.backup, "check-ask").await;
    press(window, "Continue");
    t.prompt_after(4).await.answer(&spare);
    shows(&t.app.backup, "done").await;
    assert_eq!(safe(&t), [FILE]);
}

pub async fn a_second_recovery_file_leaves_the_first() {
    let t = Test::new();
    let first = done(&t, &key(1), &key(9)).await;
    let before = fs::read(&first).unwrap();
    let prompts = t.computer.prompts.get();
    t.app.pick(Pick::SetUpBackupKey);
    shows(&t.app.backup, "intro").await;
    let window = t.app.backup.window();
    press(window, "Continue");
    t.computer.chooser().await.choose(&[&t.path("Safe")]);
    shows(&t.app.backup, "main-ask").await;
    press(window, "Continue");
    t.prompt_after(prompts).await.answer(&key(2));
    shows(&t.app.backup, "name").await;
    press(window, "Create Backup Key");
    t.prompt_after(prompts + 1).await.save(&key(8), Gives::KeyNow);
    shows(&t.app.backup, "check-ask").await;
    press(window, "Continue");
    t.prompt_after(prompts + 2).await.answer(&key(8));
    shows(&t.app.backup, "done").await;
    says(window, "Keep your older recovery file too, as long as you have files from its passkey.");
    assert_eq!((safe(&t).len(), fs::read(&first).unwrap()), (2, before));
}

pub async fn a_recovery_file_opens_to_its_code() {
    let t = Test::new();
    let file = done(&t, &key(1), &key(9)).await;
    t.unlock(&[&file]);
    t.prompt_after(3).await.answer(&key(9));
    until("its code", || t.app.recovery_code.is_open()).await;
    t.idle().await;
    let window = t.app.recovery_code.window();
    says(window, "This file holds a recovery code");
    has_buttons(window, &["Cancel", "Show Recovery Code", "Decrypt Files with This Code…"]);
    assert_eq!(window.get_passkey_code(), key(1).code().as_str());
    // Nothing was written.
    assert_eq!((safe(&t), t.app.progress.is_open()), (vec![FILE.to_owned()], false));
    t.logged(&format!("{FILE} is a recovery file. It holds the recovery code for passkey code {}.", key(1).code()));
    press(window, "Show Recovery Code");
    assert_eq!(t.app.recovery_code.words().unwrap().as_str(), key(1).words());
    has_buttons(window, &["Copy", "Decrypt Files with This Code…", "Done"]);
}

pub async fn a_screen_lock_keeps_a_recovery_files_code_from_showing() {
    let t = Test::new();
    let file = done(&t, &key(1), &key(9)).await;
    // The screen locks while something before it is still at work.
    t.gate.close("publish");
    t.unlock(&[&t.locked("report.txt", "Hello", &key(9)), &file]);
    t.prompt_after(3).await.answer(&key(9));
    t.gate.is_reached().await;
    t.app.system_stopped(StopReason::Screen);
    t.gate.open();
    t.report_is(&["A recovery file's code wasn't shown, since the screen locked. Decrypt the file again to see it."]).await;
    assert!(!t.app.recovery_code.is_open() && t.path("report.txt").exists());
}

pub async fn a_recovery_files_code_decrypts() {
    let t = Test::new();
    let file = done(&t, &key(1), &key(9)).await;
    t.unlock(&[&file]);
    t.prompt_after(3).await.answer(&key(9));
    until("its code", || t.app.recovery_code.is_open()).await;
    let window = t.app.recovery_code.window();
    press(window, "Decrypt Files with This Code…");
    let locked = t.locked("report.txt", "Hello", &key(1));
    t.computer.chooser().await.choose(&[&locked]);
    until("it to be decrypted", || t.path("report.txt").exists()).await;
    t.idle().await;
    t.logged(&format!("Recovery code for passkey code {}, from a recovery file.", key(1).code()));
    assert!(t.computer.prompts.get() == 4 && t.app.recovery_code.is_open());
    // Files that it doesn't open.
    press(window, "Decrypt Files with This Code…");
    t.computer.chooser().await.choose(&[&t.locked("other.txt", "Other", &key(2))]);
    t.report_is(&["Didn't decrypt “other.txt.filekey” because the recovery code from your recovery file doesn't open them."]).await;
    // Its window closing takes the code away from a chooser that's open.
    press(window, "Decrypt Files with This Code…");
    t.computer.chooser().await;
    press(window, "Cancel");
    until("the chooser to close", || !t.computer.chooses()).await;
}

pub async fn a_recovery_files_window_ends_what_it_started() {
    for (locks, sleeps) in [(false, false), (true, false), (false, true)] {
        let t = Test::new();
        let file = done(&t, &key(1), &key(9)).await;
        t.unlock(&[&file]);
        t.prompt_after(3).await.answer(&key(9));
        until("its code", || t.app.recovery_code.is_open()).await;
        let window = t.app.recovery_code.window();
        for moment in ["look", "try"] {
            if !t.app.recovery_code.is_open() {
                continue;
            }
            let files = ["one", "two"].map(|name| t.locked(&format!("{name} {moment}.txt"), "x", &key(2)));
            let before = t.gate.times(moment);
            t.gate.close(moment);
            press(window, "Decrypt Files with This Code…");
            t.computer.chooser().await.choose(&[&files[0], &files[1]]);
            t.gate.is_reached().await;
            // FileKey has all that it needs, so this doesn't wait for a code.
            assert!(!t.app.menus().enters_code && t.app.menus().shows_progress);
            if locks || sleeps {
                t.app.system_stopped(if locks { StopReason::Screen } else { StopReason::Sleep });
                t.gate.open();
                let why = if locks { "The screen locked" } else { "The computer went to sleep" };
                t.report_is(&[&format!("{why}, so FileKey stopped 1 job in progress.")]).await;
                assert!(!t.log().iter().any(|line| line.contains("window was closed")), "{:?}", t.log());
                continue;
            }
            // Whoever closes the window ends it, and it doesn't go on to the next file.
            press(window, "Cancel");
            t.gate.open();
            t.idle().await;
            a_moment().await;
            assert_eq!(t.gate.times(moment), before + 1);
            let names = format!("“one {moment}.txt.filekey”, “two {moment}.txt.filekey”");
            t.logged(&format!("Didn't decrypt {names} because the recovery code's window was closed."));
            assert!(!t.app.progress.is_open());
            t.unlock(&[&file]);
            t.prompt_after(t.computer.prompts.get()).await.answer(&key(9));
            until("its code", || t.app.recovery_code.is_open()).await;
        }
    }
}

pub async fn a_backup_key_decrypts() {
    let t = Test::new();
    let file = done(&t, &key(1), &key(9)).await;
    let files = [t.locked("report.txt", "Hello", &key(1)), t.locked("other.txt", "Other", &key(2))];
    t.app.pick(Pick::DecryptWithBackupKey);
    let chooser = t.computer.chooser().await;
    assert_eq!((chooser.chooser.what, chooser.chooser.button), (Choosing::LockedFiles, "Continue"));
    chooser.choose(&[&files[0], &files[1]]);
    until("the next chooser", || t.computer.choosers.get() == 3 && t.computer.chooses()).await;
    let chooser = t.computer.chooser().await;
    assert_eq!((chooser.chooser.what, chooser.chooser.start.clone()), (Choosing::LockedFile, Some(t.path("Safe"))));
    chooser.choose(&[&file]);
    let prompt = t.prompt_after(3).await;
    assert_eq!(prompt.asks, any());
    prompt.answer(&key(9));
    let why = "the code in your recovery file is for a different passkey, or the file has been changed.";
    t.report_is(&[&format!("Couldn't decrypt other.txt.filekey: {why}")]).await;
    assert_eq!(fs::read(t.path("report.txt")).unwrap(), b"Hello");
    assert_eq!((safe(&t), t.app.recovery_code.is_open()), (vec![FILE.to_owned()], false));
    t.logged(&format!("Backup key: {FILE} holds the recovery code for passkey code {}.", key(1).code()));
    // With no recovery file there's no request.
    t.app.pick(Pick::DecryptWithBackupKey);
    t.computer.chooser().await.choose(&[&files[0]]);
    until("the next chooser", || t.computer.choosers.get() == 5 && t.computer.chooses()).await;
    t.computer.chooser().await.cancel();
    a_moment().await;
    assert!(!t.app.is_waiting() && t.computer.prompts.get() == 4);
}

pub async fn a_passkey_that_opens_nothing_is_no_backup_key() {
    let t = Test::new();
    let file = done(&t, &key(1), &key(9)).await;
    let locked = t.locked("report.txt", "Hello", &key(1));
    for (uses, opens) in [(key(3), false), (key(1), true)] {
        let (prompts, choosers) = (t.computer.prompts.get(), t.computer.choosers.get());
        t.app.pick(Pick::DecryptWithBackupKey);
        t.computer.chooser().await.choose(&[&locked]);
        until("the next chooser", || t.computer.choosers.get() == choosers + 2 && t.computer.chooses()).await;
        t.computer.chooser().await.choose(&[&file]);
        t.prompt_after(prompts).await.answer(&uses);
        if !opens {
            let why = format!("because that passkey doesn't open {FILE}. Use your backup key.");
            t.report_is(&[&format!("Didn't decrypt “report.txt.filekey” {why}")]).await;
        }
        t.idle().await;
        // The person's own passkey, picked after all, decrypts them itself.
        assert_eq!(t.path("report.txt").exists(), opens);
    }
}

pub async fn a_file_thats_gone_is_no_fault_of_the_keys() {
    let t = Test::new();
    let file = done(&t, &key(1), &key(9)).await;
    let locked = [t.locked("one.txt", "1", &key(1)), t.locked("two.txt", "2", &key(1))];
    for (count, why) in [
        (1, "“one.txt.filekey” because it couldn't be checked. It may have been moved, or be damaged."),
        (2, "“one.txt.filekey”, “two.txt.filekey” because they couldn't be checked. They may have been moved, or be damaged."),
    ] {
        let (prompts, choosers) = (t.computer.prompts.get(), t.computer.choosers.get());
        t.app.pick(Pick::DecryptWithBackupKey);
        t.computer.chooser().await.choose(&locked[..count].iter().map(|file| &**file).collect::<Vec<_>>());
        until("the next chooser", || t.computer.choosers.get() == choosers + 2 && t.computer.chooses()).await;
        t.computer.chooser().await.choose(&[&file]);
        let prompt = t.prompt_after(prompts).await;
        let there: Vec<_> = locked[..count].iter().map(|file| fs::read(file).unwrap()).collect();
        locked[..count].iter().for_each(|file| fs::remove_file(file).unwrap());
        prompt.answer(&key(9));
        t.report_is(&[&format!("Didn't decrypt {why}")]).await;
        locked.iter().zip(there).for_each(|(file, bytes)| fs::write(file, bytes).unwrap());
    }
    // The same for the code in a recovery file.
    t.unlock(&[&file]);
    t.prompt_after(t.computer.prompts.get()).await.answer(&key(9));
    until("its code", || t.app.recovery_code.is_open()).await;
    t.gate.close("try");
    press(t.app.recovery_code.window(), "Decrypt Files with This Code…");
    t.computer.chooser().await.choose(&[&locked[0]]);
    t.gate.is_reached().await;
    fs::remove_file(&locked[0]).unwrap();
    t.gate.open();
    t.report_is(&["Didn't decrypt “one.txt.filekey” because it couldn't be checked. It may have been moved, or be damaged."]).await;
}

pub async fn the_same_passkey_is_no_backup_key() {
    let t = Test::new();
    named(&t, &key(1)).await;
    let window = t.app.backup.window();
    press(window, "Use Existing Passkey");
    let prompt = t.prompt_after(1).await;
    assert_eq!((t.app.backup.state(), &prompt.asks), ("existing", &any()));
    prompt.answer(&key(1));
    shows(&t.app.backup, "same").await;
    says(window, "Your backup key has to be a different passkey. Try again with another one.");
    press(window, "Try Again");
    shows(&t.app.backup, "name").await;
    // It has the same ID, and another key.
    press(window, "Use Existing Passkey");
    t.prompt_after(2).await.answer(&key(1).answering_differently());
    shows(&t.app.backup, "inconsistent").await;
    press(window, "Cancel");
    until("the window to go", || !t.app.backup.is_open()).await;
    assert!(safe(&t).is_empty() && !t.saved().is_backup_key(&key(1).id));
}

pub async fn a_new_passkey_that_answers_as_the_main_one_is_refused() {
    let t = Test::new();
    named(&t, &key(1)).await;
    let window = t.app.backup.window();
    type_into(window, "Passkey name", "First");
    press(window, "Create Backup Key");
    // A password manager gives the passkey that it has already.
    t.prompt_after(1).await.save(&key(1), Gives::KeyNow);
    shows(&t.app.backup, "same").await;
    assert!(!t.saved().is_backup_key(&key(1).id));
    press(window, "Try Again");
    shows(&t.app.backup, "name").await;
    press(window, "Create Backup Key");
    t.prompt_after(2).await.save(&key(9), Gives::KeyNow);
    shows(&t.app.backup, "check-ask").await;
    t.logged("Set Up a Backup Key didn't use “First”. If it was saved, it isn't a backup key, and you can delete it where it was saved.");
    press(window, "Continue");
    t.prompt_after(3).await.answer(&key(9));
    shows(&t.app.backup, "done").await;
}

/// The first lock is done with a new passkey, `key(5)`, and its last screen leads to a backup key.
async fn from_the_first_lock() -> Test {
    let t = crate::Setup::new().start();
    t.lock(&[&t.file("report.txt", "Hello")]);
    shows(&t.app.setup, "choose").await;
    press(t.app.setup.window(), "Create Passkey");
    t.prompt().await.save(&key(5), Gives::KeyLater);
    t.prompt_after(1).await.answer(&key(5));
    shows(&t.app.setup, "ready").await;
    press(t.app.setup.window(), "Set Up a Backup Key…");
    shows(&t.app.backup, "intro").await;
    press(t.app.backup.window(), "Continue");
    fs::create_dir(t.path("Safe")).unwrap();
    t.computer.chooser().await.choose(&[&t.path("Safe")]);
    shows(&t.app.backup, "main-ask").await;
    t
}

pub async fn only_the_passkey_that_locked_the_file_is_backed_up() {
    let t = from_the_first_lock().await;
    let window = t.app.backup.window();
    says(window, "Use the passkey you just encrypted with. It's the one you're backing up.");
    press(window, "Continue");
    let prompt = t.prompt_after(2).await;
    assert_eq!(prompt.asks, only(&key(5)));
    says(window, "Use the passkey you encrypted report.txt.filekey with.");
    prompt.answer(&key(5).answering_differently());
    shows(&t.app.backup, "main-wrong").await;
    says(window, "That passkey doesn't open report.txt.filekey");
    press(window, "Try Again");
    t.prompt_after(3).await.answer(&key(5));
    shows(&t.app.backup, "name").await;
    t.logged(&format!("backing up passkey code {}, which opens report.txt.filekey.", key(5).code()));
}

pub async fn a_locked_file_thats_gone_doesnt_hold_up_the_backup() {
    let t = from_the_first_lock().await;
    press(t.app.backup.window(), "Continue");
    let prompt = t.prompt_after(2).await;
    fs::remove_file(t.path("report.txt.filekey")).unwrap();
    // There's nothing to try the passkey on any more, as when this starts from the menu.
    prompt.answer(&key(5));
    shows(&t.app.backup, "name").await;
    t.logged(&format!("Set Up a Backup Key: backing up passkey code {}.", key(5).code()));
}

pub async fn a_passkey_thats_backed_up_is_set_up() {
    let t = crate::Setup::new().start();
    named(&t, &key(1)).await;
    assert!(t.saved().passkey_ready);
    press(t.app.backup.window(), "Cancel");
    until("the window to go", || !t.app.backup.is_open()).await;
    // So the first lock doesn't offer to create one.
    t.lock(&[&t.file("report.txt", "Hello")]);
    assert_eq!(t.prompt_after(1).await.asks, any());
    assert!(!t.app.setup.is_open());
}

pub async fn a_backup_key_is_never_backed_up() {
    let t = Test::new();
    done(&t, &key(1), &key(9)).await;
    let prompts = t.computer.prompts.get();
    t.app.pick(Pick::SetUpBackupKey);
    shows(&t.app.backup, "intro").await;
    let window = t.app.backup.window();
    press(window, "Continue");
    t.computer.chooser().await.choose(&[&t.path("Safe")]);
    shows(&t.app.backup, "main-ask").await;
    press(window, "Continue");
    t.prompt_after(prompts).await.answer(&key(9).via(Via::SecurityKey));
    shows(&t.app.backup, "main-is-backup").await;
    says(window, "That's a backup key");
    // It isn't taken for the person's own.
    assert_eq!(t.saved().last_key_passkey(), None);
    press(window, "Try Again");
    t.prompt_after(prompts + 1).await.answer(&key(1));
    shows(&t.app.backup, "name").await;
}

pub async fn a_backup_key_has_to_answer_the_same_twice() {
    let t = Test::new();
    named(&t, &key(1)).await;
    let window = t.app.backup.window();
    press(window, "Use Existing Passkey");
    t.prompt_after(1).await.answer(&key(9));
    shows(&t.app.backup, "check-ask").await;
    press(window, "Continue");
    t.prompt_after(2).await.answer(&key(9).answering_differently());
    shows(&t.app.backup, "answered-differently").await;
    assert!(safe(&t).is_empty());
    press(window, "Cancel");
    until("the window to go", || !t.app.backup.is_open()).await;
    // One that was there before isn't taken for a backup key after that.
    assert!(!t.saved().is_backup_key(&key(9).id) && t.leaves_nothing());
    until("the file to go", || everything_in_safe(&t).is_empty()).await;
}

pub async fn another_passkey_doesnt_pass_the_check() {
    let t = Test::new();
    saved(&t, &key(1), &key(9)).await;
    let window = t.app.backup.window();
    press(window, "Continue");
    t.prompt_after(2).await.answer_anyway(&key(8));
    shows(&t.app.backup, "other-passkey").await;
    says(window, "Use the same backup key as a moment ago.");
    // It uses the one that's saved, and saves no other.
    press(window, "Try Again");
    shows(&t.app.backup, "spare-ask").await;
    press(window, "Continue");
    let prompt = t.prompt_after(3).await;
    assert_eq!(prompt.asks, only(&key(9)));
    prompt.answer_anyway(&key(8));
    shows(&t.app.backup, "other-passkey").await;
    press(window, "Try Again");
    shows(&t.app.backup, "spare-ask").await;
    press(window, "Continue");
    t.prompt_after(4).await.answer(&key(9));
    shows(&t.app.backup, "check-ask").await;
    press(window, "Continue");
    t.prompt_after(5).await.answer(&key(9));
    shows(&t.app.backup, "done").await;
    assert_eq!(safe(&t), [FILE]);
}

pub async fn an_existing_passkey_can_be_the_backup_key() {
    let t = Test::new();
    named(&t, &key(1)).await;
    let window = t.app.backup.window();
    press(window, "Use Existing Passkey");
    let spare = key(9).via(Via::SecurityKey);
    t.prompt_after(1).await.answer(&spare);
    shows(&t.app.backup, "check-ask").await;
    assert!(!t.saved().is_backup_key(&spare.id));
    press(window, "Continue");
    let check = t.prompt_after(2).await;
    assert_eq!(check.asks, only(&spare));
    check.answer(&spare);
    shows(&t.app.backup, "done").await;
    // It says nothing of where the person's own is.
    assert!(t.saved().is_backup_key(&spare.id) && t.saved().last_key_passkey().is_none());
    press(window, "Done");
    until("the window to go", || !t.app.backup.is_open()).await;
    assert!(!t.log().iter().any(|line| line.contains("didn't use")));
}

pub async fn a_no_at_the_save_asks_again() {
    let t = Test::new();
    named(&t, &key(1)).await;
    let window = t.app.backup.window();
    press(window, "Create Backup Key");
    t.prompt_after(1).await.say_no();
    shows(&t.app.backup, "said-no").await;
    says(window, "Your backup key wasn't saved");
    press(window, "Cancel");
    until("the window to go", || !t.app.backup.is_open()).await;
    // Whoever said no knows, and nothing was left behind.
    a_moment().await;
    assert!(safe(&t).is_empty() && !t.app.progress.is_open());
    assert!(!t.log().iter().any(|line| line.contains("didn't use")));
}

pub async fn a_backup_key_that_doesnt_work_is_refused() {
    let t = Test::new();
    named(&t, &key(1)).await;
    let window = t.app.backup.window();
    type_into(window, "Passkey name", "Useless");
    press(window, "Create Backup Key");
    t.prompt_after(1).await.save(&key(7), Gives::NoKey);
    shows(&t.app.backup, "no-key").await;
    says(window, "“Useless” was saved, but it doesn't work with FileKey. Try again and save it somewhere else. You can delete that one.");
    press(window, "Try Again");
    shows(&t.app.backup, "name").await;
    assert_ne!(window.get_name(), "Useless");
    press(window, "Cancel");
    until("the window to go", || !t.app.backup.is_open()).await;
    assert!(safe(&t).is_empty());
}

pub async fn a_folder_that_wont_do_is_refused_first() {
    let t = Test::new();
    t.app.pick(Pick::SetUpBackupKey);
    shows(&t.app.backup, "intro").await;
    let window = t.app.backup.window();
    press(window, "Continue");
    t.computer.chooser().await.choose(&[&t.path("Gone")]);
    shows(&t.app.backup, "folder-refused").await;
    assert_eq!((texts(window)[0].as_str(), t.computer.prompts.get()), ("Choose another folder", 0));
    has_buttons(window, &["Cancel", "Choose Another Folder…"]);
    press(window, "Choose Another Folder…");
    until("the next chooser", || t.computer.choosers.get() == 2 && t.computer.chooses()).await;
    // Changing their mind ends it.
    t.computer.chooser().await.cancel();
    until("the window to go", || !t.app.backup.is_open()).await;
    a_moment().await;
    assert!(!t.app.progress.is_open() && !t.app.menus().working);
}

pub async fn a_file_that_cant_be_saved_can_be_tried_again() {
    let t = Test::new();
    saved(&t, &key(1), &key(9)).await;
    let window = t.app.backup.window();
    t.gate.fail("publish");
    press(window, "Continue");
    t.prompt_after(2).await.answer(&key(9));
    shows(&t.app.backup, "save-failed").await;
    says(window, "Couldn't save the recovery file");
    assert!(safe(&t).is_empty());
    // It was checked already, so this needs no passkey.
    t.gate.open();
    press(window, "Try Again");
    shows(&t.app.backup, "done").await;
    assert_eq!((safe(&t), t.computer.prompts.get()), (vec![FILE.to_owned()], 3));
}

pub async fn a_disk_that_fails_isnt_blamed_on_the_backup_key() {
    let t = Test::new();
    named(&t, &key(1)).await;
    let window = t.app.backup.window();
    // What was written never got onto the disk, so it isn't used.
    t.gate.fail("sync");
    press(window, "Use Existing Passkey");
    t.prompt_after(1).await.answer(&key(9));
    shows(&t.app.backup, "save-failed").await;
    t.gate.open();
    press(window, "Try Again");
    shows(&t.app.backup, "spare-ask").await;
    press(window, "Continue");
    t.prompt_after(2).await.answer(&key(9));
    shows(&t.app.backup, "check-ask").await;
    // Then it can't be read back.
    t.gate.fail("read back");
    press(window, "Continue");
    t.prompt_after(3).await.answer(&key(9));
    shows(&t.app.backup, "save-failed").await;
    assert!(safe(&t).is_empty());
    t.gate.open();
    press(window, "Try Again");
    shows(&t.app.backup, "spare-ask").await;
    press(window, "Continue");
    t.prompt_after(4).await.answer(&key(9));
    shows(&t.app.backup, "check-ask").await;
    press(window, "Continue");
    t.prompt_after(5).await.answer(&key(9));
    shows(&t.app.backup, "done").await;
    assert_eq!(safe(&t), [FILE]);
}

pub async fn a_stop_closes_it_and_saves_nothing() {
    let t = Test::new();
    named(&t, &key(1)).await;
    type_into(t.app.backup.window(), "Passkey name", "Half done");
    press(t.app.backup.window(), "Create Backup Key");
    t.prompt_after(1).await;
    t.app.pick(Pick::Stop);
    until("it to end", || !t.app.menus().working).await;
    assert!(!t.app.backup.is_open() && !t.computer.asks() && t.leaves_nothing());
    until("the file to go", || everything_in_safe(&t).is_empty()).await;
    t.logged("Set Up a Backup Key didn't use “Half done”. If it was saved, it isn't a backup key");
    // While a folder is chosen, the chooser closes too.
    t.app.pick(Pick::SetUpBackupKey);
    shows(&t.app.backup, "intro").await;
    press(t.app.backup.window(), "Continue");
    t.computer.chooser().await;
    t.app.system_stopped(StopReason::Screen);
    until("it to end", || !t.app.menus().working).await;
    a_moment().await;
    assert!(!t.app.backup.is_open() && !t.computer.chooses());
}

pub async fn a_stop_before_its_window_opens_leaves_that_closed() {
    let t = Test::new();
    t.app.pick(Pick::SetUpBackupKey);
    t.app.pick(Pick::Stop);
    until("it to end", || !t.app.menus().working).await;
    assert!(!t.app.backup.is_open());
}

pub async fn a_stop_just_as_its_saved_says_so() {
    let t = Test::new();
    saved(&t, &key(1), &key(9)).await;
    t.gate.close("published");
    press(t.app.backup.window(), "Continue");
    t.prompt_after(2).await.answer(&key(9));
    t.gate.is_reached().await;
    t.app.pick(Pick::Stop);
    t.gate.open();
    t.report_is(&["Saved a recovery file anyway, since it was almost done when FileKey stopped."]).await;
    assert!(!t.app.backup.is_open() && safe(&t) == [FILE] && t.saved().is_backup_key(&key(9).id));
    assert!(!t.log().iter().any(|line| line.contains("didn't use")));
}

pub async fn a_screen_lock_and_sleep_say_that_they_ended_it() {
    for (reason, why) in [(StopReason::Screen, "The screen locked"), (StopReason::Sleep, "The computer went to sleep")] {
        let t = Test::new();
        named(&t, &key(1)).await;
        t.app.system_stopped(reason);
        t.report_is(&[&format!("{why}, so setting up a backup key stopped.")]).await;
        assert!(!t.app.backup.is_open() && !t.app.menus().working);
        // Once it's done there's nothing to say.
        let t = Test::new();
        done(&t, &key(1), &key(9)).await;
        t.app.system_stopped(reason);
        a_moment().await;
        assert!(!t.app.progress.is_open() && t.report().is_empty());
    }
}

pub async fn a_backup_key_thats_saved_just_as_its_stopped_is_remembered() {
    let t = Test::new();
    named(&t, &key(1)).await;
    t.computer.saves_late.set(true);
    press(t.app.backup.window(), "Create Backup Key");
    let save = t.prompt_after(1).await;
    t.app.system_stopped(StopReason::Screen);
    save.save(&key(9), Gives::KeyLater);
    t.report_is(&["The screen locked, so setting up a backup key stopped."]).await;
    assert!(t.saved().is_backup_key(&key(9).id) && !t.app.backup.is_open());
    // Another setup never takes it for the passkey to back up.
    begun(&t).await;
    t.prompt_after(2).await.answer(&key(9));
    shows(&t.app.backup, "main-is-backup").await;
}

pub async fn closing_it_ends_it() {
    let t = Test::new();
    for closes in [false, true] {
        t.app.pick(Pick::SetUpBackupKey);
        shows(&t.app.backup, "intro").await;
        if closes {
            close(t.app.backup.window());
        } else {
            press(t.app.backup.window(), "Cancel");
        }
        until("it to end", || !t.app.menus().working).await;
        a_moment().await;
        assert!(!t.app.backup.is_open() && !t.computer.chooses() && !t.app.progress.is_open());
    }
    // Continue, and then its close button before anything came of that.
    t.app.pick(Pick::SetUpBackupKey);
    shows(&t.app.backup, "intro").await;
    press(t.app.backup.window(), "Continue");
    close(t.app.backup.window());
    t.computer.chooser().await.cancel();
    until("it to end", || !t.app.menus().working).await;
    a_moment().await;
    assert!(!t.app.backup.is_open());
}

pub async fn its_window_comes_forward() {
    let t = Test::new();
    begun(&t).await;
    t.prompt().await;
    // Its prompt goes over it.
    t.app.pick(Pick::Prompt);
    assert_eq!(t.computer.brought_forward.get(), 1);
    t.app.pick(Pick::SetUpBackupKey);
    a_moment().await;
    assert_eq!((t.app.backup.state(), t.computer.prompts.get()), ("main", 1));
}
