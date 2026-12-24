//! A recovery code: showing it, behind a warning, and taking one that's typed or pasted.
//!
//! It opens every file that was encrypted with its passkey, and nothing can cancel it. So FileKey never writes one down (not on the
//! disk and not in the Logs window), keeps these windows out of screenshots and screen sharing as far as the system allows, and
//! empties them when they close.

use super::{Button, Buttons, Role, Told, bring_forward, prepare, show};
use crate::ui::{RecoveryCodeWindow, RecoveryEntryWindow, Tone};
use crate::wording::{self, Status, Trial};
use crate::{system, tasks};
use filekey_core::files::{CancelFlag, Files};
use filekey_core::format::{Identity, Namespace};
use filekey_core::recovery::{self, EntryState};
use filekey_core::{Error, Result};
use slint::winit_030::WinitWindowAccessor;
use slint::{CloseRequestResponse, ComponentHandle, ModelRc, SharedString, VecModel};
use std::cell::RefCell;
use std::path::PathBuf;
use std::rc::Rc;
use std::sync::Arc;
use tokio::sync::oneshot;
use zeroize::Zeroizing;

/// What a hidden word shows: the same for every word, so that it gives nothing away.
const HIDDEN: &str = "••••••••";

/// Keep a window out of screenshots, recordings and screen sharing, where the system honors that.
fn keep_private(window: &slint::Window) {
    window.with_winit_window(|window| window.set_content_protected(true));
}

/// What was pressed in the recovery code's window, for the app to do.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum RecoveryCodePress {
    Copy,
    DecryptWithCode,
    /// The offline recovery tool, in the note.
    OpenTool,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Press {
    Copy,
    Cancel,
    Show,
    Decrypt,
    Done,
}

/// The recovery code, behind a warning: the words are dots until Show Recovery Code is pressed.
pub struct RecoveryCode {
    window: RecoveryCodeWindow,
    now: RefCell<Shown>,
    /// Told when the window closes, and how: "done", "cancel", "close" for its close button, or why FileKey closed it.
    closed: Told<&'static str>,
    pressed: Told<RecoveryCodePress>,
}

#[derive(Default)]
struct Shown {
    is_open: bool,
    /// The words show.
    revealed: bool,
    /// The window says that they're on the clipboard.
    copied: bool,
    /// They came from a recovery file that the backup key opened, and not from the passkey.
    from_file: bool,
    words: Zeroizing<String>,
    passkey_code: String,
    buttons: Vec<Button<Press>>,
}

impl RecoveryCode {
    pub fn new() -> Rc<Self> {
        let window = RecoveryCodeWindow::new().expect("a window");
        prepare(&window);
        let code = Rc::new(Self { window, now: RefCell::default(), closed: Told::default(), pressed: Told::default() });
        let weak = Rc::downgrade(&code);
        code.window.on_pressed(move |i| {
            let Some(code) = weak.upgrade() else { return };
            let press = usize::try_from(i).ok().and_then(|i| code.now.borrow().buttons.get(i).map(|button| button.choice));
            match press {
                Some(Press::Copy) => code.pressed.tell(RecoveryCodePress::Copy),
                Some(Press::Decrypt) => code.pressed.tell(RecoveryCodePress::DecryptWithCode),
                Some(Press::Show) => code.reveal(),
                Some(Press::Cancel) => code.close("cancel"),
                Some(Press::Done) => code.close("done"),
                None => {}
            }
        });
        let weak = Rc::downgrade(&code);
        code.window.on_open_link(move || {
            if let Some(code) = weak.upgrade() {
                code.pressed.tell(RecoveryCodePress::OpenTool);
            }
        });
        let weak = Rc::downgrade(&code);
        code.window.window().on_close_requested(move || {
            if let Some(code) = weak.upgrade() {
                code.finish("close");
            }
            CloseRequestResponse::HideWindow
        });
        code
    }

