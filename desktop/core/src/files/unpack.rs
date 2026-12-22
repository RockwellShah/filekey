//! Unlocking a locked folder: the zip it was locked as becomes the folder again.
//!
//! The lock marks the file as holding a folder. Its zip is decrypted and checked whole, and only then is the folder built,
//! in a scratch folder beside where it goes, and renamed into place, so it appears complete or not at all. A zip that
//! can't be unpacked exactly as it is comes back as the zip instead, with the reason: never a folder that differs from what
//! was locked. The mark only says how to read the file. One from someone else can carry it too, so every check applies to
//! every file, and a few more to those.

use super::ledger::FOLDER;
use super::scratch::{Destination, ScratchFolder};
use super::source::write_at;
use super::zip::{ZipEntry, ZipFile, read_folder_zip};
use super::{Files, Job, Stage, write_failure};
use crate::error::{Error, os_message};
use crate::format::Metadata;
use crate::sys::{self, Dir, Kind};
use std::collections::HashMap;
use std::collections::hash_map::Entry as Slot;
use std::ffi::{OsStr, OsString};
use std::fs::File;
use std::io;
use std::path::PathBuf;

/// What a folder's lock adds to the file's description. Its one value means for good: a zip of stored entries under one
/// top folder. filekey.app keeps what it doesn't know in a description, and goes on giving the zip.
pub(super) const BUNDLE_KEY: &str = "app.filekey.bundle";
pub(super) const BUNDLE_FOLDER: &[u8] = b"folder";

pub(super) fn holds_folder(m: &Metadata) -> bool {
    m.mime_type == "application/zip" && m.filename.ends_with(".zip") && m.extra(BUNDLE_KEY) == Some(BUNDLE_FOLDER)
}

/// Why a locked folder came back as its zip.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ZipReason {
    pub code: &'static str,
    /// It follows "came back as a zip because".
    pub message: &'static str,
    /// Which check it was, for the tests and the log. The app doesn't show it.
    pub detail: String,
}

impl ZipReason {
    pub(super) const UNSAFE_NAME: Self = Self::new("unsafe_name", "a name in it isn't safe to use");
    pub(super) const SAME_NAME: Self = Self::new("same_name", "two of the items in it would have the same name here");
    pub(super) const LINKS: Self = Self::new("links", "it came from someone else and has links in it");
    pub(super) const NO_LINKS_HERE: Self = Self::new(
        "no_links_here",
        if cfg!(windows) {
            "it has links in it, which FileKey can't make on Windows"
        } else {
            "it has links in it, which this disk can't hold"
        },
    );
    pub(super) const NOT_UNPACKABLE: Self = Self::new("not_unpackable", "FileKey can't unpack this kind of zip");
    pub(super) const CHECKSUM: Self = Self::new("checksum", "part of it is damaged");
    pub(super) const DISK_NAME: Self = Self::new("disk_name", "this disk can't hold one of the names in it");
    pub(super) const NO_SPACE: Self = Self::new("no_space", "there isn't room on this disk to unpack it");
    pub(super) const NO_MARKS: Self = Self::new("quarantine", "this disk can't mark the files in it as downloaded");
    pub(super) const NO_FOLDERS: Self = Self::new("no_folders", "the folder it's in doesn't allow new folders");

    const fn new(code: &'static str, message: &'static str) -> Self {
        Self { code, message, detail: String::new() }
    }

    pub(super) fn with(self, detail: impl Into<String>) -> Self {
        Self { detail: detail.into(), ..self }
    }
}

/// Why unpacking stopped: the zip can't be unpacked, and comes back, or the whole unlock failed.
#[derive(Debug)]
pub(super) enum Stop {
    Zip(ZipReason),
    Failed(Error),
}

impl From<ZipReason> for Stop {
    fn from(reason: ZipReason) -> Self {
        Self::Zip(reason)
    }
}

impl From<Error> for Stop {
    fn from(e: Error) -> Self {
        Self::Failed(e)
    }
}

type Result<T> = std::result::Result<T, Stop>;

/// An item in the folder that's being built. A folder that only the names of things in it imply is one too: filekey.app's
/// zips list only empty ones.
struct Node<'z> {
    kind: Kind,
    entry: Option<&'z ZipEntry>,
    /// What's in it, in the zip's order, and where each name is in that.
    children: Vec<(&'z [u8], Node<'z>)>,
    places: HashMap<&'z [u8], usize>,
}

