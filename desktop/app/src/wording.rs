//! What FileKey says in its windows: the progress window's rows, and the lines of its report and of the Logs window. The words are
//! the Mac app's.

use crate::job::{Mode, Shown};
use crate::ui::Tone;
use filekey_core::Error;
use filekey_core::files::Stage;
use filekey_core::files::names::{display_name, display_os_name};
use filekey_core::recovery::{CODE_LEN, EntryState};
use std::path::{Path, PathBuf};
use std::time::Duration;

/// Where a request's key comes from: the passkey, as a rule, a recovery code that's typed in, or the one in a recovery file that
/// the backup key opens.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum KeySource {
    Passkey,
    RecoveryCode,
    BackupKey,
}

/// Why FileKey stopped everything.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum StopReason {
    Stop,
    Sleep,
    Screen,
    Quit,
}

impl StopReason {
    /// The system stopped it, and not the person.
    pub fn is_systems(self) -> bool {
        matches!(self, Self::Sleep | Self::Screen)
    }

    /// Why `what` stopped, for something that isn't a request of files: "The screen locked, so creating a passkey stopped."
    pub fn stopped(self, what: &str) -> String {
        match self {
            Self::Sleep => format!("The computer went to sleep, so {what} stopped."),
            Self::Screen => format!("The screen locked, so {what} stopped."),
            Self::Stop | Self::Quit => format!("{} stopped.", capitalized(what)),
        }
    }
}

/// The person said no: to the passkey prompt, or to one of FileKey's own windows. So they know, and needn't be told.
pub fn is_no(error: &Error) -> bool {
    matches!(error.code, "cancelled" | "declined" | "setup_cancelled")
}

pub fn setup_cancelled() -> Error {
    Error::new("setup_cancelled", "Passkey setup was cancelled")
}

pub fn stopped() -> Error {
    Error::new("cancelled", "Stopped")
}

/// A name as it's shown: no direction-changing or control characters.
pub fn display(path: &Path) -> String {
    path.file_name().map_or_else(|| display_name(&path.to_string_lossy()), display_os_name)
}

/// Up to three names in quotes, then how many more.
pub fn names(paths: &[PathBuf]) -> String {
    let shown: Vec<_> = paths.iter().take(3).map(|path| format!("“{}”", display(path))).collect();
    let shown = shown.join(", ");
    if paths.len() > 3 { format!("{shown} and {} more", paths.len() - 3) } else { shown }
}

fn capitalized(text: &str) -> String {
    let mut letters = text.chars();
    letters.next().map_or_else(String::new, |first| first.to_uppercase().chain(letters).collect())
}

/// `text` ending with a full stop, as a line of the report does.
pub fn sentence(text: &str) -> String {
    if text.is_empty() || text.ends_with(['.', '!', '?', '…']) { text.to_owned() } else { format!("{text}.") }
}

/// A passkey step's error as a sentence of its own: with a capital first letter (the core's start lowercase, since most follow a
/// file's name or "because") and a full stop.
pub fn error_sentence(error: &Error) -> String {
    sentence(&capitalized(&message(error, KeySource::Passkey)))
}

/// Why a passkey step ended without a key. `what` says what didn't happen, and `limit` is how long the prompt had. A reason that's
/// known goes after "because". Anything else follows as a sentence of its own.
pub fn key_failure(error: &Error, what: &str, limit: Duration) -> String {
    match error.code {
        "setup_cancelled" => format!("{what} because passkey setup was cancelled."),
        "cancelled" | "declined" => format!("{what} because the passkey prompt was cancelled."),
        "timeout" => {
            let span = if limit.as_secs() == 60 { "a minute".into() } else { format!("{} seconds", limit.as_secs_f64()) };
            format!("{what} because the passkey prompt closed after {span} with no answer.")
        }
        _ => format!("{what}. {}", error_sentence(error)),
    }
}

/// The progress window's bottom line while a request has its turn at the passkey: what the prompt is for, and how many wait
/// behind it.
pub fn request_line(what: &str, behind: usize) -> String {
    let more = match behind {
        0 => String::new(),
        1 => " Another one is waiting.".into(),
        n => format!(" {n} others are waiting."),
    };
    format!("This passkey prompt is for {what}.{more}")
}

/// The report's lines as the progress window shows them: the first six, then how many more there are.
pub fn report_shown<'a>(mut lines: impl ExactSizeIterator<Item = &'a str>) -> Vec<String> {
    let mut shown: Vec<_> = lines.by_ref().take(6).map(str::to_owned).collect();
    if lines.len() > 0 {
        shown.push(format!("…and {} more. See Logs in the FileKey menu for all of them.", lines.len()));
    }
    shown
}

