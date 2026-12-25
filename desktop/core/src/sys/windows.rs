//! The Windows side.
//!
//! What's in a folder is opened through the folder's handle with `NtCreateFile`, which is also what Windows' own calls come
//! down to. It takes a name as it is: none of the other things Windows makes of a path (a device called NUL, dots at the
//! end left out) happen to it.

use super::{Id, Kind, Stat, Time};
use crate::files::names::NameRules;
use std::ffi::{OsStr, OsString};
use std::fs::{File, OpenOptions};
use std::io;
use std::os::windows::ffi::{OsStrExt, OsStringExt};
use std::os::windows::fs::{FileExt, OpenOptionsExt};
use std::os::windows::io::{AsHandle, AsRawHandle, BorrowedHandle, FromRawHandle, OwnedHandle};
use std::path::{Component, Path, PathBuf, Prefix};
use std::ptr::{null, null_mut};
use std::sync::OnceLock;
use std::time::Duration;
use windows_sys::Wdk::Foundation::OBJECT_ATTRIBUTES;
use windows_sys::Wdk::Storage::FileSystem as nt;
use windows_sys::Win32::Foundation::{self as win, HANDLE, NTSTATUS, UNICODE_STRING};
use windows_sys::Win32::Security::{self as security, PSECURITY_DESCRIPTOR};
use windows_sys::Win32::Storage::FileSystem as fs;
use windows_sys::Win32::System::IO::IO_STATUS_BLOCK;
use windows_sys::Win32::System::SystemServices::FLUSH_FLAGS_NO_SYNC;

pub use std::os::windows::io::AsHandle as Open;

/// OneDrive and Dropbox leave names like these alone.
pub const SCRATCH_PREFIX: &str = "~filekey-";
pub const SCRATCH_SUFFIX: &str = ".tmp";
/// A temp file goes by itself when FileKey ends.
pub const TEMP_FILES_VANISH: bool = true;
/// Making links takes a right most people don't have.
pub const MAKES_LINKS: bool = false;

const SHARE_ALL: u32 = fs::FILE_SHARE_READ | fs::FILE_SHARE_WRITE | fs::FILE_SHARE_DELETE;

/// A folder, held open.
#[derive(Debug)]
pub struct Dir(OwnedHandle);

impl AsHandle for Dir {
    fn as_handle(&self) -> BorrowedHandle<'_> {
        self.0.as_handle()
    }
}

/// How something in a folder is opened.
struct How {
    access: u32,
    share: u32,
    /// `FILE_OPEN` or `FILE_CREATE`.
    disposition: u32,
    options: u32,
    /// For something new.
    attributes: u32,
    /// For something new that only this user may open.
    security: PSECURITY_DESCRIPTOR,
}

impl How {
    const fn open(access: u32, options: u32) -> Self {
        Self { access, share: SHARE_ALL, disposition: nt::FILE_OPEN, options, attributes: 0, security: null_mut() }
    }

    const fn create(access: u32, options: u32, attributes: u32) -> Self {
        Self { access, share: fs::FILE_SHARE_NONE, disposition: nt::FILE_CREATE, options, attributes, security: null_mut() }
    }
}

const LIST: u32 = fs::FILE_LIST_DIRECTORY | fs::FILE_TRAVERSE | fs::FILE_READ_ATTRIBUTES;
const READ_WRITE: u32 = fs::FILE_GENERIC_READ | fs::FILE_GENERIC_WRITE;

impl Dir {
    /// The folder at `path`, to make things in and find them by name. It needn't be one whose names can be listed: a drop
    /// folder is a place for a result too.
    pub fn open(path: &Path) -> io::Result<Self> {
        open_path(path, fs::FILE_TRAVERSE | fs::FILE_READ_ATTRIBUTES, 0).and_then(Self::from_handle)
    }

    /// The folder at `path` itself, never one a link there leads to, to go through what's in it.
    pub fn open_to_list(path: &Path) -> io::Result<Self> {
        let link = open_path(path, fs::FILE_READ_ATTRIBUTES, fs::FILE_FLAG_OPEN_REPARSE_POINT)?;
        not_a_link(&link)?;
        same_item(open_path(path, LIST, 0)?, &link).and_then(Self::from_handle)
    }

    fn from_handle(handle: OwnedHandle) -> io::Result<Self> {
        if stat(&handle)?.kind == Kind::Folder { Ok(Self(handle)) } else { Err(error(win::ERROR_DIRECTORY)) }
    }

    /// The folder `name` in this one, the same way.
    pub fn dir(&self, name: &OsStr) -> io::Result<Self> {
        self.open_itself(name, LIST, nt::FILE_DIRECTORY_FILE, SHARE_ALL).map(Self)
    }

    pub fn stat(&self) -> io::Result<Stat> {
        stat(self)
    }

    /// What `name` is: a link itself.
    pub fn look(&self, name: &OsStr) -> io::Result<Stat> {
        stat(self.nt_open(name, &How::open(fs::FILE_READ_ATTRIBUTES, nt::FILE_OPEN_REPARSE_POINT))?)
    }

    /// What `name` leads to.
    pub fn follow(&self, name: &OsStr) -> io::Result<Stat> {
        stat(self.nt_open(name, &How::open(fs::FILE_READ_ATTRIBUTES, 0))?)
    }