impl<'z> Node<'z> {
    fn new(kind: Kind, entry: Option<&'z ZipEntry>) -> Self {
        Self { kind, entry, children: Vec::new(), places: HashMap::new() }
    }
}

/// The zip's folder as a tree, and how many items it has. Two items with one name refuse the zip, and so does anything
/// inside a file or a link, and more than twice as many items as a zip may have entries. (One name can imply up to 99
/// folders.)
fn build_tree<'z>(entries: &'z [ZipEntry], most: usize, job: &Job) -> Result<(Node<'z>, usize)> {
    let mut root = Node::new(Kind::Folder, None);
    let mut items = 1;
    let mut count = || {
        items += 1;
        if items > 2 * most { Err(ZipReason::NOT_UNPACKABLE.with(format!("more than {} items", 2 * most))) } else { Ok(()) }
    };
    for (i, entry) in entries.iter().enumerate() {
        if i % 4096 == 0 {
            job.cancel.check()?;
        }
        let same_name = || Stop::Zip(ZipReason::SAME_NAME.with(format!("entry {i}: a name already used")));
        let mut node = &mut root;
        let mut parts = entry.parts().peekable();
        if parts.peek().is_none() {
            if node.entry.replace(entry).is_some() {
                return Err(same_name());
            }
            continue;
        }
        while let Some(part) = parts.next() {
            let last = parts.peek().is_none();
            let at = match node.places.entry(part) {
                Slot::Occupied(place) => {
                    let at = *place.get();
                    let there = &mut node.children[at].1;
                    match there.kind {
                        Kind::Folder if !last => {}
                        // A folder that an earlier name implied, listed now.
                        Kind::Folder if entry.kind == Kind::Folder && there.entry.is_none() => there.entry = Some(entry),
                        Kind::Link if !last => return Err(ZipReason::UNSAFE_NAME.with(format!("entry {i}: inside a link")).into()),
                        _ => return Err(same_name()),
                    }
                    at
                }
                Slot::Vacant(place) => {
                    count()?;
                    let new = if last { Node::new(entry.kind, Some(entry)) } else { Node::new(Kind::Folder, None) };
                    place.insert(node.children.len());
                    node.children.push((part, new));
                    node.children.len() - 1
                }
            };
            node = &mut node.children[at].1;
        }
    }
    Ok((root, items))
}

impl Files {
    /// Build the folder a decrypted zip holds, and put it in the destination as `base`, or `base (2)` and so on. Gives where
    /// it is, and whether everything in it is marked as downloaded.
    pub(super) fn unpack_folder(
        &self,
        zip: &File,
        dest: &Destination,
        base: &str,
        foreign: bool,
        job: &mut Job,
    ) -> Result<(PathBuf, bool)> {
        let zip = ZipFile::new(zip)?;
        let most = self.most_zip_entries();
        let entries = read_folder_zip(&zip, foreign, most, job.cancel)?;
        if entries.iter().any(|e| e.kind == Kind::Link) {
            // In your own files links come back exactly as they were. In one from someone else, where a link leads can't be
            // trusted.
            if foreign {
                return Err(ZipReason::LINKS.into());
            }
            if !sys::MAKES_LINKS {
                return Err(ZipReason::NO_LINKS_HERE.into());
            }
        }
        let (tree, items) = build_tree(&entries, most, job)?;
        let scratch = match ScratchFolder::new(self, dest)? {
            Ok(scratch) => scratch,
            // It can still take the zip.
            Err(e) => return Err(ZipReason::NO_FOLDERS.with(e.to_string()).into()),
        };
        let total = entries.iter().map(|e| e.size).sum();
        let mut unpacker =
            Unpacker { files: self, zip: &zip, dest, scratch: &scratch, foreign, job, total, done: 0, unmarked: 0, buf: vec![0; 1 << 20] };
        match unpacker.build(&tree, &entries, items) {
            Ok(built) => {
                let marked = unpacker.unmarked == 0;
                let output = scratch.publish(built, job.cancel, &|n| if n > 1 { format!("{base} ({n})") } else { base.to_owned() })?;
                Ok((output, marked))
            }
            Err(stop) => {
                if let Stop::Zip(_) = stop {
                    scratch.clear();
                }
                Err(stop)
            }
        }
    }
}

