//! The Linux side.

use super::{Id, Kind, Stat, Time};
use crate::files::names::NameRules;
use rustix::fs::{self as unix, AtFlags, CWD, Mode, OFlags, RenameFlags, StatxFlags, Timespec, Timestamps};
use rustix::io::Errno;
use std::ffi::{CStr, OsStr, OsString};
use std::fs::File;
use std::io;
use std::os::fd::{AsFd, AsRawFd, BorrowedFd, OwnedFd};
use std::os::unix::ffi::{OsStrExt, OsStringExt};
use std::os::unix::fs::{DirBuilderExt, FileExt};
use std::path::{Path, PathBuf};
use std::time::Duration;

pub use std::os::fd::AsFd as Open;

/// The dot keeps what FileKey makes while it works out of sight.
pub const SCRATCH_PREFIX: &str = ".filekey-scratch-";
pub const SCRATCH_SUFFIX: &str = "";
/// A temp file goes by itself when FileKey ends.
pub const TEMP_FILES_VANISH: bool = false;
/// Links can be made, so a folder that has some comes back as it was.
pub const MAKES_LINKS: bool = true;

const NEW_FILE: OFlags = OFlags::RDWR.union(OFlags::CREATE).union(OFlags::EXCL).union(OFlags::NOFOLLOW).union(OFlags::CLOEXEC);
const LIST: OFlags = OFlags::RDONLY.union(OFlags::DIRECTORY).union(OFlags::CLOEXEC);
/// Never waits: opening a pipe would otherwise wait for someone to write to it.
const READ: OFlags = OFlags::RDONLY.union(OFlags::NONBLOCK).union(OFlags::CLOEXEC);
const PRIVATE_FILE: Mode = Mode::RUSR.union(Mode::WUSR);

/// A folder, held open.
#[derive(Debug)]
pub struct Dir(OwnedFd);

impl AsFd for Dir {
    fn as_fd(&self) -> BorrowedFd<'_> {
        self.0.as_fd()
    }
}

impl Dir {
    /// The folder at `path`, to make things in and find them by name. It needn't be one whose names can be listed: a drop
    /// folder is a place for a result too.
    pub fn open(path: &Path) -> io::Result<Self> {
        Ok(Self(unix::openat(CWD, path, OFlags::PATH | OFlags::DIRECTORY | OFlags::CLOEXEC, Mode::empty())?))
    }

    /// The folder at `path` itself, never one a link there leads to, to go through what's in it.
    pub fn open_to_list(path: &Path) -> io::Result<Self> {
        Ok(Self(unix::openat(CWD, path, LIST | OFlags::NOFOLLOW, Mode::empty())?))
    }

    /// The folder `name` in this one, the same way.
    pub fn dir(&self, name: &OsStr) -> io::Result<Self> {
        Ok(Self(unix::openat(self, name, LIST | OFlags::NOFOLLOW, Mode::empty())?))
    }

    pub fn stat(&self) -> io::Result<Stat> {
        stat(self)
    }

    /// What `name` is: a link itself.
    pub fn look(&self, name: &OsStr) -> io::Result<Stat> {
        Ok(convert(&unix::statat(self, name, AtFlags::SYMLINK_NOFOLLOW)?))
    }

    /// What `name` leads to.
    pub fn follow(&self, name: &OsStr) -> io::Result<Stat> {
        Ok(convert(&unix::statat(self, name, AtFlags::empty())?))
    }

    /// Give `each` every name in the folder, in the disk's order.
    pub fn list<E: From<io::Error>>(&self, mut each: impl FnMut(OsString) -> Result<(), E>) -> Result<(), E> {
        for entry in unix::Dir::read_from(self).map_err(io::Error::from)? {
            let entry = entry.map_err(io::Error::from)?;
            let name = entry.file_name();
            if name != c"." && name != c".." {
                each(os_string(name))?;
            }
        }
        Ok(())
    }

    /// Whether the person may open `name`, a folder or a file, and look through or read it.
    pub fn may_read(&self, name: &OsStr, folder: bool) -> io::Result<()> {
        let access = if folder { unix::Access::READ_OK | unix::Access::EXEC_OK } else { unix::Access::READ_OK };
        Ok(unix::accessat(self, name, access, AtFlags::empty())?)
    }

