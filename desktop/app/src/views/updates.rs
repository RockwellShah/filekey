//! What Check for Updates found.

use super::{Button, Buttons, Role, Told, bring_forward, prepare, show};
use crate::ui::UpdatesWindow;
use slint::{CloseRequestResponse, ComponentHandle, ModelRc, SharedString, VecModel};
use std::cell::{Cell, RefCell};
use std::rc::Rc;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum UpdateChoice {
    /// Stop asking filekey.app.
    Cancel,
    /// Open the download page.
    Download,
    Dismiss,
}

#[derive(Clone, Default)]
pub struct UpdateScreen {
    pub headline: String,
    pub detail: String,
    /// What's new, a line each.
    pub changes: Vec<String>,
    /// It's still asking.
    pub busy: bool,
    pub buttons: Vec<Button<UpdateChoice>>,
}

pub struct Updates {
    window: UpdatesWindow,
    buttons: RefCell<Buttons<UpdateChoice>>,
    is_open: Cell<bool>,
    /// Told of a press, after which the window is closed. Its close button counts as the one that cancels, or as OK.
    pressed: Told<UpdateChoice>,
}

impl Updates {
    pub fn new() -> Rc<Self> {
        let window = UpdatesWindow::new().expect("a window");
        prepare(&window);
        let updates =
            Rc::new(Self { window, buttons: RefCell::new(Buttons(Vec::new())), is_open: Cell::new(false), pressed: Told::default() });
        let weak = Rc::downgrade(&updates);
        updates.window.on_pressed(move |i| {
            let Some(updates) = weak.upgrade() else { return };
            let choice = updates.buttons.borrow().choice(i);
            if let Some(choice) = choice {
                updates.close();
                updates.pressed.tell(choice);
            }
        });
        let weak = Rc::downgrade(&updates);
        updates.window.window().on_close_requested(move || {
            if let Some(updates) = weak.upgrade() {
                updates.is_open.set(false);
                let cancels = updates.buttons.borrow().0.iter().any(|button| button.choice == UpdateChoice::Cancel);
                updates.pressed.tell(if cancels { UpdateChoice::Cancel } else { UpdateChoice::Dismiss });
            }
            CloseRequestResponse::HideWindow
        });
        updates
    }

    pub fn on_pressed(&self, tell: impl Fn(UpdateChoice) + 'static) {
        self.pressed.set(tell);
    }

    pub fn is_open(&self) -> bool {
        self.is_open.get()
    }

    pub fn window(&self) -> &UpdatesWindow {
        &self.window
    }

    pub fn show(&self, screen: &UpdateScreen) {
        let w = &self.window;
        let buttons = Buttons::new(&screen.buttons);
        w.set_headline(screen.headline.as_str().into());
        w.set_detail(screen.detail.as_str().into());
        w.set_changes(ModelRc::new(screen.changes.iter().map(SharedString::from).collect::<VecModel<_>>()));
        w.set_busy(screen.busy);
        w.set_preferred(-1);
        w.set_cancels(-1);
        w.set_buttons(buttons.model());
        w.set_preferred(buttons.index(Role::Preferred));
        // Escape closes what only has an OK, as it does in other programs here.
        w.set_cancels(if screen.buttons.len() == 1 { 0 } else { buttons.index(Role::Cancel) });
        *self.buttons.borrow_mut() = buttons;
        let was_open = self.is_open.replace(true);
        show(w, was_open);
        w.invoke_focus_keys();
    }

    pub fn bring_forward(&self) {
        if self.is_open() {
            bring_forward(&self.window);
        }
    }

    pub fn close(&self) {
        self.is_open.set(false);
        let _ = self.window.hide();
    }
}
