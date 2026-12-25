//! Linux's passkey window. A phone and a security key are asked at once, and it says what each of them needs, asks for the key's PIN,
//! and shows the key's passkeys when it has several. What it says of the security key is what the Mac app's window for one says.

use crate::computer::{Later, Prompt, Wanted};
use crate::system::{LAST_WORD, note};
use crate::tasks;
use crate::ui::PanelWindow;
use crate::views::{Button, Choice, Panel, Screen};
use crate::wording;
use filekey_core::files::CancelFlag;
use filekey_core::files::names::display_name;
use filekey_core::format::{Identity, Namespace, prf_input};
use filekey_core::{Error, Result};
use filekey_passkeys::security_key::{Finder, PinAsk, Prompter, Reply, Step};
use filekey_passkeys::{Answer, Asking, Created, Via, Window, phone};
use qrcodegen::{QrCode, QrCodeEcc};
use slint::{Image, Rgb8Pixel, SharedPixelBuffer};
use std::rc::Rc;
use std::sync::Arc;
use std::thread;
use tokio::sync::mpsc::{UnboundedSender, unbounded_channel};
use zeroize::Zeroizing;

pub struct Passkeys {
    panel: Rc<Panel>,
    /// The security keys that are plugged in.
    keys: &'static dyn Finder,
    /// Each thread that asks has one of these.
    threads: Arc<()>,
}

/// What happens while a passkey is asked for: what the phone and the key say, and what the person presses.
enum Event<T> {
    Phone(phone::Step),
    Key(Step),
    Using(Via),
    AskPin(PinAsk, Reply<Zeroizing<String>>),
    Pick(Vec<String>, Reply<usize>),
    Log(String),
    Pressed(Choice),
    Closed,
    Done(Result<T>),
}

/// Carries what happens on the threads that ask to the event loop.
struct Courier<T>(UnboundedSender<Event<T>>);

impl<T> Courier<T> {
    fn send(&self, event: Event<T>) {
        let _ = self.0.send(event);
    }
}

impl<T: Send> Prompter for Courier<T> {
    fn show(&self, step: Step) {
        self.send(Event::Key(step));
    }

    fn ask_pin(&self, ask: PinAsk, reply: Reply<Zeroizing<String>>) {
        self.send(Event::AskPin(ask, reply));
    }

    fn pick(&self, passkeys: Vec<String>, reply: Reply<usize>) {
        self.send(Event::Pick(passkeys, reply));
    }

    fn log(&self, line: &str) {
        note(&format!("passkey: {line}"));
        self.send(Event::Log(line.to_owned()));
    }
}

impl<T: Send> Window for Courier<T> {
    fn show_phone(&self, step: phone::Step) {
        self.send(Event::Phone(step));
    }

    fn using(&self, via: Via) {
        self.send(Event::Using(via));
    }
}

/// The window is up, and the threads are asking. Letting go of it ends both.
struct Up {
    panel: Rc<Panel>,
    stop: CancelFlag,
}

impl Drop for Up {
    fn drop(&mut self) {
        self.stop.cancel();
        self.panel.close("done");
    }
}

impl Passkeys {
    pub fn new(keys: &'static dyn Finder) -> Self {
        Self { panel: Panel::new(), keys, threads: Arc::default() }
    }

    pub fn is_asking(&self) -> bool {
        Arc::strong_count(&self.threads) > 1
    }

    pub fn panel(&self) -> &Panel {
        &self.panel
    }

    pub fn window(&self) -> &PanelWindow {
        self.panel.window()
    }

    pub fn bring_forward(&self) {
        self.panel.bring_forward();
    }

    pub fn sign_in(&self, prompt: Prompt, wanted: Wanted) -> Later<Result<Answer>> {
        let (allow, preferred, only) = match wanted {
            Wanted::Any { first } => (None, first, None),
            Wanted::Only(passkey) => (Some(passkey.id), None, Some(passkey.via)),
        };
        self.ask(prompt, false, only, move |asking| {
            asking.sign_in(&prf_input(), &allow.iter().map(|id| &id[..]).collect::<Vec<_>>(), preferred.as_deref(), &describe)
        })
    }

