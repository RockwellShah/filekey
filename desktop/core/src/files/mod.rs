//! Locking and unlocking files and folders.
//!
//! A result lands beside what it was made from. It never replaces anything, and it only appears once it's whole: it's
//! written where nothing else can get at it, and given its name at the very end (see `scratch`). The folder it goes into is
//! held open from the start, so it lands in that very folder even when something on its path is renamed meanwhile.

mod folder;
mod ledger;
pub mod names;
mod recovery_file;
#[cfg(not(windows))]
mod rename;
mod scratch;
mod source;
#[cfg(test)]
mod tests;
mod unpack;
mod zip;

pub use ledger::Sweep;
pub use recovery_file::{
    RECOVERY_FILE_NAME, RecoveryFileContents, RecoveryFolder, StagedRecoveryFile, is_recovery_file, recovery_file_bytes,
};
pub use unpack::ZipReason;

use crate::bytes::ByteSource;
use crate::error::{Error, Result, os_message};
use crate::format::{self, FileKind, HEADER_LEN, Identity, Metadata, Namespace, OpenedFile};
use crate::sys::{self, Disk, Kind};
use names::{display_os_name, locked_name, metadata_safe_name, numbered, output_name};
use scratch::{Destination, Staged};
use source::FileSource;
use std::collections::HashSet;
use std::ffi::OsStr;
use std::io;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, SystemTime, UNIX_EPOCH};

/// Set when FileKey locks or quits. The work stops at its next piece, and what it was writing goes.
#[derive(Clone, Debug, Default)]
pub struct CancelFlag(Arc<AtomicBool>);

impl CancelFlag {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn cancel(&self) {
        self.0.store(true, Ordering::Release);
    }

    pub fn is_cancelled(&self) -> bool {
        self.0.load(Ordering::Acquire)
    }

    pub(crate) fn check(&self) -> Result<()> {
        if self.is_cancelled() {
            return Err(Error::new("cancelled", "stopped because FileKey was locked; nothing was saved"));
        }
        Ok(())
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Stage {
    /// Putting a folder into the zip that's then locked. Both numbers are 0 while it's still being looked through.
    Zipping,
    /// Locking or unlocking: how much of the source is read.
    Working,
    /// Taking an unlocked folder's files out of its zip.
    Unpacking,
}

/// How far a lock or unlock has got: `done` of `total` bytes.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Progress {
    pub stage: Stage,
    pub done: u64,
    pub total: u64,
}

/// One lock or unlock: what stops it, and who hears how far it's got.
pub struct Job<'a> {
    pub cancel: &'a CancelFlag,
    pub progress: &'a mut dyn FnMut(Progress),
}

impl Job<'_> {
    fn report(&mut self, stage: Stage, done: u64, total: u64) {
        (self.progress)(Progress { stage, done, total });
    }
}

/// Called at the moments that matter: "look" and "try" before a FileKey file is looked at and before a key is tried on it,
/// "destination" before the folder a result goes into is opened, "sync" before what's written is seen onto the disk, "read
/// back" before a recovery file is read again to check it, "publish" before a result gets its name, "placeholder" once an empty
/// item has that name, "unpack" after each file of a folder, and "published" once a result is in place. An error stops the work
/// there, but for the last.
#[doc(hidden)]
pub type Checkpoint = Box<dyn Fn(&str, &Path) -> Result<()> + Send + Sync>;

/// What the tests change, to play a disk they don't have or a crash at a bad moment. The app changes none of it.
#[doc(hidden)]
#[derive(Default)]
pub struct Switches {
    /// Every disk is taken for a network disk.
    pub network: bool,
    /// No disk has files without a name.
    pub no_unnamed_files: bool,
    /// ...or a rename that fails when a name is taken.
    pub no_exclusive_rename: bool,
    /// ...or hard links.
    pub no_links: bool,
    /// A file that gets a second name keeps the first, whatever's asked.
    pub keeps_first_names: bool,
    /// ...or puts a folder in an empty one's place.
    pub keeps_folders: bool,
    /// Every change of permissions is refused.
    pub refuse_modes: bool,
    /// No disk keeps its items' numbers.
    pub loses_numbers: bool,
    /// Every disk has Windows' rules for names.
    pub windows_names: bool,
    /// Nothing can be marked as downloaded...
    pub no_marks: bool,
    /// ...or only a folder's items can't.
    pub no_marks_in_folders: bool,
    /// A locked folder comes back as its zip.
    pub keep_zipped: bool,
    pub most_zip_entries: Option<usize>,
    /// Writing an unlocked folder's files fails, this way, once this many bytes are in.
    pub fail_write: Option<(io::ErrorKind, u64)>,
    /// How long each name takes to list.
    pub slow_list: Duration,
    pub checkpoint: Option<Checkpoint>,
}

