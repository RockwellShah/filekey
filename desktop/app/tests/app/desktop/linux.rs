//! What a Linux desktop does for FileKey, with stand-ins for its services on a bus of the tests' own.

use super::{Chosen, Stops};
use crate::Test;
use crate::stand::key;
use crate::wait::{a_moment, until};
use filekey_app::app::{Request, Route};
use filekey_app::computer::{Choosing, Computer};
use filekey_app::errand::Errand;
use filekey_app::job::Mode;
use filekey_app::system::{self, Desktop, OnlyCopy, claim};
use filekey_app::tasks;
use filekey_app::wording::StopReason;
use std::cell::{Cell, RefCell};
use std::collections::HashMap;
use std::ffi::OsStr;
use std::future::poll_fn;
use std::io::{BufRead, BufReader, Read, pipe};
use std::os::unix::ffi::OsStrExt;
use std::os::unix::fs::PermissionsExt;
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Stdio};
use std::rc::Rc;
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use std::sync::{Arc, Mutex};
use std::task::Poll;
use std::time::{Duration, Instant};
use std::{env, fs};
use zbus::Connection;
use zbus::connection::Builder;
use zbus::message::Header;
use zbus::object_server::Interface;
use zbus::zvariant::{DynamicType, OwnedFd, OwnedObjectPath, OwnedValue, Value};

type Options = HashMap<String, OwnedValue>;

/// A bus with nothing on it, and nothing that it could start.
const CONFIG: &str = r#"<!DOCTYPE busconfig PUBLIC "-//freedesktop//DTD D-Bus Bus Configuration 1.0//EN"
 "http://www.freedesktop.org/standards/dbus/1.0/busconfig.dtd">
<busconfig>
  <type>session</type>
  <listen>unix:tmpdir=/tmp</listen>
  <auth>EXTERNAL</auth>
  <policy context="default"><allow send_destination="*"/><allow receive_sender="*"/><allow own="*"/></policy>
</busconfig>"#;

/// What the commands that FileKey runs are here: each says what it was run with, and answers what the test wrote for it.
const COMMAND: &str = r#"#!/bin/sh
here=$(dirname "$0") me=$(basename "$0")
echo "$*" >> "$here/$me.runs"
[ -f "$here/$me.says" ] && cat "$here/$me.says"
[ ! -f "$here/$me.fails" ]
"#;

/// A computer with nothing on it but a bus.
pub struct Bare {
    bus: Child,
    _folder: tempfile::TempDir,
}

impl Bare {
    /// It's before anything else, since nothing else may read the environment meanwhile.
    pub fn new() -> Self {
        let folder = tempfile::tempdir().unwrap();
        let config = folder.path().join("bus.conf");
        fs::write(&config, CONFIG).unwrap();
        let mut bus = Command::new("dbus-daemon")
            .arg("--nofork")
            .arg("--print-address")
            .arg(format!("--config-file={}", config.display()))
            .stdout(Stdio::piped())
            .spawn()
            .expect("dbus-daemon, which these tests need");
        let mut address = String::new();
        BufReader::new(bus.stdout.as_mut().unwrap()).read_line(&mut address).unwrap();
        let commands = folder.path().join("bin");
        fs::create_dir(&commands).unwrap();
        for name in ["xdg-open", "gsettings", "xfconf-query"] {
            fs::write(commands.join(name), COMMAND).unwrap();
            fs::set_permissions(commands.join(name), fs::Permissions::from_mode(0o755)).unwrap();
        }
        let path = [commands.into_os_string(), env::var_os("PATH").unwrap_or_default()].join(OsStr::new(":"));
        // SAFETY: There's no other thread yet.
        unsafe {
            env::set_var("DBUS_SESSION_BUS_ADDRESS", address.trim());
            env::set_var("DBUS_SYSTEM_BUS_ADDRESS", address.trim());
            env::set_var("PATH", path);
            env::set_var("XDG_CONFIG_HOME", folder.path().join("config"));
            env::remove_var("XDG_SESSION_ID");
            env::remove_var("APPIMAGE");
        }
        Self { bus, _folder: folder }
    }
}

impl Drop for Bare {
    fn drop(&mut self) {
        let _ = self.bus.kill();
        let _ = self.bus.wait();
    }
}

/// A command of the stand-in computer's.
struct Tool(PathBuf);

