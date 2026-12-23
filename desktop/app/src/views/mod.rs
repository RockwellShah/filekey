//! FileKey's windows, as the rest of the app uses them. Each shows what it's handed, and says which of its buttons was pressed. What
//! it says, and what comes next, is for others to decide.

mod home;
mod logs;
mod panel;
mod progress;
mod recovery;
mod updates;

pub use home::Home;
pub use logs::Logs;
pub use panel::{Choice, Panel, Row, Screen, clean_name};
pub use progress::Progress;
pub use recovery::{RecoveryCode, RecoveryCodePress, RecoveryEntry};
pub use updates::{UpdateChoice, UpdateScreen, Updates};

use crate::system;
use crate::ui::{HomeWindow, LogsWindow, Look, PanelWindow, Press, ProgressWindow, RecoveryCodeWindow, RecoveryEntryWindow, UpdatesWindow};
use slint::platform::WindowEvent;
use slint::winit_030::winit::{event, window::UserAttentionType};
use slint::winit_030::{EventResult, WinitWindowAccessor};
use slint::{ComponentHandle, LogicalSize, ModelRc, PhysicalSize, Timer, VecModel};
use std::cell::RefCell;
use std::rc::Rc;
use std::time::Duration;

/// A button of a window's, and what pressing it means.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Button<C> {
    pub title: String,
    pub choice: C,
    pub role: Role,
    pub disabled: bool,
}

/// Return presses the preferred one, and Escape the one that cancels. A leading one sits at the left, apart from the rest.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Role {
    Plain,
    Preferred,
    Cancel,
    Leading,
}

impl<C> Button<C> {
    pub fn new(title: impl Into<String>, choice: C, role: Role) -> Self {
        Self { title: title.into(), choice, role, disabled: false }
    }

    pub fn preferred(title: impl Into<String>, choice: C) -> Self {
        Self::new(title, choice, Role::Preferred)
    }

    pub fn cancel(choice: C) -> Self {
        Self::new("Cancel", choice, Role::Cancel)
    }
}

/// A window's buttons in the order that they show in, which is given as the Mac app has it: the preferred one last. Windows' own
/// dialogs have it first.
struct Buttons<C>(Vec<Button<C>>);

impl<C: Copy> Buttons<C> {
    fn new(buttons: &[Button<C>]) -> Self {
        let mut all = buttons.to_vec();
        all.sort_by_key(|button| button.role != Role::Leading);
        if cfg!(windows) {
            let leading = all.iter().filter(|button| button.role == Role::Leading).count();
            all[leading..].reverse();
        }
        Self(all)
    }

    fn model(&self) -> ModelRc<Press> {
        let press = |button: &Button<C>| Press {
            title: button.title.as_str().into(),
            preferred: button.role == Role::Preferred,
            cancels: button.role == Role::Cancel,
            leading: button.role == Role::Leading,
            disabled: button.disabled,
        };
        ModelRc::new(self.0.iter().map(press).collect::<VecModel<_>>())
    }

    /// Where the button with this role is, or -1.
    fn index(&self, role: Role) -> i32 {
        self.0.iter().position(|button| button.role == role).map_or(-1, |i| i as i32)
    }

    fn choice(&self, index: i32) -> Option<C> {
        usize::try_from(index).ok().and_then(|i| self.0.get(i)).filter(|button| !button.disabled).map(|button| button.choice)
    }
}

/// What someone else is told, once they've said that they want to be.
pub(crate) struct Told<T>(RefCell<Option<Tell<T>>>);

type Tell<T> = Rc<dyn Fn(T)>;

impl<T> Default for Told<T> {
    fn default() -> Self {
        Self(RefCell::new(None))
    }
}

impl<T> Told<T> {
    pub(crate) fn set(&self, tell: impl Fn(T) + 'static) {
        *self.0.borrow_mut() = Some(Rc::new(tell));
    }

    pub(crate) fn tell(&self, what: T) {
        let tell = self.0.borrow().clone();
        if let Some(tell) = tell {
            tell(what);
        }
    }
}

