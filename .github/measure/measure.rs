//! FileKey itself, with a passkey that answers by itself, and what it takes of the computer: `measure FOLDER STEP…`, where a step is a
//! word and a number: `idle:10 windows:50 big:1024 many:1000 folder:100000 requests:500 refused:2000 log:100000 prompts:100`.

use filekey_app::app::{App, Request, Route, Times};
use filekey_app::computer::{Chooser, Computer, Later, Prompt, Wanted};
use filekey_app::errand::Errand;
use filekey_app::job::Mode;
use filekey_app::settings::Settings;
use filekey_app::system::{self, Desktop};
use filekey_app::tasks::{self, sleep};
use filekey_app::ui::{Pick, Tray};
use filekey_app::updates::Found;
use filekey_core::Result;
use filekey_core::files::Files;
use filekey_passkeys::{Answer, Created, Via};
use slint::{Timer, TimerMode};
use std::any::Any;
use std::cell::Cell;
use std::fs;
use std::path::{Path, PathBuf};
use std::rc::Rc;
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::time::{Duration, Instant};
use zeroize::Zeroizing;

/// This computer, but for its passkeys and what would change something for good.
struct Measured {
    desktop: Rc<Desktop>,
    prompts: Cell<usize>,
    #[cfg(target_os = "linux")]
    real: Option<real::Desk>,
}

impl Computer for Measured {
    fn sign_in(&self, prompt: Prompt, wanted: Wanted) -> Later<Result<Answer>> {
        self.prompts.set(self.prompts.get() + 1);
        #[cfg(target_os = "linux")]
        if let Some(real) = &self.real {
            return real.passkeys.sign_in(prompt, wanted);
        }
        let _ = (prompt, wanted);
        let answer = Answer { credential_id: vec![7; 16], key: Zeroizing::new([7; 32]), name: None, via: Via::ThisComputer };
        Box::pin(async move { Ok(answer) })
    }

    fn create_passkey(&self, _: Prompt, _: String, _: bool) -> Later<Result<Created>> {
        unreachable!("nothing here makes one")
    }

    fn show_prompt(&self) {}

    fn is_asking(&self) -> bool {
        false
    }

    fn choose(&self, chooser: Chooser) -> Later<Result<Vec<PathBuf>>> {
        self.desktop.choose(chooser)
    }

    fn open(&self, _: &str) -> Later<bool> {
        Box::pin(async { true })
    }

    fn show_in_folder(&self, _: &Path) {}

    fn copy(&self, text: &str, private: bool) -> bool {
        self.desktop.copy(text, private)
    }

    fn clear_copied(&self, is_it: &dyn Fn(&str) -> bool) -> bool {
        self.desktop.clear_copied(is_it)
    }

    fn keep_awake(&self, why: &'static str) -> Box<dyn Any> {
        self.desktop.keep_awake(why)
    }

    fn is_installed(&self) -> bool {
        self.desktop.is_installed()
    }

    fn right_click_needs_shift(&self) -> bool {
        self.desktop.right_click_needs_shift()
    }

    fn opens_at_login(&self) -> bool {
        self.desktop.opens_at_login()
    }

    fn set_open_at_login(&self, _: bool) -> Result<()> {
        Ok(())
    }

    fn store_page(&self) -> Option<String> {
        self.desktop.store_page()
    }

    fn find_newest(&self) -> Later<Found> {
        self.desktop.find_newest()
    }

    fn system_version(&self) -> String {
        self.desktop.system_version()
    }
}

/// Linux's own passkey window, with a security key in software that answers it.
#[cfg(target_os = "linux")]
mod real {
    use filekey_app::system::Passkeys;
    use filekey_core::Result;
    use filekey_passkeys::security_key::{Finder, ReportLink};
    use filekey_passkeys::soft_key::{Settings, SoftKey};

    pub struct Port(SoftKey);

    impl Finder for Port {
        fn plugged_in(&self) -> Vec<String> {
            vec!["key".into()]
        }

        fn open(&self, _: &str) -> Result<Box<dyn ReportLink>> {
            Ok(self.0.link())
        }
    }

    pub struct Desk {
        pub passkeys: Passkeys,
    }

    impl Desk {
        pub fn new(never_touched: bool) -> Self {
            let key = SoftKey::new(Settings { never_touched, ..Settings::default() });
            key.add_passkey("filekey.app", "FileKey", true);
            Self { passkeys: Passkeys::new(Box::leak(Box::new(Port(key)))) }
        }
    }
}

