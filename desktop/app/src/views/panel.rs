//! One thing at a time: a headline, a few words, and the buttons that answer it. The setup, backup key, welcome and passkey windows
//! are each one of these.

use super::{Button, Buttons, Role, Told, bring_forward, prepare, show};
use crate::ui::{PanelRow, PanelWindow, Symbol};
use slint::winit_030::{WinitWindowAccessor, winit::window::WindowButtons};
use slint::{CloseRequestResponse, ComponentHandle, Image, ModelRc, Rgb8Pixel, SharedPixelBuffer, SharedString, VecModel};
use std::cell::RefCell;
use std::rc::Rc;
use tokio::sync::oneshot;
use zeroize::Zeroizing;

/// What a button of a panel's means. Closing the window is `Cancel`.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Choice {
    Create,
    Existing,
    Cancel,
    Done,
    Recovery,
    Again,
    Ok,
    Backup,
    Show,
}

/// What a panel shows. `state` names it for the app and its tests.
#[derive(Clone, Default)]
pub struct Screen {
    pub state: &'static str,
    pub title: String,
    pub headline: String,
    pub detail: String,
    pub note: String,
    pub buttons: Vec<Button<Choice>>,
    /// The buttons show but can't be pressed, and the window can't be closed: it waits for something else.
    pub waiting: bool,
    /// Something's under way that shows nowhere else, so this has to show it.
    pub busy: bool,
    /// The box for the new passkey's name shows. It keeps what was typed from screen to screen.
    pub shows_name: bool,
    /// A welcoming look: the icon on top, everything centered under it, and then the rows.
    pub centered: bool,
    pub rows: Vec<Row>,
    /// The box for a security key's PIN shows, empty and with the keyboard.
    pub shows_pin: bool,
    /// One of these is to be picked: which passkey on a security key.
    pub choices: Vec<String>,
    /// A code for a phone's camera, with a pixel for each of its squares.
    pub code: Option<Image>,
}

#[derive(Clone)]
pub struct Row {
    pub symbol: Symbol,
    pub title: String,
    pub text: String,
}

/// The most that a passkey's name can have, in characters: passkey pickers and password managers cut long ones short.
const NAME_LIMIT: usize = 40;

pub struct Panel {
    window: PanelWindow,
    now: RefCell<Now>,
    /// What the name box held before the latest edit.
    last_name: RefCell<String>,
    /// Told when the window closes, and how: "close" for its close button, or why FileKey closed it.
    closed: Told<&'static str>,
    /// Told of a press on a screen that nothing asks for.
    pressed: Told<Choice>,
}

#[derive(Default)]
struct Now {
    is_open: bool,
    /// The state of the screen that shows, or "" while it's closed.
    state: &'static str,
    waiting: bool,
    buttons: Vec<Button<Choice>>,
    answer: Option<oneshot::Sender<Choice>>,
}

impl Panel {
    pub fn new() -> Rc<Self> {
        let window = PanelWindow::new().expect("a window");
        prepare(&window);
        let panel = Rc::new(Self {
            window,
            now: RefCell::default(),
            last_name: RefCell::default(),
            closed: Told::default(),
            pressed: Told::default(),
        });
        let weak = Rc::downgrade(&panel);
        panel.window.on_pressed(move |i| {
            if let Some(panel) = weak.upgrade() {
                panel.press(i);
            }
        });
        let weak = Rc::downgrade(&panel);
        panel.window.window().on_close_requested(move || match weak.upgrade() {
            Some(panel) if panel.now.borrow().waiting => CloseRequestResponse::KeepWindowShown,
            Some(panel) => {
                panel.finish("close");
                CloseRequestResponse::HideWindow
            }
            None => CloseRequestResponse::HideWindow,
        });
        let weak = Rc::downgrade(&panel);
        panel.window.on_name_edited(move |text| {
            let Some(panel) = weak.upgrade() else { return };
            let (name, cursor) = fit_name(&panel.last_name.borrow(), &text);
            if name == text.as_str() {
                *panel.last_name.borrow_mut() = name;
            } else {
                panel.set_name(&name);
                panel.window.invoke_place_name_cursor(cursor as i32);
            }
        });
        panel
    }

