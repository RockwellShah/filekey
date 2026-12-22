//! What FileKey remembers between launches: which passkeys it has seen, by their public IDs, and a few choices. No key and no
//! file's name is ever among it.

use filekey_core::{from_hex, hex};
use serde::{Deserialize, Serialize};
use std::cell::RefCell;
use std::fs;
use std::io::{self, Write};
use std::path::{Path, PathBuf};

/// The most backup keys that are remembered, newest first.
const MOST_BACKUP_KEYS: usize = 50;

#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(default)]
pub struct Saved {
    /// A passkey has answered here, or was made here. Until then the first lock opens the setup window.
    pub passkey_ready: bool,
    /// The person's own passkey answered from a phone or a security key: one that this computer doesn't hold.
    pub passkey_elsewhere: bool,
    /// The number in the usual name of the passkey that was last saved here: "FileKey 2" is 2.
    pub passkey_number: u32,
    /// The passkey on a security key that was used last, which is offered first when the key has more than one.
    last_key_passkey: String,
    /// The passkeys that are backup keys.
    backup_keys: Vec<String>,
    /// Where the last recovery file was saved.
    pub recovery_folder: Option<PathBuf>,
    /// The welcome window was shown, or wasn't needed.
    pub welcomed: bool,
    /// Opening at login was turned on once, or the person has chosen.
    pub open_at_login_set: bool,
}

impl Saved {
    pub fn last_key_passkey(&self) -> Option<Vec<u8>> {
        from_hex(&self.last_key_passkey).filter(|id| !id.is_empty())
    }

    pub fn set_last_key_passkey(&mut self, id: &[u8]) {
        self.last_key_passkey = hex(id);
    }

    pub fn is_backup_key(&self, id: &[u8]) -> bool {
        self.backup_keys.contains(&hex(id))
    }

    pub fn backup_keys(&self) -> Vec<Vec<u8>> {
        self.backup_keys.iter().filter_map(|id| from_hex(id)).collect()
    }

    pub fn add_backup_key(&mut self, id: &[u8]) {
        let id = hex(id);
        self.backup_keys.retain(|known| *known != id);
        self.backup_keys.insert(0, id);
        self.backup_keys.truncate(MOST_BACKUP_KEYS);
    }
}

pub struct Settings {
    /// `None` keeps them in memory only.
    file: Option<PathBuf>,
    saved: RefCell<Saved>,
}

impl Settings {
    /// What was saved in `folder`. A file that's missing or damaged counts as none.
    pub fn load(folder: Option<&Path>) -> Self {
        let file = folder.map(|folder| folder.join("settings.json"));
        let saved = file.as_ref().and_then(|file| fs::read(file).ok()).and_then(|text| serde_json::from_slice(&text).ok());
        Self { file, saved: RefCell::new(saved.unwrap_or_default()) }
    }

    pub fn get<T>(&self, read: impl FnOnce(&Saved) -> T) -> T {
        read(&self.saved.borrow())
    }

    /// Change them, and save them if that changed anything. One that can't be saved still counts until FileKey quits.
    pub fn change(&self, change: impl FnOnce(&mut Saved)) {
        let before = self.saved.borrow().clone();
        change(&mut self.saved.borrow_mut());
        if *self.saved.borrow() != before {
            let _ = self.save();
        }
    }

    /// The new file takes the old one's place in one step, so a crash leaves one of the two.
    fn save(&self) -> io::Result<()> {
        let Some(file) = &self.file else { return Ok(()) };
        let text = serde_json::to_vec_pretty(&*self.saved.borrow())?;
        fs::create_dir_all(file.parent().unwrap_or(Path::new(".")))?;
        let new = file.with_extension("new");
        let mut out = fs::File::create(&new)?;
        out.write_all(&text)?;
        out.sync_all()?;
        drop(out);
        fs::rename(new, file)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn folder(name: &str) -> PathBuf {
        let folder = std::env::temp_dir().join(format!("filekey-settings-{name}-{}", std::process::id()));
        let _ = fs::remove_dir_all(&folder);
        folder
    }

    #[test]
    fn a_change_is_there_at_the_next_launch() {
        let folder = folder("change");
        let settings = Settings::load(Some(&folder));
        assert_eq!(settings.get(Clone::clone), Saved::default());
        settings.change(|saved| {
            saved.passkey_ready = true;
            saved.passkey_number = 3;
            saved.recovery_folder = Some("/media/stick".into());
            saved.set_last_key_passkey(&[1, 0xAB]);
            saved.add_backup_key(&[7]);
        });
        let again = Settings::load(Some(&folder));
        assert_eq!(again.get(Clone::clone), settings.get(Clone::clone));
        assert_eq!(again.get(Saved::last_key_passkey), Some(vec![1, 0xAB]));
        assert!(again.get(|saved| saved.is_backup_key(&[7]) && !saved.is_backup_key(&[8])));
        fs::remove_dir_all(folder).unwrap();
    }

    #[test]
    fn a_damaged_file_counts_as_none() {
        let folder = folder("damaged");
        fs::create_dir_all(&folder).unwrap();
        for text in ["", "{", r#"{"passkey_ready": "yes"}"#, "[]"] {
            fs::write(folder.join("settings.json"), text).unwrap();
            assert_eq!(Settings::load(Some(&folder)).get(Clone::clone), Saved::default(), "{text}");
        }
        // One from another version has what both know.
        fs::write(folder.join("settings.json"), r#"{"welcomed": true, "color": "blue"}"#).unwrap();
        assert!(Settings::load(Some(&folder)).get(|saved| saved.welcomed && !saved.passkey_ready));
        fs::remove_dir_all(folder).unwrap();
    }

    #[test]
    fn the_newest_backup_keys_are_kept() {
        let mut saved = Saved::default();
        for id in 0..60 {
            saved.add_backup_key(&[id]);
        }
        saved.add_backup_key(&[20]);
        let known = saved.backup_keys();
        assert_eq!((known.len(), &known[..2]), (50, &[vec![20], vec![59]][..]));
        assert_eq!(saved.last_key_passkey(), None);
    }
}
