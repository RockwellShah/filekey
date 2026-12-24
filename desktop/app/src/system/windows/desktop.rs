//! This computer, as FileKey uses it.

use super::copy::OnlyCopy;
use super::passkeys::Passkeys;
use super::window::Said;
use super::{chooser, login, package};
use crate::computer::{Chooser, Computer, Later, Prompt, Wanted};
use crate::system::{Clipboard, ScreenLocks, Stop};
use crate::tasks;
use crate::updates::{self, Found};
use crate::wording::StopReason;
use filekey_core::Result;
use filekey_passkeys::{Answer, Created};
use std::any::Any;
use std::cell::Cell;
use std::path::{Path, PathBuf};
use tokio::sync::mpsc::UnboundedReceiver;
use windows::Win32::Foundation::HANDLE;
use windows::Win32::System::Com::{COINIT_APARTMENTTHREADED, COINIT_DISABLE_OLE1DDE, CoInitializeEx, CoTaskMemFree, CoUninitialize};
use windows::Win32::System::Power::{PowerCreateRequest, PowerRequestSystemRequired, PowerSetRequest};
use windows::Win32::System::Threading::{POWER_REQUEST_CONTEXT_SIMPLE_STRING, REASON_CONTEXT, REASON_CONTEXT_0};
use windows::Win32::UI::Shell::{
    SEE_MASK_FLAG_NO_UI, SEE_MASK_NOASYNC, SHELLEXECUTEINFOW, SHOpenFolderAndSelectItems, SHParseDisplayName, ShellExecuteExW,
};
use windows::Win32::UI::WindowsAndMessaging::SW_SHOWNORMAL;
use windows::core::{HSTRING, Owned, PCWSTR, PWSTR};
use windows_registry::LOCAL_MACHINE;

pub struct Desktop {
    said: Cell<Option<UnboundedReceiver<Said>>>,
    passkeys: Passkeys,
    clipboard: Clipboard,
}

/// Run `work` on a thread of its own that Windows' shell can be used on.
pub async fn with_shell<T: Send + 'static>(work: impl FnOnce() -> Result<T> + Send + 'static) -> Result<T> {
    let work = move || {
        // SAFETY: The thread is a new one. All that `work` makes with it is gone once it's done.
        unsafe {
            let started = CoInitializeEx(None, COINIT_APARTMENTTHREADED | COINIT_DISABLE_OLE1DDE);
            let done = work();
            if started.is_ok() {
                CoUninitialize();
            }
            done
        }
    };
    tasks::background(work).await
}

impl Desktop {
    pub fn new(copy: &OnlyCopy) -> Self {
        if package::is_packaged() {
            package::stay_through_updates();
        }
        Self { said: Cell::new(copy.said.take()), passkeys: Passkeys::new(copy.window.clone()), clipboard: Clipboard::default() }
    }

    /// FileKey is about to go. What was copied stays, as Windows keeps it.
    pub fn close(&self) {}

    /// Say when the computer goes to sleep, and when the screen locks.
    pub fn watch(&self, stop: Stop) {
        let Some(mut said) = self.said.take() else { return };
        tasks::start(async move {
            let locks = ScreenLocks::new(stop.clone());
            while let Some(said) = said.recv().await {
                match said {
                    Said::Locked => locks.locked(),
                    Said::Unlocked => locks.unlocked(),
                    Said::Sleeping(hold) => {
                        let stopped = stop(StopReason::Sleep);
                        tasks::start(async move {
                            stopped.await;
                            drop(hold);
                        });
                    }
                }
            }
        });
    }

    /// The taskbar always has a place for FileKey's icon.
    pub fn tray_is_there(&self) -> Later<()> {
        Box::pin(async {})
    }
}

impl Computer for Desktop {
    fn sign_in(&self, prompt: Prompt, wanted: Wanted) -> Later<Result<Answer>> {
        self.passkeys.sign_in(prompt, wanted)
    }

    fn create_passkey(&self, prompt: Prompt, name: String, with_key: bool) -> Later<Result<Created>> {
        self.passkeys.create(prompt, name, with_key)
    }

    /// With Windows Hello set up, the first pages of Windows' window stay until the person goes on or closes it.
    fn save_can_stay_open(&self) -> bool {
        true
    }

    fn show_prompt(&self) {
        self.passkeys.bring_forward();
    }

    fn is_asking(&self) -> bool {
        self.passkeys.is_asking()
    }

    fn choose(&self, chooser: Chooser) -> Later<Result<Vec<PathBuf>>> {
        Box::pin(chooser::choose(chooser))
    }

