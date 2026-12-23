//! Recovery files: a passkey's recovery code, kept in an ordinary FileKey file that a second passkey opens, the backup key.
//! Someone who loses their passkey opens it with that, and the code in it opens everything the passkey did.
//!
//! Nothing about the format changes: it's a self-encrypted file, marked by an extra in its description whose value is the
//! code (SPEC 4.6.6). Its contents are text for people, with the 24 words on a line of their own, so an app that doesn't
//! know the mark still gives them the code.
//!
//! FileKey never writes the code in plain form. The file is built in memory, written where nothing else sees it, checked
//! with a fresh answer from the backup key, and only then named, in one step that never replaces a file. Decrypting one
//! shows the code in a window instead of saving the text.

use super::scratch::{Destination, Staged};
use super::source::FileSource;
use super::{CancelFlag, Files, display, full, is_another_key, locked_name, now_ms, open_failure, require_locked, sys};
use crate::bytes::{ByteSource, MemorySource, decode_utf8_strict};
use crate::error::{Error, Result};
use crate::format::{self, Identity, Metadata, Namespace, OpenedFile, SUITE_SELF};
use crate::recovery;
use std::path::{Path, PathBuf};
use subtle::ConstantTimeEq;
use zeroize::Zeroizing;

/// Marks a recovery file. Its value is the code in its `fkeyrec1` form.
const KEY: &str = "filekey.recovery-code";
/// FileKey's own are well under 1 KiB.
const LIMIT: usize = 4096;
/// The name stored in a recovery file. It's saved under that with .filekey added, and a number when it's taken.
pub const RECOVERY_FILE_NAME: &str = "FileKey recovery code.txt";

/// What a recovery file holds, once FileKey has checked it.
pub struct RecoveryFileContents {
    /// The one its code restores: the main passkey's.
    pub identity: Identity,
    pub words: Zeroizing<String>,
}

fn damaged() -> Error {
    Error::new("recovery_damaged", "it's a recovery file, but it's damaged")
}

fn wrong_folder() -> Error {
    Error::new(
        "recovery_folder",
        "FileKey can't save a recovery file there. Choose a folder on this computer; you can copy the file to the drive afterward",
    )
}

/// Only the line with the words is fixed for good (24 lowercase words with single spaces, on a line of their own). The rest
/// may change between versions.
fn text(words: &str, passkey_code: &str) -> Zeroizing<String> {
    Zeroizing::new(format!(
        "FileKey recovery code\n\
         For the passkey with code {passkey_code}\n\
         \n\
         {words}\n\
         \n\
         To use it, open FileKey for Mac, Windows or Linux and choose Recovery > Decrypt with Recovery Code, or open the offline recovery \
         tool at filekey.app/recover.html, and type in these 24 words.\n\
         Then delete this file. Anyone who reads it can open everything encrypted with that passkey.\n"
    ))
}

/// Whether an opened file is a recovery file. Which key opened it doesn't matter: only someone with that key could have made
/// it.
pub fn is_recovery_file(opened: &OpenedFile) -> bool {
    opened.suite == SUITE_SELF && opened.metadata.extra(KEY).is_some()
}

/// Read what a recovery file holds into memory, and check it: at most 4 KiB, UTF-8 with no carriage return, a strict code
/// for this file's own site in the extra, and that code's 24 words on exactly one line. Anything else is damage, unless the
/// disk can't read it: that's `read_failed`.
pub(super) fn read(
    source: &dyn ByteSource,
    opened: &OpenedFile,
    namespaces: &[Namespace],
    cancel: &CancelFlag,
) -> Result<RecoveryFileContents> {
    let code = opened.metadata.extra(KEY).and_then(decode_utf8_strict).ok_or_else(damaged)?;
    let strict = code.len() == recovery::CODE_LEN && code.starts_with("fkeyrec1") && !code.contains(|c: char| c.is_ascii_uppercase());
    if !strict || opened.metadata.original_size > LIMIT as u64 {
        return Err(damaged());
    }
    let (master, site) = recovery::from_code(code, namespaces).map_err(|_| damaged())?;
    if site.rp_id() != opened.namespace.rp_id() {
        return Err(damaged());
    }
    // Room for all of it at once, so it's never moved and left behind somewhere.
    let mut text = Zeroizing::new(Vec::with_capacity(LIMIT));
    format::read_payload(source, opened, &mut |_| cancel.check(), &mut |bytes| {
        if text.len() + bytes.len() > LIMIT {
            return Err(damaged());
        }
        text.extend_from_slice(bytes);
        Ok(())
    })
    .map_err(|e| if matches!(e.code, "cancelled" | "read_failed") { e } else { damaged() })?;
    let words = recovery::to_words(&master);
    let lines = text.split(|b| *b == b'\n').filter(|line| *line == words.as_bytes()).count();
    if decode_utf8_strict(&text).is_none() || text.contains(&b'\r') || lines != 1 {
        return Err(damaged());
    }
    Ok(RecoveryFileContents { identity: Identity::from_master_prk(&master, &site)?, words })
}