    /// Give `each` every name in the folder, in the disk's order.
    pub fn list<E: From<io::Error>>(&self, mut each: impl FnMut(OsString) -> Result<(), E>) -> Result<(), E> {
        // As the entries are aligned.
        let mut buf = vec![0u64; 8192];
        let mut class = fs::FileFullDirectoryRestartInfo;
        loop {
            let len = size_of_val(&buf[..]) as u32;
            // SAFETY: the buffer is as long as it's said to be.
            if unsafe { fs::GetFileInformationByHandleEx(raw(self), class, buf.as_mut_ptr().cast(), len) } == 0 {
                let e = io::Error::last_os_error();
                return match code(&e) {
                    // Some say an empty folder has no files at all, not even "." and "..".
                    win::ERROR_NO_MORE_FILES | win::ERROR_FILE_NOT_FOUND => Ok(()),
                    _ => Err(e.into()),
                };
            }
            class = fs::FileFullDirectoryInfo;
            let bytes = buf.as_ptr().cast::<u8>();
            let mut at = 0;
            loop {
                // SAFETY: Windows filled the buffer with entries, each of which says where the next one starts and how long
                // its name is.
                let (next, name) = unsafe {
                    let entry = bytes.add(at).cast::<fs::FILE_FULL_DIR_INFO>();
                    let len = (*entry).FileNameLength as usize / 2;
                    let name = std::slice::from_raw_parts((&raw const (*entry).FileName).cast::<u16>(), len);
                    ((*entry).NextEntryOffset as usize, OsString::from_wide(name))
                };
                if name != "." && name != ".." {
                    each(name)?;
                }
                if next == 0 {
                    break;
                }
                at += next;
            }
        }
    }

    /// Whether the person may open `name`, a folder or a file, and look through or read it.
    pub fn may_read(&self, name: &OsStr, folder: bool) -> io::Result<()> {
        let options = if folder { nt::FILE_DIRECTORY_FILE } else { nt::FILE_NON_DIRECTORY_FILE };
        self.open_itself(name, fs::FILE_READ_DATA | fs::FILE_READ_ATTRIBUTES, options, SHARE_ALL).map(drop)
    }

    /// Open the file `name` to read, never what a link there leads to.
    pub fn read_file(&self, name: &OsStr) -> io::Result<Reading> {
        let options = nt::FILE_NON_DIRECTORY_FILE | nt::FILE_SEQUENTIAL_ONLY;
        reading(|share| self.open_itself(name, fs::FILE_GENERIC_READ, options, share).map(File::from))
    }

    /// Make a new, empty file. Nothing else can open it until it's closed. Who can then is up to the folder it's in.
    pub fn new_file(&self, name: &OsStr) -> io::Result<File> {
        self.nt_open(name, &How::create(READ_WRITE, nt::FILE_NON_DIRECTORY_FILE, fs::FILE_ATTRIBUTE_ARCHIVE)).map(File::from)
    }

    /// A hidden file to write a result in, which goes by itself when it's closed. `private` says that what goes in isn't
    /// encrypted, so only this user may open it, whoever may open what's in the folder.
    pub fn new_temp_file(&self, name: &OsStr, private: bool) -> io::Result<File> {
        let how = How::create(READ_WRITE | fs::DELETE, nt::FILE_NON_DIRECTORY_FILE, fs::FILE_ATTRIBUTE_ARCHIVE | fs::FILE_ATTRIBUTE_HIDDEN);
        let file = if private { self.create_private(name, how, false)? } else { self.nt_open(name, &how)? };
        let file = File::from(file);
        // Without this it's only a crash or a power cut that leaves it, for the next launch to remove.
        let _ = delete_on_close(&file, true);
        Ok(file)
    }

    /// A new file with no name, which Windows doesn't have.
    pub fn new_unnamed_file(&self) -> io::Result<Option<File>> {
        Ok(None)
    }

    pub fn name_file(&self, _file: &File, _name: &OsStr) -> io::Result<()> {
        Err(io::ErrorKind::Unsupported.into())
    }

    /// Make a folder in one that only this user can open, so it's the same with this one.
    pub fn new_dir(&self, name: &OsStr) -> io::Result<()> {
        self.nt_open(name, &How::create(LIST, nt::FILE_DIRECTORY_FILE, 0)).map(drop)
    }

    /// Make a folder that only this user can open, whoever may open what's in this one.
    pub fn new_private_dir(&self, name: &OsStr, hidden: bool) -> io::Result<()> {
        let attributes = if hidden { fs::FILE_ATTRIBUTE_HIDDEN } else { 0 };
        self.create_private(name, How::create(LIST, nt::FILE_DIRECTORY_FILE, attributes), true).map(drop)
    }

    fn create_private(&self, name: &OsStr, how: How, folder: bool) -> io::Result<OwnedHandle> {
        match self.nt_open(name, &How { security: only_this_user(folder)?, ..how }) {
            // A server may know nothing of this user, or of such rules. Then its own say who can open it.
            Err(e) if !super::is_taken(&e) && !Disk::of(self)?.local => self.nt_open(name, &how),
            made => made,
        }
    }

    pub fn new_link(&self, _target: &[u8], _name: &OsStr) -> io::Result<()> {
        Err(io::ErrorKind::Unsupported.into())
    }

    pub fn read_link(&self, _name: &OsStr) -> io::Result<Vec<u8>> {
        Err(io::ErrorKind::Unsupported.into())
    }

    pub fn set_link_modified(&self, _name: &OsStr, _at: Time) -> io::Result<()> {
        Err(io::ErrorKind::Unsupported.into())
    }

    pub fn remove_file(&self, name: &OsStr) -> io::Result<()> {
        self.remove(name, nt::FILE_NON_DIRECTORY_FILE)
    }

    /// Remove an empty folder.
    pub fn remove_dir(&self, name: &OsStr) -> io::Result<()> {
        self.remove(name, nt::FILE_DIRECTORY_FILE)
    }

    fn remove(&self, name: &OsStr, options: u32) -> io::Result<()> {
        let options = options | nt::FILE_OPEN_REPARSE_POINT;
        let item = self.nt_open(name, &How::open(fs::DELETE | fs::FILE_READ_ATTRIBUTES, options))?;
        // This way its name is free at once, even while a virus scanner still has it open.
        let flags = fs::FILE_DISPOSITION_FLAG_DELETE
            | fs::FILE_DISPOSITION_FLAG_POSIX_SEMANTICS
            | fs::FILE_DISPOSITION_FLAG_IGNORE_READONLY_ATTRIBUTE;
        match set_info(&item, fs::FileDispositionInfoEx, &fs::FILE_DISPOSITION_INFO_EX { Flags: flags }) {
            Err(e) if is_unsupported(&e) => {}
            done => return done,
        }
        // FAT, network disks and older versions of Windows 10 don't have that.
        if stat(&item)?.dos & 1 != 0 {
            let _ = self.nt_open(name, &How::open(fs::FILE_WRITE_ATTRIBUTES, options)).and_then(|item| set_dos(item, 0));
        }
        delete_on_close(&item, true)
    }

