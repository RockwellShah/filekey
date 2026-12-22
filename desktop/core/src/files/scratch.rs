//! Where a result is while it's made, and how it gets its name.
//!
//! On Linux a result is written in a file with no name, in the folder it goes into: nothing else can open it, nothing syncs
//! it, and a crash leaves nothing of it. It's then given its name in one step, which fails when that's taken. Some disks
//! have no such files (FAT, exFAT, NTFS, most network disks), and Windows has none at all. There it's a hidden file of
//! FileKey's own beside the result, in the record before anything is written in it (see `ledger`). On Windows nothing else
//! can open that one either, and it goes by itself when FileKey ends, whichever way.
//!
//! A folder is built in a hidden scratch folder of FileKey's own, which is in the record too, and renamed into place.

use super::ledger::{Entry, FOLDER, empty_scratch_folder, remove_tree};
use super::source::write_at;
use super::names::NameRules;
use super::{CancelFlag, Files, leaf, open_failure, write_failure};
use crate::error::{Error, Result};
use crate::sys::{self, Dir, Disk, Id, Stat};
use std::ffi::{OsStr, OsString};
use std::fs::File;
use std::io;
use std::path::{Path, PathBuf};

/// How many names a result may lose to another program (see `Miss::Lost`) before the work fails. On a disk where FileKey can
/// never tell its own empty file, it would otherwise leave one at every name there is.
const MOST_LOST_NAMES: u32 = 3;
const LAST_NUMBER: u32 = 999;

/// The folder a result goes into, held open from the moment the work starts.
pub(super) struct Destination {
    pub path: PathBuf,
    pub dir: Dir,
    pub disk: Disk,
}

impl Files {
    /// Open the folder `item` is in, once sure that it holds `held`: the item as it was opened. A folder put at its path
    /// since isn't taken for it.
    pub(super) fn open_destination(&self, item: &Path, held: &Stat) -> Result<Destination> {
        let path = item.parent().ok_or_else(super::folder::whole_disk)?;
        self.checkpoint("destination", path)?;
        let dir = Dir::open(path).map_err(|e| open_failure(&e, path))?;
        if !dir.follow(leaf(item)?).is_ok_and(|now| now.id == held.id) {
            return Err(Error::new("moved", "it was moved, or the folder it's in was. Try again"));
        }
        let disk = self.disk(&dir).map_err(|e| open_failure(&e, path))?;
        Ok(Destination { path: path.to_owned(), dir, disk })
    }
}

/// What a failure to make something in the folder at `path` says.
fn cannot_save(e: &io::Error, path: &Path) -> Error {
    write_failure(e, format_args!("can't save in {}", path.display()))
}

/// Why a result didn't get a name.
enum Miss {
    /// Something has it already.
    Taken,
    /// FileKey's own empty item had it, and then another program changed that. It's that program's now.
    Lost,
    Cancelled,
    Failed(io::Error),
}

impl From<io::Error> for Miss {
    fn from(e: io::Error) -> Self {
        if sys::is_taken(&e) { Self::Taken } else { Self::Failed(e) }
    }
}

/// Try the names `name` gives, from the first on, until `place` has put the result at one. Gives its path. `cancel` is
/// checked right up to that, so a stop that comes after the last byte is written still keeps the result from appearing.
fn first_free(
    files: &Files,
    dest: &Destination,
    cancel: &CancelFlag,
    name: &dyn Fn(u32) -> String,
    mut place: impl FnMut(&OsStr) -> Result<(), Miss>,
) -> Result<PathBuf> {
    let mut lost = 0;
    for n in 1..=LAST_NUMBER {
        let to = name(n);
        let path = dest.path.join(&to);
        files.checkpoint("publish", &path)?;
        cancel.check()?;
        match place(OsStr::new(&to)) {
            Ok(()) => {
                // It's there: nothing can stop it now.
                let _ = files.checkpoint("published", &path);
                return Ok(path);
            }
            Err(Miss::Taken) => {}
            Err(Miss::Lost) if lost < MOST_LOST_NAMES => lost += 1,
            Err(Miss::Lost) => return Err(Error::new("write_failed", format!("{}: another program keeps taking its name", path.display()))),
            Err(Miss::Cancelled) => cancel.check()?,
            Err(Miss::Failed(e)) => return Err(write_failure(&e, path.display())),
        }
    }
    Err(Error::new("write_failed", format!("no unused name in {}", dest.path.display())))
}

/// One result, a file, while it's written.
pub(super) struct Staged<'a> {
    files: &'a Files,
    dest: &'a Destination,
    /// Open until it's named or gone.
    file: Option<File>,
    /// What it's called until then, if anything.
    temp: Option<Temp<'a>>,
}

