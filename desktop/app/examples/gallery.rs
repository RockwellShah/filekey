//! Every window of FileKey's with something in it, to see how they look on this system: `cargo run --example gallery -- FOLDER`
//! saves a picture of each, light and dark, and quits. A name after the folder, or part of one, saves only those. Nothing else happens,
//! and no passkey is asked for.

use filekey::updates;
use filekey::views::{
    Button, Choice, Home, Logs, Panel, Progress, RecoveryCode, RecoveryEntry, Role, Row, Screen, UpdateChoice, UpdateScreen, Updates,
};
use filekey_app as filekey;
use filekey_core::format::{Identity, Namespace};
use slint::ComponentHandle;
use slint::language::ColorScheme;
use std::fs;
use std::path::{Path, PathBuf};
use std::time::Duration;

use filekey::ui::{Menus, Palette, Symbol};

struct Gallery {
    folder: PathBuf,
    only: String,
    dark: bool,
}

impl Gallery {
    /// Once it's been laid out and drawn, and long enough to see it.
    async fn picture(&self, window: &slint::Window, name: &str) {
        if !name.contains(&self.only) {
            return;
        }
        filekey::tasks::sleep(Duration::from_millis(700)).await;
        let file = self.folder.join(format!("{name}{}.ppm", if self.dark { "-dark" } else { "" }));
        match window.take_snapshot() {
            Ok(picture) => save(&file, &picture),
            Err(e) => println!("{name}: {e}"),
        }
    }
}

/// As a PPM, which needs no library.
fn save(file: &Path, picture: &slint::SharedPixelBuffer<slint::Rgba8Pixel>) {
    let mut out = format!("P6\n{} {}\n255\n", picture.width(), picture.height()).into_bytes();
    out.extend(picture.as_slice().iter().flat_map(|p| [p.r, p.g, p.b]));
    fs::write(file, out).expect("the picture");
}

fn main() {
    let folder = PathBuf::from(std::env::args().nth(1).expect("a folder for the pictures"));
    let only = std::env::args().nth(2).unwrap_or_default();
    fs::create_dir_all(&folder).expect("the folder");
    let tray_free = async move {
        for dark in [false, true] {
            show_all(&Gallery { folder: folder.clone(), only: only.clone(), dark }).await;
        }
        slint::quit_event_loop().expect("the end");
    };
    slint::spawn_local(tray_free).expect("the event loop");
    slint::run_event_loop_until_quit().expect("the windows");
}

macro_rules! scheme {
    ($gallery:expr, $view:expr) => {
        $view.window().global::<Palette>().set_color_scheme(if $gallery.dark { ColorScheme::Dark } else { ColorScheme::Light })
    };
}