impl Tool {
    /// It answers `says`, and fails if that's `None`.
    fn new(name: &str, says: Option<&str>) -> Self {
        let first = env::var_os("PATH").and_then(|path| env::split_paths(&path).next());
        let tool = Self(first.unwrap().join(name));
        let _ = fs::remove_file(tool.file("runs"));
        fs::write(tool.file("says"), says.unwrap_or_default()).unwrap();
        match says {
            Some(_) => drop(fs::remove_file(tool.file("fails"))),
            None => fs::write(tool.file("fails"), "").unwrap(),
        }
        tool
    }

    fn file(&self, what: &str) -> PathBuf {
        self.0.with_extension(what)
    }

    /// What it was run with, a line for each time.
    fn runs(&self) -> Vec<String> {
        fs::read_to_string(self.file("runs")).unwrap_or_default().lines().map(String::from).collect()
    }
}

/// Another program on the bus.
struct Program(Connection);

impl Program {
    async fn new(name: &str, path: &str, object: impl Interface) -> Self {
        let bus = Builder::session().unwrap().serve_at(path, object).unwrap().name(name).unwrap().build().await;
        Self(bus.unwrap_or_else(|e| panic!("{name}: {e}")))
    }

    async fn and(self, path: &str, object: impl Interface) -> Self {
        assert!(self.0.object_server().at(path, object).await.unwrap());
        self
    }

    async fn says(&self, path: &str, interface: &str, signal: &str, body: &(impl serde::Serialize + DynamicType)) {
        self.0.emit_signal(None::<&str>, path, interface, signal, body).await.unwrap();
    }

    /// What it was asked last is answered by then: its thread, which does one thing after another, asks the bus something first.
    async fn ends(self) {
        zbus::fdo::DBusProxy::new(&self.0).await.unwrap().get_id().await.unwrap();
        self.0.close().await.unwrap();
    }
}

/// What a stand-in was asked, by its own bus's thread.
struct Heard<T>(Arc<Mutex<Vec<T>>>);

impl<T> Default for Heard<T> {
    fn default() -> Self {
        Self(Arc::default())
    }
}

impl<T> Clone for Heard<T> {
    fn clone(&self) -> Self {
        Self(self.0.clone())
    }
}

impl<T> Heard<T> {
    fn hear(&self, what: T) {
        self.0.lock().unwrap().push(what);
    }

    async fn next(&self, what: &str) -> T {
        until(what, || !self.0.lock().unwrap().is_empty()).await;
        self.0.lock().unwrap().remove(0)
    }

    fn is_empty(&self) -> bool {
        self.0.lock().unwrap().is_empty()
    }
}

/// The one copy, with what it was started for taken.
async fn this_copy() -> OnlyCopy {
    let mut copy = claim(&Errand::Open).expect("no other copy");
    assert_eq!(copy.next().await, Some(Errand::Open));
    let bus = copy.bus.clone().unwrap();
    let names = zbus::fdo::DBusProxy::new(&bus).await.unwrap();
    let ends = Instant::now() + Duration::from_secs(20);
    // The one before it may be just quitting.
    while names.get_name_owner(system::NAME.try_into().unwrap()).await.ok().as_ref() != bus.unique_name() {
        assert!(Instant::now() < ends, "the name is another copy's");
        a_moment().await;
    }
    copy
}

// Choosing files

const PORTAL: &str = "org.freedesktop.portal.Desktop";
const PORTAL_PATH: &str = "/org/freedesktop/portal/desktop";

/// The desktop's own chooser.
#[derive(Clone, Default)]
struct Portal {
    asked: Heard<Asked>,
    closed: Arc<AtomicUsize>,
    /// It answers this before it has said that it's up.
    at_once: Arc<Mutex<Option<Vec<&'static str>>>>,
}

struct Asked {
    title: String,
    options: Options,
    asker: String,
    request: String,
}

#[zbus::interface(name = "org.freedesktop.portal.FileChooser")]
impl Portal {
    async fn open_file(
        &self,
        #[zbus(header)] header: Header<'_>,
        #[zbus(connection)] bus: &Connection,
        _over: String,
        title: String,
        options: Options,
    ) -> OwnedObjectPath {
        let asker = header.sender().unwrap().to_string();
        let token = String::try_from(options["handle_token"].try_clone().unwrap()).unwrap();
        let request = format!("{PORTAL_PATH}/request/{}/{token}", asker.trim_start_matches(':').replace('.', "_"));
        bus.object_server().at(request.as_str(), Up(self.closed.clone())).await.unwrap();
        let asked = Asked { title, options, asker, request: request.clone() };
        let at_once = self.at_once.lock().unwrap().take();
        if let Some(addresses) = at_once {
            asked.answer(bus, 0, &addresses).await;
        }
        self.asked.hear(asked);
        OwnedObjectPath::try_from(request).unwrap()
    }
}

