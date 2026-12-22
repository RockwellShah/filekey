//! What each system does its own way.

mod clipboard;
#[cfg(target_os = "linux")]
mod linux;
#[cfg(windows)]
mod windows;

pub use clipboard::Clipboard;
#[cfg(target_os = "linux")]
pub use linux::*;
#[cfg(windows)]
pub use windows::*;
