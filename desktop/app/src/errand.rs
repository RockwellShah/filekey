//! What FileKey is started for. A second copy hands its errand to the one that's running, and goes.

use crate::app::{Request, Route};
use crate::job::Mode;
use std::ffi::OsString;
use std::path::{Path, PathBuf, absolute};

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Errand {
    /// The person opened FileKey, so it shows something.
    Open,
    /// They logged in, so it doesn't.
    Login,
    /// Files to encrypt or decrypt: from a right-click, or by opening them.
    Request(Request),
    Quit,
}

impl Errand {
    /// Read the command line, without the program's own name. `None` when it makes no sense.
    pub fn read(arguments: impl IntoIterator<Item = OsString>) -> Option<Self> {
        let mut arguments = arguments.into_iter().peekable();
        let option = arguments.next_if(|first| first.to_string_lossy().starts_with("--") && first != "--");
        arguments.next_if(|next| next == "--");
        let paths = arguments.map(|path| absolute(&path).unwrap_or_else(|_| path.into())).collect();
        Self::new(option.as_ref().map_or(Some(""), |option| option.to_str())?.trim_start_matches('-'), paths)
    }

    fn new(name: &str, paths: Vec<PathBuf>) -> Option<Self> {
        let request =
            |mode, route| if paths.is_empty() { None } else { Some(Self::Request(Request { mode, paths: paths.clone(), route })) };
        match name {
            "encrypt" => request(Mode::Lock, Route::RightClick),
            "decrypt" => request(Mode::Unlock, Route::RightClick),
            // An encrypted file that's opened is decrypted. Nothing else is FileKey's to open.
            "" if !paths.is_empty() => request(Mode::Unlock, Route::Opened),
            _ if !paths.is_empty() => None,
            "" => Some(Self::Open),
            "at-login" => Some(Self::Login),
            "quit" => Some(Self::Quit),
            _ => None,
        }
    }

    /// Its name and its files, to hand over.
    pub fn parts(&self) -> (&'static str, &[PathBuf]) {
        match self {
            Self::Open => ("", &[]),
            Self::Login => ("at-login", &[]),
            Self::Quit => ("quit", &[]),
            Self::Request(request) => {
                let name = match (request.route, request.mode) {
                    (Route::Opened, _) => "",
                    (_, Mode::Lock) => "encrypt",
                    (_, Mode::Unlock) => "decrypt",
                };
                (name, &request.paths)
            }
        }
    }

    /// What another copy handed over. It's taken only as the command line would be.
    pub fn from_parts(name: &str, paths: Vec<PathBuf>) -> Option<Self> {
        if paths.iter().all(|path| path.is_absolute()) { Self::new(name, paths) } else { None }
    }
}

/// How FileKey is started for this, to put in what the system starts it by.
pub fn command_line(program: &Path, name: &str) -> Option<String> {
    let program = program.to_str()?;
    Some(if name.is_empty() { format!("\"{program}\"") } else { format!("\"{program}\" --{name}") })
}

#[cfg(test)]
mod tests {
    use super::*;

    fn read(arguments: &[&str]) -> Option<Errand> {
        Errand::read(arguments.iter().map(OsString::from))
    }

    fn request(mode: Mode, route: Route, paths: &[&str]) -> Option<Errand> {
        Some(Errand::Request(Request { mode, route, paths: paths.iter().map(|path| absolute(path).unwrap()).collect() }))
    }

    #[test]
    fn a_command_line_is_an_errand() {
        assert_eq!(read(&[]), Some(Errand::Open));
        assert_eq!(read(&["--at-login"]), Some(Errand::Login));
        assert_eq!(read(&["--quit"]), Some(Errand::Quit));
        assert_eq!(read(&["--encrypt", "a.txt", "b"]), request(Mode::Lock, Route::RightClick, &["a.txt", "b"]));
        assert_eq!(read(&["--decrypt", "--", "--quit", "--"]), request(Mode::Unlock, Route::RightClick, &["--quit", "--"]));
        assert_eq!(read(&["a.txt.filekey"]), request(Mode::Unlock, Route::Opened, &["a.txt.filekey"]));
        assert_eq!(read(&["--", "--encrypt"]), request(Mode::Unlock, Route::Opened, &["--encrypt"]));
        for wrong in [&["--encrypt"][..], &["--quit", "a.txt"], &["--delete", "a.txt"], &["--help"]] {
            assert_eq!(read(wrong), None, "{wrong:?}");
        }
    }

    #[test]
    fn an_errand_is_handed_over_whole() {
        let errands = [
            Errand::Open,
            Errand::Login,
            Errand::Quit,
            request(Mode::Lock, Route::RightClick, &["a.txt", "b"]).unwrap(),
            request(Mode::Unlock, Route::RightClick, &["a.txt.filekey"]).unwrap(),
            request(Mode::Unlock, Route::Opened, &["a.txt.filekey"]).unwrap(),
        ];
        for errand in errands {
            let (name, paths) = errand.parts();
            assert_eq!(Errand::from_parts(name, paths.to_vec()), Some(errand));
        }
        assert_eq!(Errand::from_parts("encrypt", vec!["a.txt".into()]), None);
        assert_eq!(Errand::from_parts("encrypt", Vec::new()), None);
        assert_eq!(Errand::from_parts("something", Vec::new()), None);
    }
}