/// What the process takes, in bytes, and how many of what.
#[derive(Clone, Copy, Default)]
struct Taken {
    /// Linux: resident. Windows: the private bytes.
    all: u64,
    /// Linux: what no other process shares. Windows: the private working set, which the Task Manager shows.
    own: u64,
    /// Linux: what the heap has in use, and what it keeps though it's free.
    heap: u64,
    kept: u64,
    threads: u64,
    /// Linux: file descriptors. Windows: handles.
    handles: u64,
    /// Windows: GDI and USER objects.
    gdi: u64,
    user: u64,
    cpu: Duration,
    main_cpu: Duration,
    /// Linux: how many times it went to wait.
    waits: u64,
}

#[cfg(target_os = "linux")]
mod taken {
    use super::Taken;
    use std::fs;
    use std::time::Duration;

    fn clock(which: libc::clockid_t) -> Duration {
        let mut time = libc::timespec { tv_sec: 0, tv_nsec: 0 };
        // SAFETY: it only fills that in.
        unsafe { libc::clock_gettime(which, &mut time) };
        Duration::new(time.tv_sec as u64, time.tv_nsec as u32)
    }

    pub fn now() -> Taken {
        let rollup = fs::read_to_string("/proc/self/smaps_rollup").unwrap_or_default();
        let kb = |name: &str| {
            let line = rollup.lines().find_map(|line| line.strip_prefix(name));
            line.and_then(|line| line.trim_start_matches(':').trim().trim_end_matches(" kB").parse::<u64>().ok()).unwrap_or(0) * 1024
        };
        // SAFETY: they only read.
        let (heap, mut usage) = unsafe { (libc::mallinfo2(), std::mem::zeroed::<libc::rusage>()) };
        unsafe { libc::getrusage(libc::RUSAGE_SELF, &mut usage) };
        Taken {
            all: kb("Rss"),
            own: kb("Private_Clean") + kb("Private_Dirty"),
            heap: (heap.uordblks + heap.hblkhd) as u64,
            kept: heap.fordblks as u64,
            threads: fs::read_dir("/proc/self/task").map_or(0, |all| all.count() as u64),
            handles: fs::read_dir("/proc/self/fd").map_or(0, |all| all.count() as u64),
            cpu: clock(libc::CLOCK_PROCESS_CPUTIME_ID),
            main_cpu: clock(libc::CLOCK_THREAD_CPUTIME_ID),
            waits: usage.ru_nvcsw as u64,
            ..Taken::default()
        }
    }

    /// What a look a hundred times a second can afford.
    pub fn quick() -> u64 {
        let statm = fs::read_to_string("/proc/self/statm").unwrap_or_default();
        statm.split(' ').nth(1).and_then(|pages| pages.parse::<u64>().ok()).unwrap_or(0) * 4096
    }
}

#[cfg(windows)]
#[allow(non_snake_case)]
mod taken {
    use super::Taken;
    use std::ffi::c_void;
    use std::time::Duration;

    #[repr(C)]
    #[derive(Default)]
    struct Counters {
        cb: u32,
        faults: u32,
        peak_working_set: usize,
        working_set: usize,
        quota: [usize; 4],
        pagefile: usize,
        peak_pagefile: usize,
        private: usize,
        private_working_set: usize,
        shared_commit: u64,
    }

    #[repr(C)]
    #[derive(Default)]
    struct ThreadEntry {
        size: u32,
        usage: u32,
        thread: u32,
        owner: u32,
        rest: [i32; 3],
    }

    #[link(name = "kernel32")]
    unsafe extern "system" {
        fn GetCurrentProcess() -> *mut c_void;
        fn GetCurrentThread() -> *mut c_void;
        fn GetCurrentProcessId() -> u32;
        fn GetProcessHandleCount(process: *mut c_void, count: *mut u32) -> i32;
        fn GetProcessTimes(process: *mut c_void, times: *mut u64, exit: *mut u64, kernel: *mut u64, user: *mut u64) -> i32;
        fn GetThreadTimes(thread: *mut c_void, times: *mut u64, exit: *mut u64, kernel: *mut u64, user: *mut u64) -> i32;
        fn K32GetProcessMemoryInfo(process: *mut c_void, counters: *mut Counters, size: u32) -> i32;
        fn CreateToolhelp32Snapshot(flags: u32, process: u32) -> *mut c_void;
        fn Thread32First(snapshot: *mut c_void, entry: *mut ThreadEntry) -> i32;
        fn Thread32Next(snapshot: *mut c_void, entry: *mut ThreadEntry) -> i32;
        fn CloseHandle(handle: *mut c_void) -> i32;
    }