    /// Open the file `name` to read, never what a link there leads to.
    pub fn read_file(&self, name: &OsStr) -> io::Result<Reading> {
        reading(unix::openat(self, name, READ | OFlags::NOFOLLOW, Mode::empty())?)
    }

    /// Make a new, empty file that only this user can open.
    pub fn new_file(&self, name: &OsStr) -> io::Result<File> {
        Ok(File::from(unix::openat(self, name, NEW_FILE, PRIVATE_FILE)?))
    }

    /// A hidden file to write a result in. `private` says that what goes in isn't encrypted. It makes no difference here:
    /// only this user can open any of them.
    pub fn new_temp_file(&self, name: &OsStr, _private: bool) -> io::Result<File> {
        self.new_file(name)
    }

    /// A new file with no name: nothing else can open it, and a crash leaves nothing of it. `None` on a disk without them.
    pub fn new_unnamed_file(&self) -> io::Result<Option<File>> {
        match unix::openat(self, c".", OFlags::TMPFILE | OFlags::RDWR | OFlags::CLOEXEC, PRIVATE_FILE) {
            Ok(fd) => Ok(Some(File::from(fd))),
            // How a disk, or an old Linux, says it doesn't have them.
            Err(Errno::OPNOTSUPP | Errno::ISDIR | Errno::INVAL | Errno::NOENT | Errno::NOSYS) => Ok(None),
            Err(e) => Err(e.into()),
        }
    }

    /// Give a file with no name a name in this folder. It fails when the name is taken.
    pub fn name_file(&self, file: &File, name: &OsStr) -> io::Result<()> {
        let held = format!("/proc/self/fd/{}", file.as_raw_fd());
        match unix::linkat(CWD, held, self, name, AtFlags::SYMLINK_FOLLOW) {
            // No /proc here.
            Err(Errno::NOENT) => Ok(unix::linkat(file, c"", self, name, AtFlags::EMPTY_PATH)?),
            done => Ok(done?),
        }
    }

    /// Make a folder that only this user can open.
    pub fn new_dir(&self, name: &OsStr) -> io::Result<()> {
        Ok(unix::mkdirat(self, name, Mode::RWXU)?)
    }

    /// The same, whoever may open what's in this one, which is Windows' concern. There a hidden one is marked as that too.
    /// Here the dot its name starts with does it.
    pub fn new_private_dir(&self, name: &OsStr, _hidden: bool) -> io::Result<()> {
        self.new_dir(name)
    }

    pub fn new_link(&self, target: &[u8], name: &OsStr) -> io::Result<()> {
        Ok(unix::symlinkat(target, self, name)?)
    }

    /// Where the link `name` leads, as it's written.
    pub fn read_link(&self, name: &OsStr) -> io::Result<Vec<u8>> {
        Ok(unix::readlinkat(self, name, Vec::new())?.into_bytes())
    }

    pub fn remove_file(&self, name: &OsStr) -> io::Result<()> {
        Ok(unix::unlinkat(self, name, AtFlags::empty())?)
    }

    /// Remove an empty folder.
    pub fn remove_dir(&self, name: &OsStr) -> io::Result<()> {
        Ok(unix::unlinkat(self, name, AtFlags::REMOVEDIR)?)
    }

    /// Remove a temp file. `file` is that, while it's still open.
    pub fn discard(&self, name: &OsStr, _file: Option<File>) -> io::Result<()> {
        self.remove_file(name)
    }

    /// Rename `from` to `to` in the folder `into`, unless something has that name.
    pub fn rename_new(&self, from: &OsStr, into: &Dir, to: &OsStr) -> io::Result<()> {
        Ok(unix::renameat_with(self, from, into, to, RenameFlags::NOREPLACE)?)
    }

    /// Rename `from` to `to` in the folder `into`, in place of a file, or of an empty folder, that has that name.
    pub fn rename_over(&self, from: &OsStr, into: &Dir, to: &OsStr) -> io::Result<()> {
        Ok(unix::renameat(self, from, into, to)?)
    }

    /// Give the file `from` a second name, `to`, in the folder `into`. It fails when that's taken.
    pub fn link(&self, from: &OsStr, into: &Dir, to: &OsStr) -> io::Result<()> {
        Ok(unix::linkat(self, from, into, to, AtFlags::empty())?)
    }

