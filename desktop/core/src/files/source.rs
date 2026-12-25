//! Reading a file, and telling whether it changed meanwhile.

use super::{CancelFlag, Files, display, open_failure};
use crate::bytes::ByteSource;
use crate::error::{Error, Result, os_message};
use crate::sys::{self, Dir, Disk, Kind, Stat, Time};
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
    trust: Trust,
    /// A checksum of what has been read so far, for a file whose times alone can't tell whether it changed.
    seen: Option<RefCell<Seen>>,
}

#[derive(Default)]
struct Seen {
    upto: u64,
    sum: crc32fast::Hasher,
}

/// How far a file's times can be gone by.
#[derive(Clone, Copy, Debug)]
pub(super) struct Trust {
    /// It's on a disk of this computer. A server settles the time of a file's last write seconds after it (Windows and Samba
    /// both put that off), so there it can move although nobody touched the file.
    pub local: bool,
    /// Another program had it open to write in when it was opened. Windows may show a change of its only once that program
    /// closes it.
    pub in_use: bool,
}

impl Trust {
    /// Whether a file that was `was` is as it was, now that it's `now`. A program that writes in it changes its size or
    /// times. (One of the times nobody can set back.) `None`: they don't tell, so it has to be read again.
    pub fn is_unchanged(self, was: &Stat, now: &Stat) -> Option<bool> {
        let same_times = now.modified == was.modified && now.changed == was.changed;
        if now.size != was.size || self.local && !same_times {
            return Some(false);
        }
        (same_times && !self.in_use).then_some(true)
    }
}

impl FileSource {
    /// The file at `path`, or the one a link there leads to.
    pub fn open(path: &Path) -> Result<Self> {
        let reading = sys::read_file(path).map_err(|e| open_failure(&e, path))?;
        let opened = sys::stat(&reading.file).map_err(|e| open_failure(&e, path))?;
        if opened.kind != Kind::File {
            return Err(Error::new("not_a_file", format!("{} isn't a regular file", display(path))));
        }
        Ok(Self { file: reading.file, opened, trust: Trust { local: true, in_use: reading.in_use }, seen: None })
    }

    /// The same, to lock it: it has to stay as it is until it's all read.
    pub fn open_to_lock(files: &Files, path: &Path) -> Result<Self> {
        let mut source = Self::open(path)?;
        source.trust.local = files.disk(&source.file).map_err(|e| open_failure(&e, path))?.local;
        if !source.trust.local || source.trust.in_use {
            source.seen = Some(RefCell::default());
        }
        Ok(source)
    }

    /// A file FileKey has just written itself. On a network disk only its size is gone by.
    pub fn written(files: &Files, file: &File) -> Result<Self> {
        let failed = |e: io::Error| Error::new("read_failed", format!("can't read it back: {}", os_message(&e)));
        let trust = Trust { local: files.disk(file).map_err(failed)?.local, in_use: false };
        Ok(Self { file: file.try_clone().map_err(failed)?, opened: sys::stat(file).map_err(failed)?, trust, seen: None })
    }

    pub fn file(&self) -> &File {
        &self.file
    }

    pub fn opened(&self) -> &Stat {
        &self.opened
    }

    /// Whether the file is as it was when it was opened, so what was read is all of one version of it. A program that saves
    /// over it puts another file in its place, which its name then leads to: `named` is the folder it's in, and its name
    /// there.
    pub fn is_unchanged(&self, named: Option<(&Dir, &OsStr)>, cancel: &CancelFlag) -> Result<bool> {
        let Ok(now) = sys::stat(&self.file) else { return Ok(false) };
        if !named.is_none_or(|(dir, name)| dir.follow(name).is_ok_and(|item| item.id == self.opened.id)) {
            return Ok(false);
        }
        self.trust.is_unchanged(&self.opened, &now).map_or_else(|| self.reads_the_same(cancel), Ok)
    }

    fn reads_the_same(&self, cancel: &CancelFlag) -> Result<bool> {
        let Some(seen) = &self.seen else { return Ok(true) };
        let mut again = Seen::default();
        let mut buf = vec![0u8; 1 << 20];
        while again.upto < self.opened.size {
            cancel.check()?;
            let n = self.fill(again.upto, &mut buf)?;
            if n == 0 {
                return Ok(false);
            }
            again.sum.update(&buf[..n]);
            again.upto += n as u64;
        }
        let seen = seen.borrow();
        Ok(seen.upto == again.upto && seen.sum.clone().finalize() == again.sum.finalize())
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
                seen.sum.update(&buf[..n]);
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
        // Some ext disks, small or old ones, keep whole seconds only. Just the times on them say so.
        let whole = stat.changed.nanos == 0;
        let grain = |disk: Disk| if whole { disk.grain.max(Duration::from_secs(1)) } else { disk.grain };
        self.disk(item).map_or(Ok(()), |disk| wait_until_later(&times, grain(disk), cancel))
    }
}

fn wait_until_later(times: &[f64], grain: Duration, cancel: &CancelFlag) -> Result<()> {
    let until = later(times, grain, Time::now().as_seconds());
    while Time::now().as_seconds() < until {
        cancel.check()?;
        std::thread::sleep(Duration::from_millis(5));
    }
    Ok(())
}

/// From when on a change gets another time than these, on a disk that keeps times as coarsely as `grain`.
fn later(times: &[f64], grain: Duration, now: f64) -> f64 {
    let grain = grain.as_secs_f64();
    // A moment more than the disk needs, as clocks aren't exact either.
    let spare = grain.min(0.1);
    let newest = times.iter().copied().filter(|t| *t > now - grain - spare && *t < now + grain).fold(f64::MIN, f64::max);
    (newest / grain).floor() * grain + grain + spare
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_moment_is_waited_out_as_coarsely_as_the_disk_keeps_it() {
        let now = 1_000.5;
        for (times, grain, wait) in [
            (vec![now - 10.0, now - 60.0], 2_000, 0.0),
            (vec![now + 100.0], 2_000, 0.0), // a clock that's off can't be waited out
            (vec![now + 100.0, now - 0.3, now], 1_000, 0.6),
            (vec![now - 0.7], 1_000, 0.0),
            (vec![now - 0.7], 2_000, 0.0),
            (vec![now], 2_000, 1.6),
            (vec![now + 0.003], 10, 0.02),
        ] {
            let until = later(&times, Duration::from_millis(grain), now);
            assert!(((until - now).max(0.0) - wait).abs() < 1e-6, "{times:?} {grain}: {until}");
        }
        let now = Time::now().as_seconds();
        wait_until_later(&[now], Duration::from_millis(100), &CancelFlag::new()).unwrap();
        assert!(Time::now().as_seconds() > now + 0.1);
    }

    #[test]
    fn a_disk_that_keeps_whole_seconds_is_noticed() {
        let path = std::env::temp_dir().join(format!("filekey-test-{}-seconds", std::process::id()));
        let file = File::create(&path).unwrap();
        let mut stat = sys::stat(&file).unwrap();
        let now = Time { nanos: 0, ..Time::now() };
        (stat.modified, stat.changed) = (now, now);
        Files::new(None).wait_out_coarse_times(&file, &stat, &CancelFlag::new()).unwrap();
        assert!(Time::now().as_seconds() > now.as_seconds() + 1.0);
        std::fs::remove_file(path).unwrap();
    }

    #[test]
    fn a_stop_ends_the_wait() {
        let cancel = CancelFlag::new();
        cancel.cancel();
        let stopped = wait_until_later(&[Time::now().as_seconds()], Duration::from_secs(2), &cancel);
        assert_eq!(stopped.unwrap_err().code, "cancelled");
    }
}
