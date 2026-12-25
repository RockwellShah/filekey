//! FileKey's errors.

use std::fmt;

/// What went wrong. The short code is the same one the Mac app and filekey.app's code use for it, so logs and tests
/// line up. The message is for people.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Error {
    pub code: &'static str,
    pub message: String,
}

pub type Result<T, E = Error> = std::result::Result<T, E>;

impl Error {
    pub fn new(code: &'static str, message: impl Into<String>) -> Self {
        Self { code, message: message.into() }
    }

    /// An error that needs no words of its own.
    pub(crate) fn bare(code: &'static str) -> Self {
        Self { code, message: String::new() }
    }
}

impl fmt::Display for Error {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        if self.message.is_empty() { f.write_str(self.code) } else { write!(f, "{}: {}", self.code, self.message) }
    }
}

impl std::error::Error for Error {}

/// What the system says about one of its errors, without the number Rust adds after it or the full stop Windows does.
pub fn os_message(e: &std::io::Error) -> String {
    let text = e.to_string();
    let text = match text.rfind(" (os error ") {
        Some(at) => &text[..at],
        None => &text,
    };
    text.trim_end_matches(['.', '\r', '\n', ' ']).to_owned()
}