    pub fn on_closed(&self, tell: impl Fn(&'static str) + 'static) {
        self.closed.set(tell);
    }

    pub fn on_pressed(&self, tell: impl Fn(RecoveryCodePress) + 'static) {
        self.pressed.set(tell);
    }

    pub fn is_open(&self) -> bool {
        self.now.borrow().is_open
    }

    pub fn is_from_file(&self) -> bool {
        self.now.borrow().from_file
    }

    pub fn window(&self) -> &RecoveryCodeWindow {
        &self.window
    }

    /// The 24 words, for Copy, once they show.
    pub fn words(&self) -> Option<Zeroizing<String>> {
        let now = self.now.borrow();
        now.revealed.then(|| now.words.clone())
    }

    /// Open with `words` hidden behind the warning. They're for the passkey with this code.
    pub fn show(&self, words: Zeroizing<String>, passkey_code: String, from_file: bool) {
        let was_open = {
            let mut now = self.now.borrow_mut();
            let was_open = now.is_open;
            *now = Shown { is_open: true, from_file, words, passkey_code, ..Shown::default() };
            was_open
        };
        self.render();
        show(&self.window, was_open);
        keep_private(self.window.window());
        self.window.invoke_focus_keys();
    }

    pub fn bring_forward(&self) {
        if self.is_open() {
            bring_forward(&self.window);
        }
    }

    /// The words were copied, and leave the clipboard in this many seconds, or (`None`) they aren't on it any more, which only a window
    /// that said they were says.
    pub fn note_copied(&self, seconds: Option<u64>) {
        let was_copied = std::mem::replace(&mut self.now.borrow_mut().copied, seconds.is_some());
        match seconds {
            Some(n) => self.window.set_copied(format!("Copied. Cleared from the clipboard in {n} seconds.").into()),
            None if was_copied => self.window.set_copied("No longer on the clipboard.".into()),
            None => {}
        }
    }

    pub fn note_copy_failed(&self) {
        self.now.borrow_mut().copied = false;
        self.window.set_copied("Couldn't copy. Try again.".into());
    }

    fn reveal(&self) {
        self.now.borrow_mut().revealed = true;
        self.render();
        self.window.invoke_focus_keys();
    }

    fn render(&self) {
        let mut now = self.now.borrow_mut();
        let w = &self.window;
        let code = &now.passkey_code;
        let (headline, detail) = match (now.from_file, now.revealed) {
            (false, false) => (
                "Show your recovery code?",
                "Anyone with it can open everything encrypted with this passkey. Make sure no one can see or record your screen.".into(),
            ),
            (false, true) => {
                ("Your recovery code", "Write down these 24 words in order and keep them safe. FileKey doesn't keep a copy.".into())
            }
            (true, false) => (
                "This file holds a recovery code",
                format!(
                    "It's for passkey code {code}. You can decrypt your files with it without showing the words. If you show them, make sure \
                     no one can see or record your screen."
                ),
            ),
            (true, true) => (
                "The recovery code in this file",
                format!("It's for passkey code {code}. Anyone with these 24 words can open everything encrypted with that passkey."),
            ),
        };
        w.set_headline(headline.into());
        w.set_detail(detail.into());
        w.set_passkey_code(code.as_str().into());
        w.set_from_file(now.from_file);
        w.set_readable(system::has_screen_reader());
        w.set_shown(now.revealed);
        let words: VecModel<SharedString> =
            now.words.split(' ').map(|word| SharedString::from(if now.revealed { word } else { HIDDEN })).collect();
        w.set_words(ModelRc::new(words));
        w.set_copied("".into());

        let decrypt = |role| Button::new("Decrypt Files with This Code…", Press::Decrypt, role);
        // Return never shows the words: showing them is a press of its own.
        let wanted = match (now.revealed, now.from_file) {
            (false, false) => vec![Button::cancel(Press::Cancel), Button::new("Show Recovery Code", Press::Show, Role::Plain)],
            (false, true) => {
                vec![Button::cancel(Press::Cancel), Button::new("Show Recovery Code", Press::Show, Role::Plain), decrypt(Role::Preferred)]
            }
            (true, false) => vec![Button::new("Copy", Press::Copy, Role::Leading), Button::preferred("Done", Press::Done)],
            (true, true) => {
                vec![Button::new("Copy", Press::Copy, Role::Leading), decrypt(Role::Plain), Button::preferred("Done", Press::Done)]
            }
        };
        let buttons = Buttons::new(&wanted);
        w.set_preferred(-1);
        w.set_cancels(-1);
        w.set_buttons(buttons.model());
        w.set_preferred(buttons.index(Role::Preferred));
        w.set_cancels(buttons.index(Role::Cancel));
        now.buttons = buttons.0;
    }

    /// Close it, saying why.
    pub fn close(&self, why: &'static str) {
        self.finish(why);
        let _ = self.window.hide();
    }

    /// Empty it, once: nothing of the code stays in the window.
    fn finish(&self, how: &'static str) {
        if !std::mem::take(&mut *self.now.borrow_mut()).is_open {
            return;
        }
        self.window.set_words(ModelRc::default());
        self.window.set_shown(false);
        self.window.set_passkey_code("".into());
        self.window.set_copied("".into());
        self.closed.tell(how);
    }
}

/// Takes a recovery code for the files that were chosen: the 24 words, or the code that starts with fkeyrec1. It says how the code
/// stands as it's typed, then whose it is, and whether it opens the files, by opening the start of each, which writes nothing.
/// Decrypt is on only once the code opens at least one of them.
pub struct RecoveryEntry {
    window: RecoveryEntryWindow,
    files: &'static Files,
    now: RefCell<Entering>,
    /// Told when the window closes, and how: "decrypt", "cancel", "close" for its close button, or why FileKey closed it.
    closed: Told<&'static str>,
}

#[derive(Default)]
struct Entering {
    waiting: Option<oneshot::Sender<Result<Arc<Identity>>>>,
    paths: Vec<PathBuf>,
    namespaces: Vec<Namespace>,
    /// A whole code, once it's known to open one of the files.
    ready: Option<Arc<Identity>>,
    /// Trying the code on the files. It's stopped when the text changes or the window closes, and what it finds is dropped.
    trial: CancelFlag,
}

impl RecoveryEntry {
    pub fn new(files: &'static Files) -> Rc<Self> {
        let window = RecoveryEntryWindow::new().expect("a window");
        prepare(&window);
        #[cfg(target_os = "linux")]
        Self::keep_selection_private(&window);
        let buttons = [Button::cancel(false), Button { disabled: true, ..Button::preferred("Decrypt", true) }];
        let entry = Rc::new(Self { window, files, now: RefCell::default(), closed: Told::default() });
        entry.set_buttons(&buttons);
        let weak = Rc::downgrade(&entry);
        entry.window.on_pressed(move |i| {
            let Some(entry) = weak.upgrade() else { return };
            if i == entry.window.get_cancels() {
                entry.finish(Err(Error::new("cancelled", "Cancelled")), "cancel");
            } else {
                let ready = entry.now.borrow_mut().ready.take();
                if let Some(identity) = ready {
                    entry.finish(Ok(identity), "decrypt");
                }
            }
        });
        let weak = Rc::downgrade(&entry);
        entry.window.on_edited(move || {
            if let Some(entry) = weak.upgrade() {
                entry.evaluate();
            }
        });
        let weak = Rc::downgrade(&entry);
        entry.window.window().on_close_requested(move || {
            if let Some(entry) = weak.upgrade() {
                entry.finish(Err(Error::new("cancelled", "Cancelled")), "close");
            }
            CloseRequestResponse::HideWindow
        });
        entry
    }