    /// Remove a temp file. `file` is that, while it's still open.
    pub fn discard(&self, name: &OsStr, file: Option<File>) -> io::Result<()> {
        match file {
            Some(file) => delete_on_close(&file, true),
            None => self.remove_file(name),
        }
    }

    /// Whether it's the top of a disk, or of what a server shares.
    pub fn is_disk_top(&self) -> bool {
        let Ok(path) = final_path(self, fs::VOLUME_NAME_NONE) else { return false };
        let path = path.to_string_lossy().into_owned();
        // On a network disk that starts with the server's name and the share's.
        let above = if Disk::of(self).is_ok_and(|disk| disk.local) { 0 } else { 2 };
        path.split('\\').filter(|part| !part.is_empty()).count() <= above
    }

    /// How much more fits on its disk, or `None` when the disk doesn't say. A network disk that says nothing does may only
    /// not know.
    pub fn free_space(&self, local: bool) -> Option<u64> {
        let size = self.volume_size().ok()?;
        let free = u64::try_from(size.available).ok()?.checked_mul(size.unit())?;
        (free > 0 || local).then_some(free)
    }

    /// The size of the pieces its disk gives out.
    pub fn block_size(&self) -> u64 {
        self.volume_size().map_or(0, |size| size.unit())
    }

    fn volume_size(&self) -> io::Result<VolumeSize> {
        let mut size = VolumeSize::default();
        let mut done = IO_STATUS_BLOCK::default();
        let len = size_of::<VolumeSize>() as u32;
        // SAFETY: the struct is laid out as Windows fills it in, and as long as it's said to be.
        check(unsafe {
            nt::NtQueryVolumeInformationFile(raw(self), &mut done, (&raw mut size).cast(), len, nt::FileFsFullSizeInformation)
        })?;
        Ok(size)
    }

    /// Have everything written in this folder so far really there. (Each file was written out when it was closed. What's
    /// left is to tell the disk itself not to keep it back.)
    pub fn sync_disk(&self) -> io::Result<()> {
        // Not every disk does this for a folder, and one that doesn't isn't a failure to save.
        if let Ok(itself) = self.nt_open(OsStr::new("."), &How::open(fs::FILE_GENERIC_WRITE, nt::FILE_DIRECTORY_FILE)) {
            let _ = File::from(itself).sync_all();
        }
        Ok(())
    }

    /// Have what's called what in this folder really on its disk, as far as that does this for a folder.
    pub fn sync_names(&self) {
        let _ = self.sync_disk();
    }

    /// Open `name` itself, and fail when it's a link. What's only kept in the cloud is a link of a kind too, to Windows, and
    /// opens as what it stands for.
    fn open_itself(&self, name: &OsStr, access: u32, options: u32, share: u32) -> io::Result<OwnedHandle> {
        let itself = How { share, ..How::open(access, options | nt::FILE_OPEN_REPARSE_POINT) };
        let item = self.nt_open(name, &itself)?;
        if not_a_link(&item)? {
            return Ok(item);
        }
        same_item(self.nt_open(name, &How { options, ..itself })?, &item)
    }

    fn nt_open(&self, name: &OsStr, how: &How) -> io::Result<OwnedHandle> {
        // No name at all is the folder itself.
        let mut name: Vec<u16> = if name == "." { Vec::new() } else { name.encode_wide().collect() };
        let bytes = u16::try_from(name.len() * 2).map_err(|_| error(win::ERROR_FILENAME_EXCED_RANGE))?;
        let name = UNICODE_STRING { Length: bytes, MaximumLength: bytes, Buffer: name.as_mut_ptr() };
        let object = OBJECT_ATTRIBUTES {
            Length: size_of::<OBJECT_ATTRIBUTES>() as u32,
            RootDirectory: raw(self),
            ObjectName: &name,
            Attributes: win::OBJ_CASE_INSENSITIVE,
            SecurityDescriptor: how.security.cast(),
            SecurityQualityOfService: null(),
        };
        let mut handle: HANDLE = null_mut();
        let mut done = IO_STATUS_BLOCK::default();
        // SAFETY: everything pointed to lives until the call returns, and the handle is this folder's.
        check(unsafe {
            nt::NtCreateFile(
                &mut handle,
                how.access | fs::SYNCHRONIZE,
                &object,
                &mut done,
                null(),
                how.attributes,
                how.share,
                how.disposition,
                how.options | nt::FILE_SYNCHRONOUS_IO_NONALERT,
                null(),
                0,
            )
        })?;
        // SAFETY: it was just opened, and is nobody else's.
        Ok(unsafe { OwnedHandle::from_raw_handle(handle) })
    }
}

/// `FILE_FS_FULL_SIZE_INFORMATION`: "available" is what this user may still use.
#[repr(C)]
#[derive(Default)]
struct VolumeSize {
    total: i64,
    available: i64,
    free: i64,
    sectors: u32,
    bytes: u32,
}

impl VolumeSize {
    fn unit(&self) -> u64 {
        u64::from(self.sectors) * u64::from(self.bytes)
    }
}

/// Fail when an item, opened as it is, is a link. `false`: it stands for something else in another way.
fn not_a_link(item: &OwnedHandle) -> io::Result<bool> {
    let basic: fs::FILE_BASIC_INFO = info(item, fs::FileBasicInfo)?;
    let tag = reparse_tag(item, basic.FileAttributes)?;
    if is_link(tag) { Err(error(win::ERROR_STOPPED_ON_SYMLINK)) } else { Ok(tag == 0) }
}

