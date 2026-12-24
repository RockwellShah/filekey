//! Windows' own passkey window. It asks for passkeys on this computer, on phones and on security keys.

use super::window::HiddenWindow;
use crate::computer::{Later, Prompt, Wanted};
use crate::system::LAST_WORD;
use crate::tasks;
use filekey_core::Result;
use filekey_core::files::CancelFlag;
use filekey_core::format::{DEFAULT_RP_ID, prf_input};
use filekey_passkeys::{Answer, Asking, Created};
use std::rc::Rc;
use std::sync::Arc;
use windows::Win32::UI::WindowsAndMessaging::{ASFW_ANY, AllowSetForegroundWindow, FindWindowW, SetForegroundWindow};
use windows::core::w;

pub struct Passkeys {
    /// What Windows' window goes over while FileKey has no window up. It's refused without any.
    hidden: Option<Rc<HiddenWindow>>,
    /// Each thread that asks has one of these.
    threads: Arc<()>,
}

/// Letting go of the prompt closes it.
struct Up(CancelFlag);

impl Drop for Up {
    fn drop(&mut self) {
        self.0.cancel();
    }
}

impl Passkeys {
    pub fn new(hidden: Option<Rc<HiddenWindow>>) -> Self {
        Self { hidden, threads: Arc::default() }
    }

    pub fn is_asking(&self) -> bool {
        Arc::strong_count(&self.threads) > 1
    }

    pub fn sign_in(&self, prompt: Prompt, wanted: Wanted) -> Later<Result<Answer>> {
        // Which of the person's is offered first is up to Windows.
        let allow = match wanted {
            Wanted::Any { .. } => None,
            Wanted::Only(passkey) => Some(passkey.id),
        };
        self.ask(prompt, false, move |asking| asking.sign_in(&prf_input(), &allow.iter().map(|id| &id[..]).collect::<Vec<_>>()))
    }

    /// Windows is asked for the new passkey's key in any case, or it may say that this has none. Without `with_key` it goes at once.
    pub fn create(&self, prompt: Prompt, name: String, with_key: bool) -> Later<Result<Created>> {
        self.ask(prompt, true, move |asking| {
            let made = asking.create(&name, &prf_input())?;
            Ok(Created { key: made.key.filter(|_| with_key), ..made })
        })
    }

    fn ask<T: Send + 'static>(
        &self,
        prompt: Prompt,
        saves: bool,
        work: impl FnOnce(&Asking) -> Result<T> + Send + 'static,
    ) -> Later<Result<T>> {
        let window = prompt.over.or_else(|| self.hidden.as_ref().map(|window| window.in_the_middle())).unwrap_or(0);
        let one_more = self.threads.clone();
        Box::pin(async move {
            let up = Up(CancelFlag::new());
            let cancel = up.0.clone();
            let ask = move || {
                let _one_more = one_more;
                // It's another program's window, and this lets it come up in front.
                // SAFETY: It only gives leave.
                let _ = unsafe { AllowSetForegroundWindow(ASFW_ANY) };
                work(&Asking { rp_id: DEFAULT_RP_ID, window, cancel: &cancel })
            };
            let mut asked = Box::pin(tasks::background(ask));
            let answer = prompt.stop.or(&mut asked).await;
            if !saves || !prompt.stop.is_ended() {
                return answer;
            }
            drop(up);
            // A passkey that was saved just then is there now.
            tasks::within(LAST_WORD, asked).await.and_then(Result::ok).map_or(answer, Ok)
        })
    }

    pub fn bring_forward(&self) {
        // SAFETY: The name is one of the program's own, and a window that's gone meanwhile just isn't there.
        unsafe {
            if let Ok(window) = FindWindowW(w!("Credential Dialog Xaml Host"), None) {
                let _ = SetForegroundWindow(window);
            }
        }
    }
}
