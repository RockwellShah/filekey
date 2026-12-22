//! What FileKey asks of the desktop over D-Bus: its file chooser, not to go to sleep, to show a file in its folder, and to say when
//! the computer goes to sleep or the screen locks. Each desktop has some of it its own way.

use crate::computer::{Chooser, Choosing};
use crate::tasks;
use crate::wording::StopReason;
use filekey_core::{Error, Result};
use std::cell::Cell;
use std::collections::HashMap;
use std::ffi::OsString;
use std::os::unix::ffi::{OsStrExt, OsStringExt};
use std::path::{Path, PathBuf};
use std::process::Command;
use std::rc::Rc;
use std::time::{Duration, Instant};
use zbus::export::ordered_stream::OrderedStreamExt;
use zbus::zvariant::{OwnedFd, OwnedObjectPath, OwnedValue, Value};
use zbus::{Connection, Proxy};

const PORTAL: &str = "org.freedesktop.portal.Desktop";

/// Another program's object. Nothing of it is kept: each look is a fresh one.
async fn object<'a>(bus: &Connection, program: &'a str, path: &'a str, interface: &'a str) -> zbus::Result<Proxy<'a>> {
    zbus::proxy::Builder::new(bus)
        .destination(program)?
        .path(path)?
        .interface(interface)?
        .cache_properties(zbus::proxy::CacheProperties::No)
        .build()
        .await
}

// Choosing files

