//! Looking through a folder, and zipping it.
//!
//! A folder is locked as a zip that FileKey makes itself, in the one form its unlock reads back (see `unpack`). It's
//! stored, not compressed: it's encrypted next, and big folders are mostly photos, video and other files that don't
//! compress. It has an entry for every item: the folder first, then what's in each folder sorted by name, each folder's
//! contents right after it. Links are kept as links. A file with two names is stored under both.
//!
//! The folder is looked through three times: to check it, to zip it, and once more after. All three must find the same
//! things, or it changed meanwhile and nothing is saved.

use super::names::{display_name, display_os_name};
use super::scratch::is_scratch_name;
use super::source::{Trust, read_at};
use super::zip::{self, MAX_DEPTH, MAX_DIRECTORY, MAX_LINK, MAX_NAME, ZipWriter};
use super::{CancelFlag, Files, Job, Stage, display};
use crate::error::{Error, Result, os_message};
use crate::sys::{self, Dir, Disk, Kind, Reading, Stat, Time};
use sha2::{Digest, Sha256};
use std::collections::HashMap;
use std::ffi::{OsStr, OsString};
use std::fs::File;
use std::io;
use std::path::Path;
use unicode_normalization::UnicodeNormalization;

/// Something found in a folder.
pub(super) struct Item<'a> {
    /// Its name in the zip: the top folder's name, then a slash and a name for each step down, and a slash at the end for a
    /// folder.
    pub zip_name: &'a [u8],
    pub stat: Stat,
    /// The folder it's in, and its name there. The top folder has neither.
    pub place: Option<(&'a Dir, &'a OsStr)>,
    /// The disk it's on. One that nothing is known of is taken for a network disk.
    pub disk: Option<Disk>,
}

impl Item<'_> {
    fn is_local(&self) -> bool {
        self.disk.is_some_and(|disk| disk.local)
    }
}

pub(super) type Visit<'v> = &'v mut dyn FnMut(&Item) -> Result<()>;

/// What a look through a folder found: a digest of every item (its name, what it is, its size and when it was modified),
/// how many bytes the files in it have, and how many items there are, the top folder included.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(super) struct Summary {
    digest: [u8; 32],
    pub bytes: u64,
    items: usize,
}

pub(super) struct Zipped {
    pub summary: Summary,
    /// Each file as it went in the zip, in the order they were found.
    pub reads: Vec<Read>,
}

/// A file that was read: its times then, one of which nobody can set back, and the checksum of what was in it.
pub(super) struct Read {
    modified: Time,
    changed: Time,
    sum: u32,
}

/// Reads the files of the folder called `shown`.
pub(super) struct Reader<'a> {
    shown: &'a str,
    cancel: &'a CancelFlag,
    buf: Vec<u8>,
}

impl<'a> Reader<'a> {
    pub fn new(shown: &'a str, cancel: &'a CancelFlag) -> Self {
        Self { shown, cancel, buf: vec![0u8; 1 << 20] }
    }

    /// Give `take` the file's `size` bytes, piece by piece. Gives their checksum.
    fn read(&mut self, file: &File, name: &OsStr, size: u64, take: &mut dyn FnMut(&[u8]) -> Result<()>) -> Result<u32> {
        let mut sum = crc32fast::Hasher::new();
        let mut at = 0;
        while at < size {
            self.cancel.check()?;
            let want = usize::try_from(size - at).unwrap_or(usize::MAX).min(self.buf.len());
            let n = read_at(file, at, &mut self.buf[..want]).map_err(|e| item_failure(&e, name, self.shown))?;
            if n < want {
                return Err(changed(self.shown)); // it got shorter
            }
            sum.update(&self.buf[..n]);
            take(&self.buf[..n])?;
            at += n as u64;
        }
        Ok(sum.finalize())
    }

    fn reads_as(&mut self, file: &File, name: &OsStr, size: u64, sum: u32) -> Result<bool> {
        Ok(self.read(file, name, size, &mut |_| Ok(()))? == sum)
    }

    /// Whether a file found after it was read is still as it was then: so a change is caught whenever it was made, even with
    /// the file's other time put back.
    pub fn is_kept(&mut self, item: &Item, read: &Read) -> Result<bool> {
        if (item.stat.modified, item.stat.changed) == (read.modified, read.changed) {
            return Ok(true);
        }
        // A server may have settled its times since, so there it's read again.
        let Some((dir, name)) = item.place.filter(|_| !item.is_local()) else { return Ok(false) };
        let reading = dir.read_file(name).map_err(|e| item_failure(&e, name, self.shown))?;
        self.reads_as(&reading.file, name, item.stat.size, read.sum)
    }
}

