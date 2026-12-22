//! Linux desktops' own ways.

use slint::PhysicalPosition;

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