async fn show_all(gallery: &Gallery) {
    let home = Home::new();
    scheme!(gallery, home);
    home.set_menus(Menus { opens_at_login: true, ..Menus::default() });
    home.show();
    gallery.picture(home.window().window(), "home").await;
    home.set_menus(Menus { prompt: "Show Passkey Prompt".into(), working: true, shows_progress: true, ..Menus::default() });
    gallery.picture(home.window().window(), "home-working").await;
    home.window().set_shows_recovery(true);
    gallery.picture(home.window().window(), "home-recovery").await;
    home.close();

    let panel = Panel::new();
    scheme!(gallery, panel);
    panel.start_name("FileKey");
    for (name, screen) in screens() {
        panel.show(&screen);
        gallery.picture(panel.window().window(), name).await;
    }
    panel.close("done");

    let progress = Progress::new();
    scheme!(gallery, progress);
    progress.show_rows(&[
        ("Encrypting “Holiday video.mov”: 1.24 GB of 3.10 GB".into(), Some(0.4)),
        ("Preparing “Taxes” to encrypt…".into(), None),
    ]);
    progress.set_buttons(true, false);
    progress.present();
    gallery.picture(progress.window().window(), "progress").await;
    let report: Vec<String> = (1..=9)
        .map(|n| match n {
            1 => "Couldn't encrypt “A rather long name for a file, which goes on and on.pdf” because the passkey prompt was cancelled."
                .into(),
            n => format!("Couldn't decrypt “Report {n}.pdf.filekey”: it was encrypted with a different passkey, or it has been changed."),
        })
        .collect();
    progress.show_report(report.iter().map(String::as_str));
    progress.show_request(Some("This passkey prompt is for encrypting “Report.pdf”. 2 others are waiting."));
    gallery.picture(progress.window().window(), "progress-report").await;
    progress.show_rows(&[]);
    progress.show_request(None);
    progress.show_report(report[..1].iter().map(String::as_str));
    progress.set_buttons(false, true);
    gallery.picture(progress.window().window(), "progress-done").await;
    progress.put_away();

    let logs = Logs::new();
    scheme!(gallery, logs);
    logs.log("FileKey started");
    for n in 1..30 {
        logs.log(&format!("Encrypted “Report {n}.pdf” as “Report {n}.pdf.filekey”, with a line that's long enough to need a second one."));
    }
    logs.show();
    gallery.picture(logs.window().window(), "logs").await;
    logs.close();

    let site = Namespace::filekey_app();
    let identity = Identity::from_prf(&[7; 32], &site).expect("an identity");
    let code = RecoveryCode::new();
    scheme!(gallery, code);
    code.show(identity.recovery_words(), identity.fingerprint().code(), false);
    gallery.picture(code.window().window(), "recovery-warning").await;
    press(code.window(), "Show Recovery Code");
    code.note_copied(Some(30));
    gallery.picture(code.window().window(), "recovery-words").await;
    code.show(identity.recovery_words(), identity.fingerprint().code(), true);
    gallery.picture(code.window().window(), "recovery-file").await;
    code.close("done");

    let entry = RecoveryEntry::new(Box::leak(Box::default()));
    scheme!(gallery, entry);
    let asks = entry.clone();
    filekey::tasks::start(async move {
        let names = "“Report.pdf.filekey”, “Taxes.zip.filekey” and 4 more";
        let _ = asks.ask(vec!["nothing.filekey".into()], names, vec![site]).await;
    });
    gallery.picture(entry.window().window(), "entry-empty").await;
    entry.window().set_code("abandon ability able abuot above".into());
    entry.window().invoke_edited();
    gallery.picture(entry.window().window(), "entry-wrong").await;
    entry.window().set_code(identity.recovery_words().as_str().into());
    entry.window().invoke_edited();
    gallery.picture(entry.window().window(), "entry-whole").await;
    entry.cancel(filekey::wording::stopped(), "stop");

    let window = Updates::new();
    scheme!(gallery, window);
    let cancel = Button::cancel(UpdateChoice::Cancel);
    window.show(&UpdateScreen {
        headline: "Checking for updates…".into(),
        detail: "Checking filekey.app for the latest version.".into(),
        busy: true,
        buttons: vec![cancel],
        ..UpdateScreen::default()
    });
    gallery.picture(window.window().window(), "updates-checking").await;
    window.show(&UpdateScreen {
        headline: "A new version is available".into(),
        detail: format!("Version 1.1 is ready to download. You have {}.", updates::VERSION),
        changes: vec!["Bigger files encrypt faster.".into(), "A folder that changes while it's being encrypted is noticed sooner.".into()],
        busy: false,
        buttons: vec![Button::new("Not Now", UpdateChoice::Dismiss, Role::Cancel), Button::preferred("Download", UpdateChoice::Download)],
    });
    gallery.picture(window.window().window(), "updates-newer").await;
    window.close();
}

/// Press a button by what it says.
fn press(window: &filekey::ui::RecoveryCodeWindow, title: &str) {
    use slint::Model;
    let at = window.get_buttons().iter().position(|button| button.title == title).expect("the button");
    window.invoke_pressed(at as i32);
}

