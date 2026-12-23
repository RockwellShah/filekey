//! The record of what FileKey is working in, and what's done at launch about anything a crash left behind.
//!
//! Each temp file or folder that has a name gets a small file in the record before anything is written in it, and FileKey
//! keeps that locked for as long as it's in use. A lock ends with the program that holds it, however it ends. So one that
//! isn't locked is a leftover, and the next launch removes what it names.

use super::Files;
use super::scratch::is_scratch_name;
use crate::bytes::{from_hex, hex};
use crate::error::{Error, Result, os_message};
use crate::sys::{self, Dir, Kind, Stat};
use std::ffi::{OsStr, OsString};
use std::fs::{self, File, OpenOptions, TryLockError};
use std::io::{self, Read, Write};
use std::path::{Path, PathBuf};
use std::time::{Duration, Instant};

/// What FileKey makes in a scratch folder.
pub(super) const FOLDER: &str = "folder";

/// One temp file or folder in the record, for as long as it's in use.
pub(super) struct Entry<'f> {
    files: &'f Files,
    path: PathBuf,
    /// Open, and so locked.
    held: File,
    /// What it names is on another disk than the record.
    is_elsewhere: bool,
}

impl Entry<'_> {
    /// What it names isn't in the folder `dir` any more: it's gone, or it's a result by now.
    pub fn strike(self, dir: &Dir) {
        // On another disk that has to be there for good first. A power cut could bring the item back otherwise, with nothing left that
        // knows of it. (One disk keeps the order of things by itself.)
        if self.is_elsewhere {
            dir.sync_names();
        }
        let _ = fs::remove_file(&self.path);
    }
}

impl Entry<'_> {
    /// Keep other copies of FileKey from taking it for a leftover. On a disk without locks (some network disks) they can't tell.
    fn lock(&self) {
        // One of them may be looking at it right now, which takes a moment. It leaves one alone that's still empty.
        let until = Instant::now() + Duration::from_secs(5);
        while matches!(self.held.try_lock(), Err(TryLockError::WouldBlock)) && Instant::now() < until {
            std::thread::sleep(Duration::from_millis(1));
        }
    }
}

impl Drop for Entry<'_> {
    fn drop(&mut self) {
        self.files.live.lock().unwrap_or_else(|e| e.into_inner()).remove(&self.path);
    }
}

/// Whether a name is one that `record` gives an entry. Whatever else is in the record's folder isn't FileKey's.
fn is_entry_name(name: &OsStr) -> bool {
    name.to_str().is_some_and(|name| name.len() == 32 && name.bytes().all(|c| matches!(c, b'0'..=b'9' | b'a'..=b'f')))
}

/// What an entry says: which item it is, and where.
#[derive(Debug, PartialEq, Eq)]
struct Record {
    folder: bool,
    item: u128,
    disk: String,
    path: PathBuf,
}

impl Record {
    fn to_text(&self) -> String {
        let kind = if self.folder { "folder" } else { "file" };
        format!("1 {kind} {} {} {}\n", self.item, hex(self.disk.as_bytes()), hex(&sys::path_to_bytes(&self.path)))
    }

    /// The line feed says it was written to the end.
    fn parse(text: &str) -> Option<Self> {
        let mut fields = text.strip_suffix('\n')?.split(' ');
        let folder = match (fields.next()?, fields.next()?) {
            ("1", "folder") => true,
            ("1", "file") => false,
            _ => return None,
        };
        let item = fields.next()?.parse().ok()?;
        let disk = String::from_utf8(from_hex(fields.next()?)?).ok()?;
        let path = sys::path_from_bytes(from_hex(fields.next()?)?)?;
        (fields.next().is_none() && path.is_absolute()).then_some(Self { folder, item, disk, path })
    }
}

enum Removal {
    Removed,
    /// It isn't there any more, and its disk is.
    Gone,
    /// What's there now isn't it.
    NotOurs,
    /// Its disk isn't connected, or won't let go of it yet.
    OutOfReach,
}

