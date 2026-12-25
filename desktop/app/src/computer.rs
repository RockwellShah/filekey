//! What FileKey asks of the computer that it runs on. The tests have one of their own.

use crate::ending::Ending;
use crate::updates::Found;
use filekey_core::Result;
use filekey_passkeys::{Answer, Created, Via};
use std::any::Any;
use std::path::{Path, PathBuf};
use std::pin::Pin;
use std::rc::Rc;

pub type Later<T> = Pin<Box<dyn Future<Output = T>>>;

/// One time that the person is asked for a passkey.
pub struct Prompt {
    /// What it's for. It's the title of FileKey's own passkey window; Windows' has no place for it.
    pub title: String,
    /// The window of FileKey's that it goes over, if one is up, as Windows knows it.
    pub over: Option<isize>,
    /// Told whenever the person gets on with it (a code scanned, a touch, a PIN), so that they get the whole time again.
    pub moved: Rc<dyn Fn()>,
    /// Told what happens behind it, for whoever looks into why it came to nothing. There are no keys, IDs, names or PINs in that.
    pub log: Rc<dyn Fn(&str)>,
    /// Closes it once it ends.
    pub stop: Rc<Ending>,
}

/// A passkey, by its public ID, and where it was saved.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Passkey {
    pub id: Vec<u8>,
    pub via: Via,
}

/// Which passkey may answer.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Wanted {
    /// Any of filekey.app's. Of several on a security key, the one with this ID is offered first.
    Any {
        first: Option<Vec<u8>>,
    },
    Only(Passkey),
}

/// A window to choose files or folders in.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Chooser {
    pub title: &'static str,
    /// The button that takes what's chosen.
    pub button: &'static str,
    pub what: Choosing,
    /// The folder that it starts in, if not the one that was used last.
    pub start: Option<PathBuf>,
    pub over: Option<isize>,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Choosing {
    Files,
    Folders,
    /// Encrypted files: other kinds don't show at first.
    LockedFiles,
    LockedFile,
    Folder,
}

pub trait Computer {
    /// Letting go of what this gives closes the prompt.
    fn sign_in(&self, prompt: Prompt, wanted: Wanted) -> Later<Result<Answer>>;

    /// Save a new passkey called `name`. `with_key` asks for its key right away, which only some give. A few seconds after `prompt.stop`
    /// this ends at the latest: with the passkey if it was saved all the same, since it's there now.
    fn create_passkey(&self, prompt: Prompt, name: String, with_key: bool) -> Later<Result<Created>>;

    /// The window that a new passkey is saved in can stay open when `prompt.stop` ends. Then it has no time limit: that would only say
    /// that the window closed.
    fn save_can_stay_open(&self) -> bool {
        false
    }

    /// Bring the passkey prompt that's open forward.
    fn show_prompt(&self);

    /// A passkey is still being asked for. After its prompt has closed, that's only until a security key has been told, which would go on
    /// blinking without that.
    fn is_asking(&self) -> bool;

    /// What the person chose, which is nothing if they changed their mind. Letting go of what this gives closes the chooser.
    fn choose(&self, chooser: Chooser) -> Later<Result<Vec<PathBuf>>>;

    /// Open a web page or a new email. It gives false if nothing here does that.
    fn open(&self, address: &str) -> Later<bool>;

    fn show_in_folder(&self, path: &Path);

    /// `private` keeps it out of the clipboard's history and off other devices, as far as the system lets a program say so.
    fn copy(&self, text: &str, private: bool) -> bool;

    /// Clear the clipboard if `is_it` says so of the text on it. It gives whether that's off the clipboard now, which it can't tell, or
    /// change, while another program holds that.
    fn clear_copied(&self, is_it: &dyn Fn(&str) -> bool) -> bool;

    /// The computer doesn't go to sleep by itself until what this gives is let go. Anyone on it may read the reason.
    fn keep_awake(&self, why: &'static str) -> Box<dyn Any>;

    /// This copy is where it stays, and not somewhere that's gone after a restart.
    fn is_installed(&self) -> bool;

    /// FileKey's items aren't in the menu that a right-click opens here, but only in the one that it opens with the Shift key down.
    fn right_click_needs_shift(&self) -> bool;

    fn opens_at_login(&self) -> bool;

    fn set_open_at_login(&self, on: bool) -> Result<()>;

    /// FileKey's page in the store that this copy came from, if any did. That's where it's updated, then.
    fn store_page(&self) -> Option<String> {
        None
    }

    fn find_newest(&self) -> Later<Found>;

    /// The system's name and version, for an email to FileKey.
    fn system_version(&self) -> String;
}
