//! Windows' own file chooser. It runs on a thread of its own, so everything else goes on while it's open.

use super::desktop::with_shell;
use crate::computer::{Chooser, Choosing};
use crate::system::note;
use filekey_core::files::CancelFlag;
use filekey_core::{Error, Result};
use std::cell::RefCell;
use std::path::PathBuf;
use windows::Win32::Foundation::{ERROR_CANCELLED, HWND, LPARAM, LRESULT, WPARAM};
use windows::Win32::System::Com::{CLSCTX_INPROC_SERVER, CoCreateInstance};
use windows::Win32::System::Ole::IOleWindow;
use windows::Win32::System::Threading::GetCurrentThreadId;
use windows::Win32::UI::Shell::Common::COMDLG_FILTERSPEC;
use windows::Win32::UI::Shell::{
    FOS_ALLOWMULTISELECT, FOS_DONTADDTORECENT, FOS_FILEMUSTEXIST, FOS_FORCEFILESYSTEM, FOS_NOCHANGEDIR, FOS_PATHMUSTEXIST, FOS_PICKFOLDERS,
    FileOpenDialog, IFileOpenDialog, IShellItem, SHCreateItemFromParsingName, SIGDN_FILESYSPATH,
};
use windows::Win32::UI::WindowsAndMessaging::{
    CallNextHookEx, GetLastActivePopup, HCBT_ACTIVATE, KillTimer, PostMessageW, SetTimer, SetWindowsHookExW, UnhookWindowsHookEx, WH_CBT,
    WM_CLOSE,
};
use windows::core::{HSTRING, Interface, w};

/// How often an open chooser looks whether it's been let go, in milliseconds.
const LOOK: u32 = 100;

thread_local!(static OPEN: RefCell<Option<(IFileOpenDialog, CancelFlag)>> = const { RefCell::new(None) });

/// Letting go of the chooser closes it.
struct Open(CancelFlag);

impl Drop for Open {
    fn drop(&mut self) {
        self.0.cancel();
    }
}

pub async fn choose(chooser: Chooser) -> Result<Vec<PathBuf>> {
    let open = Open(CancelFlag::new());
    let stop = open.0.clone();
    let choose = move || {
        show(&chooser, stop).map_err(|e| {
            note(&format!("chooser: {e}"));
            Error::new("chooser_failed", "Windows' file chooser didn't open")
        })
    };
    with_shell(choose).await
}

fn show(chooser: &Chooser, stop: CancelFlag) -> windows::core::Result<Vec<PathBuf>> {
    let mut options = FOS_FORCEFILESYSTEM | FOS_PATHMUSTEXIST | FOS_FILEMUSTEXIST | FOS_NOCHANGEDIR | FOS_DONTADDTORECENT;
    if matches!(chooser.what, Choosing::Files | Choosing::Folders | Choosing::LockedFiles) {
        options |= FOS_ALLOWMULTISELECT;
    }
    if matches!(chooser.what, Choosing::Folders | Choosing::Folder) {
        options |= FOS_PICKFOLDERS;
    }
    // SAFETY: Everything that's given is there until its call returns, and the chooser stays on this thread.
    unsafe {
        let dialog: IFileOpenDialog = CoCreateInstance(&FileOpenDialog, None, CLSCTX_INPROC_SERVER)?;
        dialog.SetOptions(options)?;
        dialog.SetTitle(&HSTRING::from(chooser.title))?;
        dialog.SetOkButtonLabel(&HSTRING::from(chooser.button))?;
        if matches!(chooser.what, Choosing::LockedFiles | Choosing::LockedFile) {
            let kind = |name, pattern| COMDLG_FILTERSPEC { pszName: name, pszSpec: pattern };
            dialog.SetFileTypes(&[kind(w!("Encrypted files"), w!("*.filekey")), kind(w!("All files"), w!("*.*"))])?;
        }
        if let Some(folder) = &chooser.start
            && let Ok(folder) = SHCreateItemFromParsingName::<_, _, IShellItem>(&HSTRING::from(folder.as_path()), None)
        {
            let _ = dialog.SetFolder(&folder);
        }
        OPEN.set(Some((dialog.clone(), stop)));
        let timer = SetTimer(None, 0, LOOK, Some(look));
        let hook = SetWindowsHookExW(WH_CBT, Some(place), None, GetCurrentThreadId());
        let shown = dialog.Show(chooser.over.map(|over| HWND(over as *mut _)));
        let _ = hook.and_then(|hook| UnhookWindowsHookEx(hook));
        let _ = KillTimer(None, timer);
        OPEN.take();
        match shown {
            // The person changed their mind, or FileKey did.
            Err(e) if e.code() == ERROR_CANCELLED.to_hresult() => return Ok(Vec::new()),
            shown => shown?,
        }
        let chosen = dialog.GetResults()?;
        let path = |i| chosen.GetItemAt(i)?.GetDisplayName(SIGDN_FILESYSPATH).map(|path| super::taken(path).into());
        (0..chosen.GetCount()?).map(path).collect()
    }
}

/// The first chooser that goes over no other window comes up in the corner of the screen. Windows remembers where the person moves it.
unsafe extern "system" fn place(what: i32, window: WPARAM, more: LPARAM) -> LRESULT {
    if what == HCBT_ACTIVATE as i32 {
        super::out_of_the_corner(HWND(window.0 as *mut _));
    }
    // SAFETY: It's all as Windows gave it.
    unsafe { CallNextHookEx(None, what, window, more) }
}

/// Only its own thread can close a chooser, and that runs nothing but this until it's closed. It goes as with its close button: its
/// `Close` only works while it's telling FileKey something.
unsafe extern "system" fn look(_: HWND, _: u32, _: usize, _: u32) {
    let is_over = OPEN.with_borrow(|open| open.as_ref().filter(|(_, stop)| stop.is_cancelled()).map(|(dialog, _)| dialog.clone()));
    // SAFETY: It's on its own thread.
    if let Some(window) = is_over.and_then(|dialog| unsafe { dialog.cast::<IOleWindow>().ok()?.GetWindow().ok() }) {
        // What it asks the person goes first, and then itself the next time.
        // SAFETY: Closing has nothing more to it.
        let _ = unsafe { PostMessageW(Some(GetLastActivePopup(window)), WM_CLOSE, WPARAM(0), LPARAM(0)) };
    }
}