/// Locks and unlocks files and folders.
#[derive(Default)]
pub struct Files {
    /// Where what's being worked in is recorded, so the next launch can remove what a crash or a power cut left behind.
    /// Without it (the test tool) there's no record. With it, nothing is ever written that isn't recorded first.
    ledger: Option<PathBuf>,
    /// The records of the work under way here.
    live: Mutex<HashSet<PathBuf>>,
    switches: Switches,
}

/// What decrypting a file gave.
pub enum Decrypted {
    File(Box<Unlocked>),
    /// It's a recovery file: the code it holds. Nothing was written.
    RecoveryFile(RecoveryFileContents),
}

pub struct Unlocked {
    pub output: PathBuf,
    pub file: OpenedFile,
    /// Windows was told that it (for a folder: everything in it) was downloaded, so Windows checks it before it opens. The
    /// app says so when it couldn't be. Linux has nothing like it, and there this is always true.
    pub marked: bool,
    /// It held a folder, and its zip was unpacked.
    pub is_folder: bool,
    /// It held a folder but came back as its zip: why.
    pub zip_reason: Option<ZipReason>,
}

impl Files {
    pub fn new(ledger: Option<PathBuf>) -> Self {
        Self { ledger, ..Self::default() }
    }

    #[doc(hidden)]
    pub fn with_switches(ledger: Option<PathBuf>, switches: Switches) -> Self {
        Self { ledger, switches, ..Self::default() }
    }

    fn checkpoint(&self, name: &str, at: &Path) -> Result<()> {
        self.switches.checkpoint.as_ref().map_or(Ok(()), |check| check(name, at))
    }

    fn disk(&self, item: impl sys::Open) -> io::Result<Disk> {
        let mut disk = Disk::of(item)?;
        disk.local &= !self.switches.network;
        disk.keeps_modes &= disk.local;
        disk.keeps_numbers &= disk.local && !self.switches.loses_numbers;
        if self.switches.windows_names {
            disk.names = names::NameRules::WINDOWS;
        }
        Ok(disk)
    }

    /// Give an open file or folder the permissions `mode`. Only a disk that keeps permissions can fail to: a server may let
    /// nobody change them (a NAS or a Windows share can be set up so), and then its own rules say who can read what's there,
    /// whatever FileKey asks for.
    fn set_mode(&self, item: impl sys::Open, disk: &Disk, mode: u32) -> io::Result<()> {
        let set = if self.switches.refuse_modes { Err(io::ErrorKind::PermissionDenied.into()) } else { sys::set_mode(item, mode) };
        if disk.keeps_modes { set } else { Ok(()) }
    }

    // Locking

    /// Check an item before any passkey is asked for: a file that isn't a FileKey file already, or a folder FileKey can
    /// zip whole. It fails as `lock` would.
    pub fn preflight_lock(&self, path: &Path, cancel: &CancelFlag) -> Result<()> {
        let path = full(path)?;
        if check_lockable(&path)? == Kind::Folder {
            let folder = real_folder(&path)?;
            let root = sys::Dir::open_to_list(&folder).map_err(|e| folder::folder_failure(&e, &folder))?;
            self.walk(&folder, &root, cancel, true, &mut |_| Ok(()))?;
        }
        Ok(())
    }