/// A chooser that's up.
struct Up(Arc<AtomicUsize>);

#[zbus::interface(name = "org.freedesktop.portal.Request")]
impl Up {
    fn close(&self) {
        self.0.fetch_add(1, Ordering::Relaxed);
    }
}

impl Asked {
    async fn answer(&self, bus: &Connection, how: u32, addresses: &[&str]) {
        let results = HashMap::from([("uris", Value::from(addresses.to_vec()))]);
        let to = Some(self.asker.as_str());
        bus.emit_signal(to, self.request.as_str(), "org.freedesktop.portal.Request", "Response", &(how, results)).await.unwrap();
    }

    fn option<T: TryFrom<OwnedValue>>(&self, name: &str) -> Option<T> {
        self.options.get(name).and_then(|value| T::try_from(value.try_clone().unwrap()).ok())
    }
}

pub async fn files_are_chosen_in_the_desktops_own_window() {
    let (copy, portal) = (this_copy().await, Portal::default());
    let desktop = Desktop::new(&copy);
    let program = Program::new(PORTAL, PORTAL_PATH, portal.clone()).await;

    let chosen = Chosen::new(&desktop, Choosing::Files, None);
    let asked = portal.asked.next("a chooser").await;
    assert_eq!(asked.title, "Choose files");
    assert_eq!(asked.option::<String>("accept_label").as_deref(), Some("Take"));
    assert_eq!((asked.option("multiple"), asked.option("directory")), (Some(true), Some(false)));
    assert!(!asked.options.contains_key("filters") && !asked.options.contains_key("current_folder"));
    asked.answer(&program.0, 0, &["file:///home/me/%C3%9Cbung%20100%25.txt", "file:///home/me/b", "trash:///c"]).await;
    assert_eq!(chosen.paths().await.unwrap(), [Path::new("/home/me/Übung 100%.txt"), Path::new("/home/me/b")]);

    for (what, multiple, directory) in [
        (Choosing::Folders, true, true),
        (Choosing::Folder, false, true),
        (Choosing::LockedFiles, true, false),
        (Choosing::LockedFile, false, false),
    ] {
        let chosen = Chosen::new(&desktop, what, Some(Path::new("/home/me/Documents")));
        let asked = portal.asked.next("a chooser").await;
        assert_eq!((asked.option("multiple"), asked.option("directory")), (Some(multiple), Some(directory)), "{what:?}");
        // It's bytes, and ends with a zero.
        assert_eq!(asked.option::<Vec<u8>>("current_folder").as_deref(), Some(&b"/home/me/Documents\0"[..]));
        let filters = asked.option::<Vec<(String, Vec<(u32, String)>)>>("filters");
        let first = filters.map(|filters| (filters[0].0.clone(), filters.len()));
        assert_eq!(first, (!directory).then(|| ("Encrypted files".to_owned(), 2)), "{what:?}");
        // The person changed their mind.
        asked.answer(&program.0, 1, &[]).await;
        assert!(chosen.paths().await.unwrap().is_empty());
    }
    program.ends().await;
    copy.name().release();
}

pub async fn a_chooser_closes_once_its_let_go() {
    let (copy, portal) = (this_copy().await, Portal::default());
    let desktop = Desktop::new(&copy);
    let program = Program::new(PORTAL, PORTAL_PATH, portal.clone()).await;

    let chosen = Chosen::new(&desktop, Choosing::Files, None);
    portal.asked.next("a chooser").await;
    a_moment().await;
    assert_eq!(portal.closed.load(Ordering::Relaxed), 0);
    chosen.let_go();
    until("the chooser to be closed", || portal.closed.load(Ordering::Relaxed) == 1).await;

    let chosen = Chosen::new(&desktop, Choosing::Files, None);
    let asked = portal.asked.next("a chooser").await;
    asked.answer(&program.0, 2, &[]).await;
    assert_eq!(chosen.paths().await.unwrap_err().code, "chooser_failed");

    // An answer can come before the call for it has returned.
    *portal.at_once.lock().unwrap() = Some(vec!["file:///home/me/a"]);
    assert_eq!(Chosen::new(&desktop, Choosing::Files, None).paths().await.unwrap(), [Path::new("/home/me/a")]);
    program.ends().await;
    copy.name().release();
}

