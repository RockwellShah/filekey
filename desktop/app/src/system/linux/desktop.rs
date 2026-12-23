//! This computer, as FileKey uses it.

use super::copy::OnlyCopy;
use super::passkeys::Passkeys;
use super::{bus, login};
use crate::computer::{Chooser, Computer, Later, Prompt, Wanted};
use crate::system::{Clipboard, Stop, note};
use crate::tasks;
use crate::updates::{self, Found};
use filekey_core::{Error, Result};
use filekey_passkeys::security_key::plugged_in;
use filekey_passkeys::{Answer, Created};
use std::any::Any;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::thread;
use std::time::{Duration, Instant};
use std::{env, fs};
use zbus::Connection;

pub struct Desktop {
    /// The session's, if it has one.
    bus: Option<Connection>,
    passkeys: Passkeys,
    clipboard: Clipboard,
}

impl Desktop {
    pub fn new(copy: &OnlyCopy) -> Self {
        Self { bus: copy.bus.clone(), passkeys: Passkeys::new(plugged_in()), clipboard: Clipboard::default() }
    }

    /// FileKey is about to go.
    pub fn close(&self) {
        self.clipboard.close();
    }

    /// Say when the computer goes to sleep, and when the screen locks.
    pub fn watch(&self, stop: Stop) {
        bus::watch(self.bus.clone(), stop);
        if let Some(bus) = self.bus.clone() {
            tasks::start(async move {
                let _ = bus::watch_screen_reader(bus, super::set_screen_reader).await;
            });
        }
    }
}

impl Desktop {
    /// Wait until the desktop has a place for FileKey's icon. Some never have.
    pub fn tray_is_there(&self) -> Later<()> {
        let bus = self.bus.clone();
        Box::pin(async move {
            let Some(bus) = bus else { return std::future::pending().await };
            if let Err(e) = bus::tray_host(&bus).await {
                note(&format!("tray: {e}"));
                std::future::pending::<()>().await;
            }
        })
    }
}

impl Computer for Desktop {
    fn sign_in(&self, prompt: Prompt, wanted: Wanted) -> Later<Result<Answer>> {
        self.passkeys.sign_in(prompt, wanted)
    }

    fn create_passkey(&self, prompt: Prompt, name: String, with_key: bool) -> Later<Result<Created>> {
        self.passkeys.create(prompt, name, with_key)
    }

    fn show_prompt(&self) {
        self.passkeys.bring_forward();
    }

    fn is_asking(&self) -> bool {
        self.passkeys.is_asking()
    }

    fn choose(&self, chooser: Chooser) -> Later<Result<Vec<PathBuf>>> {
        let Some(bus) = self.bus.clone() else {
            return Box::pin(async { Err(Error::new("no_chooser", "this session has no D-Bus, which file choosers need")) });
        };
        Box::pin(bus::choose(bus, chooser))
    }

    fn open(&self, address: &str) -> Later<bool> {
        let address = address.to_owned();
        Box::pin(async move { tasks::background(move || Ok(open(&address))).await.unwrap_or(false) })
    }

    fn show_in_folder(&self, path: &Path) {
        let (bus, path) = (self.bus.clone(), path.to_owned());
        tasks::start(async move {
            let shown = match &bus {
                Some(bus) => bus::show_in_folder(bus, &path).await,
                None => false,
            };
            if !shown && let Some(folder) = path.parent().and_then(Path::to_str).map(str::to_owned) {
                let _ = tasks::background(move || Ok(open(&folder))).await;
            }
        });
    }

    fn copy(&self, text: &str, private: bool) -> bool {
        self.clipboard.copy(text, private)
    }

    fn clear_copied(&self, is_it: &dyn Fn(&str) -> bool) -> bool {
        self.clipboard.clear_if(is_it)
    }

    fn keep_awake(&self, why: &'static str) -> Box<dyn Any> {
        self.bus.clone().map_or_else(|| Box::new(()) as Box<dyn Any>, |bus| Box::new(bus::keep_awake(bus, why)))
    }

    fn is_installed(&self) -> bool {
        login::is_installed()
    }

    fn right_click_needs_shift(&self) -> bool {
        false
    }

    fn opens_at_login(&self) -> bool {
        login::is_on()
    }

    fn set_open_at_login(&self, on: bool) -> Result<()> {
        login::set(on)
    }

    fn find_newest(&self) -> Later<Found> {
        Box::pin(updates::find())
    }

    fn system_version(&self) -> String {
        let release = fs::read_to_string("/etc/os-release").unwrap_or_default();
        let name = release.lines().find_map(|line| line.strip_prefix("PRETTY_NAME=")).map(|name| name.trim_matches('"').to_owned());
        let desktop = env::var("XDG_CURRENT_DESKTOP").ok().map(|name| name.replace(':', " "));
        [name, desktop].into_iter().flatten().filter(|name| !name.is_empty()).collect::<Vec<_>>().join(", ")
    }
}

/// Open an address, or a folder, with whatever the person opens those with. It waits until that has started.
fn open(address: &str) -> bool {
    let start = Command::new("xdg-open").arg(address).stdin(Stdio::null()).stdout(Stdio::null()).stderr(Stdio::null()).spawn();
    let Ok(mut opener) = start else { return false };
    let ends = Instant::now() + Duration::from_secs(5);
    while Instant::now() < ends {
        match opener.try_wait() {
            Ok(Some(how)) => return how.success(),
            Ok(None) => thread::sleep(Duration::from_millis(20)),
            Err(_) => return false,
        }
    }
    // On some desktops it stays for as long as the browser that it started.
    thread::spawn(move || opener.wait());
    true
}