impl Files {
    pub(super) fn most_zip_entries(&self) -> usize {
        self.switches.most_zip_entries.unwrap_or(zip::MAX_ENTRIES)
    }

    /// Look through `folder`, held open as `root`, and give `visit` each item as it's found. Links aren't followed.
    ///
    /// Anything the zip can't hold, or that an unlock couldn't give back as it was, ends it with an error that names the
    /// item. So does a folder that can't be read through, so a folder never looks emptier than it is. With `check`, so does
    /// anything FileKey isn't allowed to open, before a byte of it is read.
    pub(super) fn walk(&self, folder: &Path, root: &Dir, cancel: &CancelFlag, check: bool, visit: Visit) -> Result<Summary> {
        let name = folder.file_name().ok_or_else(whole_disk)?;
        let shown = display_os_name(name);
        let name = sys::name_bytes(name).ok_or_else(|| Error::new("unreadable_name", format!("FileKey can't read {shown}'s name")))?;
        if !fits_some_disk(name) {
            return Err(Error::new("name_too_long", format!("{shown}'s name is too long to encrypt")));
        }
        if check {
            root.may_read(OsStr::new("."), true).map_err(|e| folder_failure(&e, folder))?;
        }
        let top = root.stat().map_err(|e| folder_failure(&e, folder))?;
        if root.is_disk_top() {
            return Err(whole_disk());
        }
        let mut walk = Walk {
            files: self,
            shown: &shown,
            cancel,
            check,
            visit,
            hash: Sha256::new(),
            bytes: 0,
            items: 0,
            seen: 0,
            offset: 0,
            directory: 0,
            disks: HashMap::new(),
        };
        let path = [name, b"/"].concat();
        walk.ask_disk(&top, root);
        walk.add(&path, top, None)?;
        walk.inside(root, &path, None, 2)?;
        cancel.check()?;
        Ok(Summary { digest: walk.hash.finalize().into(), bytes: walk.bytes, items: walk.items })
    }

    /// Zip the folder into `file`, a new, empty one. Each file must be the one that's found, and stay as it was until its
    /// last byte is in.
    pub(super) fn zip_folder(&self, folder: &Path, root: &Dir, file: &File, total: u64, job: &mut Job) -> Result<Zipped> {
        let shown = display(folder);
        let cancel = job.cancel;
        let mut out = ZipWriter::new(file);
        let mut reader = Reader::new(&shown, cancel);
        let mut reads = Vec::new();
        let mut done = 0;
        let summary = self.walk(folder, root, cancel, false, &mut |item| {
            let Some((dir, name)) = item.place else { return out.add_folder(item) };
            match item.stat.kind {
                Kind::File => {
                    out.start_file(item)?;
                    let read = self.copy_file(dir, name, item, &mut reader, &mut |bytes| {
                        out.write(bytes)?;
                        done += bytes.len() as u64;
                        job.report(Stage::Zipping, done, total);
                        Ok(())
                    })?;
                    reads.push(read);
                    out.finish_file()
                }
                Kind::Link => {
                    let target = dir.read_link(name).map_err(|e| item_failure(&e, name, &shown))?;
                    match target.len() {
                        0 => Err(changed(&shown)),
                        1..=MAX_LINK => out.add_link(item, &target),
                        _ => Err(link_too_long(&shown, name)),
                    }
                }
                _ => out.add_folder(item),
            }
        })?;
        out.finish()?;
        Ok(Zipped { summary, reads })
    }

    /// Read a file that was found, piece by piece. It must be the very one, as it was then, from before its first byte is
    /// read until after its last.
    fn copy_file(
        &self,
        dir: &Dir,
        name: &OsStr,
        found: &Item,
        reader: &mut Reader,
        write: &mut dyn FnMut(&[u8]) -> Result<()>,
    ) -> Result<Read> {
        let shown = reader.shown;
        let failure = |e: io::Error| item_failure(&e, name, shown);
        let Reading { file, in_use } = dir.read_file(name).map_err(failure)?;
        let opened = sys::stat(&file).map_err(failure)?;
        let trust = Trust { local: found.is_local(), in_use };
        // (Nothing is read yet, so when its times don't tell there's nothing to compare, and nothing to mix up.)
        let same = trust.is_unchanged(&found.stat, &opened) != Some(false);
        if opened.kind != Kind::File || opened.id != found.stat.id || opened.mode != found.stat.mode || !same {
            return Err(changed(shown));
        }
        self.wait_out_coarse_times(&file, &opened, reader.cancel)?;
        let sum = reader.read(&file, name, opened.size, write)?;
        let end = sys::stat(&file).map_err(|_| changed(shown))?;
        if !trust.is_unchanged(&opened, &end).map_or_else(|| reader.reads_as(&file, name, opened.size, sum), Ok)? {
            return Err(changed(shown));
        }
        Ok(Read { modified: end.modified, changed: end.changed, sum })
    }
}