/// A size as the system's own windows give it: Windows counts 1,024 bytes to a KB, and Linux desktops 1,000.
pub fn size(bytes: u64) -> String {
    size_in(bytes, if cfg!(windows) { 1024.0 } else { 1000.0 })
}

fn size_in(bytes: u64, unit: f64) -> String {
    let mut n = bytes as f64;
    if n < unit {
        return if bytes == 1 { "1 byte".into() } else { format!("{bytes} bytes") };
    }
    let mut units = ["KB", "MB", "GB", "TB", "PB", "EB"].into_iter();
    let mut name = "bytes";
    // A size that would round up to 1000 (or 1024) of a unit is 1 of the next.
    while n >= unit - 0.5
        && let Some(next) = units.next()
    {
        n /= unit;
        name = next;
    }
    let places = match name {
        "KB" => 0,
        "MB" => 1,
        _ => 2,
    };
    format!("{n:.places$} {name}")
}

/// One request's row: the file (and which of its files it is), what's being done to it, and how far that has got, if there's
/// telling. Once the screen has locked it isn't `named`, and says all that without the file's name.
pub fn progress_row(s: &Shown, mode: Mode, named: bool) -> (String, Option<f32>) {
    let mut file = match s.progress.map(|at| at.stage) {
        _ if named => format!("“{}”", s.name),
        Some(Stage::Zipping | Stage::Unpacking) => "a folder".into(),
        _ => "a file".into(),
    };
    if s.count > 1 {
        file += &format!(" ({} of {})", s.index, s.count);
    }
    let verb = if mode == Mode::Lock { "Encrypting" } else { "Decrypting" };
    let Some(at) = s.progress else { return (format!("{verb} {file}…"), None) };
    let part = if at.total == 0 { 1.0 } else { (at.done as f64 / at.total as f64) as f32 };
    let doing = match at.stage {
        // No total yet while the folder is still being looked through.
        Stage::Zipping if at.total == 0 => return (format!("Preparing {file} to encrypt…"), None),
        Stage::Zipping => format!("Preparing {file} to encrypt"),
        // Every byte is through. What's left is making sure that it's on the disk, then giving it its name.
        Stage::Working | Stage::Unpacking if at.done >= at.total => return (format!("Saving {file}…"), Some(1.0)),
        Stage::Working => format!("{verb} {file}"),
        Stage::Unpacking => format!("Unpacking {file}"),
    };
    (format!("{doing}: {} of {}", size(at.done), size(at.total)), Some(part))
}

/// Why `path` was refused before the passkey step, naming it once: the checks' own messages name the item, and anything else gets
/// its name in front.
pub fn refusal(error: &Error, path: &Path) -> String {
    let name = display(path);
    let own = display_name(&error.message);
    if own.contains(&name) { own } else { format!("{name}: {}", message(error, KeySource::Passkey)) }
}

/// Why `error` happened, for a line of the report. The core's messages can hold names and paths, so they're shown as names are.
pub fn message(error: &Error, via: KeySource) -> String {
    match error.code {
        "auth_failed" | "hpke_setup_failed" => match via {
            KeySource::RecoveryCode => "this recovery code is for a different passkey, or the file has been changed".into(),
            KeySource::BackupKey => "the code in your recovery file is for a different passkey, or the file has been changed".into(),
            KeySource::Passkey => "it was encrypted with a different passkey, or it has been changed".into(),
        },
        "wrong_namespace" => "it was encrypted for a different FileKey site".into(),
        code @ ("truncated" | "no_chunks" | "incomplete_chunk" | "size_mismatch" | "size_overrun" | "empty_final_mismatch") => {
            format!("the file is incomplete or damaged ({code})")
        }
        code if DAMAGED.contains(&code) => "it's damaged, or needs a newer version of FileKey".into(),
        code if error.message.is_empty() => code.into(),
        _ => display_name(&error.message),
    }
}