/// Give back `opened`, once sure that it's still `item`: something may have been put in its place meanwhile.
fn same_item(opened: OwnedHandle, item: &OwnedHandle) -> io::Result<OwnedHandle> {
    if stat(&opened)?.id == stat(item)?.id { Ok(opened) } else { Err(error(win::ERROR_STOPPED_ON_SYMLINK)) }
}

/// Symbolic links, junctions, and folders where another disk is: Windows marks what leads to another item with this bit.
fn is_link(tag: u32) -> bool {
    tag & 0x2000_0000 != 0
}

/// What an item with these attributes stands for, or 0 when that's only itself. FAT, which has no other kind, doesn't even know
/// the question.
fn reparse_tag(item: impl AsHandle, attributes: u32) -> io::Result<u32> {
    if attributes & fs::FILE_ATTRIBUTE_REPARSE_POINT == 0 {
        return Ok(0);
    }
    info::<fs::FILE_ATTRIBUTE_TAG_INFO>(item, fs::FileAttributeTagInfo).map(|about| about.ReparseTag)
}

/// A file open to read.
pub struct Reading {
    pub file: File,
    /// Another program has it open to write in.
    pub in_use: bool,
}

/// Open the file at `path` to read, or what a link there leads to.
pub fn read_file(path: &Path) -> io::Result<Reading> {
    reading(|share| {
        OpenOptions::new().access_mode(win::GENERIC_READ).share_mode(share).custom_flags(fs::FILE_FLAG_SEQUENTIAL_SCAN).open(long(path))
    })
}

/// Nobody can write in the file while FileKey reads it, as when Windows copies one. That can't be had when another program
/// has it open to write in already.
fn reading(open: impl Fn(u32) -> io::Result<File>) -> io::Result<Reading> {
    match open(fs::FILE_SHARE_READ | fs::FILE_SHARE_DELETE) {
        Err(e) if code(&e) == win::ERROR_SHARING_VIOLATION => Ok(Reading { file: open(SHARE_ALL)?, in_use: true }),
        file => Ok(Reading { file: file?, in_use: false }),
    }
}

/// Open what's at `path`, a file or a folder, whoever else has it open.
fn open_path(path: &Path, access: u32, flags: u32) -> io::Result<OwnedHandle> {
    let mut options = OpenOptions::new();
    options.access_mode(access).share_mode(SHARE_ALL).custom_flags(fs::FILE_FLAG_BACKUP_SEMANTICS | flags);
    options.open(long(path)).map(OwnedHandle::from)
}