pub async fn a_desktop_without_a_chooser_says_what_to_install() {
    let copy = this_copy().await;
    let failed = Chosen::new(&Desktop::new(&copy), Choosing::Files, None).paths().await.unwrap_err();
    assert_eq!(failed.code, "no_chooser");
    assert!(failed.message.contains("xdg-desktop-portal-gtk"), "{failed:?}");
    copy.name().release();
}

// Not going to sleep

/// GNOME's session, or its likes. It gives 7 to give back.
#[derive(Clone, Default)]
struct Session(Heard<String>);

#[zbus::interface(name = "org.gnome.SessionManager")]
impl Session {
    fn inhibit(&self, app: String, window: u32, why: String, what: u32) -> u32 {
        self.0.hear(format!("{app} {window} {what}: {why}"));
        7
    }

    fn uninhibit(&self, cookie: u32) {
        self.0.hear(format!("over {cookie}"));
    }
}

/// KDE's way, and its likes'.
#[derive(Clone, Default)]
struct Power(Heard<String>);

#[zbus::interface(name = "org.freedesktop.PowerManagement.Inhibit")]
impl Power {
    fn inhibit(&self, app: String, why: String) -> u32 {
        self.0.hear(format!("{app}: {why}"));
        8
    }

    #[zbus(name = "UnInhibit")]
    fn uninhibit(&self, cookie: u32) {
        self.0.hear(format!("over {cookie}"));
    }
}

pub async fn the_computer_stays_awake_for_as_long_as_its_told() {
    let (copy, session, power) = (this_copy().await, Session::default(), Power::default());
    let desktop = Desktop::new(&copy);
    let program = Program::new("org.freedesktop.PowerManagement", "/org/freedesktop/PowerManagement/Inhibit", power.clone()).await;
    let awake = desktop.keep_awake("FileKey is encrypting");
    assert_eq!(power.0.next("KDE to be asked").await, "FileKey: FileKey is encrypting");
    a_moment().await;
    assert!(power.0.is_empty());
    drop(awake);
    assert_eq!(power.0.next("KDE to be told that it's over").await, "over 8");

    let other = Program::new("org.gnome.SessionManager", "/org/gnome/SessionManager", session.clone()).await;
    let awake = desktop.keep_awake("FileKey is encrypting");
    // 4 keeps the computer from going to sleep by itself, and nothing else.
    assert_eq!(session.0.next("GNOME to be asked").await, "app.filekey.FileKey 0 4: FileKey is encrypting");
    drop(awake);
    assert_eq!(session.0.next("GNOME to be told that it's over").await, "over 7");
    assert!(power.0.is_empty());
    program.ends().await;
    other.ends().await;

    // Some desktops have neither, and work goes on all the same.
    drop(desktop.keep_awake("FileKey is encrypting"));
    a_moment().await;
    copy.name().release();
}

// Sleep and screen locks

const LOGIN: &str = "org.freedesktop.login1";
const LOGIN_PATH: &str = "/org/freedesktop/login1";
const SESSION_PATH: &str = "/org/freedesktop/login1/session/_32";

/// systemd's part.
#[derive(Clone, Default)]
struct Login {
    /// What sleep waits for, and whether that has been let go.
    waits: Heard<(String, Arc<AtomicBool>)>,
}

#[zbus::interface(name = "org.freedesktop.login1.Manager")]
impl Login {
    fn inhibit(&self, what: String, who: String, _why: String, mode: String) -> OwnedFd {
        let (mut mine, theirs) = pipe().unwrap();
        let is_over = Arc::new(AtomicBool::new(false));
        self.waits.hear((format!("{what} {who} {mode}"), is_over.clone()));
        std::thread::spawn(move || {
            // It ends once the other end is closed.
            let _ = mine.read(&mut [0]);
            is_over.store(true, Ordering::Relaxed);
        });
        std::os::fd::OwnedFd::from(theirs).into()
    }

    fn get_session(&self, _id: String) -> OwnedObjectPath {
        OwnedObjectPath::try_from(SESSION_PATH).unwrap()
    }
}

struct LoginSession;

#[zbus::interface(name = "org.freedesktop.login1.Session")]
impl LoginSession {}

