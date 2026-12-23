//! The names FileKey shows, stores and gives.

use std::ffi::OsStr;
use unicode_normalization::UnicodeNormalization;

/// What a disk takes as a name.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct NameRules {
    /// Windows' rules: no `< > : " | ? *`, no device names such as NUL, no space or dot at the end. They hold on
    /// Windows, and on the disks Linux shares with it (FAT, exFAT, NTFS, Windows shares).
    pub windows: bool,
    /// How long a name may be.
    pub longest: usize,
    /// It's counted in UTF-16 units, as Windows does, and not in bytes.
    pub in_utf16: bool,
}

impl NameRules {
    pub const UNIX: Self = Self { windows: false, longest: 255, in_utf16: false };
    pub const WINDOWS: Self = Self { windows: true, longest: 255, in_utf16: true };

    fn length(self, name: &str) -> usize {
        if self.in_utf16 { name.encode_utf16().count() } else { name.len() }
    }

    /// Whether a disk with these rules can hold `name` just as it is.
    pub fn allow(self, name: &str) -> bool {
        self.length(name) <= self.longest && !(self.windows && breaks_windows_rules(name))
    }
}

/// Direction controls and marks: they can make a name read as something it isn't (an .exe as a .pdf).
pub fn is_bidi_control(c: char) -> bool {
    matches!(c, '\u{202A}'..='\u{202E}' | '\u{2066}'..='\u{2069}' | '\u{061C}' | '\u{200E}' | '\u{200F}')
}

fn is_control(c: char) -> bool {
    c <= '\u{1f}' || c == '\u{7f}'
}

/// A name safe to show: without direction controls or other control characters, which could make a message read as
/// something it isn't.
pub fn display_name(name: &str) -> String {
    name.chars().filter(|c| !is_bidi_control(*c) && !is_control(*c)).collect()
}

/// The same for a name as the system has it. What isn't text in it shows as �.
pub fn display_os_name(name: &OsStr) -> String {
    display_name(&name.to_string_lossy())
}

/// The name to store in a locked file. It passes the format's rule (SPEC 5.4.1 rule 2: no controls or separators, no
/// space at either end, not . or ..), and is composed, as most systems expect it.
pub fn metadata_safe_name(name: &str) -> String {
    let mapped: String = name.nfc().map(|c| if is_control(c) || c == '/' || c == '\\' { '_' } else { c }).collect();
    match mapped.trim_matches(' ') {
        "" | "." | ".." => "file".to_owned(),
        kept => kept.to_owned(),
    }
}

/// The name to unlock a file under. What's stored may come from anyone, so it's cleaned as filekey.app cleans it: no
/// direction controls, separators or control characters, nothing at the ends, never hidden by a dot at its start, and
/// short enough to leave room for a number. On a disk with Windows' rules it follows those too.
pub fn output_name(name: &str, rules: NameRules) -> String {
    let mut s: String = name
        .chars()
        .filter(|c| !is_bidi_control(*c) && !is_control(*c))
        .map(|c| if c == '/' || c == '\\' || rules.windows && is_windows_reserved(c) { '_' } else { c })
        .collect();
    s = s.trim_matches(char::is_whitespace).to_owned();
    if s.starts_with('.') {
        s = format!("_{}", s.trim_start_matches('.'));
    }
    let trim = |s: String| if rules.windows { s.trim_end_matches(ends_badly).to_owned() } else { s };
    s = trim(s);
    if s.is_empty() || s == "_" {
        s = "filekey-output".to_owned();
    }
    // Cutting a name short can leave a space or a dot at its end again, or a device's name: "CON" and 240 spaces before an "x".
    s = trim(fitting(&s, rules.longest.saturating_sub(25), rules));
    if rules.windows && is_windows_device(&s) {
        s.insert(0, '_');
    }
    s
}