/// What reading a locked file's header and metadata can refuse once its first bytes passed: a damaged file, or a format that this
/// version doesn't know.
const DAMAGED: [&str; 32] = [
    "bad_magic",
    "header_length",
    "format_version",
    "suite_id",
    "flags_nonzero",
    "reserved_nonzero",
    "rpid_length",
    "pk_length",
    "pk_prefix",
    "pk_invalid",
    "self_salt_length",
    "aad_length",
    "metadata_ct_bounds",
    "metadata_too_large",
    "metadata_version",
    "metadata_trailing",
    "filename_length",
    "filename_control",
    "filename_separator",
    "filename_space",
    "filename_utf8",
    "filename_dotdot",
    "mime_length",
    "mime_utf8",
    "extras_count",
    "extras_key_length",
    "extras_key_utf8",
    "extras_value_length",
    "extras_duplicate",
    "size_too_large",
    "created_too_large",
    "empty_nonfinal_chunk",
];

/// What the icon by the clock is called, for the pointer and for screen readers.
pub fn icon_label(waiting: bool, busy: bool) -> &'static str {
    match (waiting, busy) {
        (true, _) => "FileKey, waiting for your passkey",
        (false, true) => "FileKey, working",
        (false, false) => "FileKey",
    }
}

/// How many requests a stop stopped, by what they were doing.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct Stopped {
    pub in_progress: usize,
    pub waiting: usize,
    pub waiting_for_code: usize,
}

impl Stopped {
    /// What a stop stopped, as its line in the Logs window (and, for sleep and a screen lock, the report): "The screen locked, so
    /// FileKey stopped 1 job in progress and 2 waiting for your passkey." The first count says what it counts, and the ones after
    /// it share that noun. `None` when there was nothing.
    pub fn line(self, reason: StopReason) -> Option<String> {
        let mut what: Vec<String> = Vec::new();
        for (n, state) in [
            (self.in_progress, "in progress"),
            (self.waiting, "waiting for your passkey"),
            (self.waiting_for_code, "waiting for a recovery code"),
        ] {
            if n > 0 {
                let noun = if !what.is_empty() {
                    ""
                } else if n == 1 {
                    "job "
                } else {
                    "jobs "
                };
                what.push(format!("{n} {noun}{state}"));
            }
        }
        let last = what.pop()?;
        let all = if what.is_empty() { last } else { format!("{} and {last}", what.join(", ")) };
        let start = match reason {
            StopReason::Sleep => "The computer went to sleep, so FileKey stopped",
            StopReason::Screen => "The screen locked, so FileKey stopped",
            StopReason::Stop | StopReason::Quit => "Stopped",
        };
        Some(format!("{start} {all}."))
    }
}

/// The line under the box that a recovery code is typed into: how the code stands.
#[derive(Clone, Debug, PartialEq)]
pub struct Status {
    pub text: String,
    pub tone: Tone,
}

impl Status {
    fn plain(text: impl Into<String>) -> Self {
        Self { text: text.into(), tone: Tone::Plain }
    }

    fn bad(text: impl Into<String>) -> Self {
        Self { text: text.into(), tone: Tone::Bad }
    }
}

/// How a recovery code stands as it's typed.
pub fn entry_status(state: EntryState) -> Status {
    match state {
        EntryState::Empty | EntryState::Valid => Status::plain(""),
        EntryState::Words(n) => Status::plain(format!("{n} of 24 words.")),
        EntryState::UnknownWord(k) => Status::bad(format!("Word {k} isn't a recovery code word. Check its spelling.")),
        EntryState::TooMany(n) => Status::bad(format!("That's {n} words. A recovery code has 24.")),
        EntryState::Checksum => Status::bad("These 24 words don't match a recovery code. Check each word and the order."),
        EntryState::ChecksumTyping => {
            Status::plain("These 24 words don't match a recovery code yet. If you're still typing the last one, keep going.")
        }
        EntryState::CodeLength(n) => Status::plain(format!("{n} of {CODE_LEN} characters.")),
        EntryState::CodeInvalid => Status::bad("This code doesn't check out. A character may be mistyped."),
        EntryState::WrongSite => Status::bad("This recovery code isn't for filekey.app."),
        EntryState::NewerVersion => Status::bad("This code needs a newer FileKey. Update FileKey and try again."),
    }
}

/// A whole recovery code is being tried on `count` files. It's for the passkey with this code.
pub fn trying(code: &str, count: usize) -> Status {
    let files = if count == 1 { "the file".into() } else { format!("the {count} files") };
    Status::plain(format!("Recovery code for passkey code {code}. Checking it against {files}…"))
}

/// What trying a recovery code on some files found.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct Trial {
    pub count: usize,
    pub opens: usize,
    /// They couldn't be read, which says nothing about the code.
    pub unread: usize,
}

