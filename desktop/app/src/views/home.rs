//! FileKey's main window, with everything that the menu has.

use super::{Told, prepare, show};
use crate::system;
use crate::ui::{HomeWindow, Menus, Pick};
use slint::winit_030::WinitWindowAccessor;
use slint::{CloseRequestResponse, ComponentHandle};
use std::cell::Cell;
use std::rc::Rc;

pub struct Home {
    window: HomeWindow,
    is_open: Cell<bool>,
    picked: Told<Pick>,
}

impl Home {
    pub fn new() -> Rc<Self> {
        let window = HomeWindow::new().expect("a window");
        prepare(&window);
        let home = Rc::new(Self { window, is_open: Cell::new(false), picked: Told::default() });
        let weak = Rc::downgrade(&home);
        home.window.on_pick(move |pick| {
            if let Some(home) = weak.upgrade() {
                home.picked.tell(pick);
            }
        });
        let weak = Rc::downgrade(&home);
        home.window.window().on_close_requested(move || {
            if let Some(home) = weak.upgrade() {
                home.is_open.set(false);
            }
            CloseRequestResponse::HideWindow
        });
        home
    }

    pub fn on_picked(&self, tell: impl Fn(Pick) + 'static) {
        self.picked.set(tell);
    }

    pub fn is_open(&self) -> bool {
        self.is_open.get()
    }

    pub fn window(&self) -> &HomeWindow {
        &self.window
    }

    /// Its number, for a chooser to go over it, if this is where the person is. They may have come from the icon's menu instead.
    pub fn in_use(&self) -> Option<isize> {
        let has_focus = self.window.window().with_winit_window(|window| window.has_focus());
        if has_focus == Some(true) { system::handle(self.window.window()) } else { None }
    }

    pub fn set_menus(&self, menus: Menus) {
        self.window.set_menus(menus);
    }

    /// Show it, and bring it forward.
    pub fn show(&self) {
        if let Some(tallest) = system::screen_height() {
            // Its title bar takes about this much.
            self.window.set_tallest((tallest - 32.0).max(120.0));
        }
        let was_open = self.is_open.replace(true);
        if !was_open {
            self.window.set_shows_recovery(false);
        }
        show(&self.window, was_open);
        self.window.invoke_focus_keys();
    }

    pub fn close(&self) {
        self.is_open.set(false);
        let _ = self.window.hide();
    }
}