/// A locked file's name: "a.pdf.filekey", then "a (2).pdf.filekey". It shows in folders, so it has no direction
/// controls. One too long for the disk is shortened, and the whole name is kept inside.
pub fn locked_name(stored: &str, n: u32, rules: NameRules) -> String {
    const SUFFIX: &str = ".filekey";
    let mut shown: String = stored.chars().filter(|c| !is_bidi_control(*c)).collect();
    if shown.is_empty() {
        shown = "file".to_owned();
    }
    let full = numbered(&shown, n);
    let length = rules.length(&full) + SUFFIX.len();
    if length <= rules.longest {
        return full + SUFFIX;
    }
    let number = rules.length(&full) - rules.length(&shown);
    let room = rules.longest.saturating_sub(SUFFIX.len() + number);
    numbered(&fitting(&shown, room, rules), n) + SUFFIX
}

/// `name`, then "name (2)", "name (3)" and so on, the number before the extension.
pub fn numbered(name: &str, n: u32) -> String {
    if n <= 1 {
        return name.to_owned();
    }
    match split_extension(name) {
        Some((stem, ext)) => format!("{stem} ({n}).{ext}"),
        None => format!("{name} ({n})"),
    }
}

/// `name` cut to at most `longest`, from the end of what's before its extension. An extension too long to be one isn't
/// kept.
pub fn fitting(name: &str, longest: usize, rules: NameRules) -> String {
    if rules.length(name) <= longest {
        return name.to_owned();
    }
    let (stem, tail) = match split_extension(name) {
        Some((stem, ext)) if ext.len() <= 16 => (stem, format!(".{ext}")),
        _ => (name, String::new()),
    };
    let room = longest.saturating_sub(rules.length(&tail));
    let mut kept = String::new();
    let mut length = 0;
    for piece in clusters(stem) {
        length += rules.length(piece);
        if length > room {
            break;
        }
        kept.push_str(piece);
    }
    if kept.is_empty() { format!("file{tail}") } else { kept + &tail }
}

/// `text` in pieces that shouldn't be cut in two: a character with the marks that belong to it.
fn clusters(text: &str) -> impl Iterator<Item = &str> {
    let mut rest = text;
    std::iter::from_fn(move || {
        let mut chars = rest.char_indices();
        let (_, mut last) = chars.next()?;
        let mut end = rest.len();
        for (at, c) in chars {
            let joined = unicode_normalization::char::is_combining_mark(c)
                || matches!(c, '\u{200D}' | '\u{FE00}'..='\u{FE0F}' | '\u{1F3FB}'..='\u{1F3FF}')
                || last == '\u{200D}';
            if !joined {
                end = at;
                break;
            }
            last = c;
        }
        let (piece, more) = rest.split_at(end);
        rest = more;
        Some(piece)
    })
}

/// What's before a name's last dot and what's after it, when that's an extension: something on both sides, and no space
/// in it ("Dr. Smith" has none).
pub fn split_extension(name: &str) -> Option<(&str, &str)> {
    let (stem, ext) = name.rsplit_once('.')?;
    let is_one = !stem.is_empty() && !ext.is_empty() && !ext.contains(char::is_whitespace) && !stem.chars().all(|c| c == '.');
    is_one.then_some((stem, ext))
}

/// Characters no name on Windows may have. The backslash is one too, and is seen to where separators are.
fn is_windows_reserved(c: char) -> bool {
    matches!(c, '<' | '>' | ':' | '"' | '|' | '?' | '*')
}

fn ends_badly(c: char) -> bool {
    c == ' ' || c == '.'
}

/// Whether Windows takes a name for a device: CON, NUL, COM1 and so on, with any extension.
fn is_windows_device(name: &str) -> bool {
    let stem = name.split('.').next().unwrap_or(name).trim_end_matches(' ').to_ascii_uppercase();
    if matches!(stem.as_str(), "CON" | "PRN" | "AUX" | "NUL" | "CONIN$" | "CONOUT$") {
        return true;
    }
    let Some(port) = stem.strip_prefix("COM").or_else(|| stem.strip_prefix("LPT")) else { return false };
    let mut digits = port.chars();
    matches!((digits.next(), digits.next()), (Some('1'..='9' | '¹' | '²' | '³'), None))
}

