//! Compiles FileKey's windows, and notes which copy this is. On Windows it also gives the program its icons and its description.

#[path = "../windows/describe.rs"]
mod describe;

use std::process::Command;
use std::time::{SystemTime, UNIX_EPOCH};

fn main() {
    // The tests find what's in a window by names that a released copy goes without.
    let for_tests = std::env::var("PROFILE").is_ok_and(|profile| profile == "debug");
    let settings = slint_build::CompilerConfiguration::new().with_style("fluent".into()).with_debug_info(for_tests);
    slint_build::compile_with_config("ui/app.slint", settings).expect("FileKey's windows");

    // "1.0.0" is "1.0" to people.
    let version = env!("CARGO_PKG_VERSION");
    let (version, build) = (version.strip_suffix(".0").unwrap_or(version), build());
    println!("cargo::rustc-env=FILEKEY_VERSION={version}");
    println!("cargo::rustc-env=FILEKEY_BUILD={build}");
    if std::env::var_os("CARGO_CFG_WINDOWS").is_some() {
        // The first icon is FileKey's, and the second one that of encrypted files.
        let [icon, document, manifest] = ["filekey.ico", "document.ico", "filekey.exe.manifest"].map(describe::part);
        let more = format!("1 ICON \"{icon}\"\n2 ICON \"{document}\"\n1 24 \"{manifest}\"");
        let list = describe::describe("FileKey.exe", "FileKey", &format!("{version} (build {build})"), &more);
        embed_resource::compile(&list, embed_resource::NONE).manifest_required().expect("FileKey's icons");
    }
}

/// When what this copy is made of was last changed: yyyymmdd.hhmm in UTC. The same source gives the same number everywhere.
fn build() -> String {
    println!("cargo::rerun-if-env-changed=FILEKEY_BUILD");
    println!("cargo::rerun-if-env-changed=SOURCE_DATE_EPOCH");
    if let Ok(build) = std::env::var("FILEKEY_BUILD") {
        return build;
    }
    let git = |arguments: &[&str]| {
        let answer = Command::new("git").args(arguments).output().ok().filter(|answer| answer.status.success())?;
        Some(String::from_utf8(answer.stdout).ok()?.trim().to_owned())
    };
    if let Some(head) = git(&["rev-parse", "--git-path", "logs/HEAD"]) {
        println!("cargo::rerun-if-changed={head}");
    }
    let now = || SystemTime::now().duration_since(UNIX_EPOCH).map_or(0, |since| since.as_secs());
    let given = std::env::var("SOURCE_DATE_EPOCH").ok().or_else(|| git(&["log", "-1", "--format=%ct"]));
    stamp(given.and_then(|seconds| seconds.parse().ok()).unwrap_or_else(now))
}

fn stamp(seconds: u64) -> String {
    let (days, minutes) = (seconds / 86_400, seconds % 86_400 / 60);
    // Howard Hinnant's civil_from_days, for days after 1970.
    let z = days + 719_468;
    let era_day = z % 146_097;
    let era_year = (era_day - era_day / 1_460 + era_day / 36_524 - era_day / 146_096) / 365;
    let year_day = era_day - (365 * era_year + era_year / 4 - era_year / 100);
    let shifted = (5 * year_day + 2) / 153;
    let day = year_day - (153 * shifted + 2) / 5 + 1;
    let month = if shifted < 10 { shifted + 3 } else { shifted - 9 };
    let year = era_year + z / 146_097 * 400 + u64::from(month <= 2);
    format!("{year:04}{month:02}{day:02}.{:02}{:02}", minutes / 60, minutes % 60)
}