struct Walk<'a> {
    files: &'a Files,
    /// The folder's name, to show.
    shown: &'a str,
    cancel: &'a CancelFlag,
    check: bool,
    visit: Visit<'a>,
    hash: Sha256,
    bytes: u64,
    items: usize,
    seen: usize,
    /// Where the zip's next entry starts, and how long its directory is so far, for its limits.
    offset: u64,
    directory: u64,
    /// The disks that the folders found so far are on.
    disks: HashMap<u64, Disk>,
}

impl Walk<'_> {
    fn add(&mut self, zip_name: &[u8], stat: Stat, place: Option<(&Dir, &OsStr)>) -> Result<()> {
        let item = Item { zip_name, stat, place, disk: self.disks.get(&stat.id.disk).copied() };
        let st = &item.stat;
        let size = if st.kind == Kind::Folder { 0 } else { st.size };
        let sizes = zip::entry_sizes(item.zip_name.len(), size, self.offset);
        self.items += 1;
        self.offset += sizes.local + size;
        self.directory += sizes.central;
        if self.items > self.files.most_zip_entries() || self.directory > MAX_DIRECTORY {
            return Err(too_many_items(self.shown));
        }
        self.hash.update(item.zip_name);
        self.hash.update([0]);
        // Not a folder's size: that's the disk's own affair, and NTFS-3G says another one once it has read it again.
        self.hash.update(u64::from(st.mode).to_le_bytes());
        self.hash.update(size.to_le_bytes());
        // A server may still settle these times.
        if item.is_local() {
            self.hash.update(st.modified.seconds.to_le_bytes());
            self.hash.update(st.modified.nanos.to_le_bytes());
        }
        // Elsewhere an item may have another number whenever it's asked for.
        if item.disk.is_some_and(|disk| disk.keeps_numbers) {
            self.hash.update(st.id.disk.to_le_bytes());
            self.hash.update(st.id.item.to_le_bytes());
        }
        if st.kind == Kind::File {
            self.bytes += size;
        }
        (self.visit)(&item)
    }

    /// Learn about the disk that the open folder `dir` is on, unless it's known already.
    fn ask_disk(&mut self, stat: &Stat, dir: &Dir) {
        if !self.disks.contains_key(&stat.id.disk)
            && let Ok(disk) = self.files.disk(dir)
        {
            self.disks.insert(stat.id.disk, disk);
        }
    }

    /// Everything in the folder `dir`, called `prefix` in the zip and `leaf` in the folder it's in. `parts`: how many parts
    /// the names in it have.
    fn inside(&mut self, dir: &Dir, prefix: &[u8], leaf: Option<&OsStr>, parts: usize) -> Result<()> {
        for name in self.names(dir, leaf)? {
            self.seen += 1;
            if self.seen.is_multiple_of(256) {
                self.cancel.check()?;
            }
            let name = name.as_os_str();
            let shown = self.shown;
            let failure = |e: io::Error| item_failure(&e, name, shown);
            let refusal = |code, what| Err(Error::new(code, contains(shown, name, what)));
            let st = dir.look(name).map_err(failure)?;
            if sys::is_system_link(&st) || is_scratch_name(name) {
                continue;
            }
            match st.kind {
                Kind::Other => return refusal("not_a_file", "which isn't a regular file or folder"),
                Kind::Link if !sys::MAKES_LINKS => return refusal("has_links", "a link, and FileKey can't encrypt those on Windows"),
                _ => {}
            }
            let Some(text) = sys::name_bytes(name) else { return refusal("unreadable_name", "whose name FileKey can't read") };
            if !fits_some_disk(text) {
                return refusal("name_too_long", "whose name is too long to encrypt");
            }
            if parts > MAX_DEPTH {
                return refusal("too_deep", "which is nested too deep to encrypt");
            }
            let mut path = [prefix, text].concat();
            if st.kind == Kind::Folder {
                path.push(b'/');
            }
            if path.len() > MAX_NAME {
                return refusal("name_too_long", "whose path is too long to encrypt");
            }
            if st.kind == Kind::Link && st.size > MAX_LINK as u64 {
                return Err(link_too_long(shown, name));
            }
            if self.check && st.kind != Kind::Link {
                dir.may_read(name, st.kind == Kind::Folder).map_err(failure)?;
            }
            let place = Some((dir, name));
            if st.kind == Kind::Folder {
                let inner = dir.dir(name).map_err(failure)?;
                if inner.stat().map_err(failure)?.id != st.id {
                    return Err(changed(shown));
                }
                // Another disk can be mounted here, and only what's in it is on that.
                self.ask_disk(&st, &inner);
                self.add(&path, st, place)?;
                self.inside(&inner, &path, Some(name), parts + 1)?;
            } else {
                self.add(&path, st, place)?;
            }
        }
        Ok(())
    }

    /// The names in a folder, sorted by their bytes. A huge folder can't fill the memory with them before a limit sees it.
    fn names(&self, dir: &Dir, leaf: Option<&OsStr>) -> Result<Vec<OsString>> {
        let most = self.files.most_zip_entries();
        let slow = self.files.switches.slow_list;
        let mut names = Vec::new();
        let listed = dir.list(|name| {
            // Listing a big folder on a slow disk can take a while.
            self.cancel.check()?;
            if !slow.is_zero() {
                std::thread::sleep(slow);
            }
            if names.len() == most {
                return Err(Listing::Stop(too_many_items(self.shown)));
            }
            names.push(name);
            Ok(())
        });
        listed.map_err(|stop| match stop {
            Listing::Stop(e) => e,
            Listing::Disk(e) => match leaf {
                Some(leaf) => item_failure(&e, leaf, self.shown),
                None => folder_failure_named(&e, self.shown),
            },
        })?;
        self.cancel.check()?;
        names.sort_unstable_by(|a, b| a.as_encoded_bytes().cmp(b.as_encoded_bytes()));
        Ok(names)
    }
}