fn breaks_windows_rules(name: &str) -> bool {
    name.chars().any(|c| is_windows_reserved(c) || c == '\\' || c <= '\u{1f}') || name.ends_with(ends_badly) || is_windows_device(name)
}

#[cfg(test)]
mod tests {
    use super::*;

    const UNIX: NameRules = NameRules::UNIX;
    const WINDOWS: NameRules = NameRules::WINDOWS;

    #[test]
    fn shown_names_lose_what_could_disguise_them() {
        assert_eq!(display_name("photo\u{202E}fdp.exe"), "photofdp.exe");
        assert_eq!(
            display_name("a\u{202A}b\u{202B}c\u{202C}d\u{202D}e\u{2066}f\u{2067}g\u{2068}h\u{2069}i\u{200E}j\u{200F}k\u{061C}l"),
            "abcdefghijkl"
        );
        assert_eq!(display_name("a\tb\nc\u{7F}d"), "abcd");
        assert_eq!(display_name("Résumé 文件 🎉 final.pdf"), "Résumé 文件 🎉 final.pdf");
    }

    #[test]
    fn stored_names_pass_the_formats_rule() {
        assert_eq!(metadata_safe_name("Cafe\u{0301}.txt"), "Caf\u{00E9}.txt");
        assert_eq!(metadata_safe_name("a/b\\c\td.txt"), "a_b_c_d.txt");
        assert_eq!(metadata_safe_name("  x.txt  "), "x.txt");
        for nothing in ["", ".", "..", "   "] {
            assert_eq!(metadata_safe_name(nothing), "file");
        }
        // The rule goes by bytes, so a space with an accent on it is a space all the same.
        assert_eq!(metadata_safe_name(" \u{0301}x.txt"), "\u{0301}x.txt");
        assert_eq!(metadata_safe_name("  \u{FE0F}x.txt "), "\u{FE0F}x.txt");
    }

    #[test]
    fn unlocked_names_are_cleaned() {
        let out = |name: &str| output_name(name, UNIX);
        assert_eq!(out(".zshrc"), "_zshrc");
        assert_eq!(out("...hidden.txt"), "_hidden.txt");
        assert_eq!(out("../../etc/passwd"), "__.._etc_passwd");
        assert_eq!(out("a\\b.txt"), "a_b.txt");
        assert_eq!(out("  report\u{202E}.txt \n"), "report.txt");
        for nothing in ["", ".", "..", "\u{202E}"] {
            assert_eq!(out(nothing), "filekey-output");
        }
        assert_eq!(out("a/\u{0301}b.txt"), "a_\u{0301}b.txt");
        assert_eq!(out(".\u{0301}zshrc"), "_\u{0301}zshrc");
        assert_eq!(out("a\u{200F}b\u{061C}c\u{200E}.txt"), "abc.txt");
    }

    #[test]
    fn unlocked_names_follow_windows_rules_where_they_hold() {
        let out = |name: &str| output_name(name, WINDOWS);
        assert_eq!(out("what? 12:30 <a|b> \"c\"*.txt"), "what_ 12_30 _a_b_ _c__.txt");
        assert_eq!(out("notes. . "), "notes");
        assert_eq!(out("NUL"), "_NUL");
        assert_eq!(out("con.txt"), "_con.txt");
        assert_eq!(out("Com1.tar.gz"), "_Com1.tar.gz");
        assert_eq!(out("lpt9 .txt"), "_lpt9 .txt");
        assert_eq!(out("COM¹"), "_COM¹");
        for fine in ["COM0.txt", "COM10", "console.txt", "nullify", "a.nul", "résumé.pdf"] {
            assert_eq!(out(fine), fine);
        }
        assert_eq!(out("..."), "filekey-output");
        assert_eq!(output_name("what?.txt", UNIX), "what?.txt");
    }