    pub fn create(&self, prompt: Prompt, name: String, with_key: bool) -> Later<Result<Created>> {
        self.ask(prompt, true, None, move |asking| asking.create(&name, with_key.then(prf_input).as_ref()))
    }

    fn ask<T: Send + 'static>(
        &self,
        prompt: Prompt,
        saves: bool,
        only: Option<Via>,
        work: impl FnOnce(&Asking) -> Result<T> + Send + 'static,
    ) -> Later<Result<T>> {
        let (panel, keys, one_more) = (self.panel.clone(), self.keys, self.threads.clone());
        Box::pin(async move {
            let (events, mut happens) = unbounded_channel();
            let up = Up { panel, stop: CancelFlag::new() };
            // Not strong ones: once the thread is gone, nothing more comes.
            let (pressed, closed) = (events.downgrade(), events.downgrade());
            up.panel.on_pressed(move |choice| {
                if let Some(events) = pressed.upgrade() {
                    let _ = events.send(Event::Pressed(choice));
                }
            });
            up.panel.on_closed(move |how| {
                if let Some(events) = closed.upgrade().filter(|_| how == "close") {
                    let _ = events.send(Event::Closed);
                }
            });
            let stop = up.stop.clone();
            let asks = move || {
                let _one_more = one_more;
                let (site, window) = (Namespace::filekey_app(), Courier(events));
                let result = work(&Asking { rp_id: site.rp_id(), only, finder: keys, window: &window, cancel: &stop });
                window.send(Event::Done(result));
            };
            thread::Builder::new()
                .name("filekey-passkey".into())
                .spawn(asks)
                .map_err(|e| Error::new("no_thread", filekey_core::os_message(&e)))?;

            let mut asked = Asked { title: prompt.title, saves, via: only, phone: None, key: None, question: None };
            let why = loop {
                let event = async { happens.recv().await.ok_or_else(|| Error::new("broke", "something went wrong in FileKey")) };
                let event = match prompt.stop.or(event).await {
                    Ok(event) => event,
                    Err(why) => break why,
                };
                let is_persons = asked.is_persons(&event);
                match event {
                    Event::Phone(step) => asked.phone = Some(step),
                    // Beside a code for a phone there's no telling that the key is being looked at.
                    Event::Key(Step::Working) if asked.via.is_none() => continue,
                    Event::Key(step) => asked.key = Some(step),
                    Event::Using(via) => asked.via = Some(via),
                    // A question comes forward, and stays until it's answered.
                    Event::AskPin(ask, reply) => {
                        up.panel.show(&asked.pin_screen(&ask));
                        asked.question = Some(Question::Pin(reply));
                    }
                    Event::Pick(passkeys, reply) => {
                        up.panel.show(&asked.pick_screen(passkeys));
                        asked.question = Some(Question::Pick(reply));
                    }
                    Event::Pressed(Choice::Ok) => match asked.question.take() {
                        Some(Question::Pin(reply)) => drop(reply.send(up.panel.take_pin())),
                        Some(Question::Pick(reply)) => drop(reply.send(up.panel.chosen())),
                        None => continue,
                    },
                    Event::Log(line) => {
                        (prompt.log)(&line);
                        continue;
                    }
                    Event::Pressed(_) | Event::Closed => break Error::new("declined", "Cancelled"),
                    Event::Done(result) => return result,
                }
                // What it says after that changes without it coming forward: the person may be in another program meanwhile.
                if asked.question.is_none()
                    && let Some(screen) = asked.screen()
                {
                    up.panel.show_in_place(&screen);
                }
                if is_persons {
                    (prompt.moved)();
                }
            };
            drop((up, asked));
            // A passkey that was saved just then is there now.
            let last_word = async {
                loop {
                    if let Event::Done(result) = happens.recv().await? {
                        return result.ok();
                    }
                }
            };
            let saved = if saves { tasks::within(LAST_WORD, last_word).await.flatten() } else { None };
            saved.ok_or(why)
        })
    }
}