impl Trial {
    pub fn status(self, code: &str) -> Status {
        let Self { count, opens, unread } = self;
        let one = count == 1;
        if opens > 0 {
            let what = match opens {
                _ if one => "It opens this file.".into(),
                n if n == count => format!("It opens all {count} files."),
                n => format!("It opens {n} of the {count} files."),
            };
            return Status { text: format!("Recovery code for passkey code {code}. {what}"), tone: Tone::Good };
        }
        Status::bad(match (unread == count, one) {
            (true, true) => "This file couldn't be checked. It may have been moved, or be damaged.".into(),
            (true, false) => "These files couldn't be checked. They may have been moved, or be damaged.".into(),
            (false, _) => {
                let (these, they) = if one { ("this file", "It") } else { ("any of these files", "They") };
                format!(
                    "This is the recovery code for passkey code {code}, but it doesn't open {these}. {they} may have been encrypted with a \
                     different passkey."
                )
            }
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use filekey_core::files::Progress;

    fn paths(names: &[&str]) -> Vec<PathBuf> {
        names.iter().map(|name| Path::new("folder").join(name)).collect()
    }

    #[test]
    fn a_request_names_up_to_three_files() {
        let five = paths(&["a.txt", "b.txt", "c.txt", "d.txt", "e.txt"]);
        assert_eq!(names(&five[..1]), "“a.txt”");
        assert_eq!(names(&five[..3]), "“a.txt”, “b.txt”, “c.txt”");
        assert_eq!(names(&five), "“a.txt”, “b.txt”, “c.txt” and 2 more");
        assert_eq!(names(&paths(&["x\u{202E}fdp.exe"])), "“xfdp.exe”");
    }

    #[test]
    fn a_reason_is_in_plain_words() {
        let why = |code, message: &str, via| super::message(&Error::new(code, message), via);
        let passkey = KeySource::Passkey;
        assert_eq!(why("auth_failed", "", passkey), "it was encrypted with a different passkey, or it has been changed");
        assert_eq!(why("hpke_setup_failed", "", passkey), why("auth_failed", "", passkey));
        let code = "this recovery code is for a different passkey, or the file has been changed";
        assert_eq!(why("auth_failed", "", KeySource::RecoveryCode), code);
        let backup = "the code in your recovery file is for a different passkey, or the file has been changed";
        assert_eq!(why("auth_failed", "", KeySource::BackupKey), backup);
        assert_eq!(why("wrong_namespace", "x", passkey), "it was encrypted for a different FileKey site");
        for code in ["truncated", "no_chunks", "incomplete_chunk", "size_mismatch", "size_overrun", "empty_final_mismatch"] {
            assert_eq!(why(code, "the format's own words", passkey), format!("the file is incomplete or damaged ({code})"));
        }
        for code in DAMAGED {
            assert_eq!(why(code, "the format's own words", passkey), "it's damaged, or needs a newer version of FileKey");
        }
        assert_eq!(why("open_failed", "can't open “a\u{202E}b”\n", passkey), "can't open “ab”");
        assert_eq!(why("odd_code", "", passkey), "odd_code");
    }

    #[test]
    fn a_refused_file_is_named_once() {
        let file = Path::new("folder/Report.pdf.filekey");
        let named = Error::new("already_locked", "Report.pdf.filekey is already encrypted");
        assert_eq!(refusal(&named, file), "Report.pdf.filekey is already encrypted");
        let unnamed = Error::new("wrong_namespace", "x");
        assert_eq!(refusal(&unnamed, file), "Report.pdf.filekey: it was encrypted for a different FileKey site");
        for (text, ended) in [("Locked “a”", "Locked “a”."), ("Done.", "Done."), ("Really?", "Really?"), ("", "")] {
            assert_eq!(sentence(text), ended);
        }
    }

    #[test]
    fn a_row_says_how_far_a_file_has_got() {
        let row = |progress: Option<(Stage, u64, u64)>, mode, name: &str, index, count| {
            let progress = progress.map(|(stage, done, total)| Progress { stage, done, total });
            progress_row(&Shown { name: name.into(), index, count, progress }, mode, true)
        };
        let video = |progress, mode| row(progress, mode, "Video.mov", 1, 1);
        let (text, part) = row(Some((Stage::Working, 1_200_000_000, 4_000_000_000)), Mode::Lock, "Video.mov", 2, 3);
        let of = if cfg!(windows) { "1.12 GB of 3.73 GB" } else { "1.20 GB of 4.00 GB" };
        assert_eq!((text, part), (format!("Encrypting “Video.mov” (2 of 3): {of}"), Some(0.3)));
        assert_eq!(video(Some((Stage::Working, 5, 10)), Mode::Unlock), ("Decrypting “Video.mov”: 5 bytes of 10 bytes".into(), Some(0.5)));
        assert_eq!(video(None, Mode::Lock), ("Encrypting “Video.mov”…".into(), None));
        let photos = |done, total| row(Some((Stage::Zipping, done, total)), Mode::Lock, "Photos", 1, 1);
        assert_eq!(photos(0, 0), ("Preparing “Photos” to encrypt…".into(), None));
        assert_eq!(photos(50, 100), ("Preparing “Photos” to encrypt: 50 bytes of 100 bytes".into(), Some(0.5)));
        assert_eq!(video(Some((Stage::Working, 10, 10)), Mode::Lock), ("Saving “Video.mov”…".into(), Some(1.0)));
        assert_eq!(video(Some((Stage::Working, 0, 0)), Mode::Lock), ("Saving “Video.mov”…".into(), Some(1.0)));
        assert_eq!(video(Some((Stage::Unpacking, 7, 7)), Mode::Unlock), ("Saving “Video.mov”…".into(), Some(1.0)));
        assert!(video(Some((Stage::Unpacking, 1, 4)), Mode::Unlock).0.starts_with("Unpacking “Video.mov”: "));
    }

    #[test]
    fn a_row_names_nothing_once_the_screen_has_locked() {
        let row = |progress: Option<(Stage, u64, u64)>, mode, count| {
            let progress = progress.map(|(stage, done, total)| Progress { stage, done, total });
            progress_row(&Shown { name: "Video.mov".into(), index: 1, count, progress }, mode, false)
        };
        for (progress, mode, count, text) in [
            (None, Mode::Unlock, 1, "Decrypting a file…"),
            (Some((Stage::Working, 5, 10)), Mode::Lock, 3, "Encrypting a file (1 of 3): 5 bytes of 10 bytes"),
            (Some((Stage::Working, 10, 10)), Mode::Lock, 1, "Saving a file…"),
            (Some((Stage::Zipping, 0, 0)), Mode::Lock, 1, "Preparing a folder to encrypt…"),
            (Some((Stage::Unpacking, 1, 4)), Mode::Unlock, 1, "Unpacking a folder: 1 byte of 4 bytes"),
        ] {
            assert_eq!(row(progress, mode, count).0, text);
        }
    }

    #[test]
    fn sizes_are_short() {
        for (bytes, shown) in [
            (0, "0 bytes"),
            (1, "1 byte"),
            (999, "999 bytes"),
            (1000, "1 KB"),
            (999_499, "999 KB"),
            (999_600, "1.0 MB"),
            (1_200_000, "1.2 MB"),
            (3_450_000_000, "3.45 GB"),
            (u64::MAX, "18.45 EB"),
        ] {
            assert_eq!(size_in(bytes, 1000.0), shown);
        }
        assert_eq!((size_in(1023, 1024.0), size_in(1536 * 1024, 1024.0)), ("1023 bytes".into(), "1.5 MB".into()));
    }

    #[test]
    fn a_passkey_step_says_why_it_failed() {
        let failure =
            |code, message: &str, limit| key_failure(&Error::new(code, message), "Didn't encrypt “a.txt”", Duration::from_secs_f64(limit));
        for (code, message, expected) in [
            ("declined", "Cancelled", "Didn't encrypt “a.txt” because the passkey prompt was cancelled."),
            ("cancelled", "Stopped", "Didn't encrypt “a.txt” because the passkey prompt was cancelled."),
            ("timeout", "No answer in time", "Didn't encrypt “a.txt” because the passkey prompt closed after a minute with no answer."),
            ("setup_cancelled", "", "Didn't encrypt “a.txt” because passkey setup was cancelled."),
            ("no_prf", "this passkey doesn't work", "Didn't encrypt “a.txt”. This passkey doesn't work."),
        ] {
            assert_eq!(failure(code, message, 60.0), expected);
        }
        let short = "Didn't encrypt “a.txt” because the passkey prompt closed after 2.5 seconds with no answer.";
        assert_eq!(failure("timeout", "", 2.5), short);
    }

    #[test]
    fn a_stop_says_what_it_stopped() {
        let line = |reason, in_progress, waiting, waiting_for_code| Stopped { in_progress, waiting, waiting_for_code }.line(reason);
        assert_eq!(line(StopReason::Stop, 1, 0, 0).unwrap(), "Stopped 1 job in progress.");
        assert_eq!(line(StopReason::Quit, 0, 0, 1).unwrap(), "Stopped 1 job waiting for a recovery code.");
        let screen = "The screen locked, so FileKey stopped 1 job in progress and 2 waiting for your passkey.";
        assert_eq!(line(StopReason::Screen, 1, 2, 0).unwrap(), screen);
        let sleep = "The computer went to sleep, so FileKey stopped 1 job waiting for your passkey.";
        assert_eq!(line(StopReason::Sleep, 0, 1, 0).unwrap(), sleep);
        let three = "Stopped 2 jobs in progress, 1 waiting for your passkey and 1 waiting for a recovery code.";
        assert_eq!(line(StopReason::Stop, 2, 1, 1).unwrap(), three);
        assert_eq!(line(StopReason::Stop, 0, 0, 0), None);
        assert_eq!(StopReason::Screen.stopped("creating a passkey"), "The screen locked, so creating a passkey stopped.");
        assert_eq!(StopReason::Stop.stopped("creating a passkey"), "Creating a passkey stopped.");
    }

    #[test]
    fn the_prompt_says_what_its_for_and_who_waits() {
        for (behind, end) in [(0, ""), (1, " Another one is waiting."), (3, " 3 others are waiting.")] {
            assert_eq!(request_line("encrypting “a.txt”", behind), format!("This passkey prompt is for encrypting “a.txt”.{end}"));
        }
    }

    #[test]
    fn a_long_report_is_cut_short() {
        let lines: Vec<_> = (1..=9).map(|n| format!("Line {n}.")).collect();
        let shown = |count| report_shown(lines[..count].iter().map(String::as_str));
        assert_eq!(shown(6), lines[..6]);
        let shown = shown(9);
        assert_eq!((shown.len(), &shown[..6]), (7, &lines[..6]));
        assert_eq!(shown[6], "…and 3 more. See Logs in the FileKey menu for all of them.");
    }

    #[test]
    fn a_recovery_code_says_how_it_stands() {
        let says = |state, text: &str, tone| assert_eq!(entry_status(state), Status { text: text.into(), tone });
        says(EntryState::Empty, "", Tone::Plain);
        says(EntryState::Words(3), "3 of 24 words.", Tone::Plain);
        says(EntryState::UnknownWord(2), "Word 2 isn't a recovery code word. Check its spelling.", Tone::Bad);
        says(EntryState::TooMany(25), "That's 25 words. A recovery code has 24.", Tone::Bad);
        says(EntryState::Checksum, "These 24 words don't match a recovery code. Check each word and the order.", Tone::Bad);
        says(EntryState::CodeLength(30), "30 of 74 characters.", Tone::Plain);
        says(EntryState::CodeInvalid, "This code doesn't check out. A character may be mistyped.", Tone::Bad);
        says(EntryState::WrongSite, "This recovery code isn't for filekey.app.", Tone::Bad);
        says(EntryState::NewerVersion, "This code needs a newer FileKey. Update FileKey and try again.", Tone::Bad);
        assert_eq!(entry_status(EntryState::ChecksumTyping).tone, Tone::Plain);
    }

    #[test]
    fn a_whole_code_says_what_it_opens() {
        assert_eq!(trying("B29F 9A14", 1).text, "Recovery code for passkey code B29F 9A14. Checking it against the file…");
        assert_eq!(trying("B29F 9A14", 3).text, "Recovery code for passkey code B29F 9A14. Checking it against the 3 files…");
        let says = |count, opens, unread| Trial { count, opens, unread }.status("B29F 9A14");
        let good = |what: &str| Status { text: format!("Recovery code for passkey code B29F 9A14. {what}"), tone: Tone::Good };
        assert_eq!(says(1, 1, 0), good("It opens this file."));
        assert_eq!(says(3, 3, 0), good("It opens all 3 files."));
        assert_eq!(says(3, 1, 2), good("It opens 1 of the 3 files."));
        assert_eq!(says(1, 0, 1), Status::bad("This file couldn't be checked. It may have been moved, or be damaged."));
        assert_eq!(says(2, 0, 2), Status::bad("These files couldn't be checked. They may have been moved, or be damaged."));
        let other = "This is the recovery code for passkey code B29F 9A14, but it doesn't open";
        assert_eq!(says(1, 0, 0), Status::bad(format!("{other} this file. It may have been encrypted with a different passkey.")));
        assert_eq!(
            says(2, 0, 1),
            Status::bad(format!("{other} any of these files. They may have been encrypted with a different passkey."))
        );
    }
}