async fn login() -> (Program, Login) {
    let login = Login::default();
    let program = Program::new(LOGIN, LOGIN_PATH, login.clone()).await.and(SESSION_PATH, LoginSession).await;
    (program, login)
}

pub async fn sleep_waits_until_whats_being_written_is_gone() {
    let (copy, (program, login)) = (this_copy().await, login().await);
    let stops = Stops::watch(&Desktop::new(&copy));
    let sleeps = |sleeps: bool| {
        let program = &program;
        async move { program.says(LOGIN_PATH, "org.freedesktop.login1.Manager", "PrepareForSleep", &(sleeps,)).await }
    };
    for _ in 0..2 {
        let (what, is_over) = login.waits.next("FileKey to have sleep wait for it").await;
        assert_eq!(what, "sleep FileKey delay");
        stops.has_none().await;
        sleeps(true).await;
        assert_eq!(stops.next().await, StopReason::Sleep);
        a_moment().await;
        assert!(!is_over.load(Ordering::Relaxed), "sleep has to wait until the stop is done");
        stops.over.take().unwrap().send(()).unwrap();
        until("sleep to go on", || is_over.load(Ordering::Relaxed)).await;
        // There's nothing to wait for until it's awake again.
        a_moment().await;
        assert!(login.waits.is_empty());
        sleeps(false).await;
    }
    program.ends().await;
    copy.name().release();
}

async fn is_locked(program: &Program, locked: bool) {
    let now = (LOGIN.to_owned() + ".Session", HashMap::from([("LockedHint", Value::from(locked))]), Vec::<String>::new());
    program.says(SESSION_PATH, "org.freedesktop.DBus.Properties", "PropertiesChanged", &now).await;
}

struct Screensaver;

#[zbus::interface(name = "org.cinnamon.ScreenSaver")]
impl Screensaver {}

const CINNAMON: [&str; 2] = ["org.cinnamon.ScreenSaver", "/org/cinnamon/ScreenSaver"];

pub async fn a_screen_lock_is_told_of_once() {
    let (copy, (program, login)) = (this_copy().await, login().await);
    let stops = Stops::watch(&Desktop::new(&copy));
    login.waits.next("FileKey to be watching").await;
    a_moment().await;
    is_locked(&program, false).await;
    stops.has_none().await;
    // A lock that's asked for is one too, and what follows of it isn't another.
    program.says(SESSION_PATH, "org.freedesktop.login1.Session", "Lock", &()).await;
    is_locked(&program, true).await;
    assert_eq!(stops.next().await, StopReason::Screen);
    is_locked(&program, false).await;
    stops.has_none().await;
    // The next one is another, however soon it comes.
    is_locked(&program, true).await;
    assert_eq!(stops.next().await, StopReason::Screen);
    program.ends().await;
    copy.name().release();
}

pub async fn a_screensaver_stops_filekey_only_if_it_locks() {
    let settings = Tool::new("gsettings", Some("false\n"));
    let (copy, (program, login)) = (this_copy().await, login().await);
    let stops = Stops::watch(&Desktop::new(&copy));
    login.waits.next("FileKey to be watching").await;
    // Desktops start theirs whenever they like.
    let screensaver = Program::new(CINNAMON[0], CINNAMON[1], Screensaver).await;
    a_moment().await;
    screensaver.says(CINNAMON[1], CINNAMON[0], "ActiveChanged", &(true,)).await;
    // The copies of the scenarios before this one still look too.
    until("the setting to be looked at", || !settings.runs().is_empty()).await;
    assert!(settings.runs().iter().all(|run| run == "get org.cinnamon.desktop.screensaver lock-enabled"));
    stops.has_none().await;
    screensaver.says(CINNAMON[1], CINNAMON[0], "ActiveChanged", &(false,)).await;

    Tool::new("gsettings", Some("true\n"));
    for _ in 0..2 {
        screensaver.says(CINNAMON[1], CINNAMON[0], "ActiveChanged", &(true,)).await;
        assert_eq!(stops.next().await, StopReason::Screen);
        screensaver.says(CINNAMON[1], CINNAMON[0], "ActiveChanged", &(false,)).await;
    }
    screensaver.ends().await;
    program.ends().await;
    copy.name().release();
}

// One copy