/// A recovery file's bytes, built in memory.
pub fn recovery_file_bytes(main: &Identity, backup: &Identity) -> Result<Vec<u8>> {
    let text = text(&main.recovery_words(), &main.fingerprint().code());
    let meta = Metadata {
        filename: RECOVERY_FILE_NAME.to_owned(),
        mime_type: "text/plain".to_owned(),
        created_at_unix_ms: now_ms(),
        extras: vec![(KEY.to_owned(), main.recovery_code().as_bytes().to_vec())],
        ..Metadata::default()
    };
    let mut out = Vec::new();
    format::self_encrypt(backup, &MemorySource(text.as_bytes()), &meta, &mut |_| Ok(()), &mut |bytes| {
        out.extend_from_slice(bytes);
        Ok(())
    })?;
    Ok(out)
}

/// A folder chosen for a recovery file, checked before any passkey is asked for.
pub struct RecoveryFolder<'a> {
    files: &'a Files,
    dest: Destination,
}

/// A recovery file that's written, and not named yet. Letting go of it leaves nothing.
pub struct StagedRecoveryFile<'a>(Staged<'a>);

impl Files {
    /// Open a recovery file in memory with `identity`, a backup key's, and give the code it holds. It fails as `decrypt`
    /// would when that isn't the file's key, and with `not_recovery_file` when it's another kind of file.
    pub fn open_recovery_file(
        &self,
        path: &Path,
        namespaces: &[Namespace],
        identity: &Identity,
        cancel: &CancelFlag,
    ) -> Result<RecoveryFileContents> {
        cancel.check()?;
        let path = full(path)?;
        require_locked(&path)?;
        let source = FileSource::open(&path)?;
        let opened = format::open_head(&source, namespaces, &mut |_| Ok(identity))?;
        if !is_recovery_file(&opened) {
            return Err(Error::new("not_recovery_file", format!("{} isn't a recovery file", display(&path))));
        }
        read(&source, &opened, namespaces, cancel)
    }

    /// Only a folder where FileKey can name a file in one step that never replaces another is taken. Others are often a USB
    /// drive or a network folder.
    pub fn recovery_folder(&self, path: &Path) -> Result<RecoveryFolder<'_>> {
        let path = full(path)?;
        let dir = sys::Dir::open(&path).map_err(|e| open_failure(&e, &path))?;
        let disk = self.disk(&dir).map_err(|e| open_failure(&e, &path))?;
        let folder = RecoveryFolder { files: self, dest: Destination { path, dir, disk } };
        let able = sys::TEMP_FILES_VANISH && folder.dest.disk.local
            || !self.switches.no_unnamed_files && matches!(folder.dest.dir.new_unnamed_file(), Ok(Some(_)));
        if able { Ok(folder) } else { Err(wrong_folder()) }
    }
}

impl RecoveryFolder<'_> {
    pub fn path(&self) -> &Path {
        &self.dest.path
    }

    /// Write a recovery file that holds `main`'s code, encrypted for `backup`, and see it onto the disk.
    pub fn stage(&self, main: &Identity, backup: &Identity) -> Result<StagedRecoveryFile<'_>> {
        let staged = Staged::new(self.files, &self.dest, false)?;
        if !staged.is_unnamed() && !sys::TEMP_FILES_VANISH {
            return Err(wrong_folder());
        }
        staged.writer().write(&recovery_file_bytes(main, backup)?)?;
        // Before it's checked and named, both of which can be tried again with this file. This can't.
        staged.sync()?;
        Ok(StagedRecoveryFile(staged))
    }
}

impl StagedRecoveryFile<'_> {
    /// Read the file back and open it with `backup`, a fresh answer from the backup key: it must be a recovery file whose
    /// code restores `main`. An answer that doesn't open it is `recovery_check`. Any other failure is the disk's doing, and says
    /// nothing about the key.
    pub fn check(&self, backup: &Identity, main: &Identity, namespaces: &[Namespace]) -> Result<()> {
        let source = FileSource::written(self.0.files(), self.0.file())?;
        let contents = || {
            self.0.checkpoint("read back")?;
            let opened = format::open_head(&source, namespaces, &mut |_| Ok(backup))?;
            if !is_recovery_file(&opened) {
                return Err(damaged());
            }
            read(&source, &opened, namespaces, &CancelFlag::new())
        };
        match contents() {
            Ok(held) if bool::from(held.identity.master_prk().ct_eq(main.master_prk())) => Ok(()),
            Ok(_) => Err(Error::new("recovery_check", "the file holds another passkey's code")),
            Err(e) if is_another_key(&e) => {
                Err(Error::new("recovery_check", format!("the backup key's answer doesn't open the file just written ({})", e.code)))
            }
            Err(e) if e.code == "read_failed" => Err(e),
            Err(_) => Err(Error::new("write_failed", "the disk didn't keep it as it was written")),
        }
    }

    /// Give it its name in the folder. Once it has that, the file stays. When it can't have it (the disk is full, say), this can be
    /// tried again.
    pub fn publish(&mut self, cancel: &CancelFlag) -> Result<PathBuf> {
        let rules = self.0.rules();
        self.0.publish(0o600, cancel, &|n| locked_name(RECOVERY_FILE_NAME, n, rules))
    }
}