    pub fn on_closed(&self, tell: impl Fn(&'static str) + 'static) {
        self.closed.set(tell);
    }

    pub fn is_open(&self) -> bool {
        self.now.borrow().waiting.is_some()
    }

    pub fn window(&self) -> &RecoveryEntryWindow {
        &self.window
    }

    /// Ask for the code that opens `paths`, which `names` says, and wait for it. It gives the identity that the code is for, once
    /// Decrypt is pressed, or "cancelled".
    pub async fn ask(self: &Rc<Self>, paths: Vec<PathBuf>, names: &str, namespaces: Vec<Namespace>) -> Result<Arc<Identity>> {
        let (waiting, answered) = oneshot::channel();
        *self.now.borrow_mut() = Entering { waiting: Some(waiting), paths, namespaces, ..Entering::default() };
        let w = &self.window;
        w.set_detail(format!("Type or paste the 24 words, or the code that starts with fkeyrec1, to decrypt {names}.").into());
        w.set_code("".into());
        w.set_readable(system::has_screen_reader());
        self.evaluate();
        show(w, false);
        keep_private(w.window());
        w.invoke_focus_box();
        answered.await.unwrap_or_else(|_| Err(Error::new("cancelled", "Cancelled")))
    }

    pub fn bring_forward(&self) {
        if self.is_open() {
            bring_forward(&self.window);
        }
    }

    /// FileKey ends the wait: the window closes, and the request gets `error`.
    pub fn cancel(&self, error: Error, why: &'static str) {
        self.finish(Err(error), why);
    }

    /// On Linux, what's selected with the mouse or a finger goes to a second clipboard, which a middle click pastes from. So nothing is
    /// selected while Slint hears that either went up, which is when it copies.
    #[cfg(target_os = "linux")]
    fn keep_selection_private(window: &RecoveryEntryWindow) {
        use slint::winit_030::winit::event::{ElementState, MouseButton, Touch, TouchPhase, WindowEvent};
        let weak = window.as_weak();
        super::listen(window, move |what| {
            let is_up = matches!(
                what,
                WindowEvent::MouseInput { state: ElementState::Released, button: MouseButton::Left, .. }
                    | WindowEvent::Touch(Touch { phase: TouchPhase::Ended | TouchPhase::Cancelled, .. })
            );
            if is_up && let Some(window) = weak.upgrade() {
                let (from, to) = (window.get_selected_from(), window.get_selected_to());
                if from != to {
                    window.invoke_select(to, to);
                    let weak = weak.clone();
                    slint::Timer::single_shot(std::time::Duration::ZERO, move || {
                        if let Some(window) = weak.upgrade() {
                            window.invoke_select(from, to);
                        }
                    });
                }
            }
        });
    }

    /// Read what's typed so far, and say how it stands. A whole code is then tried on the files, on a thread of its own, since they
    /// can be on a slow disk.
    fn evaluate(self: &Rc<Self>) {
        let trial = CancelFlag::new();
        let (paths, namespaces) = {
            let mut now = self.now.borrow_mut();
            now.trial.cancel();
            now.trial = trial.clone();
            now.ready = None;
            (now.paths.clone(), now.namespaces.clone())
        };
        self.set_ready(false);
        let typed = Zeroizing::new(self.window.get_code().to_string());
        let entry = recovery::entry(&typed, &namespaces);
        let (EntryState::Valid, Some(master_prk)) = (entry.state, entry.master_prk) else {
            return self.say(&wording::entry_status(entry.state));
        };
        let namespace = entry.namespace.or_else(|| namespaces.first().cloned());
        let Some(Ok(identity)) = namespace.map(|namespace| Identity::from_master_prk(&master_prk, &namespace)) else {
            return self.say(&Status { text: "Couldn't read this recovery code.".into(), tone: Tone::Bad });
        };
        let (code, count) = (identity.fingerprint().code(), paths.len());
        let identity = Arc::new(identity);
        self.say(&wording::trying(&code, count));
        let (entry, files) = (Rc::downgrade(self), self.files);
        tasks::start(async move {
            let (stopped, tried) = (trial.clone(), identity.clone());
            let found = tasks::background(move || {
                let mut found = Trial { count, ..Trial::default() };
                for path in &paths {
                    if stopped.is_cancelled() {
                        break;
                    }
                    match files.opens(path, &namespaces, &tried) {
                        Some(true) => found.opens += 1,
                        // Another passkey's, or changed.
                        Some(false) => {}
                        None => found.unread += 1,
                    }
                }
                Ok(found)
            });
            let found = found.await;
            let (Some(entry), Ok(found)) = (entry.upgrade(), found) else { return };
            if trial.is_cancelled() || !entry.is_open() {
                return;
            }
            entry.say(&found.status(&code));
            if found.opens > 0 {
                entry.now.borrow_mut().ready = Some(identity);
                entry.set_ready(true);
            }
        });
    }

    fn say(&self, status: &Status) {
        self.window.set_status(status.text.as_str().into());
        self.window.set_tone(status.tone);
    }

    fn set_ready(&self, ready: bool) {
        self.set_buttons(&[Button::cancel(false), Button { disabled: !ready, ..Button::preferred("Decrypt", true) }]);
    }

    fn set_buttons(&self, buttons: &[Button<bool>]) {
        let buttons = Buttons::new(buttons);
        self.window.set_buttons(buttons.model());
        self.window.set_preferred(buttons.index(Role::Preferred));
        self.window.set_cancels(buttons.index(Role::Cancel));
    }

    /// Close it, once, and empty it: the request gets `result`, and nothing of the code stays in the window.
    fn finish(&self, result: Result<Arc<Identity>>, how: &'static str) {
        let now = std::mem::take(&mut *self.now.borrow_mut());
        let Some(waiting) = now.waiting else { return };
        now.trial.cancel();
        self.window.set_code("".into());
        self.window.set_status("".into());
        self.window.set_detail("".into());
        self.set_ready(false);
        self.window.invoke_focus_keys();
        let _ = self.window.hide();
        self.closed.tell(how);
        let _ = waiting.send(result);
    }
}
