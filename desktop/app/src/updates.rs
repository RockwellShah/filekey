//! Check for Updates: only when the person chooses it, never on its own. One request for a small file on filekey.app, sent with
//! nothing but a plain user agent, which says what the newest FileKey is.

use crate::tasks;
use serde_json::Value;
use std::sync::Arc;
use std::time::{Duration, Instant};
use ureq::http::{Uri, header::LOCATION};
use ureq::tls::{RootCerts, TlsConfig};

/// The system that this FileKey is for, as people call it.
pub const SYSTEM: &str = if cfg!(windows) { "Windows" } else { "Linux" };
/// This copy's version, which people see, and its build (yyyymmdd.hhmm), which only goes up.
pub const VERSION: &str = env!("FILEKEY_VERSION");
pub const BUILD: &str = env!("FILEKEY_BUILD");

/// Where the newest version is listed, as `{"version": "1.1", "build": "20270115.0900", "url": "https://filekey.app/windows/",
/// "whatsNew": [{"version": "1.1", "changes": ["…"]}]}`. The page is taken only when it's on filekey.app.
pub const LIST: &str = if cfg!(windows) { "https://filekey.app/windows/latest.json" } else { "https://filekey.app/linux/latest.json" };
pub const PAGE: &str = if cfg!(windows) { "https://filekey.app/windows/" } else { "https://filekey.app/linux/" };

const MOST_BYTES: u64 = 64 * 1024;
const WAIT: Duration = Duration::from_secs(15);
/// The most lines that a window lists. The page has them all.
const MOST_CHANGES: usize = 8;

pub fn version_line() -> String {
    format!("FileKey for {SYSTEM} {VERSION} (build {BUILD})")
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Latest {
    pub version: String,
    pub build: String,
    pub page: String,
    pub whats_new: Vec<WhatsNew>,
}

/// What's new in one version.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct WhatsNew {
    pub version: String,
    pub changes: Vec<String>,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Found {
    /// This copy is the newest, or newer than what filekey.app lists.
    Current,
    Newer(Latest),
    Failed(Failure),
}

/// Why there's no answer to go by.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Failure {
    /// filekey.app has no list for this system.
    NotListed,
    Unreadable,
    Unreachable,
    Http(u16),
}

impl Failure {
    pub fn sentence(self) -> String {
        match self {
            Self::NotListed => format!("filekey.app doesn't list a version of FileKey for {SYSTEM} yet."),
            Self::Unreadable => "The version information on filekey.app couldn't be read.".into(),
            Self::Unreachable => "Couldn't reach filekey.app. Check your internet connection and try again.".into(),
            Self::Http(status) => format!("filekey.app answered with an error ({status}). Try again later."),
        }
    }
}

/// Ask filekey.app for the newest version, while everything else goes on.
pub async fn find() -> Found {
    tasks::background(|| Ok(check())).await.unwrap_or(Found::Failed(Failure::Unreachable))
}

/// Ask filekey.app for the newest version. It blocks for 15 seconds at most.
pub fn check() -> Found {
    fetch(LIST, WAIT).map_or_else(Found::Failed, |file| judge(&file, BUILD))
}

/// Read the file at `address`, going only where filekey.app sends it on its own site.
fn fetch(address: &str, wait: Duration) -> Result<Vec<u8>, Failure> {
    let ends = Instant::now() + wait;
    #[expect(deprecated, reason = "it has no post-quantum key exchange, and a file that anyone can read needs none")]
    let crypto = Arc::new(rustls::crypto::ring::default_provider());
    // The certificates that this computer trusts, as its browsers do.
    let tls = TlsConfig::builder().root_certs(RootCerts::PlatformVerifier).unversioned_rustls_crypto_provider(crypto).build();
    let mut address: Uri = address.parse().map_err(|_| Failure::Unreadable)?;
    for _ in 0..5 {
        let left = ends.checked_duration_since(Instant::now()).ok_or(Failure::Unreachable)?;
        let agent = ureq::Agent::config_builder()
            .timeout_global(Some(left))
            .max_redirects(0)
            .http_status_as_error(false)
            .user_agent("FileKey")
            .tls_config(tls.clone())
            .build()
            .new_agent();
        let mut answer = agent.get(&address).call().map_err(|_| Failure::Unreachable)?;
        match answer.status().as_u16() {
            200 => {
                let body = answer.body_mut().with_config().limit(MOST_BYTES).read_to_vec();
                return body
                    .map_err(|e| if matches!(e, ureq::Error::BodyExceedsLimit(_)) { Failure::Unreadable } else { Failure::Unreachable });
            }
            404 => return Err(Failure::NotListed),
            301 | 302 | 303 | 307 | 308 => {
                let to = answer.headers().get(LOCATION).and_then(|to| to.to_str().ok()).unwrap_or_default();
                let to = if to.starts_with('/') { format!("https://{}{to}", address.host().unwrap_or_default()) } else { to.to_owned() };
                address = to.parse().ok().filter(|_| is_filekey_page(&to)).ok_or(Failure::Unreachable)?;
            }
            status => return Err(Failure::Http(status)),
        }
    }
    Err(Failure::Unreachable)
}

