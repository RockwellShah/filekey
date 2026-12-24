//! FileKey's file format, recovery codes and file handling, for the Windows and Linux app.
//!
//! It follows the Mac app's core (`mac/Sources/Core`) and filekey.app's code (`reference/src`). Files go every way
//! between the three.

mod bytes;
mod error;
pub mod files;
pub mod format;
pub mod recovery;
mod sys;
mod wordlist;

pub use bytes::{ByteSource, MemorySource, from_hex, hex, sha256};
pub use error::{Error, Result, os_message};
