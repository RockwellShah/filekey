//! How far slow work has got, and what didn't happen.

use super::{Button, Buttons, Role, Told, prepare, show};
use crate::ui::{ProgressRow, ProgressWindow};
use crate::{system, wording};
use slint::{CloseRequestResponse, ComponentHandle, Model, ModelRc, SharedString, VecModel};
use std::cell::{Cell, RefCell};
use std::rc::Rc;

/// What the window's buttons mean.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Press {
    Stop,
    Ok,
}

pub struct Progress {
    window: ProgressWindow,
    rows: Rc<VecModel<ProgressRow>>,
    buttons: RefCell<Buttons<Press>>,
    is_open: Cell<bool>,
    /// Told that Stop was pressed.
    stopped: Told<()>,
    /// Told when the person puts the window away, with OK ("ok") or its close button ("close").
    dismissed: Told<&'static str>,
}

impl Progress {
    pub fn new() -> Rc<Self> {
        let window = ProgressWindow::new().expect("a window");
        prepare(&window);
        let rows = Rc::new(VecModel::default());
        window.set_rows(ModelRc::from(rows.clone()));
        let progress = Rc::new(Self {
            window,
            rows,
            buttons: RefCell::new(Buttons(Vec::new())),
            is_open: Cell::new(false),
            stopped: Told::default(),
            dismissed: Told::default(),
        });
        let weak = Rc::downgrade(&progress);
        progress.window.on_pressed(move |i| {
            let Some(progress) = weak.upgrade() else { return };
            let press = progress.buttons.borrow().choice(i);
            match press {
                Some(Press::Stop) => progress.stopped.tell(()),
                Some(Press::Ok) => progress.dismissed.tell("ok"),
                None => {}
            }
        });
        let weak = Rc::downgrade(&progress);
        progress.window.window().on_close_requested(move || {
            if let Some(progress) = weak.upgrade() {
                progress.is_open.set(false);
                progress.dismissed.tell("close");
            }
            CloseRequestResponse::HideWindow
        });
        progress
    }

    pub fn on_stopped(&self, tell: impl Fn(()) + 'static) {
        self.stopped.set(tell);
    }

    pub fn on_dismissed(&self, tell: impl Fn(&'static str) + 'static) {
        self.dismissed.set(tell);
    }

    pub fn is_open(&self) -> bool {
        self.is_open.get()
    }

    pub fn window(&self) -> &ProgressWindow {
        &self.window
    }

    /// The title says what the passkey is being asked for, if it is.
    pub fn set_title(&self, title: Option<&str>) {
        self.window.set_window_title(title.unwrap_or("FileKey").into());
    }

    /// One row for each request at work: what it's doing, and how far that has got, if there's telling.
    pub fn show_rows(&self, rows: &[(String, Option<f32>)]) {
        let row = |(text, part): &(String, Option<f32>)| ProgressRow {
            text: text.as_str().into(),
            fraction: part.unwrap_or(0.0),
            busy: part.is_none(),
        };
        // Changed where they are, so that a bar goes on from where it was.
        for (i, shown) in rows.iter().map(row).enumerate() {
            match self.rows.row_data(i) {
                Some(old) if old == shown => {}
                Some(_) => self.rows.set_row_data(i, shown),
                None => self.rows.push(shown),
            }
        }
        while self.rows.row_count() > rows.len() {
            self.rows.remove(self.rows.row_count() - 1);
        }
    }

    pub fn show_report(&self, lines: &[String]) {
        let lines: VecModel<SharedString> = wording::report_shown(lines).iter().map(SharedString::from).collect();
        self.window.set_report(ModelRc::new(lines));
    }

    /// What the passkey prompt is for, and how many requests wait behind it.
    pub fn show_request(&self, line: Option<&str>) {
        self.window.set_request(line.unwrap_or_default().into());
    }

    pub fn set_buttons(&self, stop: bool, ok: bool) {
        let mut wanted = Vec::new();
        if stop {
            wanted.push(Button::new("Stop", Press::Stop, Role::Plain));
        }
        if ok {
            wanted.push(Button::preferred("OK", Press::Ok));
        }
        let buttons = Buttons::new(&wanted);
        if buttons.0 == self.buttons.borrow().0 {
            return;
        }
        self.window.set_preferred(-1);
        self.window.set_buttons(buttons.model());
        self.window.set_preferred(buttons.index(Role::Preferred));
        *self.buttons.borrow_mut() = buttons;
    }

    /// Show it, and bring it forward.
    pub fn present(&self) {
        if let Some(tallest) = system::screen_height() {
            // Its title bar, margins and buttons take about this much.
            self.window.set_tallest((tallest - 220.0).max(120.0));
        }
        let was_open = self.is_open.replace(true);
        show(&self.window, was_open, self.window.get_wide(), self.window.get_tall());
        self.window.invoke_focus_keys();
    }

    pub fn put_away(&self) {
        self.is_open.set(false);
        let _ = self.window.hide();
    }
}