/// How one of a security key's passkeys shows among the others. Two can have the same name, but never the same code.
fn describe(answer: &Answer) -> String {
    let code = Identity::from_prf(&answer.key, &Namespace::filekey_app()).map(|identity| identity.fingerprint().code());
    let name = answer.name.as_deref().map(display_name).filter(|name| !name.is_empty()).unwrap_or_else(|| "Passkey".into());
    format!("{name} · {}", code.unwrap_or_default())
}

/// What's known while a passkey is asked for, and what the window says of it.
struct Asked {
    title: String,
    /// A new passkey is being saved.
    saves: bool,
    /// Where the passkey can only be, or what the person is using.
    via: Option<Via>,
    phone: Option<phone::Step>,
    key: Option<Step>,
    question: Option<Question>,
}

/// Takes the answer to what the window asks.
enum Question {
    Pin(Reply<Zeroizing<String>>),
    Pick(Reply<usize>),
}

impl Asked {
    /// The person did something, so that they get the whole time again. A key can go on asking for the same thing by itself.
    fn is_persons<T>(&self, event: &Event<T>) -> bool {
        // How many keys are plugged in, and how often a finger wasn't the one.
        let count = |step: &Step| match step {
            Step::PlugIn => (0, 0),
            Step::Several => (2, 0),
            Step::Fingerprint { misses, .. } => (1, *misses),
            Step::Touch | Step::Working | Step::Unusable(_) => (1, 0),
        };
        match event {
            Event::Phone(step) => matches!(step, phone::Step::Connecting | phone::Step::Waiting),
            Event::Key(step) => self.key.as_ref().is_some_and(|last| {
                let ((keys_before, misses_before), (keys, misses)) = (count(last), count(step));
                keys != keys_before || misses > misses_before
            }),
            Event::Using(_) | Event::AskPin(..) | Event::Pick(..) | Event::Pressed(_) => true,
            Event::Log(_) | Event::Closed | Event::Done(_) => false,
        }
    }

    /// `None` until there's something to say.
    fn screen(&self) -> Option<Screen> {
        match (self.via, &self.phone) {
            (Some(Via::SecurityKey), _) => self.key_screen(String::new()),
            (None, Some(phone::Step::Unavailable(why))) => {
                let no_bluetooth = why.code == "phone_no_bluetooth";
                let note = if no_bluetooth {
                    "To use a phone instead, turn on this computer's Bluetooth.".into()
                } else {
                    wording::error_sentence(why)
                };
                self.key_screen(note)
            }
            (_, Some(step)) => Some(self.phone_screen(step)),
            (_, None) => None,
        }
    }

    fn phone_screen(&self, step: &phone::Step) -> Screen {
        match step {
            // It's about a passkey that the phone has just saved or used, so this isn't the first code. It may look like the same one.
            phone::Step::Scan(text) if self.via == Some(Via::Phone) => Screen {
                code: Some(picture(text)),
                ..self.saying("scan", "Scan one more code", "Open your phone's camera again, and use the same passkey.")
            },
            phone::Step::Scan(text) => Screen {
                note: self.key_note(),
                code: Some(picture(text)),
                ..self.saying(
                    "scan",
                    "Scan this code with your phone",
                    if self.saves {
                        "Open your phone's camera, point it at the code, and save your new passkey there."
                    } else {
                        "Open your phone's camera, point it at the code, and use your FileKey passkey."
                    },
                )
            },
            phone::Step::Connecting => Screen { busy: true, ..self.saying("connecting", "Connecting to your phone…", "") },
            phone::Step::Waiting | phone::Step::Unavailable(_) => {
                Screen { busy: true, ..self.saying("phone", "Continue on your phone", "") }
            }
        }
    }