/// What a sweep did, for the log.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct Sweep {
    pub removed: usize,
    /// Gone already.
    pub gone: usize,
    /// Left alone, and forgotten: something else is there now, or the record makes no sense.
    pub refused: usize,
    /// Still recorded, for a later launch to try.
    pub kept: usize,
    /// In use, here or by another copy of FileKey.
    pub live: usize,
}

impl std::fmt::Display for Sweep {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "removed={}", self.removed)?;
        for (name, n) in [("gone", self.gone), ("refused", self.refused), ("kept", self.kept), ("live", self.live)] {
            if n > 0 {
                write!(f, " {name}={n}")?;
            }
        }
        Ok(())
    }
}

impl Files {
    /// Record a temp file or folder that was just made, before anything is written in it. Without a record it isn't used:
    /// nothing would clean it up after a crash.
    pub(super) fn record(&self, path: &Path, made: &Stat, disk: Option<String>) -> Result<Option<Entry<'_>>> {
        let Some(ledger) = &self.ledger else { return Ok(None) };
        let failed = |e: io::Error| Error::new("ledger_failed", format!("FileKey can't write in its own folder: {}", os_message(&e)));
        // It's empty most of the time, so something that tidies up may have cleared it away since FileKey opened.
        sys::make_private_folders(ledger).map_err(failed)?;
        let name = hex(&crate::bytes::random::<16>()?);
        let at = ledger.join(name);
        self.live.lock().unwrap_or_else(|e| e.into_inner()).insert(at.clone());
        let mut options = OpenOptions::new();
        options.read(true).write(true).create_new(true);
        let made_file = options.open(&at).map_err(|e| {
            self.live.lock().unwrap_or_else(|e| e.into_inner()).remove(&at);
            failed(e)
        })?;
        let is_elsewhere = sys::stat(&made_file).map_or(true, |here| here.id.disk != made.id.disk);
        let mut entry = Entry { files: self, path: at, held: made_file, is_elsewhere };
        let text = Record { folder: made.kind == Kind::Folder, item: made.id.item, disk: disk.unwrap_or_default(), path: path.to_owned() }
            .to_text();
        entry.lock();
        match entry.held.write_all(text.as_bytes()).and_then(|()| entry.held.sync_all()) {
            Ok(()) => Ok(Some(entry)),
            Err(e) => {
                let _ = fs::remove_file(&entry.path);
                Err(failed(e))
            }
        }
    }

    /// Whether FileKey can write in its record's folder. If it can't, it encrypts and decrypts nothing.
    pub fn keeps_record(&self) -> bool {
        self.ledger.as_ref().is_some_and(|ledger| sys::make_private_folders(ledger).is_ok())
    }

    /// Remove what an earlier run recorded and never cleaned up. What's in use, here or by another copy of FileKey, is left
    /// alone, so this can run at any time.
    pub fn sweep(&self) -> Sweep {
        let mut did = Sweep::default();
        let Some(entries) = self.ledger.as_ref().and_then(|ledger| fs::read_dir(ledger).ok()) else { return did };
        for entry in entries.flatten().filter(|entry| is_entry_name(&entry.file_name())) {
            let path = entry.path();
            if self.live.lock().unwrap_or_else(|e| e.into_inner()).contains(&path) {
                did.live += 1;
                continue;
            }
            let Ok(mut file) = OpenOptions::new().read(true).write(true).open(&path) else {
                did.kept += 1;
                continue;
            };
            if let Err(TryLockError::WouldBlock) = file.try_lock() {
                did.live += 1;
                continue;
            }
            let mut text = String::new();
            let record = match file.read_to_string(&mut text) {
                Ok(_) => Record::parse(&text),
                // That's no text at all.
                Err(e) if e.kind() == io::ErrorKind::InvalidData => None,
                // It can't be read just now, so what it names isn't known.
                Err(_) => {
                    did.kept += 1;
                    continue;
                }
            };
            match record.map(|r| self.remove_recorded(&r)) {
                Some(Removal::Removed) => did.removed += 1,
                Some(Removal::Gone) => did.gone += 1,
                Some(Removal::NotOurs) => did.refused += 1,
                Some(Removal::OutOfReach) => {
                    did.kept += 1;
                    continue;
                }
                // Another copy of FileKey may be just about to lock it and write in it.
                None if is_new(&file) => {
                    did.live += 1;
                    continue;
                }
                None => did.refused += 1,
            }
            let _ = fs::remove_file(&path);
        }
        did
    }

    /// Remove what a record names, if it's still that. Where items keep their numbers it's the same item, by that, and where
    /// they keep their owners it's this user's. Some disks number their items anew once they're connected again (a FAT one
    /// does on Linux, and so does a WebDAV share), or say they're someone else's (an NFS server can take everyone for one user
    /// of its own). There its name tells: it's one FileKey made up, with 122 random bits in it.
    fn remove_recorded(&self, r: &Record) -> Removal {
        let (Some(parent), Some(name)) = (r.path.parent(), r.path.file_name()) else { return Removal::NotOurs };
        if !is_scratch_name(name) {
            return Removal::NotOurs;
        }
        match sys::look_path(&r.path) {
            Ok(_) => match self.remove_named(r, parent, name) {
                // Something was put in its place. It may have moved along with the folder it was in.
                Removal::NotOurs => self.remove_moved(r, parent).unwrap_or(Removal::NotOurs),
                done => done,
            },
            Err(e) if sys::is_gone(&e) => {
                // Its disk is there when the nearest folder still on its path is on it.
                let Some(there) = parent.ancestors().find(|up| sys::stat_path(up).is_ok_and(|st| st.kind == Kind::Folder)) else {
                    return Removal::OutOfReach;
                };
                if !is_on_its_disk(r, there) {
                    return Removal::OutOfReach;
                }
                self.remove_moved(r, there).unwrap_or(Removal::Gone)
            }
            Err(_) => Removal::OutOfReach,
        }
    }

    fn remove_moved(&self, r: &Record, there: &Path) -> Option<Removal> {
        let moved = sys::find_by_number(there, r.item).or_else(|| find_beside(&r.path, there))?;
        if moved == r.path || moved.file_name() != r.path.file_name() {
            return None;
        }
        match self.remove_named(r, moved.parent()?, moved.file_name()?) {
            Removal::NotOurs => None,
            done => Some(done),
        }
    }

    fn remove_named(&self, r: &Record, parent: &Path, name: &OsStr) -> Removal {
        if !is_on_its_disk(r, parent) {
            return Removal::OutOfReach;
        }
        let Ok(dir) = Dir::open(parent) else { return Removal::OutOfReach };
        let (Ok(st), Ok(disk)) = (dir.look(name), self.disk(&dir)) else { return Removal::OutOfReach };
        let same_kind = st.kind == if r.folder { Kind::Folder } else { Kind::File };
        if !same_kind || disk.keeps_numbers && st.id.item != r.item || disk.keeps_modes && !st.mine {
            return Removal::NotOurs;
        }
        if !r.folder {
            return if dir.remove_file(name).is_ok() { Removal::Removed } else { Removal::OutOfReach };
        }
        let Ok(folder) = dir.dir(name) else { return Removal::OutOfReach };
        match empty_scratch_folder(&folder, disk.keeps_numbers) {
            Ok(true) => {
                drop(folder);
                if dir.remove_dir(name).is_ok() { Removal::Removed } else { Removal::OutOfReach }
            }
            Ok(false) => Removal::NotOurs,
            Err(_) => Removal::OutOfReach,
        }
    }
}