pub async fn another_copy_hands_over_what_it_was_started_for() {
    let mut copy = this_copy().await;
    let odd = Path::new(OsStr::from_bytes(b"/home/me/\xFF odd \xC3\x9C"));
    let request = Errand::Request(Request { mode: Mode::Lock, route: Route::RightClick, paths: vec![odd.into(), "/home/me/b".into()] });
    for errand in [request, Errand::Open, Errand::Quit] {
        assert!(claim(&errand).is_none(), "{errand:?} is the first copy's");
        assert_eq!(copy.next().await, Some(errand));
    }
    // What comes after it was told to quit is the next copy's, and so is all that comes later.
    let mut next = claim(&Errand::Open).expect("a copy of its own");
    copy.name().release();
    a_moment().await;
    assert!(claim(&Errand::Quit).is_none());
    assert_eq!((next.next().await, next.next().await), (Some(Errand::Open), Some(Errand::Quit)));
    let mut more = Box::pin(copy.next());
    assert!(poll_fn(|context| Poll::Ready(more.as_mut().poll(context).is_pending())).await);
    next.name().release();
}

pub async fn quit_leaves_nothing_behind() {
    let t = Test::new();
    let state = t.settings().with_file_name("state");
    fs::create_dir_all(state.join("filekey")).unwrap();
    let quit = || {
        let mut command = Command::new(env!("CARGO_BIN_EXE_filekey"));
        command.arg("--quit").env("XDG_STATE_HOME", &state).stdout(Stdio::null()).stderr(Stdio::null());
        command
    };
    // No FileKey runs, but one that did crashed.
    t.crash();
    fs::rename(t.settings().with_file_name("ledger"), state.join("filekey/scratch")).unwrap();
    let left = t.listing();
    assert!(left.len() > 1 && quit().status().unwrap().success());
    assert_eq!((t.listing(), fs::read_dir(state.join("filekey/scratch")).unwrap().count()), (vec!["photos.zip.filekey".into()], 0));
    // One that runs is told to quit, and this ends once that has removed what it was writing.
    let mut copy = this_copy().await;
    let entry = state.join("filekey/scratch/0123456789abcdef0123456789abcdef");
    let writing = fs::File::create(&entry).unwrap();
    writing.lock().unwrap();
    let child = RefCell::new(quit().spawn().unwrap());
    assert_eq!(copy.next().await, Some(Errand::Quit));
    tasks::sleep(Duration::from_millis(500)).await;
    assert!(child.borrow_mut().try_wait().unwrap().is_none());
    fs::remove_file(entry).unwrap();
    until("it to end", || child.borrow_mut().try_wait().unwrap().is_some_and(|ended| ended.success())).await;
    copy.name().release();
}

// The rest

struct Watcher;

#[zbus::interface(name = "org.kde.StatusNotifierWatcher")]
impl Watcher {}

pub async fn the_icon_waits_for_a_place_to_be() {
    let copy = this_copy().await;
    let desktop = Desktop::new(&copy);
    let is_there = Rc::new(Cell::new(false));
    let (there, gives) = (desktop.tray_is_there(), is_there.clone());
    tasks::start(async move {
        there.await;
        gives.set(true);
    });
    a_moment().await;
    assert!(!is_there.get());
    let program = Program::new("org.kde.StatusNotifierWatcher", "/StatusNotifierWatcher", Watcher).await;
    until("the icon's place", || is_there.get()).await;
    desktop.tray_is_there().await;
    program.ends().await;
    copy.name().release();
}

#[derive(Clone, Default)]
struct FileManager(Heard<Vec<String>>);

#[zbus::interface(name = "org.freedesktop.FileManager1")]
impl FileManager {
    fn show_items(&self, items: Vec<String>, _startup: String) {
        self.0.hear(items);
    }
}

pub async fn a_file_is_shown_in_its_folder() {
    let (copy, files, opener) = (this_copy().await, FileManager::default(), Tool::new("xdg-open", Some("")));
    let desktop = Desktop::new(&copy);
    let program = Program::new("org.freedesktop.FileManager1", "/org/freedesktop/FileManager1", files.clone()).await;
    desktop.show_in_folder(Path::new("/home/me/a b.filekey"));
    assert_eq!(files.0.next("the file to be shown").await, ["file:///home/me/a%20b.filekey"]);
    program.ends().await;
    assert!(opener.runs().is_empty());
    // With no file manager that knows how, its folder opens.
    desktop.show_in_folder(Path::new("/home/me/a b.filekey"));
    until("the folder to open", || opener.runs() == ["/home/me"]).await;
    copy.name().release();
}