/// Read the file, and say whether it lists a newer build than `current`.
fn judge(file: &[u8], current: &str) -> Found {
    let read = || {
        let list: Value = serde_json::from_slice(file).ok()?;
        let version = list["version"].as_str().filter(|version| is_showable(version))?;
        let build = list["build"].as_str()?;
        if build_number(build)? <= build_number(current)? {
            return Some(Found::Current);
        }
        Some(Found::Newer(Latest {
            version: version.to_owned(),
            build: build.to_owned(),
            page: list["url"].as_str().filter(|page| is_filekey_page(page)).unwrap_or(PAGE).to_owned(),
            whats_new: whats_new(&list["whatsNew"]),
        }))
    };
    read().unwrap_or(Found::Failed(Failure::Unreadable))
}

/// The list's What's new, keeping only what makes sense, so that a slip there never stops a check.
fn whats_new(list: &Value) -> Vec<WhatsNew> {
    let entries = list.as_array().map_or(&[][..], Vec::as_slice);
    let read = |entry: &Value| {
        let version = entry["version"].as_str().filter(|version| version_parts(version).is_some())?;
        let lines = entry["changes"].as_array()?.iter().take(MOST_CHANGES);
        let changes: Vec<_> = lines.filter_map(|line| line.as_str().and_then(showable_line)).collect();
        (!changes.is_empty()).then(|| WhatsNew { version: version.to_owned(), changes })
    };
    entries.iter().take(20).filter_map(read).collect()
}

/// A line as it can be shown: trimmed, at most 300 characters, with nothing in it that's invisible or changes direction, so the
/// file can't reorder what the person reads or show a blank line.
fn showable_line(text: &str) -> Option<String> {
    let line = text.trim();
    let fits = !line.is_empty() && line.chars().count() <= 300 && !line.chars().any(is_hidden);
    fits.then(|| line.to_owned())
}

/// Controls, formatting, private characters, and what Unicode says to draw as nothing.
fn is_hidden(c: char) -> bool {
    c.is_control()
        || matches!(c,
            '\u{AD}' | '\u{34F}' | '\u{600}'..='\u{605}' | '\u{61C}' | '\u{6DD}' | '\u{70F}' | '\u{890}'..='\u{891}' | '\u{8E2}'
            | '\u{115F}'..='\u{1160}' | '\u{17B4}'..='\u{17B5}' | '\u{180B}'..='\u{180F}' | '\u{200B}'..='\u{200F}'
            | '\u{2028}'..='\u{202E}' | '\u{2060}'..='\u{206F}' | '\u{3164}' | '\u{E000}'..='\u{F8FF}' | '\u{FE00}'..='\u{FE0F}'
            | '\u{FEFF}' | '\u{FFA0}' | '\u{FFF0}'..='\u{FFFB}' | '\u{110BD}' | '\u{110CD}' | '\u{13430}'..='\u{1343F}'
            | '\u{1BCA0}'..='\u{1BCA3}' | '\u{1D173}'..='\u{1D17A}' | '\u{E0000}'..='\u{10FFFF}')
}

/// A version of digits and dots (1.2, 1.1.1) as numbers, with nothing at its end that says nothing: 1.2 is 1.2.0.
fn version_parts(text: &str) -> Option<Vec<u32>> {
    let parts: Vec<_> = text.split('.').collect();
    let is_number = |part: &&str| (1..=6).contains(&part.len()) && part.bytes().all(|b| b.is_ascii_digit());
    if parts.len() > 4 || !parts.iter().all(is_number) {
        return None;
    }
    let mut numbers: Vec<u32> = parts.iter().filter_map(|part| part.parse().ok()).collect();
    while numbers.last() == Some(&0) {
        numbers.pop();
    }
    Some(numbers)
}