struct Temp<'a> {
    name: OsString,
    entry: Option<Entry<'a>>,
}

impl<'a> Staged<'a> {
    /// `private`: what's written in it isn't encrypted, so only this user may ever read it.
    pub fn new(files: &'a Files, dest: &'a Destination, private: bool) -> Result<Self> {
        if !files.switches.no_unnamed_files
            && let Some(file) = dest.dir.new_unnamed_file().map_err(|e| cannot_save(&e, &dest.path))?
        {
            return Ok(Self { files, dest, file: Some(file), temp: None });
        }
        let name = scratch_name()?;
        let file = dest.dir.new_temp_file(&name, private).map_err(|e| cannot_save(&e, &dest.path))?;
        let mut staged = Self { files, dest, file: Some(file), temp: Some(Temp { name, entry: None }) };
        // From here on, letting go of it removes it.
        let made = sys::stat(staged.file()).map_err(|e| cannot_save(&e, &dest.path))?;
        if let Some(temp) = &mut staged.temp {
            temp.entry = files.record(&dest.path.join(&temp.name), &made, sys::disk_identity(&dest.dir))?;
        }
        Ok(staged)
    }

    /// The file, open to read and write.
    pub fn file(&self) -> &File {
        self.file.as_ref().expect("it's open until it's named")
    }

    pub fn files(&self) -> &'a Files {
        self.files
    }

    /// The rules for names where it's going.
    pub fn rules(&self) -> NameRules {
        self.dest.disk.names
    }

    pub fn is_unnamed(&self) -> bool {
        self.temp.is_none()
    }

    pub fn writer(&self) -> Writer<'_> {
        Writer { file: self.file(), what: &self.dest.path, at: 0 }
    }

    /// See the finished file onto the disk, give it the permissions `mode`, and then its first free name.
    pub fn publish(mut self, mode: u32, cancel: &CancelFlag, name: &dyn Fn(u32) -> String) -> Result<PathBuf> {
        cancel.check()?;
        let (files, dest) = (self.files, self.dest);
        self.file().sync_all().map_err(|e| write_failure(&e, dest.path.display()))?;
        files.set_mode(self.file(), &dest.disk, mode).map_err(|e| write_failure(&e, "can't set permissions"))?;
        let placed = match (&self.temp, cfg!(windows)) {
            (None, _) => {
                let file = self.file();
                first_free(files, dest, cancel, name, |to| Ok(dest.dir.name_file(file, to)?))
            }
            #[cfg(windows)]
            (Some(_), _) => {
                let file = self.file();
                first_free(files, dest, cancel, name, |to| Ok(sys::rename_temp_file(file, &dest.dir, to)?))
            }
            #[cfg(not(windows))]
            (Some(temp), _) => {
                let made = sys::stat(self.file()).map_err(|e| write_failure(&e, dest.path.display()))?;
                // A network disk may say only when a file is closed that something didn't get there.
                let file = self.file.take().expect("it's open until it's named");
                sys::close(file).map_err(|e| write_failure(&e, dest.path.display()))?;
                let rename = Rename { files, from_dir: &dest.dir, from: &temp.name, id: made.id, dest, folder: false };
                first_free(files, dest, cancel, name, |to| rename.to(to, cancel))
            }
        };
        if placed.is_ok()
            && let Some(temp) = self.temp.take()
            && let Some(entry) = temp.entry
        {
            entry.strike();
        }
        placed
    }
}

impl Drop for Staged<'_> {
    fn drop(&mut self) {
        let Some(temp) = self.temp.take() else { return };
        let removed = self.dest.dir.remove_file(&temp.name);
        drop(self.file.take());
        // One that couldn't be removed (a disk that went away) stays in the record, for the next launch.
        if let Some(entry) = temp.entry
            && removed.map_or_else(|e| sys::is_gone(&e), |()| true)
        {
            entry.strike();
        }
    }
}

/// Writes a file from its start on.
pub(super) struct Writer<'a> {
    file: &'a File,
    /// Where it's going, for the error.
    what: &'a Path,
    at: u64,
}

impl Writer<'_> {
    pub fn write(&mut self, bytes: &[u8]) -> Result<()> {
        write_at(self.file, self.at, bytes).map_err(|e| write_failure(&e, self.what.display()))?;
        self.at += bytes.len() as u64;
        Ok(())
    }
}

/// The scratch folder an unlocked folder is built in.
pub(super) struct ScratchFolder<'a> {
    files: &'a Files,
    dest: &'a Destination,
    name: OsString,
    path: PathBuf,
    dir: Option<Dir>,
    entry: Option<Entry<'a>>,
}