/// Builds the folder. Everything is made new, one name at a time, in folders that this made and holds open, and never
/// through a link. A name the disk takes for one it has already (A and a where case doesn't count, or two spellings of one
/// accented name) refuses the zip.
struct Unpacker<'a, 'j, 'c> {
    files: &'a Files,
    zip: &'a ZipFile<'a>,
    dest: &'a Destination,
    scratch: &'a ScratchFolder<'a>,
    foreign: bool,
    job: &'j mut Job<'c>,
    total: u64,
    done: u64,
    /// How many items couldn't be marked as downloaded.
    unmarked: usize,
    buf: Vec<u8>,
}

impl Unpacker<'_, '_, '_> {
    fn build(&mut self, tree: &Node, entries: &[ZipEntry], items: usize) -> Result<Dir> {
        for (i, entry) in entries.iter().enumerate() {
            // A disk with Windows' rules changes some names, or can't open them again.
            if !entry.parts().all(|part| std::str::from_utf8(part).is_ok_and(|part| self.dest.disk.names.allow(part))) {
                return Err(ZipReason::DISK_NAME.with(format!("entry {i}")).into());
            }
        }
        self.check_room(entries, items)?;
        self.report();
        // On Windows a folder that's moved keeps the rules it got where it was made, so this one has its own.
        let made = self.scratch.dir().new_private_dir(OsStr::new(FOLDER), false);
        let built = self.open_new(made, self.scratch.dir(), OsStr::new(FOLDER))?;
        self.fill(tree, &built)?;
        self.finish_folder(&built, tree.entry);
        if self.foreign && self.unmarked > 0 {
            return Err(ZipReason::NO_MARKS.with(format!("{} items", self.unmarked)).into());
        }
        built.sync_disk().map_err(|e| self.failure(&e, "can't save it"))?;
        Ok(built)
    }

    /// Refuse to start on what the disk can't hold: every file rounded up to a piece of the disk, and a piece for every
    /// item.
    fn check_room(&self, entries: &[ZipEntry], items: usize) -> Result<()> {
        let piece = self.scratch.dir().block_size().max(4096);
        let need = entries.iter().fold(items as u64 * piece, |sum, e| sum.saturating_add(e.size.div_ceil(piece) * piece));
        match self.scratch.dir().free_space(self.dest.disk.local) {
            Some(free) if free < need => Err(ZipReason::NO_SPACE.with(format!("needs {need} bytes, {free} free")).into()),
            _ => Ok(()),
        }
    }

    fn report(&mut self) {
        self.job.report(Stage::Unpacking, self.done, self.total);
    }

    fn fill(&mut self, node: &Node, dir: &Dir) -> Result<()> {
        // Links come last, so nothing is ever made through one.
        for links in [false, true] {
            for (name, child) in node.children.iter().filter(|(_, child)| (child.kind == Kind::Link) == links) {
                self.job.cancel.check()?;
                let name = file_name(name)?;
                match (child.kind, child.entry) {
                    (Kind::Folder, entry) => {
                        let inner = self.open_new(dir.new_dir(&name), dir, &name)?;
                        self.fill(child, &inner)?;
                        self.finish_folder(&inner, entry);
                    }
                    (Kind::Link, Some(entry)) => self.new_link(dir, &name, entry)?,
                    (_, Some(entry)) => self.new_file(dir, &name, entry)?,
                    (_, None) => {}
                }
            }
        }
        Ok(())
    }

    /// Open the folder `name` in `dir`, which was just `made`.
    fn open_new(&self, made: io::Result<()>, dir: &Dir, name: &OsStr) -> Result<Dir> {
        made.map_err(|e| self.cannot_make(&e, "can't make a folder"))?;
        let made = dir.dir(name).map_err(|e| write_failure(&e, "can't open a folder it made"))?;
        self.files.set_mode(&made, &self.dest.disk, 0o700).map_err(|e| write_failure(&e, "can't set a folder's permissions"))?;
        Ok(made)
    }

    /// A folder's time and attributes, once everything in it is made. (Making something in a folder changes its time.)
    fn finish_folder(&self, dir: &Dir, entry: Option<&ZipEntry>) {
        let Some(entry) = entry else { return };
        if !self.foreign {
            let _ = sys::set_dos(dir, entry.dos);
        }
        if let Some(at) = entry.modified() {
            let _ = sys::set_modified(dir, at);
        }
    }

    fn new_file(&mut self, dir: &Dir, name: &OsStr, entry: &ZipEntry) -> Result<()> {
        let file = dir.new_file(name).map_err(|e| self.cannot_make(&e, "can't make a file"))?;
        let mut crc = crc32fast::Hasher::new();
        let mut at = 0;
        while at < entry.size {
            self.job.cancel.check()?;
            let n = usize::try_from(entry.size - at).unwrap_or(usize::MAX).min(self.buf.len());
            if let Some((kind, after)) = self.files.switches.fail_write
                && self.done + n as u64 > after
            {
                return Err(self.failure(&kind.into(), "can't write a file"));
            }
            self.zip.fill(entry.data_start + at, &mut self.buf[..n])?;
            crc.update(&self.buf[..n]);
            write_at(&file, at, &self.buf[..n]).map_err(|e| self.failure(&e, "can't write a file"))?;
            at += n as u64;
            self.done += n as u64;
            self.report();
        }
        if crc.finalize() != entry.crc {
            return Err(ZipReason::CHECKSUM.with("a file").into());
        }
        // One from someone else comes back as a file nobody can run until they say so. Windows asks about those itself.
        let mode = if entry.executes && !self.foreign { 0o700 } else { 0o600 };
        self.files.set_mode(&file, &self.dest.disk, mode).map_err(|e| write_failure(&e, "can't set a file's permissions"))?;
        let switches = &self.files.switches;
        if switches.no_marks || switches.no_marks_in_folders || sys::mark_downloaded(&file).is_err() {
            self.unmarked += 1;
        }
        if !self.foreign {
            let _ = sys::set_dos(&file, entry.dos);
        }
        if let Some(at) = entry.modified() {
            let _ = sys::set_modified(&file, at);
        }
        sys::close_one_of_many(file).map_err(|e| self.failure(&e, "can't save a file"))?;
        self.files.checkpoint("unpack", self.scratch.path())?;
        Ok(())
    }

    fn new_link(&mut self, dir: &Dir, name: &OsStr, entry: &ZipEntry) -> Result<()> {
        let target = self.zip.read(entry.data_start, entry.size as usize)?;
        if crc32fast::hash(&target) != entry.crc {
            return Err(ZipReason::CHECKSUM.with("a link").into());
        }
        if target.contains(&0) {
            return Err(ZipReason::UNSAFE_NAME.with("a link to a name with NUL in it").into());
        }
        // The folder it's in is FileKey's own and takes files, so it's the links the disk can't hold. (Each says so its own way.)
        dir.new_link(&target, name).map_err(|e| {
            if sys::is_full(&e) { self.failure(&e, "can't make a link") } else { ZipReason::NO_LINKS_HERE.with(os_message(&e)).into() }
        })?;
        if let Some(at) = entry.modified() {
            let _ = dir.set_link_modified(name, at);
        }
        self.done += entry.size;
        self.report();
        Ok(())
    }

    /// Some disks say of a name they can't hold that there's no such thing.
    fn cannot_make(&self, e: &io::Error, what: &str) -> Stop {
        if sys::is_gone(e) { ZipReason::DISK_NAME.with(format!("{what}: {e}")).into() } else { self.failure(e, what) }
    }

    /// What a failure to make or write something means. A name the disk took for one it has, one it can't hold, and no room
    /// are the zip's. Anything else is the unlock's.
    fn failure(&self, e: &io::Error, what: &str) -> Stop {
        if sys::is_taken(e) {
            ZipReason::SAME_NAME.with(what).into()
        } else if sys::is_bad_name(e) {
            ZipReason::DISK_NAME.with(format!("{what}: {e}")).into()
        } else if sys::is_full(e) {
            ZipReason::NO_SPACE.with(what).into()
        } else {
            write_failure(e, what).into()
        }
    }
}

fn file_name(name: &[u8]) -> Result<OsString> {
    sys::name_from_bytes(name).ok_or_else(|| ZipReason::DISK_NAME.with("a name this system can't write").into())
}