fn screens() -> Vec<(&'static str, Screen)> {
    let row = |symbol, title: &str, text: &str| Row { symbol, title: title.into(), text: text.into() };
    let choose = vec![
        Button::new("Use Existing Passkey", Choice::Existing, Role::Leading),
        Button::cancel(Choice::Cancel),
        Button::preferred("Create Passkey", Choice::Create),
    ];
    let phone = qr("FIDO:/08254689345129873451298734509187234501982734509182734509187234509182734509182734509187234509");
    vec![
        (
            "welcome",
            Screen {
                state: "welcome",
                title: "FileKey".into(),
                headline: "Welcome to FileKey".into(),
                centered: true,
                rows: vec![
                    row(Symbol::Document, "Right-click any file or folder to encrypt", "In File Explorer, choose “Encrypt with FileKey”."),
                    row(Symbol::Click, "Double-click to decrypt", "Only you can open it."),
                    row(Symbol::Lock, "Find us by the clock", "Look for the little lock in your taskbar, behind the ^ arrow."),
                ],
                buttons: vec![Button::preferred("Let's Go", Choice::Ok)],
                ..Screen::default()
            },
        ),
        (
            "backup-intro",
            Screen {
                state: "intro",
                title: "Set Up a Backup Key".into(),
                headline: "Set up a backup".into(),
                detail: "If you lose your passkey, these two get you back in.".into(),
                centered: true,
                rows: vec![
                    row(
                        Symbol::Key,
                        "Backup key",
                        "A second passkey. Save it somewhere other than your main one, like another password manager or security key.",
                    ),
                    row(
                        Symbol::Document,
                        "Encrypted recovery file",
                        "Save a copy of this file somewhere you can always access. It contains your recovery code, encrypted with your backup \
                         key.",
                    ),
                ],
                buttons: vec![Button::cancel(Choice::Cancel), Button::preferred("Continue", Choice::Ok)],
                ..Screen::default()
            },
        ),
        (
            "setup-choose",
            Screen {
                state: "choose",
                title: "Set Up FileKey".into(),
                headline: "Create a passkey to encrypt files".into(),
                detail: "Your passkey is the key to your files. It's saved in your password manager, on your phone or on a security key."
                    .into(),
                note: "If you've used FileKey before, use that passkey instead. A new one won't open your old files.".into(),
                shows_name: true,
                buttons: choose.clone(),
                ..Screen::default()
            },
        ),
        (
            "setup-waiting",
            Screen {
                state: "saving",
                title: "Set Up FileKey".into(),
                headline: "Save your new passkey".into(),
                detail: "Save it in the passkey window.".into(),
                shows_name: true,
                waiting: true,
                busy: true,
                buttons: choose,
                ..Screen::default()
            },
        ),
        (
            "setup-ready",
            Screen {
                state: "ready",
                title: "Set Up FileKey".into(),
                headline: "Encrypted with your new passkey".into(),
                detail: "“Report.pdf.filekey” is next to the original.".into(),
                note: "If you lose this passkey, you'll need a backup key or its recovery code to open your files.".into(),
                buttons: vec![
                    Button::new("Set Up a Backup Key…", Choice::Backup, Role::Leading),
                    Button::new("Show Recovery Code…", Choice::Recovery, Role::Plain),
                    Button::preferred("Done", Choice::Done),
                ],
                ..Screen::default()
            },
        ),
        (
            "key-phone",
            Screen {
                state: "phone",
                title: "Encrypt “Report.pdf”".into(),
                headline: "Scan with your phone".into(),
                detail: "Your phone needs Bluetooth on. Or touch your security key.".into(),
                code: Some(phone),
                buttons: vec![Button::cancel(Choice::Cancel)],
                ..Screen::default()
            },
        ),
        (
            "key-pin",
            Screen {
                state: "pin",
                title: "Encrypt “Report.pdf”".into(),
                headline: "Enter your security key's PIN".into(),
                detail: "3 tries left before the key locks.".into(),
                shows_pin: true,
                buttons: vec![Button::cancel(Choice::Cancel), Button::preferred("Continue", Choice::Ok)],
                ..Screen::default()
            },
        ),
        (
            "key-pick",
            Screen {
                state: "pick",
                title: "Decrypt “Report.pdf.filekey”".into(),
                headline: "Choose a passkey".into(),
                detail: "Your security key has more than one FileKey passkey.".into(),
                choices: vec!["FileKey · B29F 9A14".into(), "FileKey 2 · 0C41 77D0".into()],
                buttons: vec![Button::cancel(Choice::Cancel), Button::preferred("Continue", Choice::Ok)],
                ..Screen::default()
            },
        ),
    ]
}

/// Something that looks like a QR code, one pixel for each of its squares.
fn qr(text: &str) -> slint::Image {
    let size = 37;
    let mut pixels = slint::SharedPixelBuffer::<slint::Rgb8Pixel>::new(size, size);
    for (i, pixel) in pixels.make_mut_slice().iter_mut().enumerate() {
        let on = text.bytes().cycle().nth(i * 7).is_some_and(|b| (b as usize + i * i).is_multiple_of(3));
        *pixel = if on { slint::Rgb8Pixel::new(0, 0, 0) } else { slint::Rgb8Pixel::new(255, 255, 255) };
    }
    slint::Image::from_rgb8(pixels)
}