    #[link(name = "user32")]
    unsafe extern "system" {
        fn GetGuiResources(process: *mut c_void, flags: u32) -> u32;
    }

    fn counters() -> Counters {
        let mut counters = Counters::default();
        // The private working set came with Windows 11 22H2.
        for size in [size_of::<Counters>(), size_of::<Counters>() - 16] {
            // SAFETY: the struct is as long as it's said to be.
            if unsafe { K32GetProcessMemoryInfo(GetCurrentProcess(), &mut counters, size as u32) } != 0 {
                break;
            }
        }
        counters
    }

    fn threads() -> u64 {
        // SAFETY: the snapshot is this function's own, and the entry as long as it's said to be.
        unsafe {
            let (me, all) = (GetCurrentProcessId(), CreateToolhelp32Snapshot(4, 0));
            let mut entry = ThreadEntry { size: size_of::<ThreadEntry>() as u32, ..ThreadEntry::default() };
            let mut count = 0;
            let mut more = Thread32First(all, &mut entry);
            while more != 0 {
                count += u64::from(entry.owner == me);
                more = Thread32Next(all, &mut entry);
            }
            CloseHandle(all);
            count
        }
    }

    pub fn now() -> Taken {
        let counters = counters();
        let mut handles = 0;
        let mut t = [0u64; 4];
        let mut m = [0u64; 4];
        let [a, b, c, d] = &mut t;
        let [e, f, g, h] = &mut m;
        // SAFETY: they fill in what they're given.
        let (gdi, user) = unsafe {
            GetProcessHandleCount(GetCurrentProcess(), &mut handles);
            GetProcessTimes(GetCurrentProcess(), a, b, c, d);
            GetThreadTimes(GetCurrentThread(), e, f, g, h);
            (GetGuiResources(GetCurrentProcess(), 0), GetGuiResources(GetCurrentProcess(), 1))
        };
        Taken {
            all: counters.private as u64,
            own: if counters.private_working_set > 0 { counters.private_working_set } else { counters.working_set } as u64,
            heap: counters.working_set as u64,
            threads: threads(),
            handles: handles.into(),
            gdi: gdi.into(),
            user: user.into(),
            cpu: Duration::from_nanos((t[2] + t[3]) * 100),
            main_cpu: Duration::from_nanos((m[2] + m[3]) * 100),
            ..Taken::default()
        }
    }

    pub fn quick() -> u64 {
        counters().private as u64
    }
}

fn mb(bytes: u64) -> f64 {
    bytes as f64 / 1048576.0
}

struct Measure {
    app: Rc<App>,
    computer: Rc<Measured>,
    folder: PathBuf,
    /// The most memory since the last step.
    peak: Arc<AtomicU64>,
    looks: Arc<AtomicBool>,
    /// The longest that the windows were held up.
    held_up: Rc<Cell<Duration>>,
    beat: Rc<Timer>,
}

impl Measure {
    fn beat(&self) {
        let (last, held_up) = (Cell::new(Instant::now()), self.held_up.clone());
        held_up.set(Duration::ZERO);
        self.beat.start(TimerMode::Repeated, Duration::from_millis(4), move || {
            let gap = last.replace(Instant::now()).elapsed();
            held_up.set(held_up.get().max(gap));
        });
    }

