//! The progress window: how far slow work has got, and Stop.

use crate::stand::key;
use crate::wait::{a_moment, until};
use crate::{Setup, Test, close, has_buttons, lock, press, texts};
use filekey_app::ui::Pick;
use std::cell::RefCell;
use std::fs;
use std::rc::Rc;
use std::time::Duration;

fn slow() -> Setup {
    let mut setup = Setup::default();
    setup.times.quick_work = Duration::from_millis(40);
    setup
}

pub async fn slow_work_shows_how_far_it_has_got() {
    let t = slow().start();
    let file = t.path("big.bin");
    fs::File::create(&file).unwrap().set_len(4_000_000).unwrap();
    t.gate.close("publish");
    t.lock(&[&file]);
    t.prompt().await.answer(&key(1));
    let rows = RefCell::new(Vec::<(String, f32)>::new());
    until("it all to be written", || {
        if let Some(row) = slint::Model::row_data(&t.app.progress.window().get_rows(), 0) {
            rows.borrow_mut().push((row.text.into(), row.fraction));
        }
        t.rows() == ["Saving “big.bin”…"]
    })
    .await;
    let mut rows = rows.into_inner();
    rows.dedup();
    assert_eq!(rows[0].0, "Encrypting “big.bin”…");
    let total = if cfg!(windows) { "3.8 MB" } else { "4.0 MB" };
    let counted: Vec<_> = rows.iter().filter(|(text, _)| text.ends_with(&format!(" of {total}"))).collect();
    assert!(counted.len() > 3 && counted.is_sorted_by_key(|(_, part)| *part), "{rows:?}");
    // It's up by now, or as soon as it's been slow.
    until("the window", || t.app.progress.is_open()).await;
    assert_eq!(texts(t.app.progress.window()), ["Saving “big.bin”…"]);
    has_buttons(t.app.progress.window(), &["Stop"]);
    assert_eq!(t.app.icon_label(), "FileKey, working");
    assert!(t.app.menus().shows_progress && t.computer.awake.borrow()[..] == ["Encrypting files"]);
    t.gate.open();
    until("the window to go", || !t.app.progress.is_open()).await;
    assert!(t.path("big.bin.filekey").exists() && t.rows().is_empty() && t.computer.awake.borrow().is_empty());
    assert_eq!(t.app.icon_label(), "FileKey");
}

pub async fn each_request_has_a_row() {
    let t = slow().start();
    t.gate.close("destination");
    t.lock(&[&t.file("one.txt", "1")]);
    t.lock(&[&t.file("two.txt", "2")]);
    t.prompt().await.answer(&key(1));
    until("the second prompt", || t.computer.prompts.get() == 2 && t.computer.asks()).await;
    // Not while a prompt is up.
    a_moment().await;
    a_moment().await;
    assert!(!t.app.progress.is_open());
    t.prompt().await.answer(&key(1));
    until("the window", || t.app.progress.is_open()).await;
    until("both rows", || t.rows() == ["Encrypting “one.txt”…", "Encrypting “two.txt”…"]).await;
    // The first ends, and the other's row stays.
    t.gate.close("publish");
    until("one to be at its end", || t.rows().contains(&"Saving “two.txt”…".into())).await;
    t.gate.open();
    t.idle().await;
    until("the window to go", || !t.app.progress.is_open()).await;
    assert_eq!(t.listing().len(), 4);
}

pub async fn a_row_says_which_of_the_files_its_on() {
    let t = slow().start();
    let files = [t.locked("one.txt", "1", &key(1)), t.locked("two.txt", "2", &key(1))];
    t.gate.close("destination");
    t.unlock(&[&files[0], &files[1]]);
    t.prompt().await.answer(&key(1));
    until("the first", || t.rows() == ["Decrypting “one.txt.filekey” (1 of 2)…"]).await;
    t.gate.close("publish");
    until("its end", || t.rows() == ["Saving “one.txt.filekey” (1 of 2)…"]).await;
    t.gate.close("destination");
    until("the second", || t.rows() == ["Decrypting “two.txt.filekey” (2 of 2)…"]).await;
    t.gate.open();
    t.idle().await;
    assert_eq!(t.listing().len(), 4);
}