/// Why a listing ended early.
enum Listing {
    Stop(Error),
    Disk(io::Error),
}

impl From<Error> for Listing {
    fn from(e: Error) -> Self {
        Self::Stop(e)
    }
}

impl From<io::Error> for Listing {
    fn from(e: io::Error) -> Self {
        Self::Disk(e)
    }
}

/// Whether some disk can hold a name. Those of a Mac and of Windows have room for 255 UTF-16 units of it, and one with less
/// says so when it's asked to make it.
pub(super) fn fits_some_disk(name: &[u8]) -> bool {
    std::str::from_utf8(name).map_or(name.len() <= 255, |name| name.nfc().map(char::len_utf16).sum::<usize>() <= 255)
}

/// What's said about something in a folder that's being locked.
fn contains(folder: &str, name: &OsStr, what: &str) -> String {
    format!("{folder} contains {}, {what}", display_name(&name.to_string_lossy()))
}

fn link_too_long(folder: &str, name: &OsStr) -> Error {
    Error::new("name_too_long", contains(folder, name, "a link too long to encrypt"))
}

fn too_many_items(folder: &str) -> Error {
    Error::new("too_many_items", format!("{folder} has too many items to encrypt as one folder. Encrypt the folders in it one at a time"))
}

pub(super) fn changed(folder: &str) -> Error {
    Error::new("source_changed", format!("{folder} changed while it was being encrypted. Try again once it's finished changing"))
}

pub(super) fn whole_disk() -> Error {
    Error::new("not_a_file", "FileKey can't encrypt a whole disk")
}

/// Why the folder itself can't be looked through.
pub(super) fn folder_failure(e: &io::Error, folder: &Path) -> Error {
    folder_failure_named(e, &display(folder))
}

fn folder_failure_named(e: &io::Error, folder: &str) -> Error {
    if sys::is_gone(e) {
        changed(folder)
    } else if sys::is_denied(e) {
        Error::new("open_failed", format!("FileKey isn't allowed to open {folder}"))
    } else {
        Error::new("open_failed", format!("FileKey couldn't read {folder}: {}", os_message(e)))
    }
}

/// Why something in the folder can't be read: it's gone since it was found (so the folder changed), it isn't FileKey's to
/// open, or there's trouble with the disk.
fn item_failure(e: &io::Error, name: &OsStr, folder: &str) -> Error {
    if sys::is_gone(e) {
        changed(folder)
    } else if sys::is_denied(e) {
        Error::new("open_failed", contains(folder, name, "which FileKey isn't allowed to open"))
    } else {
        Error::new("open_failed", contains(folder, name, &format!("which FileKey couldn't read: {}", os_message(e))))
    }
}