    /// Set when a link was last changed.
    pub fn set_link_modified(&self, name: &OsStr, at: Time) -> io::Result<()> {
        Ok(unix::utimensat(self, name, &timestamps(at), AtFlags::SYMLINK_NOFOLLOW)?)
    }

    /// Whether it's the top of a disk: where one is mounted.
    pub fn is_disk_top(&self) -> bool {
        const MOUNT_ROOT: u64 = 0x2000; // STATX_ATTR_MOUNT_ROOT, from Linux 5.8 on
        if let Ok(st) = unix::statx(self, c"", AtFlags::EMPTY_PATH, StatxFlags::BASIC_STATS)
            && st.stx_attributes_mask.bits() & MOUNT_ROOT != 0
        {
            return st.stx_attributes.bits() & MOUNT_ROOT != 0;
        }
        match (self.stat(), self.follow(OsStr::new(".."))) {
            (Ok(here), Ok(up)) => here.id.disk != up.id.disk || here.id.item == up.id.item,
            _ => false,
        }
    }

    /// How much more fits on its disk, or `None` when the disk doesn't say. A network disk that says nothing does may only
    /// not know.
    pub fn free_space(&self, local: bool) -> Option<u64> {
        let s = unix::fstatvfs(self).ok()?;
        let free = s.f_bavail.checked_mul(s.f_frsize)?;
        (free > 0 || local).then_some(free)
    }

    /// The size of the pieces its disk gives out.
    pub fn block_size(&self) -> u64 {
        unix::fstatvfs(self).map_or(0, |s| s.f_bsize)
    }

    /// Have everything written on its disk so far really there.
    pub fn sync_disk(&self) -> io::Result<()> {
        Ok(unix::syncfs(self)?)
    }
}

/// A file open to read.
pub struct Reading {
    pub file: File,
    /// Another program has it open to write in. Linux doesn't say, and keeps its times right all along, so they show a change.
    pub in_use: bool,
}

/// Open the file at `path` to read, or what a link there leads to.
pub fn read_file(path: &Path) -> io::Result<Reading> {
    reading(unix::openat(CWD, path, READ, Mode::empty())?)
}

fn reading(fd: OwnedFd) -> io::Result<Reading> {
    // Ordinary reads from here on. (What was opened may not be a file at all. The caller looks.)
    if let Ok(flags) = unix::fcntl_getfl(&fd) {
        let _ = unix::fcntl_setfl(&fd, flags - OFlags::NONBLOCK);
    }
    Ok(Reading { file: File::from(fd), in_use: false })
}

pub fn stat(item: impl AsFd) -> io::Result<Stat> {
    Ok(convert(&unix::fstat(item)?))
}

/// What `path` leads to.
pub fn stat_path(path: &Path) -> io::Result<Stat> {
    Ok(convert(&unix::statat(CWD, path, AtFlags::empty())?))
}

/// What's at `path`: a link itself.
pub fn look_path(path: &Path) -> io::Result<Stat> {
    Ok(convert(&unix::statat(CWD, path, AtFlags::SYMLINK_NOFOLLOW)?))
}

/// The full path of what `path` leads to, with no links in it.
pub fn real_path(path: &Path) -> io::Result<PathBuf> {
    std::fs::canonicalize(path)
}

fn convert(st: &unix::Stat) -> Stat {
    let kind = match unix::FileType::from_raw_mode(st.st_mode) {
        unix::FileType::RegularFile => Kind::File,
        unix::FileType::Directory => Kind::Folder,
        unix::FileType::Symlink => Kind::Link,
        _ => Kind::Other,
    };
    let folder = if kind == Kind::Folder { 0x10 } else { 0 };
    let read_only = if st.st_mode & 0o200 == 0 { 0x01 } else { 0 };
    // These fields are as wide as the processor's.
    #[allow(clippy::unnecessary_cast, clippy::useless_conversion)]
    Stat {
        kind,
        size: u64::try_from(st.st_size).unwrap_or(0),
        mode: st.st_mode,
        id: Id { disk: st.st_dev as u64, item: u128::from(st.st_ino) },
        modified: Time { seconds: st.st_mtime as i64, nanos: st.st_mtime_nsec as u32 },
        changed: Time { seconds: st.st_ctime as i64, nanos: st.st_ctime_nsec as u32 },
        dos: folder | read_only,
        mine: st.st_uid == rustix::process::geteuid().as_raw(),
    }
}

