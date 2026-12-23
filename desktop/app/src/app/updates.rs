//! The rest of the menu: Check for Updates…, Open filekey.app, Contact Us and Open at Login.

use super::App;
use crate::ending::Ending;
use crate::tasks;
use crate::updates::{BUILD, Found, SYSTEM, VERSION, version_line};
use crate::views::{Button, Role, UpdateChoice, UpdateScreen};
use crate::wording;
use std::rc::Rc;

const WEBSITE: &str = "https://filekey.app";
const CONTACT: &str = "contact@filekey.app";

impl App {
    /// Only when the person chooses it: FileKey never checks by itself. While it's checking, choosing it again brings its window
    /// forward. What came from a store is updated there.
    pub(super) fn check_for_updates(self: &Rc<Self>) {
        if let Some(page) = self.computer.store_page() {
            return self.open(page, "The Microsoft Store didn't open. That's where FileKey is updated.".into());
        }
        if self.update_check.borrow().is_some() {
            return self.updates.bring_forward();
        }
        self.updates.show(&UpdateScreen {
            headline: "Checking for updates…".into(),
            busy: true,
            buttons: vec![Button::cancel(UpdateChoice::Cancel)],
            ..UpdateScreen::default()
        });
        let (app, check) = (self.clone(), Rc::new(Ending::default()));
        *self.update_check.borrow_mut() = Some(check.clone());
        tasks::start(async move {
            let found = check.or(async { Ok(app.computer.find_newest().await) }).await;
            // Else it was cancelled.
            if let Ok(found) = found {
                app.update_check.take();
                app.show_found(found);
            }
        });
    }

    fn show_found(&self, found: Found) {
        let ok = vec![Button::preferred("OK", UpdateChoice::Dismiss)];
        let screen = match found {
            Found::Current => {
                self.say(&format!("FileKey {VERSION} (build {BUILD}) is up to date."));
                UpdateScreen {
                    headline: "FileKey is up to date".into(),
                    detail: format!("You have version {VERSION} (build {BUILD})."),
                    buttons: ok,
                    ..UpdateScreen::default()
                }
            }
            Found::Newer(latest) => {
                let (version, build) = (&latest.version, &latest.build);
                self.say(&format!("FileKey {version} (build {build}) is available. You have {VERSION} (build {BUILD})."));
                let screen = UpdateScreen {
                    headline: "A new version is available".into(),
                    // Builds are what's compared, so two of one version are told apart by that.
                    detail: if version == VERSION {
                        format!("Build {build} is ready to download. You have build {BUILD}.")
                    } else {
                        format!("Version {version} is ready to download. You have {VERSION}.")
                    },
                    changes: latest.changes_since(VERSION),
                    buttons: vec![
                        Button::new("Not Now", UpdateChoice::Dismiss, Role::Cancel),
                        Button::preferred("Download", UpdateChoice::Download),
                    ],
                    ..UpdateScreen::default()
                };
                *self.download_page.borrow_mut() = latest.page;
                screen
            }
            Found::Failed(failure) => {
                let why = failure.sentence();
                self.say(&format!("Couldn't check for updates: {why}"));
                UpdateScreen { headline: "Couldn't check for updates".into(), detail: why, buttons: ok, ..UpdateScreen::default() }
            }
        };
        self.updates.show(&screen);
    }

    pub(super) fn pressed_for_update(self: &Rc<Self>, choice: UpdateChoice) {
        match choice {
            UpdateChoice::Cancel => {
                if let Some(check) = self.update_check.take() {
                    check.end(wording::stopped());
                }
            }
            UpdateChoice::Download => self.open_page(self.download_page.borrow().clone()),
            UpdateChoice::Dismiss => {}
        }
    }

    pub(super) fn open_website(self: &Rc<Self>) {
        self.open_page(WEBSITE.into());
    }

    pub(super) fn open_page(self: &Rc<Self>, address: String) {
        let otherwise = format!("No browser opened. The page is {address}");
        self.open(address, otherwise);
    }

    /// Open a page or an email. If nothing here does that, the Logs window comes up and says `otherwise`.
    fn open(self: &Rc<Self>, address: String, otherwise: String) {
        let app = self.clone();
        tasks::start(async move {
            if !app.computer.open(&address).await {
                app.say(&otherwise);
                app.logs.show();
            }
        });
    }

    /// A new email to FileKey, with this copy's version at its end so that the answer can fit it. Nothing is sent until the person sends
    /// it.
    pub(super) fn contact_us(self: &Rc<Self>) {
        let about = format!("\r\n\r\n\r\n{}, {}", version_line(), self.computer.system_version());
        let subject = format!("FileKey for {SYSTEM}");
        let email = format!("mailto:{CONTACT}?subject={}&body={}", percent_encoded(&subject), percent_encoded(&about));
        self.open(email, format!("No email app opened. You can write to {CONTACT}."));
    }

    /// It's on from the first launch, so that FileKey's icon is there again after a restart. Once only: after that the person's own
    /// choice stands. A launch that couldn't turn it on leaves it to the next one.
    pub(super) fn open_at_login_by_default(&self) {
        if !self.settings.get(|saved| saved.open_at_login_set)
            && self.computer.is_installed()
            && self.computer.set_open_at_login(true).is_ok()
        {
            self.settings.change(|saved| saved.open_at_login_set = true);
        }
    }

    pub(super) fn toggle_open_at_login(&self) {
        self.settings.change(|saved| saved.open_at_login_set = true);
        let on = !self.computer.opens_at_login();
        if let Err(e) = self.computer.set_open_at_login(on) {
            let what = if on { "on" } else { "off" };
            self.say(&format!("Couldn't turn {what} Open at Login. {}", wording::error_sentence(&e)));
            self.logs.show();
        }
        self.refresh();
    }
}

fn percent_encoded(text: &str) -> String {
    let encoded = text.bytes().map(|byte| match byte {
        b'A'..=b'Z' | b'a'..=b'z' | b'0'..=b'9' | b'-' | b'.' | b'_' | b'~' => char::from(byte).to_string(),
        _ => format!("%{byte:02X}"),
    });
    encoded.collect()
}