/// The path in the form that has no limit to its length, and that Windows takes as it is.
fn long(path: &Path) -> PathBuf {
    let Some(Component::Prefix(prefix)) = path.components().next() else { return path.to_owned() };
    if !path.is_absolute() {
        return path.to_owned();
    }
    let rest = |start: &str, skip: &OsStr| {
        let mut out = OsString::from(start);
        out.push(OsString::from_wide(&path.as_os_str().encode_wide().skip(skip.encode_wide().count()).collect::<Vec<_>>()));
        PathBuf::from(out)
    };
    match prefix.kind() {
        Prefix::Disk(_) => rest(r"\\?\", OsStr::new("")),
        Prefix::UNC(..) => rest(r"\\?\UNC\", OsStr::new(r"\\")),
        _ => path.to_owned(),
    }
}

pub fn stat(item: impl AsHandle) -> io::Result<Stat> {
    let item = item.as_handle();
    let other = Stat {
        kind: Kind::Other,
        size: 0,
        mode: 0,
        id: Id { disk: 0, item: 0 },
        modified: Time { seconds: 0, nanos: 0 },
        changed: Time { seconds: 0, nanos: 0 },
        dos: 0,
        mine: true,
    };
    // SAFETY: the handle is open.
    if unsafe { fs::GetFileType(raw(item)) } != fs::FILE_TYPE_DISK {
        return Ok(other);
    }
    let basic: fs::FILE_BASIC_INFO = info(item, fs::FileBasicInfo)?;
    let standard: fs::FILE_STANDARD_INFO = info(item, fs::FileStandardInfo)?;
    let tag = reparse_tag(item, basic.FileAttributes)?;
    // Sockets, pipes and devices that Linux on Windows has made.
    let special = matches!(tag, 0x8000_0023..=0x8000_0026);
    // The permissions are what a zip says of an ordinary file and folder. Windows' own are of another kind.
    let (kind, mode) = match () {
        () if is_link(tag) => (Kind::Link, 0o120_777),
        () if standard.Directory => (Kind::Folder, 0o040_755),
        () if special => (Kind::Other, 0),
        () => (Kind::File, 0o100_644),
    };
    Ok(Stat {
        kind,
        size: u64::try_from(standard.EndOfFile).unwrap_or(0),
        mode,
        id: id(item)?,
        modified: to_time(basic.LastWriteTime),
        changed: to_time(basic.ChangeTime),
        dos: (basic.FileAttributes & 0x17) as u8,
        ..other
    })
}

fn id(item: BorrowedHandle) -> io::Result<Id> {
    if let Ok(id) = info::<fs::FILE_ID_INFO>(item, fs::FileIdInfo) {
        return Ok(Id { disk: id.VolumeSerialNumber, item: u128::from_le_bytes(id.FileId.Identifier) });
    }
    // FAT, and some network disks, have only this.
    let mut about = fs::BY_HANDLE_FILE_INFORMATION::default();
    // SAFETY: the handle is open.
    ok(unsafe { fs::GetFileInformationByHandle(raw(item), &mut about) })?;
    Ok(Id { disk: about.dwVolumeSerialNumber.into(), item: u128::from(about.nFileIndexHigh) << 32 | u128::from(about.nFileIndexLow) })
}

/// What `path` leads to.
pub fn stat_path(path: &Path) -> io::Result<Stat> {
    stat(open_path(path, fs::FILE_READ_ATTRIBUTES, 0)?)
}

/// What's at `path`: a link itself.
pub fn look_path(path: &Path) -> io::Result<Stat> {
    stat(open_path(path, fs::FILE_READ_ATTRIBUTES, fs::FILE_FLAG_OPEN_REPARSE_POINT)?)
}

/// The full path of what `path` leads to, with no links in it.
pub fn real_path(path: &Path) -> io::Result<PathBuf> {
    full_path(open_path(path, fs::FILE_READ_ATTRIBUTES, 0)?)
}

fn full_path(item: impl AsHandle) -> io::Result<PathBuf> {
    // A disk without a letter has only the second.
    final_path(&item, fs::VOLUME_NAME_DOS).or_else(|_| final_path(&item, fs::VOLUME_NAME_GUID)).map(PathBuf::from)
}

fn final_path(item: impl AsHandle, form: u32) -> io::Result<OsString> {
    let mut buf = vec![0u16; 512];
    loop {
        // SAFETY: the buffer is as long as it's said to be.
        let len = unsafe { fs::GetFinalPathNameByHandleW(raw(&item), buf.as_mut_ptr(), buf.len() as u32, form) } as usize;
        match len {
            0 => return Err(io::Error::last_os_error()),
            len if len < buf.len() => return Ok(OsString::from_wide(&buf[..len])),
            len => buf.resize(len + 1, 0),
        }
    }
}

pub fn read_at(file: &File, offset: u64, buf: &mut [u8]) -> io::Result<usize> {
    match file.seek_read(buf, offset) {
        Err(e) if code(&e) == win::ERROR_HANDLE_EOF => Ok(0),
        read => read,
    }
}

pub fn write_at(file: &File, offset: u64, bytes: &[u8]) -> io::Result<usize> {
    file.seek_write(bytes, offset)
}

/// Tell Windows that a file was downloaded, as a browser does: then Windows checks it before it opens it, and Office opens
/// it to read only.
pub fn mark_downloaded(file: &File) -> io::Result<()> {
    if is_wine() {
        // It would be a file of its own there, beside this one.
        return Ok(());
    }
    // Nothing more of a file can be opened once it's marked to go.
    let standard: fs::FILE_STANDARD_INFO = info(file, fs::FileStandardInfo)?;
    if standard.DeletePending {
        delete_on_close(file, false)?;
    }
    let mut path = full_path(file)?.into_os_string();
    path.push(":Zone.Identifier");
    let marked = OpenOptions::new()
        .write(true)
        .create(true)
        .truncate(true)
        .open(path)
        .and_then(|mut mark| io::Write::write_all(&mut mark, b"[ZoneTransfer]\r\nZoneId=3\r\n"));
    if standard.DeletePending {
        delete_on_close(file, true)?;
    }
    marked
}

/// Whether it's one of the links that Windows keeps out of sight in people's folders, for programs from long ago: "My Music"
/// in Documents and the like. Nobody may look through those.
pub fn is_system_link(st: &Stat) -> bool {
    st.kind == Kind::Link && st.dos & 6 == 6
}

/// Make a folder for FileKey itself, and those on its path. It's in the person's own, which nobody else can open.
pub fn make_private_folders(path: &Path) -> io::Result<()> {
    std::fs::create_dir_all(path)
}

/// Windows has other rules for who may open something, which are set when it's made.
pub fn set_mode(_item: impl AsHandle, _mode: u32) -> io::Result<()> {
    Ok(())
}

/// Make an item read-only, hidden or a system item, as DOS and zips write that.
pub fn set_dos(item: impl AsHandle, dos: u8) -> io::Result<()> {
    set_basic(item, fs::FILE_BASIC_INFO { FileAttributes: u32::from(dos & 7) | fs::FILE_ATTRIBUTE_ARCHIVE, ..Default::default() })
}

pub fn set_modified(item: impl AsHandle, at: Time) -> io::Result<()> {
    set_basic(item, fs::FILE_BASIC_INFO { LastWriteTime: from_time(at), LastAccessTime: from_time(at), ..Default::default() })
}

/// What's 0 stays as it is.
fn set_basic(item: impl AsHandle, basic: fs::FILE_BASIC_INFO) -> io::Result<()> {
    match set_info(&item, fs::FileBasicInfo, &basic) {
        // It's open for something else only.
        Err(e) if super::is_denied(&e) => {
            let itself = Dir(item.as_handle().try_clone_to_owned()?).nt_open(OsStr::new("."), &How::open(fs::FILE_WRITE_ATTRIBUTES, 0))?;
            set_info(&itself, fs::FileBasicInfo, &basic)
        }
        done => done,
    }
}

/// Close one of many files that were written in. This writes it out, but leaves it to the last of them to have the disk itself
/// keep nothing back, which takes a while each time.
pub fn close_one_of_many(file: File) -> io::Result<()> {
    if is_wine() {
        return file.sync_all();
    }
    let mut done = IO_STATUS_BLOCK::default();
    // SAFETY: the handle is open, and there are no parameters.
    let flushed = check(unsafe { nt::NtFlushBuffersFileEx(raw(&file), FLUSH_FLAGS_NO_SYNC, null(), 0, &mut done) });
    match flushed {
        Err(e) if is_unsupported(&e) => file.sync_all(),
        done => done,
    }
}

/// Whether it's Wine that runs FileKey, as in some of its tests. It lacks a few things, and ends a program that asks for some
/// of them.
pub(crate) fn is_wine() -> bool {
    use windows_sys::Win32::System::LibraryLoader::{GetModuleHandleW, GetProcAddress};
    use windows_sys::core::{s, w};
    // SAFETY: it only looks a name up in a library that's always loaded.
    unsafe { GetProcAddress(GetModuleHandleW(w!("ntdll.dll")), s!("wine_get_version")).is_some() }
}

/// Mark an open file to go when it's closed, whichever way that comes about, or to stay after all.
fn delete_on_close(file: impl AsHandle, delete: bool) -> io::Result<()> {
    set_info(file, fs::FileDispositionInfo, &fs::FILE_DISPOSITION_INFO { DeleteFile: delete })
}

/// Give a temp file in the folder `dir` its real name there. It fails when that's taken.
pub fn rename_temp_file(file: &File, dir: &Dir, to: &OsStr) -> io::Result<()> {
    // Most often it's this that finds a name taken, before the file is anything but a temp file for a moment.
    if dir.look(to).is_ok() {
        return Err(io::ErrorKind::AlreadyExists.into());
    }
    const HIDDEN: u8 = fs::FILE_ATTRIBUTE_HIDDEN as u8;
    if let Err(e) = set_dos(file, 0)
        && stat(file)?.dos & HIDDEN != 0
    {
        return Err(e);
    }
    let renamed = delete_on_close(file, false).and_then(|()| rename(file, dir, to));
    if renamed.is_err() {
        let _ = delete_on_close(file, true);
        let _ = set_dos(file, HIDDEN);
    }
    renamed
}

/// Rename the folder `from`, in `from_dir`, to `to` in the folder `into`. It fails when that's taken. While a virus scanner or
/// the search index has something in it open Windows won't, so then this tries again for a few seconds, until `stop` says so.
pub fn rename_folder(from_dir: &Dir, from: &OsStr, into: &Dir, to: &OsStr, stop: &dyn Fn() -> bool) -> io::Result<()> {
    let mut wait = Duration::from_millis(20);
    loop {
        let how = How::open(fs::DELETE | fs::FILE_READ_ATTRIBUTES, nt::FILE_DIRECTORY_FILE | nt::FILE_OPEN_REPARSE_POINT);
        let e = match from_dir.nt_open(from, &how).and_then(|folder| rename(&folder, into, to)) {
            Ok(()) => return Ok(()),
            Err(e) => e,
        };
        let in_use = matches!(code(&e), win::ERROR_ACCESS_DENIED | win::ERROR_SHARING_VIOLATION);
        if !in_use || wait > Duration::from_secs(3) || stop() {
            return Err(e);
        }
        std::thread::sleep(wait);
        wait *= 2;
    }
}

/// Rename an open item, never in anything's place.
fn rename(item: impl AsHandle, into: &Dir, to: &OsStr) -> io::Result<()> {
    let by_handle = rename_to(&item, raw(into), &to.encode_wide().collect::<Vec<_>>());
    let Err(e) = by_handle else { return Ok(()) };
    if super::is_taken(&e) || matches!(code(&e), win::ERROR_ACCESS_DENIED | win::ERROR_SHARING_VIOLATION | win::ERROR_DISK_FULL) {
        return Err(e);
    }
    // Some disks (and Wine's) only take a full path. As the system itself writes those, it's "\??\C:\..." for "\\?\C:\...".
    let path: Vec<u16> = full_path(into)?.join(to).as_os_str().encode_wide().collect();
    let Some(rest) = path.strip_prefix(&r"\\?\".encode_utf16().collect::<Vec<_>>()[..]) else { return Err(e) };
    let path: Vec<u16> = r"\??\".encode_utf16().chain(rest.iter().copied()).collect();
    rename_to(&item, null_mut(), &path)
}

fn rename_to(item: impl AsHandle, into: HANDLE, to: &[u16]) -> io::Result<()> {
    let start = std::mem::offset_of!(fs::FILE_RENAME_INFO, FileName);
    let len = (start + size_of_val(to)).max(size_of::<fs::FILE_RENAME_INFO>());
    let mut buf = vec![0u64; len.div_ceil(8)];
    let about = buf.as_mut_ptr().cast::<fs::FILE_RENAME_INFO>();
    let mut done = IO_STATUS_BLOCK::default();
    // SAFETY: the buffer has room for the struct with the name at its end, and is aligned for it.
    check(unsafe {
        (*about).Anonymous.ReplaceIfExists = false;
        (*about).RootDirectory = into;
        (*about).FileNameLength = size_of_val(to) as u32;
        (&raw mut (*about).FileName).cast::<u16>().copy_from_nonoverlapping(to.as_ptr(), to.len());
        nt::NtSetInformationFile(raw(item), &mut done, about.cast(), len as u32, nt::FileRenameInformation)
    })
}

/// The rules for an item that only this user, the system and administrators can open. A folder passes them on to what's made in
/// it.
fn only_this_user(folder: bool) -> io::Result<PSECURITY_DESCRIPTOR> {
    static RULES: [OnceLock<usize>; 2] = [OnceLock::new(), OnceLock::new()];
    let rules = &RULES[usize::from(folder)];
    if rules.get().is_none() {
        let inherit = if folder { "OICI" } else { "" };
        let user = user_sid()?;
        let text = format!("D:P(A;{inherit};FA;;;{user})(A;{inherit};FA;;;SY)(A;{inherit};FA;;;BA)\0");
        let text: Vec<u16> = text.encode_utf16().collect();
        let mut made: PSECURITY_DESCRIPTOR = null_mut();
        // SAFETY: the text ends in a NUL. What's made is never freed, as it's kept for as long as FileKey runs.
        ok(unsafe {
            security::Authorization::ConvertStringSecurityDescriptorToSecurityDescriptorW(text.as_ptr(), 1, &mut made, null_mut())
        })?;
        let _ = rules.set(made as usize);
    }
    Ok(rules.get().copied().unwrap_or_default() as PSECURITY_DESCRIPTOR)
}

/// This user's number, as text.
fn user_sid() -> io::Result<String> {
    use windows_sys::Win32::System::Threading::{GetCurrentProcess, OpenProcessToken};
    let mut token: HANDLE = null_mut();
    // SAFETY: the token is this process's own, and closed after. The buffer is aligned for the struct, and as long as it's said
    // to be. The text is Windows' until it's freed.
    unsafe {
        ok(OpenProcessToken(GetCurrentProcess(), security::TOKEN_QUERY, &mut token))?;
        let token = OwnedHandle::from_raw_handle(token);
        let mut buf = [0u64; 32];
        let mut len = 0;
        ok(security::GetTokenInformation(raw(&token), security::TokenUser, buf.as_mut_ptr().cast(), size_of_val(&buf) as u32, &mut len))?;
        let user = &*buf.as_ptr().cast::<security::TOKEN_USER>();
        let mut text = null_mut();
        ok(security::Authorization::ConvertSidToStringSidW(user.User.Sid, &mut text))?;
        let len = (0..).take_while(|&i| *text.add(i) != 0).count();
        let sid = String::from_utf16_lossy(std::slice::from_raw_parts(text, len));
        win::LocalFree(text.cast());
        Ok(sid)
    }
}

// What went wrong

/// How a disk says that it can't do something at all.
pub fn is_unsupported(e: &io::Error) -> bool {
    matches!(code(e), win::ERROR_INVALID_FUNCTION | win::ERROR_NOT_SUPPORTED | win::ERROR_INVALID_PARAMETER | win::ERROR_INVALID_LEVEL)
}

/// The item isn't there, or something else is: a folder on its path that isn't one now, or a link in its place.
pub fn is_gone(e: &io::Error) -> bool {
    matches!(
        code(e),
        win::ERROR_FILE_NOT_FOUND
            | win::ERROR_PATH_NOT_FOUND
            | win::ERROR_DIRECTORY
            | win::ERROR_STOPPED_ON_SYMLINK
            | win::ERROR_DELETE_PENDING
    )
}

/// The name is one the disk can't hold.
pub fn is_bad_name(e: &io::Error) -> bool {
    matches!(code(e), win::ERROR_INVALID_NAME | win::ERROR_BAD_PATHNAME | win::ERROR_FILENAME_EXCED_RANGE)
}

fn code(e: &io::Error) -> u32 {
    e.raw_os_error().unwrap_or(0) as u32
}

fn error(code: u32) -> io::Error {
    io::Error::from_raw_os_error(code as i32)
}

fn ok(done: i32) -> io::Result<()> {
    if done == 0 { Err(io::Error::last_os_error()) } else { Ok(()) }
}

fn check(status: NTSTATUS) -> io::Result<()> {
    match status {
        // Windows would call that "access denied".
        win::STATUS_DELETE_PENDING => Err(error(win::ERROR_DELETE_PENDING)),
        // SAFETY: it only looks the number up.
        ..0 => Err(error(unsafe { win::RtlNtStatusToDosError(status) })),
        _ => Ok(()),
    }
}

// Small helpers

fn raw(item: impl AsHandle) -> HANDLE {
    item.as_handle().as_raw_handle()
}

/// One of the structs `GetFileInformationByHandleEx` fills in. (All of them are plain numbers.)
fn info<T: Default>(item: impl AsHandle, class: i32) -> io::Result<T> {
    let mut about = T::default();
    // SAFETY: the callers pair each class with its struct, and that's as long as it's said to be.
    ok(unsafe { fs::GetFileInformationByHandleEx(raw(item), class, (&raw mut about).cast(), size_of::<T>() as u32) })?;
    Ok(about)
}

fn set_info<T>(item: impl AsHandle, class: i32, about: &T) -> io::Result<()> {
    // SAFETY: as above.
    ok(unsafe { fs::SetFileInformationByHandle(raw(item), class, (&raw const *about).cast(), size_of::<T>() as u32) })
}

/// Windows counts tenths of a microsecond from the start of 1601.
const TICKS: i64 = 10_000_000;
const YEARS_1601_TO_1970: i64 = 11_644_473_600;

fn to_time(ticks: i64) -> Time {
    Time { seconds: ticks.div_euclid(TICKS) - YEARS_1601_TO_1970, nanos: (ticks.rem_euclid(TICKS) * 100) as u32 }
}

fn from_time(at: Time) -> i64 {
    (at.seconds + YEARS_1601_TO_1970) * TICKS + i64::from(at.nanos / 100)
}

/// A name as a zip has it, or `None` when it isn't text.
pub fn name_bytes(name: &OsStr) -> Option<&[u8]> {
    name.to_str().map(str::as_bytes)
}

/// The name to give an item called `bytes` in a zip.
pub fn name_from_bytes(bytes: &[u8]) -> Option<OsString> {
    std::str::from_utf8(bytes).ok().map(OsString::from)
}

/// Every bit of a path, whether it's text or not.
pub fn path_to_bytes(path: &Path) -> Vec<u8> {
    path.as_os_str().encode_wide().flat_map(u16::to_le_bytes).collect()
}

pub fn path_from_bytes(bytes: Vec<u8>) -> Option<PathBuf> {
    let (units, rest) = bytes.as_chunks::<2>();
    rest.is_empty().then(|| OsString::from_wide(&units.iter().map(|unit| u16::from_le_bytes(*unit)).collect::<Vec<_>>()).into())
}

// Disks

/// What matters about a disk.
#[derive(Clone, Copy, Debug)]
pub struct Disk {
    /// It's attached to this computer. A network disk's server has the last word on its files' times and on who may open them.
    pub local: bool,
    /// An item has the same number there for good. On a FAT disk that says where its name is, which can move.
    pub keeps_numbers: bool,
    /// It keeps Unix permissions, which no disk does here.
    pub keeps_modes: bool,
    pub names: NameRules,
    /// How coarsely it keeps times.
    pub grain: Duration,
}

impl Disk {
    /// The disk an open file or folder is on.
    pub fn of(item: impl AsHandle) -> io::Result<Self> {
        let (mut name, mut longest) = ([0u16; 64], 0u32);
        // SAFETY: the buffer is as long as it's said to be, and what isn't wanted is left out.
        ok(unsafe {
            fs::GetVolumeInformationByHandleW(
                raw(&item),
                null_mut(),
                0,
                null_mut(),
                &mut longest,
                null_mut(),
                name.as_mut_ptr(),
                name.len() as u32,
            )
        })?;
        let kind = String::from_utf16_lossy(&name[..name.iter().position(|&c| c == 0).unwrap_or(name.len())]);
        let local = !is_remote(&item)?;
        // FAT32, exFAT; and a server's own disk can be one.
        let coarse = !local || kind.to_ascii_uppercase().contains("FAT");
        let longest = usize::try_from(longest).ok().filter(|n| (1..=255).contains(n)).unwrap_or(255);
        Ok(Self {
            local,
            keeps_numbers: !coarse,
            keeps_modes: false,
            names: NameRules { longest, ..NameRules::WINDOWS },
            grain: Duration::from_millis(if coarse { 2000 } else { 20 }),
        })
    }
}

fn is_remote(item: impl AsHandle) -> io::Result<bool> {
    /// `FILE_FS_DEVICE_INFORMATION`
    #[repr(C)]
    #[derive(Default)]
    struct Device {
        kind: u32,
        characteristics: u32,
    }
    const FILE_REMOTE_DEVICE: u32 = 0x10;
    let mut device = Device::default();
    let mut done = IO_STATUS_BLOCK::default();
    let len = size_of::<Device>() as u32;
    // SAFETY: the struct is laid out as Windows fills it in, and as long as it's said to be.
    check(unsafe { nt::NtQueryVolumeInformationFile(raw(item), &mut done, (&raw mut device).cast(), len, nt::FileFsDeviceInformation) })?;
    Ok(device.characteristics & FILE_REMOTE_DEVICE != 0)
}

/// What tells a disk from another one with its letter later, and stays the same when it's plugged in again: the number Windows
/// gave it, or the server and what it shares.
pub fn disk_identity(item: impl AsHandle) -> Option<String> {
    // "\\?\Volume{...}\Folder"
    if let Ok(path) = final_path(&item, fs::VOLUME_NAME_GUID) {
        let path = path.to_string_lossy().into_owned();
        if let Some(volume) = path.strip_prefix(r"\\?\").and_then(|rest| rest.split('\\').next()).filter(|v| v.starts_with("Volume{")) {
            return Some(volume.to_lowercase());
        }
    }
    // "\\?\UNC\server\share\Folder"
    let path = final_path(&item, fs::VOLUME_NAME_DOS).ok()?.to_string_lossy().into_owned();
    match path.strip_prefix(r"\\?\UNC\") {
        Some(rest) => Some(rest.split('\\').take(2).collect::<Vec<_>>().join("\\").to_lowercase()),
        None => path.strip_prefix(r"\\?\")?.split('\\').next().map(str::to_lowercase),
    }
}

/// Where the item with this number is now, on the disk that the folder `there` is on. FAT and network disks can't say.
pub fn find_by_number(there: &Path, item: u128) -> Option<PathBuf> {
    let hint = open_path(there, fs::FILE_READ_ATTRIBUTES, 0).ok()?;
    let by_long_id = fs::FILE_ID_DESCRIPTOR_0 { ExtendedFileId: fs::FILE_ID_128 { Identifier: item.to_le_bytes() } };
    let by_id = fs::FILE_ID_DESCRIPTOR_0 { FileId: i64::try_from(item).unwrap_or(0) };
    [(fs::ExtendedFileIdType, by_long_id), (fs::FileIdType, by_id)].into_iter().find_map(|(kind, id)| {
        let which = fs::FILE_ID_DESCRIPTOR { dwSize: size_of::<fs::FILE_ID_DESCRIPTOR>() as u32, Type: kind, Anonymous: id };
        let flags = fs::FILE_FLAG_BACKUP_SEMANTICS | fs::FILE_FLAG_OPEN_REPARSE_POINT;
        // SAFETY: the handle is open, and the struct lives until the call returns.
        let found = unsafe { fs::OpenFileById(raw(&hint), &which, fs::FILE_READ_ATTRIBUTES, SHARE_ALL, null(), flags) };
        // SAFETY: it was just opened, and is nobody else's.
        let found = (found != win::INVALID_HANDLE_VALUE).then(|| unsafe { OwnedHandle::from_raw_handle(found) })?;
        full_path(&found).ok()
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn times_are_the_same_both_ways() {
        // 2024-02-29 12:34:56.7890123
        let at = Time { seconds: 1_709_210_096, nanos: 789_012_300 };
        assert_eq!(from_time(at), 133_536_836_967_890_123);
        assert_eq!(to_time(133_536_836_967_890_123), at);
        assert_eq!(to_time(0), Time { seconds: -YEARS_1601_TO_1970, nanos: 0 });
    }

    #[test]
    fn paths_are_given_in_the_long_form() {
        for (path, want) in [
            (r"C:\Users\Ann\a.txt", r"\\?\C:\Users\Ann\a.txt"),
            (r"\\nas\files\a.txt", r"\\?\UNC\nas\files\a.txt"),
            (r"\\?\C:\a.txt", r"\\?\C:\a.txt"),
            (r"\\.\NUL", r"\\.\NUL"),
        ] {
            assert_eq!(long(Path::new(path)), Path::new(want));
        }
    }

    #[test]
    fn this_disk_is_known() {
        let dir = Dir::open(&std::env::temp_dir()).unwrap();
        assert!(disk_identity(&dir).is_some() && Disk::of(&dir).unwrap().names == NameRules::WINDOWS);
        assert!(Dir::open(Path::new(r"C:\")).unwrap().is_disk_top());
        assert!(!dir.is_disk_top());
        assert!(dir.free_space(true).unwrap() > 0 && dir.block_size() > 0);
        // What `sync_disk` lets pass on another disk.
        let itself = dir.nt_open(OsStr::new("."), &How::open(fs::FILE_GENERIC_WRITE, nt::FILE_DIRECTORY_FILE)).unwrap();
        File::from(itself).sync_all().unwrap();
    }
}