pub fn read_at(file: &File, offset: u64, buf: &mut [u8]) -> io::Result<usize> {
    file.read_at(buf, offset)
}

pub fn write_at(file: &File, offset: u64, bytes: &[u8]) -> io::Result<usize> {
    file.write_at(bytes, offset)
}

/// Mark a file as downloaded, so the system checks it before it opens. Linux has nothing like it.
pub fn mark_downloaded(_file: &File) -> io::Result<()> {
    Ok(())
}

/// Whether a link is one of the system's own, which nobody would miss. Only Windows has those.
pub fn is_system_link(_item: &Stat) -> bool {
    false
}

/// Make the folder at `path`, and any it's in that aren't there, for this user only.
pub fn make_private_folders(path: &Path) -> io::Result<()> {
    std::fs::DirBuilder::new().recursive(true).mode(0o700).create(path)
}

pub fn set_mode(item: impl AsFd, mode: u32) -> io::Result<()> {
    Ok(unix::fchmod(item, Mode::from_raw_mode(mode))?)
}

/// Give a file or folder open to write its DOS attributes back. Linux has none.
pub fn set_dos(_item: impl AsFd, _dos: u8) -> io::Result<()> {
    Ok(())
}

pub fn set_modified(item: impl AsFd, at: Time) -> io::Result<()> {
    Ok(unix::futimens(item, &timestamps(at))?)
}

fn timestamps(at: Time) -> Timestamps {
    let t = Timespec { tv_sec: at.seconds, tv_nsec: at.nanos.into() };
    Timestamps { last_access: t, last_modification: t }
}

/// Close a file that was written in. A network disk may say only now that something didn't get there.
pub fn close(file: File) -> io::Result<()> {
    // SAFETY: the descriptor was the file's alone, and nothing uses it after this.
    Ok(unsafe { rustix::io::try_close(std::os::fd::IntoRawFd::into_raw_fd(file)) }?)
}

/// The same for one of the many files of a folder, which `sync_disk` then sees onto the disk all at once.
pub fn close_one_of_many(file: File) -> io::Result<()> {
    close(file)
}

/// How a disk, or an old Linux, says that it can't do something at all: rename unless the name is taken, or make a link.
pub fn is_unsupported(e: &io::Error) -> bool {
    matches!(Errno::from_io_error(e), Some(Errno::INVAL | Errno::NOSYS | Errno::OPNOTSUPP))
}

/// The item isn't there, or something else is: a folder on its path that isn't one now, or a link in its place.
pub fn is_gone(e: &io::Error) -> bool {
    matches!(Errno::from_io_error(e), Some(Errno::NOENT | Errno::NOTDIR | Errno::LOOP))
}

/// The name is one the disk can't hold.
pub fn is_bad_name(e: &io::Error) -> bool {
    matches!(Errno::from_io_error(e), Some(Errno::NAMETOOLONG | Errno::ILSEQ | Errno::INVAL))
}

/// Something isn't the empty folder, or the file, that was to be replaced.
pub fn is_occupied(e: &io::Error) -> bool {
    matches!(Errno::from_io_error(e), Some(Errno::NOTEMPTY | Errno::EXIST | Errno::ISDIR | Errno::NOTDIR))
}

fn os_string(name: &CStr) -> OsString {
    OsStr::from_bytes(name.to_bytes()).to_owned()
}

/// A name as a zip has it, or `None` when it isn't text.
pub fn name_bytes(name: &OsStr) -> Option<&[u8]> {
    std::str::from_utf8(name.as_bytes()).ok().map(str::as_bytes)
}

/// The name to give an item called `bytes` in a zip.
pub fn name_from_bytes(bytes: &[u8]) -> Option<OsString> {
    Some(OsStr::from_bytes(bytes).to_owned())
}

/// Every bit of a path, whether it's text or not.
pub fn path_to_bytes(path: &Path) -> Vec<u8> {
    path.as_os_str().as_bytes().to_vec()
}

pub fn path_from_bytes(bytes: Vec<u8>) -> Option<PathBuf> {
    Some(PathBuf::from(OsString::from_vec(bytes)))
}

// Disks