impl<'a> ScratchFolder<'a> {
    /// The outer error is the unlock's. The inner one says that the destination takes no new folders.
    pub fn new(files: &'a Files, dest: &'a Destination) -> Result<Result<Self, io::Error>> {
        let name = scratch_name()?;
        match dest.dir.new_scratch_dir(&name) {
            Err(e) if sys::is_denied(&e) => return Ok(Err(e)),
            made => made.map_err(|e| cannot_save(&e, &dest.path))?,
        }
        let path = dest.path.join(&name);
        // From here on, letting go of it removes it.
        let mut scratch = Self { files, dest, name, path, dir: None, entry: None };
        let dir = dest.dir.dir(&scratch.name).map_err(|e| cannot_save(&e, &dest.path))?;
        let made = dir.stat().map_err(|e| cannot_save(&e, &dest.path))?;
        let dir = scratch.dir.insert(dir);
        scratch.entry = files.record(&scratch.path, &made, sys::disk_identity(&*dir))?;
        if made.mode & 0o777 != 0o700 {
            files.set_mode(&*dir, &dest.disk, 0o700).map_err(|e| write_failure(&e, "can't make a private folder"))?;
        }
        Ok(Ok(scratch))
    }

    pub fn dir(&self) -> &Dir {
        self.dir.as_ref().expect("it's open for as long as it's there")
    }

    pub fn path(&self) -> &Path {
        &self.path
    }

    /// Give the folder built in it, `built`, its first free name in the destination.
    pub fn publish(&self, built: Dir, cancel: &CancelFlag, name: &dyn Fn(u32) -> String) -> Result<PathBuf> {
        let what = built.stat().map_err(|e| write_failure(&e, self.dest.path.display()))?;
        drop(built);
        let from = OsStr::new(FOLDER);
        let rename = Rename { files: self.files, from_dir: self.dir(), from, id: what.id, dest: self.dest, folder: true };
        first_free(self.files, self.dest, cancel, name, |to| rename.to(to, cancel))
    }

    /// Make room for the zip, which comes back instead.
    pub fn clear(&self) {
        let _ = remove_tree(self.dir(), OsStr::new(FOLDER));
    }
}

impl Drop for ScratchFolder<'_> {
    fn drop(&mut self) {
        let emptied = self.dir.take().is_none_or(|dir| empty_scratch_folder(&dir, self.dest.disk.local).unwrap_or(false));
        let gone = emptied && self.dest.dir.remove_dir(&self.name).map_or_else(|e| sys::is_gone(&e), |()| true);
        if gone && let Some(entry) = self.entry.take() {
            entry.strike();
        }
    }
}

/// A finished item that's given its name by renaming it.
struct Rename<'a> {
    files: &'a Files,
    from_dir: &'a Dir,
    from: &'a OsStr,
    id: Id,
    dest: &'a Destination,
    folder: bool,
}

#[cfg(windows)]
impl Rename<'_> {
    /// Windows renames without ever replacing anything, on every disk.
    fn to(&self, to: &OsStr, cancel: &CancelFlag) -> Result<(), Miss> {
        sys::rename_folder(self.from_dir, self.from, &self.dest.dir, to, &|| cancel.is_cancelled()).map_err(|e| {
            if cancel.is_cancelled() { Miss::Cancelled } else { e.into() }
        })
    }
}