impl Latest {
    /// What's new since `version`, newest version first. A version that's listed twice counts once, as first listed.
    pub fn changes_since(&self, version: &str) -> Vec<String> {
        let (Some(after), Some(through)) = (version_parts(version), version_parts(&self.version)) else { return Vec::new() };
        let mut picked: Vec<(Vec<u32>, &[String])> = Vec::new();
        for entry in &self.whats_new {
            let Some(of) = version_parts(&entry.version).filter(|of| *of > after && *of <= through) else { continue };
            if !picked.iter().any(|(there, _)| *there == of) {
                picked.push((of, &entry.changes));
            }
        }
        picked.sort_by(|a, b| b.0.cmp(&a.0));
        picked.into_iter().flat_map(|(_, changes)| changes).take(MOST_CHANGES).cloned().collect()
    }
}

/// yyyymmdd.hhmm as two numbers, which compare in order.
fn build_number(text: &str) -> Option<(u32, u32)> {
    let (day, time) = text.split_once('.')?;
    let digits = |part: &str, n| part.len() == n && part.bytes().all(|b| b.is_ascii_digit());
    if digits(day, 8) && digits(time, 4) { Some((day.parse().ok()?, time.parse().ok()?)) } else { None }
}

/// Short and plain enough to show: the file can't put look-alike or direction-changing characters in front of the person.
fn is_showable(version: &str) -> bool {
    (1..=32).contains(&version.len()) && version.bytes().all(|b| b.is_ascii_alphanumeric() || b" .-".contains(&b))
}