/// What matters about a disk.
#[derive(Clone, Copy, Debug)]
pub struct Disk {
    /// It's attached to this computer. A network disk's server has the last word on its files' times, owners and
    /// permissions. One Linux says too little about is taken for a network disk.
    pub local: bool,
    /// It keeps permissions, so one it won't set is a failure.
    pub keeps_modes: bool,
    /// It's a Windows share, where another computer could get in between the two halves of an exclusive rename.
    pub links_first: bool,
    pub names: NameRules,
    /// How coarsely it keeps times.
    pub grain: Duration,
}

impl Disk {
    /// The disk an open file or folder is on.
    pub fn of(item: impl AsFd) -> io::Result<Self> {
        let s = unix::fstatfs(&item)?;
        let name_length = usize::try_from(s.f_namelen).ok().filter(|n| (1..=255).contains(n)).unwrap_or(255);
        let tick = Duration::from_millis(10);
        let own = Self {
            local: true,
            keeps_modes: true,
            links_first: false,
            names: NameRules { longest: name_length, ..NameRules::UNIX },
            grain: tick,
        };
        let windows = Self { keeps_modes: false, names: NameRules::WINDOWS, ..own };
        // Some servers give times to the second (SFTP, WebDAV), and a server's own disk can be a FAT one.
        let network = Self { local: false, keeps_modes: false, grain: Duration::from_secs(2), ..own };
        #[allow(clippy::unnecessary_cast)]
        Ok(match s.f_type as u32 {
            // ext2 to ext4, XFS, Btrfs, Bcachefs, F2FS, ZFS, tmpfs, overlay, eCryptfs, ReiserFS, JFS, NILFS2, UBIFS
            0xEF53 | 0x5846_5342 | 0x9123_683E | 0xCA45_1A4E | 0xF2F5_2010 | 0x2FC1_2FC1 | 0x0102_1994 | 0x794C_7630 | 0xF15F
            | 0x5265_4973 | 0x3153_464A | 0x3434 | 0x2405_1905 => own,
            // HFS+, whose times are to the second
            0x482B | 0x4858 => Self { grain: Duration::from_secs(1), ..own },
            // FAT and exFAT
            0x4D44 | 0x2011_BAB0 => Self { grain: Duration::from_secs(2), ..windows },
            // NTFS
            0x7366_746E | 0x5346_544E => windows,
            // Windows shares
            0x517B | 0xFF53_4D42 | 0xFE53_4D42 => Self { links_first: true, ..network },
            // FUSE: a program shows a disk, or whatever it likes, as one. Linux says when it's a real disk, but not of which
            // kind: it's NTFS or exFAT then.
            0x6573_5546 => match mount_of(&item).map(|m| m.kind) {
                Some(kind) if kind.starts_with("fuseblk") => Self { grain: Duration::from_secs(2), ..windows },
                // GNOME's file manager reaches servers through one of these. A Windows share has Windows' rules for names there:
                // some can't be made, and others come out as something else. (Linux itself has a way around that.)
                Some(kind) if kind == "fuse.gvfsd-fuse" && is_gvfs_share(&item) => Self { names: NameRules::WINDOWS, ..network },
                _ => network,
            },
            _ => network,
        })
    }
}

/// Whether something GNOME's file manager shows is on a Windows share: ".../gvfs/smb-share:server=nas,share=files/Folder".
fn is_gvfs_share(item: impl AsFd) -> bool {
    let path = std::fs::read_link(format!("/proc/self/fd/{}", item.as_fd().as_raw_fd())).unwrap_or_default();
    path.components().any(|part| part.as_os_str().as_bytes().starts_with(b"smb-share:"))
}

/// What tells a disk from another one mounted in its place later, and stays the same when it's plugged in again: its
/// UUID, or else its kind and what's mounted (a server's share).
pub fn disk_identity(item: impl AsFd) -> Option<String> {
    let m = mount_of(item)?;
    let uuid = std::fs::canonicalize(&m.source).ok().filter(|device| device.starts_with("/dev")).and_then(|device| {
        std::fs::read_dir("/dev/disk/by-uuid")
            .ok()?
            .flatten()
            .find(|link| std::fs::canonicalize(link.path()).is_ok_and(|to| to == device))
            .map(|link| link.file_name().to_string_lossy().into_owned())
    });
    Some(match uuid {
        Some(uuid) => format!("uuid {uuid}"),
        None => format!("{} {}", m.kind, m.source),
    })
}

