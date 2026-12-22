//! Linux desktops' own ways.

use slint::PhysicalPosition;
use std::path::PathBuf;

/// The number that a window goes by here, for what goes over it. There's none that other programs know.
pub fn handle(_window: &slint::Window) -> Option<isize> {
    None
}

/// The person's Documents folder.
pub fn documents() -> Option<PathBuf> {
    None
}

/// The font for text in columns.
pub const MONOSPACE: &str = "monospace";

/// Where a window of this size goes to be in the middle of the screen in use. Desktops here place windows themselves.
pub fn middle_of_screen(_width: f32, _height: f32) -> Option<PhysicalPosition> {
    None
}

/// How tall the screen in use is, less what the desktop keeps for itself.
pub fn screen_height() -> Option<f32> {
    None
}

/// Whether a screen reader is on.
pub fn has_screen_reader() -> bool {
    false
}