    async fn step(&self, name: &str, act: impl Future<Output = ()>) {
        let is_idle = name.starts_with("idle");
        self.peak.store(0, Ordering::Relaxed);
        self.looks.store(!is_idle, Ordering::Relaxed);
        if !is_idle {
            self.beat();
        }
        let (before, started) = (taken::now(), Instant::now());
        act.await;
        let (took, held_up) = (started.elapsed(), self.held_up.get());
        let after = taken::now();
        self.beat.stop();
        self.looks.store(false, Ordering::Relaxed);
        let peak = self.peak.load(Ordering::Relaxed).max(after.all);
        let cpu = after.cpu - before.cpu;
        println!(
            "{name:<34} {:>8.2}s cpu {:>7.3}s ({:>5.1}%) windows {:>7.3}s held {:>5}ms | all {:>6.1} own {:>6.1} peak {:>6.1} heap {:>6.1} kept {:>5.1} MB | threads {:>2} handles {:>3} gdi {:>3} user {:>3} waits {:>6}",
            took.as_secs_f64(),
            cpu.as_secs_f64(),
            100.0 * cpu.as_secs_f64() / took.as_secs_f64(),
            (after.main_cpu - before.main_cpu).as_secs_f64(),
            if is_idle { 0 } else { held_up.as_millis() },
            mb(after.all),
            mb(after.own),
            mb(peak),
            mb(after.heap),
            mb(after.kept),
            after.threads,
            after.handles,
            after.gdi,
            after.user,
            after.waits - before.waits,
        );
    }

    async fn done(&self) {
        // It may take a turn of the event loop to begin.
        sleep(Duration::from_millis(2)).await;
        while self.app.menus().working || self.app.is_waiting() {
            sleep(Duration::from_millis(1)).await;
        }
    }

    async fn run(&self, mode: Mode, paths: Vec<PathBuf>) {
        self.app.request(Request { mode, paths, route: Route::RightClick });
        self.done().await;
    }

    fn empty(&self) {
        let _ = fs::remove_dir_all(&self.folder);
        fs::create_dir_all(&self.folder).expect("a folder to work in");
    }

    fn files(&self, count: usize, size: usize) -> Vec<PathBuf> {
        let bytes = vec![0x5A; size];
        let paths: Vec<_> = (0..count).map(|n| self.folder.join(format!("A file with a usual name {n:06}.txt"))).collect();
        paths.iter().for_each(|path| fs::write(path, &bytes).expect("a file"));
        paths
    }

    fn locked(paths: &[PathBuf]) -> Vec<PathBuf> {
        paths
            .iter()
            .map(|path| {
                let mut name = path.file_name().unwrap().to_owned();
                name.push(".filekey");
                path.with_file_name(name)
            })
            .collect()
    }

    fn remove(paths: &[PathBuf]) {
        paths.iter().for_each(|path| fs::remove_file(path).expect("it's there"));
    }

    async fn show_and_close(&self, which: usize) {
        let app = &self.app;
        match which % 4 {
            0 => app.home.show(),
            1 => app.logs.show(),
            2 => app.updates.show(&filekey_app::views::UpdateScreen::default()),
            _ => app.welcome.show(&filekey_app::views::Screen { state: "x", headline: "Hello".into(), detail: "Words. ".repeat(20), ..Default::default() }),
        }
        sleep(Duration::from_millis(120)).await;
        match which % 4 {
            0 => app.home.close(),
            1 => app.logs.close(),
            2 => app.updates.close(),
            _ => app.welcome.close("done"),
        }
        sleep(Duration::from_millis(30)).await;
    }