/// A chooser that's up. Letting go of it closes it.
struct Open(Option<Proxy<'static>>);

impl Drop for Open {
    fn drop(&mut self) {
        if let Some(request) = self.0.take() {
            tasks::start(async move {
                let _ = request.call_method("Close", &()).await;
            });
        }
    }
}

/// The desktop's own file chooser.
pub async fn choose(bus: Connection, chooser: Chooser) -> Result<Vec<PathBuf>> {
    let failed = |e: zbus::Error| {
        super::note(&format!("chooser: {e}"));
        let why = "this desktop has no file chooser that FileKey can use. Installing xdg-desktop-portal-gtk adds one";
        Error::new("no_chooser", why)
    };
    thread_local!(static COUNT: Cell<u32> = const { Cell::new(0) });
    let token = format!("filekey{}", COUNT.replace(COUNT.get() + 1));
    let me = bus.unique_name().map(|name| name.trim_start_matches(':').replace('.', "_")).unwrap_or_default();
    let path = format!("/org/freedesktop/portal/desktop/request/{me}/{token}");
    // Its answer could come before the call returns.
    let request = zbus::proxy::Builder::<Proxy>::new(&bus)
        .destination(PORTAL)
        .and_then(|request| request.path(path))
        .and_then(|request| request.interface("org.freedesktop.portal.Request"));
    let request = request.map_err(failed)?.cache_properties(zbus::proxy::CacheProperties::No).build().await.map_err(failed)?;
    let mut answers = request.receive_signal("Response").await.map_err(failed)?;

    let mut options = HashMap::<&str, Value>::from([
        ("handle_token", token.as_str().into()),
        ("accept_label", chooser.button.into()),
        ("multiple", matches!(chooser.what, Choosing::Files | Choosing::Folders | Choosing::LockedFiles).into()),
        ("directory", matches!(chooser.what, Choosing::Folders | Choosing::Folder).into()),
    ]);
    if let Some(folder) = &chooser.start {
        options.insert("current_folder", Value::from([folder.as_os_str().as_bytes(), b"\0"].concat()));
    }
    if matches!(chooser.what, Choosing::LockedFiles | Choosing::LockedFile) {
        // Case counts in these.
        let locked = vec![(0u32, "*.[fF][iI][lL][eE][kK][eE][yY]")];
        options.insert("filters", Value::from(vec![("Encrypted files", locked), ("All files", vec![(0u32, "*")])]));
    }
    let portal = object(&bus, PORTAL, "/org/freedesktop/portal/desktop", "org.freedesktop.portal.FileChooser").await.map_err(failed)?;
    let _open = Open(Some(request.clone()));
    let _: OwnedObjectPath = portal.call("OpenFile", &("", chooser.title, options)).await.map_err(failed)?;
    let answer = answers.next().await.ok_or_else(|| failed(zbus::Error::InvalidReply))?;
    let (how, mut results) = answer.body().deserialize::<(u32, HashMap<String, OwnedValue>)>().map_err(failed)?;
    match how {
        0 => {
            let addresses = results.remove("uris").and_then(|uris| Vec::<String>::try_from(uris).ok()).unwrap_or_default();
            Ok(addresses.iter().filter_map(|address| path_of(address)).collect())
        }
        1 => Ok(Vec::new()),
        _ => Err(Error::new("chooser_failed", "the file chooser closed by itself")),
    }
}

/// The path in a file's address.
fn path_of(address: &str) -> Option<PathBuf> {
    let mut rest = address.strip_prefix("file://")?.bytes();
    let mut path = Vec::new();
    while let Some(byte) = rest.next() {
        path.push(match byte {
            b'%' => {
                let digit = |byte: Option<u8>| char::from(byte?).to_digit(16);
                (digit(rest.next())? * 16 + digit(rest.next())?) as u8
            }
            byte => byte,
        });
    }
    Some(PathBuf::from(OsString::from_vec(path))).filter(|path| path.is_absolute())
}

fn address_of(path: &Path) -> String {
    let encoded = path.as_os_str().as_bytes().iter().map(|byte| match byte {
        b'A'..=b'Z' | b'a'..=b'z' | b'0'..=b'9' | b'-' | b'.' | b'_' | b'~' | b'/' => char::from(*byte).to_string(),
        _ => format!("%{byte:02X}"),
    });
    format!("file://{}", encoded.collect::<String>())
}

/// Open the folder that `path` is in, with that selected. It gives false if no file manager here can.
pub async fn show_in_folder(bus: &Connection, path: &Path) -> bool {
    let show = async {
        let files = object(bus, "org.freedesktop.FileManager1", "/org/freedesktop/FileManager1", "org.freedesktop.FileManager1").await?;
        files.call_method("ShowItems", &(vec![address_of(path)], "")).await
    };
    show.await.is_ok()
}

// Not going to sleep

/// Each kind of desktop's own way: GNOME, Cinnamon, MATE and Budgie have the first, and KDE, Xfce and LXQt the second.
enum Awake {
    Session(u32),
    Power(u32),
}

const SESSION: [&str; 3] = ["org.gnome.SessionManager", "/org/gnome/SessionManager", "org.gnome.SessionManager"];
const POWER: [&str; 3] =
    ["org.freedesktop.PowerManagement", "/org/freedesktop/PowerManagement/Inhibit", "org.freedesktop.PowerManagement.Inhibit"];

async fn stay_awake(bus: &Connection, why: &str) -> Option<Awake> {
    let call = |[program, path, interface]: [&'static str; 3]| async move { object(bus, program, path, interface).await.ok() };
    // 4 is only the computer's own going to sleep. The person's isn't in the way of anything.
    if let Some(session) = call(SESSION).await
        && let Ok(cookie) = session.call("Inhibit", &("app.filekey.FileKey", 0u32, why, 4u32)).await
    {
        return Some(Awake::Session(cookie));
    }
    let cookie = call(POWER).await?.call("Inhibit", &("FileKey", why)).await;
    cookie.ok().map(Awake::Power)
}

async fn let_sleep(bus: &Connection, awake: Awake) {
    let ([program, path, interface], done, cookie) = match awake {
        Awake::Session(cookie) => (SESSION, "Uninhibit", cookie),
        Awake::Power(cookie) => (POWER, "UnInhibit", cookie),
    };
    if let Ok(object) = object(bus, program, path, interface).await {
        let _ = object.call_method(done, &(cookie,)).await;
    }
}

/// The computer doesn't go to sleep by itself until this is let go.
pub struct KeptAwake(Option<tokio::sync::oneshot::Sender<()>>);

pub fn keep_awake(bus: Connection, why: &'static str) -> KeptAwake {
    let (over, waits) = tokio::sync::oneshot::channel();
    tasks::start(async move {
        if let Some(awake) = stay_awake(&bus, why).await {
            let _ = waits.await;
            let_sleep(&bus, awake).await;
        }
    });
    KeptAwake(Some(over))
}

impl Drop for KeptAwake {
    fn drop(&mut self) {
        if let Some(over) = self.0.take() {
            let _ = over.send(());
        }
    }
}

// Screen locks and sleep

/// Told of each, and gives what the computer's sleep should wait for.
pub type Stop = Rc<dyn Fn(StopReason) -> crate::computer::Later<()>>;

/// Say when the computer goes to sleep, and when the screen locks.
pub fn watch(session: Option<Connection>, stop: Stop) {
    let last = Rc::new(Cell::new(None::<Instant>));
    let locked = Rc::new({
        let stop = stop.clone();
        move || {
            // One lock can be told of in several ways.
            let now = Instant::now();
            if last.replace(Some(now)).is_none_or(|last| now - last > Duration::from_secs(5)) {
                tasks::start(stop(StopReason::Screen));
            }
        }
    });
    tasks::start({
        let locked = locked.clone();
        async move {
            let Ok(system) = Connection::system().await else { return super::note("no system bus") };
            tasks::start(said(watch_sleep(system.clone(), stop), "sleep"));
            tasks::start(said(watch_lock(system, locked), "screen lock"));
        }
    });
    if let Some(session) = session {
        for desktop in &SCREENSAVERS {
            tasks::start(said(watch_screensaver(session.clone(), desktop, locked.clone()), "screensaver"));
        }
    }
}

async fn said(watch: impl Future<Output = zbus::Result<()>>, what: &str) {
    if let Err(e) = watch.await {
        super::note(&format!("{what}: {e}"));
    }
}

const LOGIN: &str = "org.freedesktop.login1";

async fn watch_sleep(system: Connection, stop: Stop) -> zbus::Result<()> {
    let login = object(&system, LOGIN, "/org/freedesktop/login1", "org.freedesktop.login1.Manager").await?;
    let mut changes = login.receive_signal("PrepareForSleep").await?;
    loop {
        // While this is held, the computer waits (for 5 seconds at most) until what's being written is gone.
        let wait: Option<OwnedFd> = login.call("Inhibit", &("sleep", "FileKey", "Stopping its work", "delay")).await.ok();
        loop {
            let Some(change) = changes.next().await else { return Ok(()) };
            if change.body().deserialize::<bool>()? {
                break;
            }
        }
        stop(StopReason::Sleep).await;
        drop(wait);
        // Until it's awake again, there's nothing to hold.
        while changes.next().await.is_some_and(|change| change.body().deserialize().unwrap_or(false)) {}
    }
}

/// GNOME and KDE say in the session's record that the screen is locked. Others at least follow when a lock is asked for there.
async fn watch_lock(system: Connection, locked: Rc<impl Fn() + 'static>) -> zbus::Result<()> {
    let login = object(&system, LOGIN, "/org/freedesktop/login1", "org.freedesktop.login1.Manager").await?;
    let named = std::env::var("XDG_SESSION_ID").unwrap_or_else(|_| "auto".into());
    let mut session: zbus::Result<OwnedObjectPath> = login.call("GetSession", &(named,)).await;
    if session.is_err() {
        session = login.call("GetSession", &("auto",)).await;
    }
    let session = session?;
    let asked = object(&system, LOGIN, session.as_str(), "org.freedesktop.login1.Session").await?;
    let mut asks = asked.receive_signal("Lock").await?;
    let properties = object(&system, LOGIN, session.as_str(), "org.freedesktop.DBus.Properties").await?;
    let mut changes = properties.receive_signal("PropertiesChanged").await?;
    tasks::start({
        let locked = locked.clone();
        async move {
            while asks.next().await.is_some() {
                locked();
            }
        }
    });
    while let Some(change) = changes.next().await {
        let (_, now, _): (String, HashMap<String, OwnedValue>, Vec<String>) = change.body().deserialize()?;
        if now.get("LockedHint").is_some_and(|hint| hint.downcast_ref::<bool>() == Ok(true)) {
            locked();
        }
    }
    Ok(())
}

/// The screensavers that lock the screen themselves and don't say so in the session's record. Whether one of them locks is a setting.
struct Screensaver {
    name: &'static str,
    path: &'static str,
    /// What says "false" when it only covers the screen.
    locks: &'static [&'static [&'static str]],
}

const SCREENSAVERS: [Screensaver; 3] = [
    Screensaver {
        name: "org.cinnamon.ScreenSaver",
        path: "/org/cinnamon/ScreenSaver",
        locks: &[&["gsettings", "get", "org.cinnamon.desktop.screensaver", "lock-enabled"]],
    },
    Screensaver {
        name: "org.mate.ScreenSaver",
        path: "/org/mate/ScreenSaver",
        locks: &[&["gsettings", "get", "org.mate.screensaver", "lock-enabled"]],
    },
    Screensaver {
        name: "org.xfce.ScreenSaver",
        path: "/org/xfce/ScreenSaver",
        locks: &[
            &["xfconf-query", "-c", "xfce4-screensaver", "-p", "/lock/enabled"],
            &["xfconf-query", "-c", "xfce4-screensaver", "-p", "/lock/saver-activation/enabled"],
        ],
    },
];

async fn watch_screensaver(session: Connection, desktop: &'static Screensaver, locked: Rc<impl Fn() + 'static>) -> zbus::Result<()> {
    let screensaver = object(&session, desktop.name, desktop.path, desktop.name).await?;
    let mut changes = screensaver.receive_signal("ActiveChanged").await?;
    while let Some(change) = changes.next().await {
        if change.body().deserialize::<bool>()? {
            let says_no = |command: &&[&str]| {
                Command::new(command[0]).args(&command[1..]).output().is_ok_and(|answer| answer.stdout.starts_with(b"false"))
            };
            let locks = tasks::background(move || Ok(!desktop.locks.iter().any(says_no))).await;
            if locks.unwrap_or(true) {
                locked();
            }
        }
    }
    Ok(())
}

// The tray

/// Wait until something shows tray icons. GNOME does only with an extension, which some distributions add.
pub async fn tray_host(bus: &Connection) -> zbus::Result<()> {
    const WATCHER: &str = "org.kde.StatusNotifierWatcher";
    let names = zbus::fdo::DBusProxy::new(bus).await?;
    let mut changes = names.receive_name_owner_changed_with_args(&[(0, WATCHER)]).await?;
    if names.name_has_owner(WATCHER.try_into()?).await? {
        return Ok(());
    }
    while let Some(change) = changes.next().await {
        if change.args()?.new_owner().is_some() {
            return Ok(());
        }
    }
    Err(zbus::Error::InvalidReply)
}

// Screen readers

/// Follow whether a screen reader is on.
pub async fn watch_screen_reader(session: Connection, tell: impl Fn(bool)) -> zbus::Result<()> {
    const BUS: &str = "org.a11y.Bus";
    const STATUS: &str = "org.a11y.Status";
    let status = object(&session, BUS, "/org/a11y/bus", STATUS).await?;
    let properties = object(&session, BUS, "/org/a11y/bus", "org.freedesktop.DBus.Properties").await?;
    let mut changes = properties.receive_signal("PropertiesChanged").await?;
    loop {
        tell(status.get_property("ScreenReaderEnabled").await.unwrap_or(false));
        if changes.next().await.is_none() {
            return Ok(());
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_path_has_an_address() {
        let path = Path::new("/home/me/Übung 100%/a#b?.txt");
        assert_eq!(address_of(path), "file:///home/me/%C3%9Cbung%20100%25/a%23b%3F.txt");
        assert_eq!(path_of(&address_of(path)).as_deref(), Some(path));
        for other in ["smb://server/share/a.txt", "file://", "file:///a%2", "file:///a%zz", "/home/me", ""] {
            assert_eq!(path_of(other), None, "{other}");
        }
    }
}