    pub fn on_closed(&self, tell: impl Fn(&'static str) + 'static) {
        self.closed.set(tell);
    }

    pub fn on_pressed(&self, tell: impl Fn(Choice) + 'static) {
        self.pressed.set(tell);
    }

    pub fn is_open(&self) -> bool {
        self.now.borrow().is_open
    }

    pub fn state(&self) -> &'static str {
        self.now.borrow().state
    }

    pub fn window(&self) -> &PanelWindow {
        &self.window
    }

    /// Show `screen`, and bring the window forward. Nothing waits for a press.
    pub fn show(&self, screen: &Screen) {
        self.put_up(screen, true);
    }

    /// Show `screen` without bringing a window that's already open forward: the person may be working in another program.
    pub fn show_in_place(&self, screen: &Screen) {
        self.put_up(screen, false);
    }

    /// Show `screen` and wait for a press. The window closing is `Cancel`, and so is another screen coming to ask.
    pub async fn ask(&self, screen: &Screen) -> Choice {
        self.give(Choice::Cancel);
        self.put_up(screen, true);
        let (answer, answered) = oneshot::channel();
        self.now.borrow_mut().answer = Some(answer);
        answered.await.unwrap_or(Choice::Cancel)
    }

    fn put_up(&self, screen: &Screen, forward: bool) {
        self.render(screen);
        let (was_open, is_new) = {
            let mut now = self.now.borrow_mut();
            now.waiting = screen.waiting;
            (std::mem::replace(&mut now.is_open, true), std::mem::replace(&mut now.state, screen.state) != screen.state)
        };
        if forward || !was_open {
            show(&self.window, was_open);
        }
        // While it waits, its close button is off too, where a program can say so.
        self.window.window().with_winit_window(|window| {
            window.set_enabled_buttons(if screen.waiting {
                WindowButtons::MINIMIZE
            } else {
                WindowButtons::MINIMIZE | WindowButtons::CLOSE
            });
        });
        // A new screen starts with nothing typed into: the keyboard goes to its buttons, and not to the name box. The PIN's box gets it
        // every time.
        if screen.shows_pin {
            self.window.invoke_focus_pin();
        } else if is_new || !was_open {
            self.window.invoke_focus_keys();
        }
    }

    fn render(&self, screen: &Screen) {
        let w = &self.window;
        let mut buttons = Buttons::new(&screen.buttons);
        buttons.0.iter_mut().for_each(|button| button.disabled |= screen.waiting);
        w.set_panel_title(screen.title.as_str().into());
        w.set_headline(screen.headline.as_str().into());
        w.set_detail(screen.detail.as_str().into());
        w.set_note(screen.note.as_str().into());
        w.set_preferred(-1);
        w.set_cancels(-1);
        w.set_buttons(buttons.model());
        w.set_preferred(buttons.index(Role::Preferred));
        w.set_cancels(buttons.index(Role::Cancel));
        w.set_waiting(screen.waiting);
        w.set_busy(screen.busy);
        w.set_centered(screen.centered);
        let row = |row: &Row| PanelRow { symbol: row.symbol, title: row.title.as_str().into(), text: row.text.as_str().into() };
        w.set_rows(ModelRc::new(screen.rows.iter().map(row).collect::<VecModel<_>>()));
        let code = screen.code.as_ref().and_then(Image::to_rgb8);
        w.set_code_squares(code.as_ref().map_or(0, |code| code.width() as i32));
        w.set_code(code.as_ref().map(enlarged).unwrap_or_default());
        w.set_shows_name(screen.shows_name);
        // A PIN that was wrong isn't left in the box.
        w.set_pin(SharedString::new());
        w.set_shows_pin(screen.shows_pin);
        w.set_choices(ModelRc::new(screen.choices.iter().map(SharedString::from).collect::<VecModel<_>>()));
        w.set_choice(0);
        self.now.borrow_mut().buttons = buttons.0;
    }

    pub fn bring_forward(&self) {
        if self.is_open() {
            bring_forward(&self.window);
        }
    }

    /// FileKey closes it, saying why.
    pub fn close(&self, why: &'static str) {
        self.finish(why);
        let _ = self.window.hide();
    }

