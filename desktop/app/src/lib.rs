//! FileKey for Windows and Linux.

pub mod app;
pub mod computer;
pub mod ending;
pub mod errand;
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
