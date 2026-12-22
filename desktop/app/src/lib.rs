//! FileKey for Windows and Linux.

pub mod job;
pub mod settings;
pub mod system;
pub mod tasks;
pub mod updates;
pub mod views;
pub mod wording;

pub mod ui {
    slint::include_modules!();
}