pub async fn a_folder_comes_back_as_it_was() {
    let mut setup = slow();
    setup.switches.slow_list = Duration::from_millis(30);
    let t = setup.start();
    t.file("Folder/one.txt", "One");
    t.file("Folder/In it/two.txt", "Two");
    t.lock(&[&t.path("Folder")]);
    t.prompt().await.answer(&key(1));
    until("it to be looked through", || t.rows() == ["Preparing “Folder” to encrypt…"]).await;
    t.idle().await;
    fs::remove_dir_all(t.path("Folder")).unwrap();
    t.gate.close("unpack");
    t.unlock(&[&t.path("Folder.zip.filekey")]);
    t.prompt().await.answer(&key(1));
    t.gate.is_reached().await;
    until("it to be unpacked", || t.rows()[0].starts_with("Unpacking “Folder.zip.filekey”: 3 bytes of 6 bytes")).await;
    t.gate.open();
    t.idle().await;
    assert_eq!(t.listing(), ["Folder", "Folder.zip.filekey"]);
    assert_eq!(fs::read(t.path("Folder/In it/two.txt")).unwrap(), b"Two");
    t.logged("Decrypted Folder.zip.filekey → Folder (");
    assert!(t.leaves_nothing());
}

pub async fn a_folder_that_cant_be_unpacked_comes_back_as_its_zip() {
    let mut setup = Setup::default();
    setup.switches.most_zip_entries = Some(1);
    let t = setup.start();
    t.file("Folder/one.txt", "One");
    t.file("Folder/two.txt", "Two");
    lock(&t.path("Folder"), &key(1));
    t.unlock(&[&t.path("Folder.zip.filekey")]);
    t.prompt().await.answer(&key(1));
    t.idle().await;
    assert_eq!(t.listing(), ["Folder", "Folder.zip", "Folder.zip.filekey"]);
    let report = t.report();
    assert!(report.len() == 1 && report[0].starts_with("“Folder” came back as a zip because "), "{report:?}");
}

pub async fn a_stop_ends_work_at_its_next_piece() {
    let t = slow().start();
    t.gate.close("destination");
    t.lock(&[&t.file("one.txt", "1"), &t.file("two.txt", "2")]);
    t.prompt().await.answer(&key(1));
    until("the window", || t.app.progress.is_open()).await;
    press(t.app.progress.window(), "Stop");
    t.gate.open();
    t.idle().await;
    until("the window to go", || !t.app.progress.is_open()).await;
    assert_eq!(t.listing(), ["one.txt", "two.txt"]);
    assert!(t.leaves_nothing() && t.report().is_empty() && t.computer.awake.borrow().is_empty());
    t.logged("Stopped 1 job in progress.");
}

pub async fn a_stop_while_a_folder_is_unpacked_removes_it() {
    let t = Test::new();
    for n in 0..3 {
        t.file(&format!("Folder/{n}.txt"), "x");
    }
    t.lock(&[&t.path("Folder")]);
    t.prompt().await.answer(&key(1));
    t.idle().await;
    fs::remove_dir_all(t.path("Folder")).unwrap();
    t.gate.close("unpack");
    t.unlock(&[&t.path("Folder.zip.filekey")]);
    t.prompt().await.answer(&key(1));
    t.gate.is_reached().await;
    t.app.pick(Pick::Stop);
    t.gate.open();
    t.idle().await;
    assert_eq!(t.listing(), ["Folder.zip.filekey"]);
    assert!(t.leaves_nothing() && !t.app.progress.is_open());
}

pub async fn a_window_thats_closed_stays_closed() {
    let t = slow().start();
    t.gate.close("destination");
    t.lock(&[&t.file("one.txt", "1")]);
    t.prompt().await.answer(&key(1));
    until("the window", || t.app.progress.is_open()).await;
    // Its close button.
    close(t.app.progress.window());
    assert!(!t.app.progress.is_open() && t.app.menus().shows_progress);
    a_moment().await;
    a_moment().await;
    assert!(!t.app.progress.is_open());
    // Show Progress brings it back.
    t.app.pick(Pick::Progress);
    assert!(t.app.progress.is_open());
    t.gate.open();
    until("the window to go", || !t.app.progress.is_open()).await;
    // A menu that stayed open has it still, and it shows nothing.
    t.app.pick(Pick::Progress);
    a_moment().await;
    assert!(!t.app.progress.is_open());
}

pub async fn the_window_waits_for_the_next_request() {
    let mut setup = slow();
    setup.times.linger = Duration::from_millis(300);
    let t = setup.start();
    let shows = Rc::new(std::cell::Cell::new(0));
    t.gate.close("destination");
    t.lock(&[&t.file("one.txt", "1")]);
    t.prompt().await.answer(&key(1));
    until("the window", || t.app.progress.is_open()).await;
    shows.set(shows.get() + 1);
    t.gate.open();
    t.idle().await;
    // Another right behind it: the window stays, and shows what the prompt is for.
    t.lock(&[&t.file("two.txt", "2")]);
    let prompt = t.prompt().await;
    assert!(t.app.progress.is_open());
    until("what it's for", || texts(t.app.progress.window()).iter().any(|text| text.contains("“two.txt”"))).await;
    prompt.answer(&key(1));
    t.idle().await;
    until("the window to go", || !t.app.progress.is_open()).await;
}