    fn open(&self, address: &str) -> Later<bool> {
        let address = HSTRING::from(address);
        Box::pin(async move { with_shell(move || Ok(open(&address))).await.unwrap_or(false) })
    }

    fn show_in_folder(&self, path: &Path) {
        let path = path.to_owned();
        tasks::start(async move {
            let show = move || {
                if !select(&path)
                    && let Some(folder) = path.parent()
                {
                    open(&folder.into());
                }
                Ok(())
            };
            let _ = with_shell(show).await;
        });
    }

    fn copy(&self, text: &str, private: bool) -> bool {
        self.clipboard.copy(text, private)
    }

    fn clear_copied(&self, is_it: &dyn Fn(&str) -> bool) -> bool {
        self.clipboard.clear_if(is_it)
    }

    fn keep_awake(&self, why: &'static str) -> Box<dyn Any> {
        Box::new(keep_awake(why))
    }

    fn is_installed(&self) -> bool {
        package::is_packaged() || login::is_installed()
    }

    /// Windows 11's own menu takes only what comes as a package.
    fn right_click_needs_shift(&self) -> bool {
        !package::is_packaged()
    }

    fn opens_at_login(&self) -> bool {
        if package::is_packaged() { package::opens_at_login() } else { login::is_on() }
    }

    fn set_open_at_login(&self, on: bool) -> Result<()> {
        if package::is_packaged() { package::set_open_at_login(on) } else { login::set(on) }
    }

    fn store_page(&self) -> Option<String> {
        package::store_page()
    }

    fn find_newest(&self) -> Later<Found> {
        Box::pin(updates::find())
    }

    fn system_version(&self) -> String {
        system_version().unwrap_or_else(|_| "Windows".into())
    }
}

/// Open an address, or a folder, with whatever the person opens those with.
fn open(address: &HSTRING) -> bool {
    let mut how = SHELLEXECUTEINFOW {
        cbSize: size_of::<SHELLEXECUTEINFOW>() as u32,
        // The thread that it's opened on doesn't stay.
        fMask: SEE_MASK_NOASYNC | SEE_MASK_FLAG_NO_UI,
        lpFile: PCWSTR(address.as_ptr()),
        nShow: SW_SHOWNORMAL.0,
        ..Default::default()
    };
    // SAFETY: It's all there until the call returns.
    unsafe { ShellExecuteExW(&mut how) }.is_ok()
}

/// Open the folder that `path` is in, with that selected.
fn select(path: &Path) -> bool {
    let mut item = std::ptr::null_mut();
    // SAFETY: Windows makes the item for whoever asks, and it's let go only once it has been shown.
    unsafe {
        let shown =
            SHParseDisplayName(&HSTRING::from(path), None, &mut item, 0, None).and_then(|()| SHOpenFolderAndSelectItems(item, None, 0));
        CoTaskMemFree(Some(item.cast()));
        shown.is_ok()
    }
}

/// The computer doesn't go to sleep by itself until this is let go. Closing it is all it takes.
fn keep_awake(why: &str) -> Option<Owned<HANDLE>> {
    let mut why: Vec<u16> = why.encode_utf16().chain([0]).collect();
    let context = REASON_CONTEXT {
        Version: 0,
        Flags: POWER_REQUEST_CONTEXT_SIMPLE_STRING,
        Reason: REASON_CONTEXT_0 { SimpleReasonString: PWSTR(why.as_mut_ptr()) },
    };
    // SAFETY: Windows keeps a copy of the reason. The handle is nobody else's.
    unsafe {
        let request = Owned::new(PowerCreateRequest(&context).ok()?);
        PowerSetRequest(*request, PowerRequestSystemRequired).ok()?;
        Some(request)
    }
}

/// As "Windows 11 Pro 24H2 (26100.2605)".
fn system_version() -> windows_registry::Result<String> {
    let version = LOCAL_MACHINE.open(r"SOFTWARE\Microsoft\Windows NT\CurrentVersion")?;
    let (mut name, build) = (version.get_string("ProductName")?, version.get_string("CurrentBuildNumber")?);
    // It still calls itself 10.
    if build.parse::<u32>().is_ok_and(|build| build >= 22_000) {
        name = name.replace("Windows 10", "Windows 11");
    }
    let release = version.get_string("DisplayVersion").map(|release| format!(" {release}")).unwrap_or_default();
    let update = version.get_u32("UBR").map(|update| format!(".{update}")).unwrap_or_default();
    Ok(format!("{name}{release} ({build}{update})"))
}