    async fn take(&self, step: &str) {
        let (what, n) = step.split_once(':').map_or((step, 1), |(what, n)| (what, n.parse::<usize>().expect("a number")));
        let app = &self.app;
        match what {
            "idle" => self.step(&format!("idle for {n}s"), sleep(Duration::from_secs(n as u64))).await,
            "home" => {
                self.step("main window opens", async {
                    app.home.show();
                    sleep(Duration::from_millis(1000)).await;
                })
                .await;
            }
            "home-closed" => {
                self.step("main window closes", async {
                    app.home.close();
                    sleep(Duration::from_millis(500)).await;
                })
                .await;
            }
            "logs" => {
                self.step("logs window opens", async {
                    app.logs.show();
                    sleep(Duration::from_millis(1000)).await;
                })
                .await;
            }
            "logs-closed" => {
                self.step("logs window closes", async {
                    app.logs.close();
                    sleep(Duration::from_millis(500)).await;
                })
                .await;
            }
            "windows" => {
                for part in 0..4 {
                    self.step(&format!("{} windows opened and closed", n * 4), async {
                        for which in 0..n * 4 {
                            self.show_and_close(which).await;
                        }
                    })
                    .await;
                    let _ = part;
                }
            }
            "big" => {
                self.empty();
                let path = self.folder.join("Holiday video.mov");
                let block: Vec<u8> = (0..1u32 << 20).map(|n| (n.wrapping_mul(2654435761) >> 13) as u8).collect();
                {
                    use std::io::Write;
                    let mut file = fs::File::create(&path).expect("a file");
                    (0..n).for_each(|_| file.write_all(&block).expect("room"));
                }
                self.step(&format!("encrypt {n} MB"), self.run(Mode::Lock, vec![path.clone()])).await;
                Self::remove(&[path.clone()]);
                self.step(&format!("decrypt {n} MB"), self.run(Mode::Unlock, Self::locked(&[path]))).await;
                self.empty();
                self.step("3s after that", sleep(Duration::from_secs(3))).await;
            }
            "many" => {
                self.empty();
                let paths = self.files(n, 1000);
                self.step(&format!("encrypt {n} files at once"), self.run(Mode::Lock, paths.clone())).await;
                Self::remove(&paths);
                self.step(&format!("decrypt {n} files at once"), self.run(Mode::Unlock, Self::locked(&paths))).await;
                self.empty();
                self.step("3s after that", sleep(Duration::from_secs(3))).await;
            }
            "folder" => {
                self.empty();
                let folder = self.folder.join("Folder");
                for i in 0..n {
                    let at = folder.join(format!("group {:05}", i / 1000));
                    if i % 1000 == 0 {
                        fs::create_dir_all(&at).expect("a folder");
                    }
                    fs::write(at.join(format!("A file with a usual name {i:07}.txt")), [0x5A; 100]).expect("a file");
                }
                self.step(&format!("encrypt a folder of {n} files"), self.run(Mode::Lock, vec![folder.clone()])).await;
                fs::remove_dir_all(&folder).expect("it's there");
                self.step(&format!("decrypt a folder of {n} files"), self.run(Mode::Unlock, vec![self.folder.join("Folder.zip.filekey")])).await;
                self.empty();
                self.step("3s after that", sleep(Duration::from_secs(3))).await;
            }
            "requests" => {
                self.empty();
                let paths = self.files(n, 1000);
                self.step(&format!("{n} requests, one after another"), async {
                    for path in &paths {
                        self.run(Mode::Lock, vec![path.clone()]).await;
                    }
                })
                .await;
                self.empty();
            }
            "burst" => {
                self.empty();
                let paths = self.files(n, 1000);
                self.step(&format!("{n} requests at the same time"), async {
                    for path in &paths {
                        app.request(Request { mode: Mode::Lock, paths: vec![path.clone()], route: Route::RightClick });
                    }
                    self.done().await;
                })
                .await;
                self.empty();
            }
            "refused" => {
                self.empty();
                let paths = self.files(n, 1000);
                self.step(&format!("{n} files that aren't FileKey's"), self.run(Mode::Unlock, paths)).await;
                app.progress.put_away();
                self.empty();
            }
            "failed" => {
                self.empty();
                let paths = self.files(n, 1000);
                self.run(Mode::Lock, paths.clone()).await;
                Self::remove(&paths);
                // The last byte of each is another one now.
                for path in Self::locked(&paths) {
                    let mut bytes = fs::read(&path).expect("it's there");
                    *bytes.last_mut().unwrap() ^= 1;
                    fs::write(&path, bytes).expect("it's there");
                }
                self.step(&format!("{n} files that are damaged"), self.run(Mode::Unlock, Self::locked(&paths))).await;
                app.progress.put_away();
                self.empty();
            }
            "log" => {
                self.step(&format!("{n} more lines in the log"), async {
                    for i in 0..n {
                        app.logs.log(&format!("Encrypted A file with a usual name {i:06}.txt → A file with a usual name {i:06}.txt.filekey (0.0s)"));
                        if i % 1000 == 999 {
                            sleep(Duration::from_millis(1)).await;
                        }
                    }
                })
                .await;
            }
            "clear" => self.step("the log is cleared", async { app.logs.clear() }).await,
            "prompts" => {
                self.empty();
                let paths = self.files(1, 1000);
                for _ in 0..4 {
                    self.step(&format!("{n} passkey prompts that are stopped"), async {
                        for _ in 0..n {
                            app.request(Request { mode: Mode::Lock, paths: paths.clone(), route: Route::RightClick });
                            sleep(Duration::from_millis(150)).await;
                            app.pick(Pick::Stop);
                            self.done().await;
                            sleep(Duration::from_millis(100)).await;
                        }
                    })
                    .await;
                }
                self.empty();
            }
            "prompt" => {
                self.empty();
                let paths = self.files(1, 1000);
                app.request(Request { mode: Mode::Lock, paths, route: Route::RightClick });
                sleep(Duration::from_millis(700)).await;
                self.step(&format!("idle for {n}s with a passkey prompt"), sleep(Duration::from_secs(n as u64))).await;
                app.pick(Pick::Stop);
                self.done().await;
                self.empty();
            }
            "progress" => {
                app.progress.show_rows(&[("Encrypting “Holiday video.mov”: 1.24 GB of 3.10 GB".into(), Some(0.4))]);
                app.progress.set_buttons(true, false);
                app.progress.present();
                sleep(Duration::from_millis(700)).await;
                self.step(&format!("idle for {n}s, progress shows"), sleep(Duration::from_secs(n as u64))).await;
                app.progress.show_rows(&[("Preparing “Taxes” to encrypt…".into(), None)]);
                self.step(&format!("idle for {n}s, a busy bar shows"), sleep(Duration::from_secs(n as u64))).await;
                app.progress.show_rows(&[]);
                app.progress.set_buttons(false, false);
                app.progress.put_away();
            }
            "trim" => {
                #[cfg(target_os = "linux")]
                self.step("what's free goes back to Linux", async {
                    // SAFETY: it only gives back what's free.
                    unsafe { libc::malloc_trim(0) };
                })
                .await;
            }
            _ => panic!("no step {what}"),
        }
        let _ = &self.computer;
    }
}

