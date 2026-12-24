//! Opening at login: a desktop entry in the person's autostart folder, which every desktop starts.

use crate::errand::command_line;
use filekey_core::{Error, Result, os_message};
use std::path::{Path, PathBuf};
use std::{env, fs};

const NAME: &str = "app.filekey.FileKey.desktop";

/// This copy, as it's started: an AppImage is somewhere else than the program in it, which is gone when that ends.
pub fn program() -> PathBuf {
    env::var_os("APPIMAGE").map(PathBuf::from).or_else(|| env::current_exe().ok()).unwrap_or_else(|| "filekey".into())
}

/// Where it stays is anywhere but where things go away: temporary folders, and disks that can be unplugged.
pub fn is_installed() -> bool {
    let program = program();
    let passing = ["/tmp", "/var/tmp", "/run", "/media", "/mnt", "/dev/shm"];
    !passing.iter().map(PathBuf::from).chain([env::temp_dir()]).any(|folder| program.starts_with(folder))
}

fn entry() -> Option<PathBuf> {
    Some(super::config_folder()?.join("autostart").join(NAME))
}

pub fn is_on() -> bool {
    let text = entry().and_then(|entry| fs::read_to_string(entry).ok());
    text.is_some_and(|text| is_enabled(&text))
}

/// Settings apps can turn an entry off and leave it there.
fn is_enabled(text: &str) -> bool {
    !text.lines().any(|line| matches!(line.replace(' ', "").to_lowercase().as_str(), "hidden=true" | "x-gnome-autostart-enabled=false"))
}

pub fn set(on: bool) -> Result<()> {
    let failed = |why: String| Error::new("autostart", why);
    let entry = entry().ok_or_else(|| failed("this account has no home folder".into()))?;
    let done = if on {
        let text = text(&program()).ok_or_else(|| failed("the name of the folder that FileKey is in can't be used for that".into()))?;
        fs::create_dir_all(entry.parent().unwrap_or(Path::new("/"))).and_then(|()| fs::write(entry, text))
    } else {
        match fs::remove_file(entry) {
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(()),
            done => done,
        }
    };
    done.map_err(|e| failed(os_message(&e)))
}

fn text(program: &Path) -> Option<String> {
    let command = escaped(&command_line(program, "at-login")?)?;
    // Desktops pass over an entry whose program is gone, as it is once FileKey is removed.
    let there = program.to_str()?.replace('\\', "\\\\");
    Some(format!(
        "[Desktop Entry]\nType=Application\nName=FileKey\nComment=Encrypt and decrypt files with your passkey\nIcon=app.filekey.FileKey\n\
         TryExec={there}\nExec={command}\nTerminal=false\nX-GNOME-Autostart-enabled=true\n"
    ))
}

/// A quoted command as a desktop entry has it (Desktop Entry Specification, "The Exec key").
fn escaped(command: &str) -> Option<String> {
    let inner = command.strip_prefix('"')?;
    let end = inner.rfind('"')?;
    if inner[..end].contains(['\n', '=']) {
        return None;
    }
    let mut quoted = String::new();
    for letter in inner[..end].chars() {
        match letter {
            // Once for the quotes, and once more for the entry's own backslashes.
            '\\' => quoted.push_str("\\\\\\\\"),
            '"' | '`' | '$' => quoted.extend(["\\\\", &letter.to_string()]),
            '%' => quoted.push_str("%%"),
            letter => quoted.push(letter),
        }
    }
    Some(format!("\"{quoted}\"{}", &inner[end + 1..]))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn an_entry_says_how_filekey_is_started() {
        let text = text(Path::new("/usr/bin/filekey")).unwrap();
        assert!(text.starts_with("[Desktop Entry]\n"));
        assert!(text.contains("\nTryExec=/usr/bin/filekey\nExec=\"/usr/bin/filekey\" --at-login\n"), "{text}");
        assert!(is_enabled(&text));
        for off in ["Hidden=true", "X-GNOME-Autostart-enabled=false", "hidden = true"] {
            assert!(!is_enabled(&format!("{text}{off}\n")), "{off}");
        }
        let odd = escaped("\"/home/me/50% \"$x\"/file`key\\\" --at-login").unwrap();
        assert_eq!(odd, r#""/home/me/50%% \\"\\$x\\"/file\\`key\\\\" --at-login"#);
        assert_eq!(escaped("\"/home/a=b/filekey\""), None);
    }
}
