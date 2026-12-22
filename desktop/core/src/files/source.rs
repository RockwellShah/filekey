//! Reading a file, and telling whether it changed meanwhile.

use super::{CancelFlag, Files, display, open_failure};
use crate::bytes::ByteSource;
use crate::error::{Error, Result, os_message};
use crate::sys::{self, Dir, Kind, Stat, Time};
use sha2::{Digest, Sha256};
use std::cell::RefCell;
use std::ffi::OsStr;
use std::fs::File;
use std::io;
use std::path::Path;
use std::time::Duration;

/// A file, read through the one handle it was opened with. Its size is fixed when it's opened, and reads never go past it.
pub(super) struct FileSource {
    file: File,
    /// As it was when it was opened.
    opened: Stat,
    /// Whether its times are gone by.
    timed: bool,
    /// Another program had it open to write in when it was opened. Windows may show a change of its only once that program
    /// closes it, so what's read is hashed on the way, and read again at the end to compare.
    seen: Option<RefCell<Seen>>,
}

struct Seen {
    upto: u64,
    hash: Sha256,
}

impl FileSource {
    /// The file at `path`, or the one a link there leads to.
    pub fn open(path: &Path) -> Result<Self> {
        let reading = sys::read_file(path).map_err(|e| open_failure(&e, path))?;
        let opened = sys::stat(&reading.file).map_err(|e| open_failure(&e, path))?;
        if opened.kind != Kind::File {
            return Err(Error::new("not_a_file", format!("{} isn't a regular file", display(path))));
        }
        let seen = reading.in_use.then(|| RefCell::new(Seen { upto: 0, hash: Sha256::new() }));
        Ok(Self { file: reading.file, opened, timed: true, seen })
    }

    /// A file FileKey has just written itself. On a network disk only its size is gone by: a server settles the time of a
    /// file's last write seconds after it (Windows and Samba both put that off), so it moves although nobody touched it.
    pub fn written(files: &Files, file: &File) -> Result<Self> {
        let failed = |e: io::Error| Error::new("read_failed", format!("can't read it back: {}", os_message(&e)));
        let timed = files.disk(file).map_err(failed)?.local;
        Ok(Self { file: file.try_clone().map_err(failed)?, opened: sys::stat(file).map_err(failed)?, timed, seen: None })
    }

    pub fn file(&self) -> &File {
        &self.file
    }

    pub fn opened(&self) -> &Stat {
        &self.opened
    }

    /// Whether the file is as it was when it was opened, so what was read is all of one version of it. A program that
    /// writes in it changes its size or times. (One of the times nobody can set back.) One that saves over it puts another
    /// file in its place, which its name then leads to: `named` is the folder it's in, and its name there.
    pub fn is_unchanged(&self, named: Option<(&Dir, &OsStr)>, cancel: &CancelFlag) -> Result<bool> {
        let Ok(now) = sys::stat(&self.file) else { return Ok(false) };
        let same = if self.timed { now.same_state(&self.opened) } else { now.size == self.opened.size };
        let there = named.is_none_or(|(dir, name)| dir.follow(name).is_ok_and(|item| item.id == self.opened.id));
        Ok(same && there && self.reads_the_same(cancel)?)
    }

    fn reads_the_same(&self, cancel: &CancelFlag) -> Result<bool> {
        let Some(seen) = &self.seen else { return Ok(true) };
        let mut again = Sha256::new();
        let mut buf = vec![0u8; 1 << 20];
        let mut at = 0;
        while at < self.opened.size {
            cancel.check()?;
            let n = self.fill(at, &mut buf)?;
            if n == 0 {
                return Ok(false);
            }
            again.update(&buf[..n]);
            at += n as u64;
        }
        let seen = seen.borrow();
        Ok(seen.upto == at && seen.hash.clone().finalize() == again.finalize())
    }

    fn fill(&self, offset: u64, buf: &mut [u8]) -> Result<usize> {
        let left = self.opened.size.saturating_sub(offset);
        let want = usize::try_from(left).unwrap_or(usize::MAX).min(buf.len());
        read_at(&self.file, offset, &mut buf[..want]).map_err(|e| Error::new("read_failed", format!("can't read it: {}", os_message(&e))))
    }
}

impl ByteSource for FileSource {
    fn size(&self) -> u64 {
        self.opened.size
    }