    fn finish(&self, how: &'static str) {
        {
            let mut now = self.now.borrow_mut();
            if !std::mem::take(&mut now.is_open) {
                return;
            }
            now.state = "";
        }
        self.window.set_pin(SharedString::new());
        self.window.invoke_focus_keys();
        self.give(Choice::Cancel);
        self.closed.tell(how);
    }

    fn press(&self, index: i32) {
        let (choice, is_asked) = {
            let now = self.now.borrow();
            if !now.is_open || now.waiting {
                return;
            }
            let Some(button) = usize::try_from(index).ok().and_then(|i| now.buttons.get(i)) else { return };
            (button.choice, now.answer.is_some())
        };
        if is_asked { self.give(choice) } else { self.pressed.tell(choice) }
    }

    fn give(&self, choice: Choice) {
        let answer = self.now.borrow_mut().answer.take();
        if let Some(answer) = answer {
            let _ = answer.send(choice);
        }
    }

    /// A new setup's name box: `name` in it, and as the hint once it's emptied, since an empty box means that name.
    pub fn start_name(&self, name: &str) {
        self.set_name(name);
        self.window.set_usual_name(name.into());
    }

    fn set_name(&self, name: &str) {
        self.window.set_name(name.into());
        name.clone_into(&mut self.last_name.borrow_mut());
    }

    /// The usual name moved on from `old` to `new`, as a passkey was saved with it: the hint moves on too, and so does the box unless
    /// it holds a name of the person's own.
    pub fn move_name(&self, old: &str, new: &str) {
        let own = self.name();
        if own.is_empty() || own == old {
            self.set_name(new);
        }
        self.window.set_usual_name(new.into());
    }

    /// What the name box holds: "" when it's empty.
    pub fn name(&self) -> String {
        clean_name(&self.window.get_name()).trim().to_owned()
    }

    /// What was typed into the PIN's box, which is empty after this.
    pub fn take_pin(&self) -> Zeroizing<String> {
        let pin = Zeroizing::new(self.window.get_pin().to_string());
        self.window.set_pin(SharedString::new());
        pin
    }

    /// Which of the screen's choices is picked.
    pub fn chosen(&self) -> usize {
        usize::try_from(self.window.get_choice()).unwrap_or(0)
    }
}

/// The same code with 20 pixels across each square. Slint's renderer goes through a picture in steps of whole 1/256ths of its pixels.
/// With one pixel for a square, that's too coarse: on a screen at 200%, the last row and column were lost, and no phone could read it.
fn enlarged(code: &SharedPixelBuffer<Rgb8Pixel>) -> Image {
    const SQUARE: u32 = 20;
    let mut pixels = SharedPixelBuffer::new(code.width() * SQUARE, code.height() * SQUARE);
    let across = pixels.width();
    for (at, pixel) in (0..).zip(pixels.make_mut_slice()) {
        let (x, y) = (at % across / SQUARE, at / across / SQUARE);
        *pixel = code.as_slice()[(y * code.width() + x) as usize];
    }
    Image::from_rgb8(pixels)
}

/// Text on one line: line breaks and other control characters become spaces.
fn one_line(text: &str) -> String {
    text.replace("\r\n", " ").chars().map(|c| if c.is_control() || matches!(c, '\u{2028}' | '\u{2029}') { ' ' } else { c }).collect()
}

pub fn clean_name(text: &str) -> String {
    one_line(text).chars().take(NAME_LIMIT).collect()
}

/// What the name box holds once `old` was changed to `new`, and where its cursor goes, in bytes. What's cut short is what was just
/// typed or pasted, never the end of the name, so that typing in a full box adds nothing.
fn fit_name(old: &str, new: &str) -> (String, usize) {
    let new: Vec<char> = one_line(new).chars().collect();
    let old: Vec<char> = old.chars().collect();
    let before = new.iter().zip(&old).take_while(|(a, b)| a == b).count();
    let after = new[before..].iter().rev().zip(old[before..].iter().rev()).take_while(|(a, b)| a == b).count();
    let added = NAME_LIMIT.saturating_sub(before + after).min(new.len() - before - after);
    let kept: String = new[..before + added].iter().collect();
    let cursor = kept.len();
    (kept.chars().chain(new[new.len() - after..].iter().copied()).take(NAME_LIMIT).collect(), cursor)
}

