//! Giving a finished item its name on Linux, where a plain rename replaces whatever has that name.

use super::ledger::names_in;
use super::scratch::{Destination, Miss};
use super::{CancelFlag, Files};
use crate::sys::{self, Dir, Id};
use std::ffi::OsStr;
use std::io;

/// A finished item that's given its name by renaming it.
pub(super) struct Rename<'a> {
    pub files: &'a Files,
    pub from_dir: &'a Dir,
    pub from: &'a OsStr,
    pub id: Id,
    pub dest: &'a Destination,
    pub folder: bool,
}

impl Rename<'_> {
    /// Rename it to `to`, never in anything's place. Three ways, for what the disk has:
    ///
    /// - A rename that fails when the name is taken.
    /// - For a file, a second name made for it, which fails when that's taken too, and then the first one removed. On a
    ///   Windows share that goes first: the rename there only looks before it goes.
    /// - An empty file or folder of FileKey's own takes the name, and the rename replaces that, once it's checked to be
    ///   still FileKey's and still empty. Between those two another program can still get in, and a crash there leaves it.
    pub fn to(&self, to: &OsStr, cancel: &CancelFlag) -> Result<(), Miss> {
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
        self.let_go();
        Ok(())
    }

    /// Remove its first name, now that it has another. If the disk won't, `Staged::publish` sees that it's still there.
    fn let_go(&self) {
        if !self.files.switches.keeps_first_names {
            let _ = self.from_dir.remove_file(self.from);
        }
    }

    /// Whether this very item has the name `to` now. If it still has its first one as well, that goes.
    fn is_at(&self, to: &OsStr) -> bool {
        let is = |dir: &Dir, name: &OsStr| dir.look(name).is_ok_and(|now| now.id == self.id);
        if !is(&self.dest.dir, to) {
            return false;
        }
        if !self.folder && is(self.from_dir, self.from) {
            self.let_go();
        }
        true
    }

    fn to_placeholder(&self, to: &OsStr, cancel: &CancelFlag) -> Result<(), Miss> {
        let (dir, folder) = (&self.dest.dir, self.folder);
        let remove = || if folder { dir.remove_dir(to) } else { dir.remove_file(to) };
        if folder {
            dir.new_dir(to)?
        } else {
            drop(dir.new_file(to)?)
        }
        let placeholder = dir.look(to).map_err(|e| {
            let _ = remove();
            Miss::Failed(e)
        })?;
        // What a server says of a file just made can change once it's closed (a WebDAV share then gives it another
        // number), so where numbers don't last an empty item of the same kind is taken for it.
        let still_ours = || {
            dir.look(to).is_ok_and(|now| {
                now.kind == placeholder.kind && (folder || now.size == 0) && (!self.dest.disk.keeps_numbers || now.id == placeholder.id)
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
        let ours = still_ours();
        let free = ours && remove().is_ok();
        // A server that won't put a folder in an empty one's place (Windows won't) takes it once the name is free.
        if folder && free && (rename().is_ok() || self.is_at(to)) {
            return Ok(());
        }
        // Something was put in the folder meanwhile, or in its place: that has the name now. (Not every disk says so.)
        let filled = || folder && dir.dir(to).and_then(|dir| names_in(&dir)).is_ok_and(|names| !names.is_empty());
        Err(if sys::is_occupied(&e) || !ours || !free && filled() { Miss::Lost } else { Miss::Failed(e) })
    }
}