/// Look for an item beside every folder on its path, in case one of those was renamed since it was recorded. Its name is
/// FileKey's own, and there's no other like it. `there` is the nearest folder still on its path. No other disk is looked at.
fn find_beside(recorded: &Path, there: &Path) -> Option<PathBuf> {
    let disk = sys::stat_path(there).ok()?.id.disk;
    let on_it = |st: io::Result<Stat>| st.is_ok_and(|st| st.id.disk == disk);
    there.ancestors().take_while(|up| on_it(sys::stat_path(up))).find_map(|up| {
        let mut below = recorded.strip_prefix(up).ok()?.components();
        below.next()?;
        let rest = below.as_path();
        if rest.as_os_str().is_empty() {
            return None;
        }
        let folders = fs::read_dir(up).ok()?.flatten().filter(|e| e.file_type().is_ok_and(|kind| kind.is_dir())).map(|e| e.path());
        folders.filter(|path| on_it(sys::look_path(path))).map(|path| path.join(rest)).find(|path| sys::look_path(path).is_ok())
    })
}

fn is_on_its_disk(r: &Record, folder: &Path) -> bool {
    Dir::open(folder).is_ok_and(|dir| sys::disk_identity(&dir).unwrap_or_default() == r.disk)
}

fn is_new(file: &File) -> bool {
    let age = file.metadata().and_then(|m| m.modified()).ok().and_then(|at| at.elapsed().ok());
    age.is_none_or(|age| age < Duration::from_secs(60))
}