#[cfg(test)]
mod tests {
    use super::*;
    use i_slint_backend_testing::{ElementHandle, TestingBackend, TestingBackendOptions};
    use slint::LogicalSize;
    use slint::platform::{WindowEvent, set_platform};

    /// A phone's camera needs them all, however sharp the screen is, and wherever between two of its pixels the code starts.
    #[test]
    fn a_code_shows_every_one_of_its_squares() {
        let draws = TestingBackendOptions { mock_time: true, renderer_name: Some("software".into()), ..Default::default() };
        set_platform(Box::new(TestingBackend::new(draws))).unwrap();
        let panel = Panel::new();
        let window = panel.window().window();
        // As many squares as a phone's code has.
        const ACROSS: u32 = 41;
        let shade = |x: u32, y: u32| if (x * x + 3 * y + x * y) % 7 < 3 { 0 } else { 255 };
        let mut code = SharedPixelBuffer::<Rgb8Pixel>::new(ACROSS, ACROSS);
        for (at, pixel) in (0..).zip(code.make_mut_slice()) {
            *pixel = [shade(at % ACROSS, at / ACROSS); 3].into();
        }
        panel.show(&Screen { code: Some(Image::from_rgb8(code)), ..Screen::default() });
        let scales = [1.0, 1.25, 1.5, 1.75, 2.0, 2.25, 2.5, 3.0];
        for (scale, start) in scales.into_iter().flat_map(|scale| [0.0, 0.25, 0.5, 0.75].map(|start| (scale, start))) {
            // What's in a window keeps to its middle, so a wider one moves the code. Fonts move it up and down.
            let size = LogicalSize::new(520.0 + 2.0 * start / scale, 320.0);
            window.dispatch_event(WindowEvent::ScaleFactorChanged { scale_factor: scale });
            window.set_size(size.to_physical(scale));
            window.dispatch_event(WindowEvent::Resized { size });
            let picture = window.take_snapshot().unwrap();
            let shown = ElementHandle::find_by_accessible_label(panel.window(), "QR code").next().unwrap();
            let (corner, square) = (shown.absolute_position(), shown.size().width * scale / ACROSS as f32);
            for (x, y) in (0..ACROSS * ACROSS).map(|at| (at % ACROSS, at / ACROSS)) {
                // Near two of its corners: the renderer starts a square less than two pixels from its place.
                for inside in [2.0, square - 2.0] {
                    let at = |start: f32, squares: u32| (start * scale + squares as f32 * square + inside) as usize;
                    let pixel = picture.as_slice()[at(corner.y, y) * picture.width() as usize + at(corner.x, x)];
                    assert_eq!(pixel.r, shade(x, y), "at {scale}, {start}: {x}, {y}");
                }
            }
        }
    }

    #[test]
    fn a_name_keeps_to_one_line_and_its_length() {
        assert_eq!(clean_name("Two\nlines\r\nand a\ttab"), "Two lines and a tab");
        assert_eq!(clean_name(&"é".repeat(60)).chars().count(), 40);
        let full: String = ('a'..='z').chain('A'..='N').collect();
        assert_eq!(full.len(), 40);
        // Typing in a full box adds nothing, wherever the cursor is.
        for at in [0, 7, 40] {
            let mut typed = full.clone();
            typed.insert(at, '!');
            assert_eq!(fit_name(&full, &typed), (full.clone(), at));
        }
        // What doesn't fit of what's pasted is left out, not the end of the name.
        let (name, cursor) = fit_name("FileKey on my laptop", &format!("FileKey {}on my laptop", "x".repeat(50)));
        assert_eq!((name.as_str(), cursor), (format!("FileKey {}on my laptop", "x".repeat(20)).as_str(), 28));
        assert_eq!(fit_name("FileKey", "FileKey 2"), ("FileKey 2".into(), 9));
        assert_eq!(fit_name("FileKey", ""), (String::new(), 0));
        assert_eq!(fit_name("", "Two\nlines"), ("Two lines".into(), 9));
    }
}