    /// Lock a file, or a folder as `Name.zip.filekey`. That's the form filekey.app gives folders too, and it's marked as
    /// holding a folder, so that unlocking gives the folder back (filekey.app gives the zip). Gives the new file's path.
    pub fn lock(&self, path: &Path, identity: &Identity, job: &mut Job) -> Result<PathBuf> {
        job.cancel.check()?;
        let path = full(path)?;
        let name = leaf(&path)?;
        let stored = metadata_safe_name(&name.to_string_lossy());
        if check_lockable(&path)? == Kind::Folder {
            return self.lock_folder(&path, name, stored, identity, job);
        }
        let source = FileSource::open_to_lock(self, &path)?;
        let dest = self.open_destination(&path, source.opened())?;
        self.wait_out_coarse_times(source.file(), source.opened(), job.cancel)?;
        let mime = mime_guess::from_path(&stored).first_raw().unwrap_or("application/octet-stream");
        let meta = Metadata { filename: stored, mime_type: mime.to_owned(), created_at_unix_ms: now_ms(), ..Metadata::default() };
        self.lock_source(&source, Some(name), &display(&path), &meta, source.opened().mode, &dest, identity, job)
    }

    fn lock_folder(&self, path: &Path, name: &OsStr, stored: String, identity: &Identity, job: &mut Job) -> Result<PathBuf> {
        job.report(Stage::Zipping, 0, 0);
        // A link to a folder locks the folder it leads to. The .filekey still takes the name that was picked.
        let folder = real_folder(path)?;
        // Held open from here on, so every look through it is at this very folder.
        let root = sys::Dir::open_to_list(&folder).map_err(|e| folder::folder_failure(&e, &folder))?;
        let held = root.stat().map_err(|e| folder::folder_failure(&e, &folder))?;
        let dest = self.open_destination(path, &held)?;
        // The zip holds what's in the folder, so nobody else may read it. It's made before the folder is first looked
        // through: it changes the folder it's made in, and that's in the one being locked when this was picked through a
        // link in it.
        let staged = Staged::new(self, &dest, true)?;
        let before = self.walk(&folder, &root, job.cancel, true, &mut |_| Ok(()))?;
        job.report(Stage::Zipping, 0, before.bytes);
        let zipped = self.zip_folder(&folder, &root, staged.file(), before.bytes, job)?;
        // The folder still has what the first walk found, and each file is as it was once it was read.
        let shown = display(&folder);
        let mut reader = folder::Reader::new(&shown, job.cancel);
        let mut reads = zipped.reads.iter();
        let mut kept = true;
        let after = self.walk(&folder, &root, job.cancel, false, &mut |item| {
            if kept && item.stat.kind == Kind::File {
                kept = reads.next().map_or(Ok(false), |read| reader.is_kept(item, read))?;
            }
            Ok(())
        })?;
        // And what was picked still leads to it, in the folder it's in (wherever that is by now).
        let there = dest.dir.follow(name).is_ok_and(|now| now.id == held.id);
        if zipped.summary != before || after != before || !kept || reads.next().is_some() || !there {
            return Err(folder::changed(&display(path)));
        }
        let source = FileSource::written(self, staged.file())?;
        let meta = Metadata {
            filename: stored + ".zip",
            mime_type: "application/zip".to_owned(),
            created_at_unix_ms: now_ms(),
            extras: vec![(unpack::BUNDLE_KEY.to_owned(), unpack::BUNDLE_FOLDER.to_vec())],
            ..Metadata::default()
        };
        self.lock_source(&source, None, &display(path), &meta, held.mode, &dest, identity, job)
    }

    /// `leaf`: the source's name in the folder the result goes into, which must still be its name at the end.
    #[allow(clippy::too_many_arguments)]
    fn lock_source(
        &self,
        source: &FileSource,
        leaf: Option<&OsStr>,
        shown: &str,
        meta: &Metadata,
        mode: u32,
        dest: &Destination,
        identity: &Identity,
        job: &mut Job,
    ) -> Result<PathBuf> {
        let changed =
            || Error::new("source_changed", format!("{shown} changed while it was being encrypted. Try again once it's finished saving"));
        let mut staged = Staged::new(self, dest, false)?;
        let mut out = staged.writer();
        let total = source.size();
        let encrypted = format::self_encrypt(
            identity,
            source,
            meta,
            &mut |done| {
                job.cancel.check()?;
                job.report(Stage::Working, done, total);
                Ok(())
            },
            &mut |bytes| out.write(bytes),
        );
        match encrypted {
            // It got shorter while it was read, so it changed.
            Err(e) if e.code == "source_short_read" => return Err(changed()),
            done => done?,
        }
        if !source.is_unchanged(leaf.map(|leaf| (&dest.dir, leaf)), job.cancel)? {
            return Err(changed());
        }
        staged.publish(mode & 0o666, job.cancel, &|n| locked_name(&meta.filename, n, dest.disk.names))
    }

