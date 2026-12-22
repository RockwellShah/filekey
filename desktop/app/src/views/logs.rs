//! What FileKey has done since it started, newest at the bottom, under a line for each day. It's in memory only: nothing is ever
//! written to the disk, a screen lock empties it, and it goes when FileKey quits.

use super::{Told, prepare, show};
use crate::ui::{LogLine, LogsWindow};
use crate::updates;
use chrono::{DateTime, Local, NaiveDate};
use slint::{CloseRequestResponse, ComponentHandle, Model, ModelRc, Timer, VecModel};
use std::cell::Cell;
use std::fmt::Write;
use std::rc::Rc;
use std::time::Duration;

pub struct Logs {
    window: LogsWindow,
    lines: Rc<VecModel<LogLine>>,
    last_day: Cell<Option<NaiveDate>>,
    is_open: Cell<bool>,
    /// Told that Copy All was pressed, with the text.
    copied: Told<String>,
}

impl Logs {
    pub fn new() -> Rc<Self> {
        let window = LogsWindow::new().expect("a window");
        prepare(&window);
        let lines = Rc::new(VecModel::default());
        window.set_version(updates::version_line().into());
        window.set_lines(ModelRc::from(lines.clone()));
        let logs = Rc::new(Self { window, lines, last_day: Cell::new(None), is_open: Cell::new(false), copied: Told::default() });
        let weak = Rc::downgrade(&logs);
        logs.window.on_clear(move || {
            if let Some(logs) = weak.upgrade() {
                logs.clear();
            }
        });
        let weak = Rc::downgrade(&logs);
        logs.window.on_copy_all(move || {
            if let Some(logs) = weak.upgrade() {
                logs.copied.tell(logs.text());
            }
        });
        let weak = Rc::downgrade(&logs);
        logs.window.on_closed(move || {
            if let Some(logs) = weak.upgrade() {
                logs.close();
            }
        });
        let weak = Rc::downgrade(&logs);
        logs.window.window().on_close_requested(move || {
            if let Some(logs) = weak.upgrade() {
                logs.is_open.set(false);
            }
            CloseRequestResponse::HideWindow
        });
        logs
    }

    pub fn on_copied(&self, tell: impl Fn(String) + 'static) {
        self.copied.set(tell);
    }

    pub fn is_open(&self) -> bool {
        self.is_open.get()
    }

    pub fn window(&self) -> &LogsWindow {
        &self.window
    }

    pub fn log(&self, text: &str) {
        self.log_at(text, Local::now());
    }

    fn log_at(&self, text: &str, now: DateTime<Local>) {
        let day = now.date_naive();
        if self.last_day.replace(Some(day)) != Some(day) {
            self.lines.push(LogLine { time: "".into(), text: now.format("%A, %B %-d, %Y").to_string().into() });
        }
        self.lines.push(LogLine { time: now.format("%H:%M:%S").to_string().into(), text: text.into() });
        if self.is_open() {
            self.scroll_to_end();
        }
    }

    pub fn clear(&self) {
        self.lines.set_vec(Vec::new());
        self.last_day.set(None);
    }

    /// The whole log under this copy's version, for pasting into an email to FileKey, say.
    pub fn text(&self) -> String {
        let mut text = updates::version_line() + "\n";
        for line in self.lines.iter() {
            let _ = if line.time.is_empty() { writeln!(text, "\n{}", line.text) } else { writeln!(text, "{}  {}", line.time, line.text) };
        }
        text
    }

    pub fn show(&self) {
        let was_open = self.is_open.replace(true);
        show(&self.window, was_open, |_| (600.0, 440.0));
        self.window.invoke_focus_log();
        self.scroll_to_end();
    }

    /// To the newest line, once it's been laid out.
    fn scroll_to_end(&self) {
        scroll_on(self.window.as_weak(), 10);
    }

    pub fn close(&self) {
        self.is_open.set(false);
        let _ = self.window.hide();
    }
}

fn scroll_on(window: slint::Weak<LogsWindow>, tries: u32) {
    Timer::single_shot(Duration::from_millis(30), move || {
        let more = window.upgrade().is_some_and(|window| window.invoke_scroll_to_end());
        if more && tries > 1 {
            scroll_on(window, tries - 1);
        }
    });
}