fn main() {
    system::keep_memory_low();
    let mut arguments = std::env::args().skip(1);
    let folder = PathBuf::from(arguments.next().expect("a folder to work in"));
    let steps: Vec<String> = arguments.collect();
    let started = Instant::now();
    let copy = system::claim(&Errand::Login).expect("no other FileKey");
    slint::BackendSelector::new().select().unwrap();
    slint::set_xdg_app_id(system::NAME).unwrap();
    let records = folder.join("records");
    fs::create_dir_all(&records).unwrap();
    let files: &'static Files = Box::leak(Box::new(Files::new(Some(records))));
    let desktop = Rc::new(Desktop::new(&copy));
    let settings = Settings::load(None);
    settings.change(|saved| (saved.passkey_ready, saved.passkey_number, saved.welcomed, saved.open_at_login_set) = (true, 1, true, true));
    let computer = Rc::new(Measured {
        desktop: desktop.clone(),
        prompts: Cell::new(0),
        #[cfg(target_os = "linux")]
        real: std::env::var("REAL").ok().map(|how| real::Desk::new(how == "untouched")),
    });
    let app = App::new(computer.clone(), files, settings, Times::default());
    let tray = Tray::new().unwrap();
    app.on_changed({
        let (icon, app) = (tray.as_weak(), Rc::downgrade(&app));
        move |()| {
            let (Some(icon), Some(app)) = (icon.upgrade(), app.upgrade()) else { return };
            icon.set_menus(app.menus());
            icon.set_waiting(app.is_waiting());
            icon.set_label(app.icon_label().into());
        }
    });
    desktop.watch({
        let app = app.clone();
        Rc::new(move |reason| {
            app.system_stopped(reason);
            let app = app.clone();
            Box::pin(async move { app.settle().await })
        })
    });
    tasks::start({
        let (tray, there) = (tray.clone_strong(), desktop.tray_is_there());
        async move {
            there.await;
            let _ = tray.show();
        }
    });
    let (peak, looks) = (Arc::new(AtomicU64::new(0)), Arc::new(AtomicBool::new(false)));
    std::thread::spawn({
        let (peak, looks) = (peak.clone(), looks.clone());
        move || {
            loop {
                std::thread::sleep(Duration::from_millis(10));
                if looks.load(Ordering::Relaxed) {
                    peak.fetch_max(taken::quick(), Ordering::Relaxed);
                }
            }
        }
    });
    let measure =
        Measure { app: app.clone(), computer, folder: folder.join("work"), peak, looks, held_up: Rc::default(), beat: Rc::default() };
    tasks::start(async move {
        app.launch(Errand::Login, true);
        println!("ready after {}ms", started.elapsed().as_millis());
        sleep(Duration::from_secs(2)).await;
        measure.step("as after a login", sleep(Duration::from_secs(1))).await;
        for step in &steps {
            measure.take(step).await;
        }
        let _ = fs::remove_dir_all(&measure.folder);
        system::exit(0);
    });
    slint::run_event_loop_until_quit().unwrap();
}