    // Unlocking

    /// Check a file before any passkey is asked for: a FileKey file for one of `namespaces`.
    pub fn preflight_unlock(&self, path: &Path, namespaces: &[Namespace]) -> Result<()> {
        let path = full(path)?;
        self.checkpoint("look", &path)?;
        let head = require_locked(&path)?;
        let header = format::parse_header(&head)?;
        if !namespaces.iter().any(|n| n.tag() == header.tag) {
            return Err(Error::new("wrong_namespace", format!("{} was encrypted for a different FileKey site", display(&path))));
        }
        Ok(())
    }

    /// Whether `identity` opens the file: its header, its key and its description are checked, and nothing is written. It
    /// fails as `decrypt` would, with `auth_failed` for a key that isn't the file's.
    pub fn trial_open(&self, path: &Path, namespaces: &[Namespace], identity: &Identity) -> Result<OpenedFile> {
        let path = full(path)?;
        self.checkpoint("try", &path)?;
        require_locked(&path)?;
        format::open_head(&FileSource::open(&path)?, namespaces, &mut |_| Ok(identity))
    }

    /// Whether `identity` opens the file. `None` if it couldn't be read to tell, which says nothing about the key.
    pub fn opens(&self, path: &Path, namespaces: &[Namespace], identity: &Identity) -> Option<bool> {
        match self.trial_open(path, namespaces, identity) {
            Ok(_) => Some(true),
            Err(e) if is_another_key(&e) => Some(false),
            Err(_) => None,
        }
    }

    /// Decrypt a FileKey file beside itself. `identity` is asked for only once the file's header is checked.
    ///
    /// Only this user can read the result, whoever could read the locked file: that says nothing about who should read
    /// what's in it. A locked folder comes back as the folder, or as its zip when that isn't one FileKey unpacks. On Windows
    /// the result is marked as downloaded, and something from someone else that can't be doesn't come back at all. A
    /// recovery file is told apart before anything is written, and gives its code instead.
    pub fn decrypt<'i>(
        &self,
        path: &Path,
        namespaces: &[Namespace],
        identity: &mut dyn FnMut(&Namespace) -> Result<&'i Identity>,
        job: &mut Job,
    ) -> Result<Decrypted> {
        job.cancel.check()?;
        let path = full(path)?;
        require_locked(&path)?;
        let source = FileSource::open(&path)?;
        let dest = self.open_destination(&path, source.opened())?;
        let opened = format::open_head(&source, namespaces, identity)?;
        if is_recovery_file(&opened) {
            return recovery_file::read(&source, &opened, namespaces, job.cancel).map(Decrypted::RecoveryFile);
        }
        let foreign = !opened.self_encrypted;
        let mut staged = Staged::new(self, &dest, true)?;
        let mut out = staged.writer();
        let total = source.size();
        format::read_payload(
            &source,
            &opened,
            &mut |done| {
                job.cancel.check()?;
                job.report(Stage::Working, done, total);
                Ok(())
            },
            &mut |bytes| out.write(bytes),
        )?;
        // It's all decrypted and checked. Nothing is unpacked or named before that.
        let marked = !self.switches.no_marks && sys::mark_downloaded(staged.file()).is_ok();
        if foreign && !marked {
            return Err(no_marks());
        }
        let name = opened.metadata.filename.clone();
        let mut zip_reason = None;
        if !self.switches.keep_zipped && unpack::holds_folder(&opened.metadata) {
            let base = output_name(name.strip_suffix(".zip").unwrap_or(&name), dest.disk.names);
            match self.unpack_folder(staged.file(), &dest, &base, foreign, job) {
                Ok((output, marked)) => {
                    let unlocked = Unlocked { output, file: opened, marked, is_folder: true, zip_reason: None };
                    return Ok(Decrypted::File(Box::new(unlocked)));
                }
                Err(unpack::Stop::Zip(reason)) => zip_reason = Some(reason),
                Err(unpack::Stop::Failed(e)) => return Err(e),
            }
        }
        let base = output_name(&name, dest.disk.names);
        let output = staged.publish(0o600, job.cancel, &|n| numbered(&base, n))?;
        Ok(Decrypted::File(Box::new(Unlocked { output, file: opened, marked, is_folder: false, zip_reason })))
    }
}