    /// Fewer bytes than there should be means the file got shorter.
    fn read_at(&self, offset: u64, buf: &mut [u8]) -> Result<usize> {
        let n = self.fill(offset, buf)?;
        if let Some(seen) = &self.seen {
            let mut seen = seen.borrow_mut();
            if offset == seen.upto {
                seen.hash.update(&buf[..n]);
                seen.upto += n as u64;
            }
        }
        Ok(n)
    }
}

/// Fill `buf` from `offset` on, or as much of it as there is.
pub(super) fn read_at(file: &File, offset: u64, buf: &mut [u8]) -> io::Result<usize> {
    let mut done = 0;
    while done < buf.len() {
        match sys::read_at(file, offset + done as u64, &mut buf[done..]) {
            Ok(0) => break,
            Ok(n) => done += n,
            Err(e) if e.kind() == io::ErrorKind::Interrupted => {}
            Err(e) => return Err(e),
        }
    }
    Ok(done)
}

/// Write all of `bytes` at `offset`.
pub(super) fn write_at(file: &File, mut offset: u64, mut bytes: &[u8]) -> io::Result<()> {
    while !bytes.is_empty() {
        match sys::write_at(file, offset, bytes) {
            Ok(0) => return Err(io::ErrorKind::WriteZero.into()),
            Ok(n) => {
                offset += n as u64;
                bytes = &bytes[n..];
            }
            Err(e) if e.kind() == io::ErrorKind::Interrupted => {}
            Err(e) => return Err(e),
        }
    }
    Ok(())
}

impl Files {
    /// A file that's written again in the same moment as before keeps its times, as coarsely as its disk keeps them, so
    /// that change wouldn't show. When an item changed that recently, wait until one would, before anything is read.
    pub(super) fn wait_out_coarse_times(&self, item: impl sys::Open, stat: &Stat, cancel: &CancelFlag) -> Result<()> {
        let now = Time::now().as_seconds();
        // No disk keeps times more coarsely than 2 seconds, so the disk is asked only about something newer than that.
        let recent = |t: f64| t > now - 3.0 && t < now + 3.0;
        // Each time counts on its own. One far from now (a date set by hand, a clock that's off) can't be waited out, and
        // mustn't keep the other from being.
        let times = [stat.modified.as_seconds(), stat.changed.as_seconds()];
        if !times.into_iter().any(recent) {
            return Ok(());
        }
        let Ok(disk) = self.disk(item) else { return Ok(()) };
        if disk.local { wait_until_later(&times, disk.grain, cancel) } else { Ok(()) }
    }
}

fn wait_until_later(times: &[f64], grain: Duration, cancel: &CancelFlag) -> Result<()> {
    let grain = grain.as_secs_f64();
    // A moment more than the disk needs, as clocks aren't exact either.
    let spare = grain.min(0.1);
    let now = Time::now().as_seconds();
    let newest = times.iter().copied().filter(|t| *t > now - grain - spare && *t < now + grain).fold(f64::MIN, f64::max);
    let until = (newest / grain).floor() * grain + grain + spare;
    while Time::now().as_seconds() < until {
        cancel.check()?;
        std::thread::sleep(Duration::from_millis(5));
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_moment_is_waited_out_as_coarsely_as_the_disk_keeps_it() {
        let wait = |times: &[f64], grain: u64| {
            let from = std::time::Instant::now();
            wait_until_later(times, Duration::from_millis(grain), &CancelFlag::new()).unwrap();
            from.elapsed().as_secs_f64()
        };
        let now = Time::now().as_seconds();
        assert!(wait(&[now - 10.0, now - 60.0], 2000) < 0.01);
        assert!(wait(&[now + 100.0], 2000) < 0.01, "a clock that's off can't be waited out");
        let now = Time::now().as_seconds();
        let waited = wait(&[now + 100.0, now], 1000);
        assert!(waited > 0.09 && waited < 1.3, "{waited}");
        assert!(Time::now().as_seconds() >= now.floor() + 1.1);
        let now = Time::now().as_seconds();
        assert!(wait(&[now], 10) < 0.05);
        assert!(Time::now().as_seconds() > now + 0.01);
    }

    #[test]
    fn a_stop_ends_the_wait() {
        let cancel = CancelFlag::new();
        cancel.cancel();
        let stopped = wait_until_later(&[Time::now().as_seconds()], Duration::from_secs(2), &cancel);
        assert_eq!(stopped.unwrap_err().code, "cancelled");
    }
}