/// One of FileKey's windows. Most are always as large as what's in them, and `size` is what a window opens with.
trait Shown: ComponentHandle + 'static {
    fn size(&self) -> LogicalSize;
    fn look(&self) -> Look<'_>;
}

macro_rules! shown {
    ($($window:ty),*) => {
        $(impl Shown for $window {
            fn size(&self) -> LogicalSize {
                LogicalSize::new(self.get_wide(), self.get_tall())
            }

            fn look(&self) -> Look<'_> {
                self.global()
            }
        })*
    };
}

shown!(HomeWindow, LogsWindow, PanelWindow, ProgressWindow, RecoveryCodeWindow, RecoveryEntryWindow, UpdatesWindow);

/// Get a new window ready: what the system has to be asked for once, and the font for text in columns.
fn prepare<W: Shown>(window: &W) {
    window.look().set_mono(system::monospace());
    listen(window, |_| ());
}

/// Hear what happens to a window, before it does.
fn listen<W: Shown>(window: &W, mut told: impl FnMut(&event::WindowEvent) + 'static) {
    use event::{ElementState, TouchPhase, WindowEvent};
    let weak = window.as_weak();
    window.window().on_winit_window_event(move |its, what| {
        told(what);
        let Some(window) = weak.upgrade() else { return EventResult::Propagate };
        let is_dealt_with = match what {
            WindowEvent::MouseInput { state: ElementState::Pressed, .. } => window.look().get_just_opened(),
            WindowEvent::Touch(touch) if touch.phase == TouchPhase::Started => window.look().get_just_opened(),
            WindowEvent::Resized(size) => {
                system::keep_on_screen(its, size.height.saturating_sub(its.size().height) as i32);
                system::keep_size(its, window.size(), PhysicalSize::new(size.width, size.height))
            }
            WindowEvent::ScaleFactorChanged { .. } => {
                // It has to be painted anew, all of it. On Wayland Slint would leave some of what was there before. For a picture it
                // forgets what it has painted.
                let _ = window.window().take_snapshot();
                false
            }
            _ => false,
        };
        if is_dealt_with { EventResult::PreventDefault } else { EventResult::Propagate }
    });
}

/// Show a window in front: in the middle of the screen in use, if it was closed.
fn show<W: Shown>(window: &W, was_open: bool) {
    if !was_open {
        // The pointer isn't on a closed window anyway. Being told so makes it lay out what's in it now.
        window.window().dispatch_event(WindowEvent::PointerExited);
        let size = window.size();
        if let Some(at) = system::middle_of_screen(size.width, size.height) {
            window.window().set_position(at);
        }
        // A press comes too soon to be meant for this window: it's the second of a double one, on what was there before.
        window.look().set_just_opened(true);
        let weak = window.as_weak();
        Timer::single_shot(Duration::from_millis(500), move || {
            if let Some(window) = weak.upgrade() {
                window.look().set_just_opened(false);
            }
        });
    }
    put_forward(window, !was_open);
}

/// Bring a window that's open in front of the other programs'.
fn bring_forward<W: Shown>(window: &W) {
    put_forward(window, false);
}

/// Where a program may not put itself in front (on Wayland, or on Windows while the person types elsewhere), its button in the taskbar
/// asks for attention instead.
fn put_forward<W: Shown>(window: &W, is_new: bool) {
    let _ = window.show();
    let weak = window.as_weak();
    let forward = async move {
        let Some(window) = weak.upgrade() else { return };
        // There's none in the tests.
        let Ok(its) = window.window().winit_window().await else { return };
        if is_new {
            system::dress(window.window(), window.size());
        }
        its.set_minimized(false);
        its.focus_window();
        drop(its);
        let weak = window.as_weak();
        Timer::single_shot(Duration::from_millis(400), move || {
            let Some(window) = weak.upgrade().filter(|window| window.window().is_visible()) else { return };
            window.window().with_winit_window(|its| {
                if !its.has_focus() {
                    its.request_user_attention(Some(UserAttentionType::Informational));
                }
            });
        });
    };
    let _ = slint::spawn_local(forward);
}