/// Find where an item is now, if a folder on its path was renamed since it was recorded. Linux doesn't open an item by its
/// number, but its name is FileKey's own and there's no other like it, so this looks for it beside every folder on its
/// path, never on another disk. `there` is the nearest folder still on its path.
pub fn find_moved(recorded: &Path, there: &Path, _item: u128) -> Option<PathBuf> {
    let disk = stat_path(there).ok()?.id.disk;
    let on_it = |st: std::io::Result<Stat>| st.is_ok_and(|st| st.id.disk == disk);
    there.ancestors().take_while(|up| on_it(stat_path(up))).find_map(|up| {
        let mut below = recorded.strip_prefix(up).ok()?.components();
        below.next()?;
        let rest = below.as_path();
        if rest.as_os_str().is_empty() {
            return None;
        }
        let beside = std::fs::read_dir(up).ok()?.flatten().filter(|e| e.file_type().is_ok_and(|kind| kind.is_dir()));
        beside.map(|e| e.path()).filter(|path| on_it(look_path(path))).map(|path| path.join(rest)).find(|path| look_path(path).is_ok())
    })
}

struct Mount {
    kind: String,
    source: String,
}

/// The mount an open file or folder was reached through, as Linux lists it.
fn mount_of(item: impl AsFd) -> Option<Mount> {
    let info = std::fs::read_to_string(format!("/proc/self/fdinfo/{}", item.as_fd().as_raw_fd())).ok()?;
    let id = info.lines().find_map(|line| line.strip_prefix("mnt_id:"))?.trim();
    let mounts = std::fs::read("/proc/self/mountinfo").ok()?;
    mount_in(&String::from_utf8_lossy(&mounts), id)
}

/// "36 35 98:0 / /mnt rw,noatime master:1 - ext4 /dev/sda1 rw": the mount's number first, and after the dash its kind and
/// what's mounted.
fn mount_in(mounts: &str, id: &str) -> Option<Mount> {
    let line = mounts.lines().find(|line| line.split(' ').next() == Some(id))?;
    let mut fields = line.split_once(" - ")?.1.split(' ');
    Some(Mount { kind: unescape(fields.next()?), source: unescape(fields.next()?) })
}

/// Spaces and the like are written as a backslash and three octal digits there.
fn unescape(field: &str) -> String {
    let mut out = Vec::new();
    let mut bytes = field.as_bytes();
    while let [first, rest @ ..] = bytes {
        if let (b'\\', [a @ b'0'..=b'3', b @ b'0'..=b'7', c @ b'0'..=b'7', after @ ..]) = (first, rest) {
            out.push((a - b'0') << 6 | (b - b'0') << 3 | (c - b'0'));
            bytes = after;
        } else {
            out.push(*first);
            bytes = rest;
        }
    }
    String::from_utf8_lossy(&out).into_owned()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn mounts_are_read_as_linux_lists_them() {
        let list = "29 1 254:0 / / rw,relatime - ext4 /dev/vda rw,discard\n\
                    129 29 0:55 / /mnt/My\\040Share rw master:1 shared:2 - cifs //nas/My\\040Share\\134x rw,vers=3.1.1\n\
                    30 29 8:17 / /media/me/STICK rw - fuseblk /dev/sdb1 rw\n";
        let m = mount_in(list, "129").unwrap();
        assert_eq!((m.kind.as_str(), m.source.as_str()), ("cifs", "//nas/My Share\\x"));
        assert_eq!(mount_in(list, "29").unwrap().source, "/dev/vda");
        assert_eq!(mount_in(list, "30").unwrap().kind, "fuseblk");
        assert!(mount_in(list, "9").is_none() && mount_in(list, "2").is_none());
        assert_eq!(unescape("a\\0"), "a\\0");
    }

    #[test]
    fn this_disk_is_known() {
        let dir = Dir::open(&std::env::temp_dir()).unwrap();
        assert!(disk_identity(&dir).is_some());
        assert!(Dir::open(Path::new("/")).unwrap().is_disk_top());
        assert!(Dir::open(Path::new("/proc")).unwrap().is_disk_top());
        assert!(!Dir::open(Path::new("/usr")).unwrap().is_disk_top());
    }
}