/// Why something from someone else wasn't unlocked.
fn no_marks() -> Error {
    Error::new(
        "no_quarantine",
        "it's from someone else, and its disk can't mark what's in it as downloaded. Copy it to this computer and decrypt it there",
    )
}

/// The checks on the item itself, not on what a folder holds. Gives which of the two it is.
fn check_lockable(path: &Path) -> Result<Kind> {
    let kind = item_kind(path)?;
    if kind == Kind::File {
        let shown = display(path);
        match kind_by_head(&read_head(path)?, path) {
            FileKind::Locked { .. } | FileKind::Unsupported(_) => {
                return Err(Error::new("already_locked", format!("{shown} is already encrypted")));
            }
            FileKind::VaultPackage => return Err(Error::new("vault_package", format!("{shown} is a FileKey Vault package"))),
            FileKind::LegacyV1 => return Err(Error::new("legacy_v1", format!("{shown} was encrypted with the original FileKey"))),
            FileKind::Plain => {}
        }
    }
    Ok(kind)
}

/// Fail with words for people unless the file is one this FileKey can open. Gives its first bytes.
fn require_locked(path: &Path) -> Result<Vec<u8>> {
    let shown = display(path);
    let head = read_head(path)?;
    match kind_by_head(&head, path) {
        FileKind::Locked { .. } => Ok(head),
        FileKind::Unsupported(_) => Err(Error::new("unsupported_file", format!("{shown} is damaged, or needs a newer version of FileKey"))),
        FileKind::VaultPackage => Err(Error::new("vault_package", format!("{shown} is a FileKey Vault package. Open it in FileKey Vault"))),
        FileKind::LegacyV1 => {
            Err(Error::new("legacy_v1", format!("{shown} was encrypted with the original FileKey. Decrypt it at v1.filekey.app")))
        }
        FileKind::Plain => Err(Error::new("not_locked", format!("{shown} isn't a FileKey file"))),
    }
}

/// Whether that's what opening a file with a key that isn't its own fails with.
fn is_another_key(e: &Error) -> bool {
    matches!(e.code, "auth_failed" | "hpke_setup_failed")
}

/// What a file's first bytes and its name say it is. (Not its name as it's shown, which some characters are left out of.)
fn kind_by_head(head: &[u8], path: &Path) -> FileKind {
    format::classify(head, &path.file_name().unwrap_or(path.as_os_str()).to_string_lossy())
}

/// Whether `path` leads to a file or a folder. Pipes, sockets and devices are refused.
fn item_kind(path: &Path) -> Result<Kind> {
    let kind = sys::stat_path(path).map_err(|e| open_failure(&e, path))?.kind;
    match kind {
        Kind::File | Kind::Folder => Ok(kind),
        _ => Err(Error::new("not_a_file", format!("{} isn't a regular file or folder", display(path)))),
    }
}

fn read_head(path: &Path) -> Result<Vec<u8>> {
    crate::bytes::read_up_to(&FileSource::open(path)?, 0, HEADER_LEN)
}

/// The folder to zip: the one picked, or the one a link leads to.
fn real_folder(path: &Path) -> Result<PathBuf> {
    sys::real_path(path).map_err(|e| open_failure(&e, path))
}

/// `path` from the top of its disk, however it was given.
fn full(path: &Path) -> Result<PathBuf> {
    std::path::absolute(path).map_err(|e| open_failure(&e, path))
}

/// The last part of a path: the item's name in its folder. The top of a disk has none.
fn leaf(path: &Path) -> Result<&OsStr> {
    path.file_name().ok_or_else(folder::whole_disk)
}

fn display(path: &Path) -> String {
    display_os_name(path.file_name().unwrap_or(path.as_os_str()))
}

fn open_failure(e: &io::Error, path: &Path) -> Error {
    let code = if e.kind() == io::ErrorKind::NotFound { "not_found" } else { "open_failed" };
    Error::new(code, format!("{}: {}", display(path), os_message(e)))
}

fn write_failure(e: &io::Error, what: impl std::fmt::Display) -> Error {
    Error::new("write_failed", format!("{what}: {}", os_message(e)))
}

fn now_ms() -> u64 {
    SystemTime::now().duration_since(UNIX_EPOCH).map_or(0, |since| since.as_millis() as u64)
}