/// FileKey's own site, or one of its subdomains, over HTTPS.
fn is_filekey_page(address: &str) -> bool {
    let Ok(address) = address.parse::<Uri>() else { return false };
    let Some(place) = address.authority() else { return false };
    // Neither a port nor a user's name comes with it.
    let host = place.as_str().to_ascii_lowercase();
    address.scheme_str() == Some("https") && (host == "filekey.app" || host.ends_with(".filekey.app") && !host.contains(['@', ':']))
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    const HERE: &str = "20261126.1346";

    fn judged(list: &Value) -> Found {
        judge(list.to_string().as_bytes(), HERE)
    }

    fn latest(version: &str, build: &str) -> Latest {
        Latest { version: version.into(), build: build.into(), page: PAGE.into(), whats_new: Vec::new() }
    }

    #[test]
    fn a_newer_build_is_offered() {
        let page = "https://filekey.app/windows/beta";
        let found = judged(&json!({"version": "0.2.0", "build": "20261201.0900", "url": page}));
        assert_eq!(found, Found::Newer(Latest { page: page.into(), ..latest("0.2.0", "20261201.0900") }));
        for (build, newer) in [
            ("20261126.1346", false),
            ("20251231.2359", false),
            ("20261126.1347", true),
            ("20261127.0000", true),
            ("20261126.1345", false),
            ("20261125.2359", false),
        ] {
            let expected = if newer { Found::Newer(latest("0.1.1", build)) } else { Found::Current };
            assert_eq!(judged(&json!({"version": "0.1.1", "build": build})), expected);
        }
    }

    #[test]
    fn a_file_that_isnt_what_it_should_be_is_no_update() {
        for file in [
            "not json",
            r#"{"version": "1.0", "build": "2026120.0900"}"#,
            r#"{"version": "1.0", "build": "20261201-0900"}"#,
            r#"{"version": "1.0", "build": "20261201.09001"}"#,
            r#"{"build": "20261201.0900"}"#,
            r#"{"version": "1.0", "build": 20261201}"#,
            r#"["20261201.0900"]"#,
            "{\"version\": \"1.0\u{202E}\", \"build\": \"20261201.0900\"}",
        ] {
            assert_eq!(judge(file.as_bytes(), HERE), Found::Failed(Failure::Unreadable), "{file}");
        }
        for version in ["1.0\u{202E}", "１.0", &"1".repeat(33), ""] {
            assert!(!is_showable(version), "{version}");
        }
        assert!(is_showable("0.2.0 beta-1"));
    }

    #[test]
    fn a_download_page_is_on_filekeys_own_site() {
        for page in ["https://filekey.app/mac/", "https://beta.filekey.app/mac", "https://FileKey.app"] {
            assert!(is_filekey_page(page), "{page}");
        }
        for page in [
            "http://filekey.app/mac/",
            "https://evilfilekey.app/",
            "https://filekey.app.example.com/",
            "https://user@filekey.app/",
            "https://user@beta.filekey.app/",
            "https://beta.filekey.app:8443/",
            "https://example.com/?filekey.app",
            "javascript:alert(1)",
            "file:///usr/bin",
            "/windows/",
        ] {
            assert!(!is_filekey_page(page), "{page}");
        }
        let elsewhere = judged(&json!({"version": "0.2.0", "build": "20261201.0900", "url": "https://example.com/"}));
        assert_eq!(elsewhere, Found::Newer(latest("0.2.0", "20261201.0900")));
    }

    #[test]
    fn whats_new_is_listed_since_this_version() {
        let since = |list: Value, after: &str, through: &str| {
            Latest { whats_new: whats_new(&list), ..latest(through, "20270101.0000") }.changes_since(after)
        };
        let list = json!([
            {"version": "1.3", "changes": ["Three A", "Three B"]},
            {"version": "1.2", "changes": ["Two"]},
            {"version": "1.1.1", "changes": ["One one"]},
            {"version": "1.1", "changes": ["One"]},
        ]);
        assert_eq!(since(list.clone(), "1.1", "1.3"), ["Three A", "Three B", "Two", "One one"]);
        assert_eq!(since(list.clone(), "1.2", "1.3"), ["Three A", "Three B"]);
        assert!(since(list.clone(), "1.3", "1.3").is_empty());
        assert_eq!(since(list.clone(), "1.1.1", "1.2"), ["Two"]);
        assert_eq!(since(list, "1.2.0", "1.3.0"), ["Three A", "Three B"]);
        let tens = json!([{"version": "1.9", "changes": ["Nine"]}, {"version": "1.10", "changes": ["Ten"]}]);
        assert_eq!(since(tens, "1.8", "1.10"), ["Ten", "Nine"]);
        let many: Vec<_> = (1..=12).map(|n| format!("Line {n}")).collect();
        let long = json!([{"version": "2.0", "changes": many[..6]}, {"version": "1.9", "changes": many[6..]}]);
        assert_eq!(since(long, "1.0", "2.0"), many[..8]);
        let twice = json!([{"version": "1.3", "changes": ["First"]}, {"version": "1.3.0", "changes": ["Second"]}]);
        assert_eq!(since(twice, "1.2", "1.3"), ["First"]);
    }

    #[test]
    fn a_line_that_could_mislead_is_left_out() {
        let messy = json!([
            "not an entry",
            {"changes": ["no version"]},
            {"version": "1.x", "changes": ["bad version"]},
            {"version": "1.4", "changes": "not a list"},
            {"version": "1.3", "changes": ["  Kept, trimmed  ", "", "Bad \u{202E}direction", "Bad\nbreak", "x".repeat(301), 7, "Zero\u{200B}width"]},
            {"version": "1.2", "changes": ["y".repeat(300)]},
        ]);
        let entry = |version: &str, line: &str| WhatsNew { version: version.into(), changes: vec![line.into()] };
        assert_eq!(whats_new(&messy), [entry("1.3", "Kept, trimmed"), entry("1.2", &"y".repeat(300))]);
        assert!(whats_new(&json!("not a list")).is_empty() && whats_new(&Value::Null).is_empty());
        for line in ["\u{34F}", "\u{3164}", "Hidden\u{34F}joiner", "Hangul\u{3164}filler", "Soft\u{AD}hyphen"] {
            assert_eq!(showable_line(line), None);
        }
        let plain = "Plain, with “quotes” and it's \"fine\"";
        assert_eq!(showable_line(plain).as_deref(), Some(plain));
        for version in ["1.2.", "1.x", "", "1.2 beta", "1.2.3.4.5", "1234567"] {
            assert_eq!(version_parts(version), None, "{version}");
        }
    }

    /// `cargo test -p filekey --lib asks_filekey_app -- --ignored`: the site's real answer.
    #[test]
    #[ignore = "asks filekey.app"]
    fn asks_filekey_app() {
        println!("{LIST}: {:?}", fetch(LIST, WAIT).map(|file| judge(&file, BUILD)));
        println!("the Mac's: {:?}", fetch("https://filekey.app/mac/latest.json", WAIT).map(|file| judge(&file, "20260101.0000")));
    }

    #[test]
    fn this_copy_knows_its_version() {
        assert!(build_number(BUILD).is_some(), "{BUILD}");
        assert!(version_parts(VERSION).is_some(), "{VERSION}");
        assert_eq!(version_line(), format!("FileKey for {SYSTEM} {VERSION} (build {BUILD})"));
    }
}