#[cfg(not(windows))]
impl Rename<'_> {
    /// Rename it to `to`, never in anything's place. Three ways, for what the disk has:
    ///
    /// - A rename that fails when the name is taken.
    /// - For a file, a second name made for it, which fails when that's taken too, and then the first one removed. On a
    ///   Windows share that goes first: the rename there only looks before it goes.
    /// - An empty file or folder of FileKey's own takes the name, and the rename replaces that, once it's checked to be
    ///   still FileKey's and still empty. Between those two another program can still get in, and a crash there leaves it.
    fn to(&self, to: &OsStr, cancel: &CancelFlag) -> Result<(), Miss> {
        let disk = &self.dest.disk;
        let links_first = disk.links_first && !self.folder;
        for link in [links_first, !links_first] {
            let done = match link {
                true if !self.folder && !self.files.switches.no_links => self.link(to),
                false if !self.files.switches.no_exclusive_rename => self.from_dir.rename_new(self.from, &self.dest.dir, to),
                _ => continue,
            };
            match done {
                Ok(()) => return Ok(()),
                // The answer to a request that did go through can get lost on the way from a server.
                Err(_) if self.is_at(to) => return Ok(()),
                Err(e) if sys::is_taken(&e) => return Err(Miss::Taken),
                Err(e) if link || sys::is_unsupported(&e) => {}
                Err(e) => return Err(Miss::Failed(e)),
            }
        }
        self.to_placeholder(to, cancel)
    }

    fn link(&self, to: &OsStr) -> io::Result<()> {
        self.from_dir.link(self.from, &self.dest.dir, to)?;
        let _ = self.from_dir.remove_file(self.from);
        Ok(())
    }

    /// Whether this very item has the name `to` now. If it still has its first one as well, that goes.
    fn is_at(&self, to: &OsStr) -> bool {
        let is = |dir: &Dir, name: &OsStr| dir.look(name).is_ok_and(|now| now.id == self.id);
        if !is(&self.dest.dir, to) {
            return false;
        }
        if !self.folder && is(self.from_dir, self.from) {
            let _ = self.from_dir.remove_file(self.from);
        }
        true
    }

    fn to_placeholder(&self, to: &OsStr, cancel: &CancelFlag) -> Result<(), Miss> {
        let (dir, folder) = (&self.dest.dir, self.folder);
        let remove = || if folder { dir.remove_dir(to) } else { dir.remove_file(to) };
        if folder { dir.new_dir(to)? } else { drop(dir.new_file(to)?) }
        let placeholder = dir.look(to).map_err(|e| {
            let _ = remove();
            Miss::Failed(e)
        })?;
        // What a server says of a file just made can change once it's closed (a WebDAV share then gives it another
        // number), so on a network disk an empty item of the same kind is taken for it.
        let still_ours = || {
            dir.look(to).is_ok_and(|now| {
                now.kind == placeholder.kind && (folder || now.size == 0) && (!self.dest.disk.local || now.id == placeholder.id)
            })
        };
        let _ = self.files.checkpoint("placeholder", &self.dest.path.join(to));
        if cancel.is_cancelled() {
            if still_ours() {
                let _ = remove();
            }
            return Err(Miss::Cancelled);
        }
        if !still_ours() {
            return Err(Miss::Lost);
        }
        let rename = || self.from_dir.rename_over(self.from, dir, to);
        let refused = folder && self.files.switches.keeps_folders;
        let e = match if refused { Err(io::ErrorKind::PermissionDenied.into()) } else { rename() } {
            Ok(()) => return Ok(()),
            Err(_) if self.is_at(to) => return Ok(()),
            Err(e) => e,
        };
        // Take it away again while it's still FileKey's. (A folder only goes while it's empty.)
        let free = still_ours() && remove().is_ok();
        // A server that won't put a folder in an empty one's place (Windows won't) takes it once the name is free.
        if folder && free && (rename().is_ok() || self.is_at(to)) {
            return Ok(());
        }
        // Something was put in the folder meanwhile, or in its place: that has the name now.
        Err(if sys::is_occupied(&e) { Miss::Lost } else { Miss::Failed(e) })
    }
}

/// A name nobody has used, or will: 122 random bits, written as a UUID.
pub(super) fn scratch_name() -> Result<OsString> {
    let mut b = crate::bytes::random::<16>()?;
    b[6] = b[6] & 0x0F | 0x40;
    b[8] = b[8] & 0x3F | 0x80;
    let h = crate::bytes::hex(&b);
    let uuid = [&h[..8], &h[8..12], &h[12..16], &h[16..20], &h[20..]].join("-");
    Ok(format!("{}{uuid}{}", sys::SCRATCH_PREFIX, sys::SCRATCH_SUFFIX).into())
}

/// Whether a name is one of those, as this or the Mac app writes them.
pub(super) fn is_scratch_name(name: &OsStr) -> bool {
    let uuid = name.to_str().and_then(|n| n.strip_prefix(sys::SCRATCH_PREFIX)?.strip_suffix(sys::SCRATCH_SUFFIX));
    uuid.is_some_and(|uuid| {
        uuid.len() == 36
            && uuid.bytes().enumerate().all(|(i, c)| if matches!(i, 8 | 13 | 18 | 23) { c == b'-' } else { c.is_ascii_hexdigit() })
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn scratch_names_are_told_apart() {
        let a = scratch_name().unwrap();
        assert!(is_scratch_name(&a) && a != scratch_name().unwrap());
        let a = a.into_string().unwrap();
        assert!(a.contains("-4") && a.len() == sys::SCRATCH_PREFIX.len() + 36 + sys::SCRATCH_SUFFIX.len());
        for not in ["", "a", &a[1..], &a.replacen('-', "", 1), &a.replace("-4", "-g"), &format!("{a}x"), &format!("x{a}")] {
            assert!(!is_scratch_name(OsStr::new(not)), "{not}");
        }
    }
}