/// Remove everything in a scratch folder. Unless it's `surely` the one FileKey made, only what FileKey makes in one goes, and
/// it's `false` when there's anything else. On a network disk it never is: others can put things in it there, and a link made on
/// the server in its place looks like an ordinary folder from here, whatever folder it leads to.
pub(super) fn empty_scratch_folder(dir: &Dir, surely: bool) -> io::Result<bool> {
    if surely {
        remove_contents(dir)?;
        return Ok(true);
    }
    let names = names_in(dir)?;
    if names.iter().any(|name| name == FOLDER) {
        remove_tree(dir, OsStr::new(FOLDER))?;
    }
    Ok(names.iter().all(|name| name == FOLDER))
}

/// Remove `name` and everything in it, never through a link, so nothing outside it goes.
pub(super) fn remove_tree(dir: &Dir, name: &OsStr) -> io::Result<()> {
    match dir.look(name) {
        Ok(st) if st.kind == Kind::Folder => {
            remove_contents(&dir.dir(name)?)?;
            dir.remove_dir(name)
        }
        Ok(_) => dir.remove_file(name),
        Err(e) if sys::is_gone(&e) => Ok(()),
        Err(e) => Err(e),
    }
}

/// As much of it as will go, whatever won't.
fn remove_contents(dir: &Dir) -> io::Result<()> {
    let mut failed = None;
    for name in names_in(dir)? {
        if let Err(e) = remove_tree(dir, &name) {
            failed = Some(e);
        }
    }
    failed.map_or(Ok(()), Err)
}

pub(super) fn names_in(dir: &Dir) -> io::Result<Vec<OsString>> {
    let mut names = Vec::new();
    dir.list(|name| {
        names.push(name);
        Ok::<_, io::Error>(())
    })?;
    Ok(names)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn records_read_back_as_they_were_written() {
        let path = if cfg!(windows) { r"C:\Users\Ann\Tax folder\~filekey-1.tmp" } else { "/home/ann/Tax\nfolder/.filekey-scratch-1" };
        for folder in [true, false] {
            let r = Record { folder, item: u128::MAX, disk: "cifs //nas/My Share".into(), path: PathBuf::from(path) };
            let text = r.to_text();
            assert_eq!(Record::parse(&text), Some(r));
            for bad in
                [&text[..text.len() - 1], &text[..text.len() / 2], &format!("{} x\n", text.trim_end()), &text.replacen('1', "2", 1), ""]
            {
                assert_eq!(Record::parse(bad), None, "{bad:?}");
            }
        }
        assert_eq!(Record::parse(&format!("1 file 7 {} {}\n", hex(b"d"), hex(b"not/from/the/top"))), None);
    }
}