    #[test]
    fn windows_rules_say_what_a_disk_can_hold() {
        for bad in ["a:b", "a?", "a*", "a\"", "a<", "a>", "a|", "a\\b", "a ", "a.", "nul", "NUL.txt", "aux.h", "a\u{1}"] {
            assert!(!WINDOWS.allow(bad), "{bad}");
        }
        for good in [".gitignore", "a.b", " a", "é", "a'b", "COM", "desktop.ini"] {
            assert!(WINDOWS.allow(good), "{good}");
        }
        assert!(UNIX.allow("a:b?") && UNIX.allow("nul"));
        assert!(WINDOWS.allow(&"é".repeat(255)) && !WINDOWS.allow(&"é".repeat(256)));
        assert!(!UNIX.allow(&"é".repeat(128)));
    }

    #[test]
    fn long_names_are_shortened_and_keep_their_extension() {
        let long = output_name(&format!("{}.pdf", "a".repeat(300)), UNIX);
        assert!(long.len() == 230 && long.ends_with(".pdf") && long.starts_with("aaaa"));
        let wide = output_name(&format!("{}.txt", "é".repeat(200)), UNIX);
        assert!(wide.len() <= 230 && wide.trim_end_matches(".txt").chars().all(|c| c == 'é'));
        let emoji = output_name(&format!("{}.txt", "📄".repeat(80)), UNIX);
        assert!(emoji.len() <= 230 && emoji.trim_end_matches(".txt").chars().all(|c| c == '📄'));
        // Not inside what looks like one character: é as two, or a family of three.
        let marks = fitting(&format!("{}.txt", "e\u{0301}".repeat(100)), 100, UNIX);
        assert!(marks.ends_with("\u{0301}.txt"));
        let family = "👩\u{200D}👩\u{200D}👧";
        assert_eq!(fitting(&family.repeat(3), family.len() + 5, UNIX), family);
        assert_eq!(fitting(&format!("{}.{}", "a".repeat(50), "x".repeat(20)), 30, UNIX).len(), 30);
        // A cut that lands on a space or a dot.
        let cut = output_name(&format!("{} {}", "a".repeat(229), "b".repeat(100)), WINDOWS);
        assert_eq!(cut, "a".repeat(229));
        // One that leaves a device's name.
        assert_eq!(output_name(&format!("CON{}x", " ".repeat(240)), WINDOWS), "_CON");
    }

    #[test]
    fn locked_names_are_numbered_before_the_extension() {
        assert_eq!(locked_name("Taxes 2025.pdf", 1, UNIX), "Taxes 2025.pdf.filekey");
        assert_eq!(locked_name("Taxes 2025.pdf", 2, UNIX), "Taxes 2025 (2).pdf.filekey");
        assert_eq!(locked_name("README", 3, UNIX), "README (3).filekey");
        assert_eq!(locked_name("x\u{202E}fdp.exe", 1, UNIX), "xfdp.exe.filekey");
        assert_eq!(locked_name("\u{202E}", 1, UNIX), "file.filekey");
        assert_eq!(numbered("Notes", 4), "Notes (4)");
        assert_eq!(numbered("Dr. Smith", 2), "Dr. Smith (2)");
        assert_eq!(numbered(".profile", 2), ".profile (2)");
        assert_eq!(numbered("a.tar.gz", 2), "a.tar (2).gz");
    }

    #[test]
    fn locked_names_always_fit() {
        for rules in [UNIX, WINDOWS] {
            for n in [1, 2, 10, 999] {
                for base in ["b".repeat(255), format!("{}.jpeg", "c".repeat(250)), format!("{}.x", "é".repeat(253))] {
                    let name = locked_name(&base, n, rules);
                    assert!(rules.allow(&name) && name.ends_with(".filekey"), "{name}");
                    assert!(n == 1 || name.contains(&format!(" ({n})")), "{name}");
                }
            }
            assert!(locked_name(&format!("{}.jpeg", "c".repeat(250)), 2, rules).ends_with(" (2).jpeg.filekey"));
        }
    }
}
