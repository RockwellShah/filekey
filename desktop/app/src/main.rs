//! FileKey for Windows and Linux. A copy that's started while another runs hands over what it was started for, and goes.
#![cfg_attr(windows, windows_subsystem = "windows")]

use filekey_app::app::{App, Times};
use filekey_app::errand::Errand;
use filekey_app::settings::Settings;
use filekey_app::system::{self, Desktop};
use filekey_app::ui::Tray;
use filekey_app::{tasks, updates};
use filekey_core::files::Files;
use slint::PlatformError;
use std::process::ExitCode;
use std::rc::Rc;
use std::sync::mpsc;
use std::time::Duration;
use std::{env, panic, thread};

const USAGE: &str = "\
filekey                        open FileKey
filekey FILE.filekey…          decrypt files
filekey --encrypt FILE…        encrypt files or folders
filekey --decrypt FILE…        decrypt files
filekey --quit                 stop everything, and quit
filekey --version

FileKey asks for your passkey in a window of its own.";

fn main() -> ExitCode {
    system::keep_memory_low();
    let mut arguments = env::args_os().skip(1).peekable();
    if arguments.peek().is_some_and(|first| first == "--version") {
        system::use_terminal();
        println!("{}", updates::version_line());
        return ExitCode::SUCCESS;
    }
    let Some(errand) = system::errand(arguments) else {
        system::use_terminal();
        eprintln!("{USAGE}");
        return ExitCode::from(2);
    };
    let copy = system::claim(&errand);
    if errand == Errand::Quit {
        drop(copy);
        leave_nothing();
        return ExitCode::SUCCESS;
    }
    let Some(copy) = copy else { return ExitCode::SUCCESS };
    if !system::can_encrypt() {
        return ExitCode::FAILURE;
    }
    // Once the windows' own thread breaks, nothing can be done with FileKey any more. The next launch removes what it was writing.
    let (usual, windows) = (panic::take_hook(), thread::current().id());
    panic::set_hook(Box::new(move |what| {
        usual(what);
        if thread::current().id() == windows {
            system::exit(101);
        }
    }));
    match run(copy) {
        // Everything is put away by now but the windows and what still waits, which isn't made to be taken apart.
        Ok(()) => system::exit(0),
        Err(e) => {
            eprintln!("FileKey couldn't open its windows: {e}");
            ExitCode::FAILURE
        }
    }
}

/// Remove what a crash left behind, and wait until a copy that was told to quit has removed what it was writing. FileKey may be about to be
/// removed itself, and nothing else knows of any of it. A disk that doesn't answer doesn't hold this up for good.
fn leave_nothing() {
    let (done, is_done) = mpsc::channel();
    thread::spawn(move || {
        let files = Files::new(system::records_folder());
        while files.sweep().live > 0 {
            thread::sleep(Duration::from_millis(100));
        }
        let _ = done.send(());
    });
    let _ = is_done.recv_timeout(Duration::from_secs(60));
}

fn run(mut copy: system::OnlyCopy) -> Result<(), PlatformError> {
    slint::BackendSelector::new().select()?;
    slint::set_xdg_app_id(system::NAME)?;
    // It's for as long as FileKey runs, and other threads work with it.
    let files: &'static Files = Box::leak(Box::new(Files::new(Some(system::records_folder().unwrap_or_default()))));
    let desktop = Rc::new(Desktop::new(&copy));
    let settings = Settings::load(system::settings_folder().as_deref());
    let app = App::new(desktop.clone(), files, settings, Times::default());

    let tray = Tray::new()?;
    tray.on_pick({
        let app = app.clone();
        move |pick| app.pick(pick)
    });
    tray.on_opened({
        let app = app.clone();
        move || app.show()
    });
    app.on_changed({
        let (icon, copy, app) = (tray.as_weak(), copy.name(), Rc::downgrade(&app));
        move |()| {
            let (Some(icon), Some(app)) = (icon.upgrade(), app.upgrade()) else { return };
            // Whatever is started from now on is the next copy's.
            if app.is_quitting() {
                copy.release();
                let _ = icon.hide();
                return;
            }
            icon.set_menus(app.menus());
            icon.set_waiting(app.is_waiting());
            icon.set_label(app.icon_label().into());
        }
    });
    app.on_quit(|()| drop(slint::quit_event_loop()));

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
            if let Err(e) = tray.show() {
                system::note(&format!("no tray icon: {e}"));
            }
        }
    });
    tasks::start({
        let app = app.clone();
        async move {
            if let Some(errand) = copy.next().await {
                app.launch(errand, files.keeps_record());
            }
            while let Some(errand) = copy.next().await {
                app.take(errand);
            }
        }
    });
    slint::run_event_loop_until_quit()?;
    desktop.close();
    Ok(())
}