pub async fn an_address_opens_with_what_the_person_uses() {
    let copy = this_copy().await;
    let desktop = Desktop::new(&copy);
    let opener = Tool::new("xdg-open", Some(""));
    assert!(desktop.open("https://filekey.app").await);
    assert_eq!(opener.runs(), ["https://filekey.app"]);
    Tool::new("xdg-open", None);
    assert!(!desktop.open("mailto:someone").await);
    copy.name().release();
}

pub async fn it_opens_at_login_by_an_entry_of_its_own() {
    let copy = this_copy().await;
    let desktop = Desktop::new(&copy);
    let entry = PathBuf::from(env::var_os("XDG_CONFIG_HOME").unwrap()).join("autostart/app.filekey.FileKey.desktop");
    assert!(!desktop.opens_at_login());
    desktop.set_open_at_login(false).unwrap();
    desktop.set_open_at_login(true).unwrap();
    assert!(desktop.opens_at_login());
    let text = fs::read_to_string(&entry).unwrap();
    let program = env::current_exe().unwrap();
    assert!(text.contains(&format!("\nExec=\"{}\" --at-login\n", program.display())), "{text}");
    // The desktop's own settings can turn it off.
    fs::write(&entry, text.replace("enabled=true", "enabled=false")).unwrap();
    assert!(!desktop.opens_at_login());
    desktop.set_open_at_login(true).unwrap();
    assert!(desktop.opens_at_login());
    desktop.set_open_at_login(false).unwrap();
    assert!(!desktop.opens_at_login() && !entry.exists());
    copy.name().release();
}

struct Accessibility(bool);

#[zbus::interface(name = "org.a11y.Status")]
impl Accessibility {
    #[zbus(property)]
    fn screen_reader_enabled(&self) -> bool {
        self.0
    }
}

pub async fn a_screen_reader_is_noticed() {
    const PATH: &str = "/org/a11y/bus";
    let copy = this_copy().await;
    let program = Program::new("org.a11y.Bus", PATH, Accessibility(false)).await;
    let _stops = Stops::watch(&Desktop::new(&copy));
    a_moment().await;
    assert!(!system::has_screen_reader());
    let status = program.0.object_server().interface::<_, Accessibility>(PATH).await.unwrap();
    for on in [true, false] {
        let mut now = status.get_mut().await;
        now.0 = on;
        now.screen_reader_enabled_changed(status.signal_emitter()).await.unwrap();
        drop(now);
        until("the screen reader to be noticed", || system::has_screen_reader() == on).await;
    }
    program.ends().await;
    copy.name().release();
}

/// zbus has threads of its own for a moment. One that stays would wake up twice a second, all day.
pub async fn nothing_that_helped_with_the_bus_stays() {
    let copy = this_copy().await;
    let is_helper = |thread: fs::DirEntry| fs::read_to_string(thread.path().join("comm")).is_ok_and(|name| name.starts_with("blocking"));
    until("them to go", || !fs::read_dir("/proc/self/task").unwrap().flatten().any(is_helper)).await;
    copy.name().release();
}

/// How much of this program is in memory, in MB.
fn memory() -> u64 {
    let status = fs::read_to_string("/proc/self/status").unwrap();
    let now = status.lines().find_map(|line| line.strip_prefix("VmRSS:")).unwrap();
    now.trim().strip_suffix(" kB").unwrap().parse::<u64>().unwrap() / 1024
}

/// glibc would keep much of it for itself.
pub async fn what_a_large_folder_took_goes_back() {
    let t = Test::new();
    let folder = t.path("Folder");
    let inside = (0..8).fold(folder.clone(), |path, _| path.join("long name ".repeat(24).trim_end()));
    fs::create_dir_all(&inside).unwrap();
    (0..5_000).for_each(|n| fs::write(inside.join(n.to_string()), "").unwrap());
    let before = memory();
    t.lock(&[&folder]);
    t.prompt().await.answer(&key(1));
    t.idle().await;
    fs::remove_dir_all(&folder).unwrap();
    t.unlock(&[&t.path("Folder.zip.filekey")]);
    t.prompt().await.answer(&key(1));
    t.idle().await;
    assert_eq!(fs::read_dir(&inside).unwrap().count(), 5_000);
    assert!(memory() < before + 8, "{before} MB before it, and {} after", memory());
}