    /// The other way, under the code for a phone.
    fn key_note(&self) -> String {
        match &self.key {
            None | Some(Step::PlugIn) => "Or plug in your security key.".into(),
            Some(Step::Several) => "Or use a security key: plug in just one.".into(),
            Some(Step::Touch | Step::Working) => "Or touch your security key.".into(),
            Some(Step::Fingerprint { misses: 0, .. }) => "Or touch your security key's fingerprint sensor.".into(),
            Some(Step::Fingerprint { left, .. }) => format!("Fingerprint not recognized. {}", try_again(*left)),
            Some(Step::Unusable(why)) => wording::error_sentence(why),
        }
    }

    fn key_screen(&self, note: String) -> Option<Screen> {
        let screen = match self.key.as_ref()? {
            Step::PlugIn => self.saying("plug-in", "Plug in your security key", ""),
            Step::Several => self.saying("several", "Plug in just one security key", "FileKey uses one security key at a time."),
            Step::Touch => self.saying("touch", "Touch your security key", ""),
            Step::Fingerprint { misses: 0, .. } => self.saying("fingerprint", "Touch your security key's fingerprint sensor", ""),
            Step::Fingerprint { left, .. } => self.saying("fingerprint-again", "Fingerprint not recognized", &try_again(*left)),
            Step::Unusable(why) => self.saying("unusable", "Plug in another security key", &wording::error_sentence(why)),
            Step::Working => self.saying("working", "One moment…", ""),
        };
        Some(Screen { note, ..screen })
    }

    fn pin_screen(&self, ask: &PinAsk) -> Screen {
        // Said only once they're few.
        let few = |left: &Option<i64>| match left {
            Some(1) => "1 try left before the key locks.".to_owned(),
            Some(n @ ..=3) => format!("{n} tries left before the key locks."),
            _ => String::new(),
        };
        let screen = match ask {
            PinAsk::Enter { left } => self.saying("pin", "Enter your security key's PIN", &few(left)),
            PinAsk::Wrong { left } => self.saying("pin-wrong", "Wrong PIN", format!("Try again. {}", few(left)).trim_end()),
            PinAsk::TooShort { minimum, left } => {
                let detail = format!("Your security key's PIN has at least {minimum} characters. {}", few(left));
                self.saying("pin-short", "That PIN is too short", detail.trim_end())
            }
        };
        Screen { shows_pin: true, ..with_continue(screen) }
    }

    fn pick_screen(&self, passkeys: Vec<String>) -> Screen {
        let screen = self.saying("pick", "Choose a passkey", "Your security key has more than one FileKey passkey.");
        Screen { choices: passkeys, ..with_continue(screen) }
    }

    fn saying(&self, state: &'static str, headline: &str, detail: &str) -> Screen {
        Screen {
            state,
            title: self.title.clone(),
            headline: headline.into(),
            detail: detail.into(),
            buttons: vec![Button::cancel(Choice::Cancel)],
            ..Screen::default()
        }
    }
}

fn with_continue(mut screen: Screen) -> Screen {
    screen.buttons.push(Button::preferred("Continue", Choice::Ok));
    screen
}

fn try_again(left: Option<i64>) -> String {
    let again = "Try again on your security key's sensor.";
    match left {
        Some(1) => format!("{again} 1 try left."),
        Some(n) => format!("{again} {n} tries left."),
        None => again.into(),
    }
}

/// `text` as a QR code, with a pixel for each of its squares.
fn picture(text: &str) -> Image {
    let Ok(code) = QrCode::encode_text(text, QrCodeEcc::Low) else { return Image::default() };
    let size = code.size().unsigned_abs();
    let mut pixels = SharedPixelBuffer::<Rgb8Pixel>::new(size, size);
    for (at, pixel) in (0..).zip(pixels.make_mut_slice()) {
        let shade = if code.get_module(at % code.size(), at / code.size()) { 0 } else { 255 };
        *pixel = Rgb8Pixel { r: shade, g: shade, b: shade };
    }
    Image::from_rgb8(pixels)
}
