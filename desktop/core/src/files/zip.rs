//! The zip a folder is locked as: writing one, and reading one back.
//!
//! Its entries are stored under one top folder, one right after another from the start of the file, and then comes the
//! directory. Names are marked UTF-8 when they aren't plain ASCII. A number too big for its place (a size, an offset, the
//! count) is in a ZIP64 field or record, as the format has it, so every zip tool reads it. There are no other extra fields.
//! Times are a zip's: local time, to 2 seconds.
//!
//! The Mac app makes the same zips, and filekey.app makes simpler ones of the same kind. The reader takes only those, so a
//! folder is never made from a zip that another program would read another way.

use super::folder::{Item, fits_some_disk};
use super::names::is_bidi_control;
use super::source::{read_at, write_at};
use super::unpack::{Stop, ZipReason};
use super::{CancelFlag, write_failure};
use crate::error::{Error, Result, os_message};
use crate::sys::{self, Kind, Time};
use chrono::{DateTime, Datelike, Local, NaiveDate, TimeDelta, TimeZone, Timelike};
use std::fs::File;
use std::io;

/// The directory of a zip this big is as much as FileKey takes into memory.
pub(super) const MAX_ENTRIES: usize = 500_000;
pub(super) const MAX_DIRECTORY: u64 = 128 << 20;
/// Parts in one name, the top folder's included. Real folders are nowhere near this deep.
pub(super) const MAX_DEPTH: usize = 100;
pub(super) const MAX_NAME: usize = 4096;
pub(super) const MAX_LINK: usize = 1024;

const LOCAL: u32 = 0x0403_4B50;
const CENTRAL: u32 = 0x0201_4B50;
const DESCRIPTOR: u32 = 0x0807_4B50;
const END: u32 = 0x0605_4B50;
const END64: u32 = 0x0606_4B50;
const LOCATOR64: u32 = 0x0706_4B50;
/// The name is UTF-8.
const UTF8: u16 = 0x0800;
/// The checksum and the sizes come after the data.
const SIZES_AFTER: u16 = 0x0008;
/// What's in a number's place when it's in a ZIP64 field instead.
const ONES: u64 = u32::MAX as u64;

pub(super) struct EntrySizes {
    pub local: u64,
    pub central: u64,
}

/// How many bytes an entry takes besides its data: its own header, and its record in the directory.
pub(super) fn entry_sizes(name: usize, size: u64, offset: u64) -> EntrySizes {
    let extra = if size >= ONES { 16 } else { 0 } + if offset >= ONES { 8 } else { 0 };
    EntrySizes {
        local: 30 + name as u64 + if size >= ONES { 20 } else { 0 },
        central: 46 + name as u64 + if extra > 0 { 4 + extra } else { 0 },
    }
}

fn low(n: u64) -> u32 {
    n.min(ONES) as u32
}

// Writing

/// Writes a zip into a file, from its start on.
pub(super) struct ZipWriter<'a> {
    file: &'a File,
    offset: u64,
    /// Headers waiting to be written, so that many small files don't take many small writes.
    pending: Vec<u8>,
    current: Option<Entry>,
    directory: Vec<u8>,
    count: u64,
}

/// The entry that's being written.
struct Entry {
    at: u64,
    crc: crc32fast::Hasher,
    /// Its record in the directory, but for the checksum.
    record: Vec<u8>,
}

const BUFFER: usize = 1 << 20;

impl<'a> ZipWriter<'a> {
    pub fn new(file: &'a File) -> Self {
        Self { file, offset: 0, pending: Vec::with_capacity(BUFFER), current: None, directory: Vec::new(), count: 0 }
    }

    pub fn add_folder(&mut self, item: &Item) -> Result<()> {
        self.start(item, 0)?;
        self.finish_entry(false)
    }

    pub fn add_link(&mut self, item: &Item, target: &[u8]) -> Result<()> {
        self.start(item, target.len() as u64)?;
        self.write(target)?;
        self.finish_entry(true)
    }

    /// Begin a file. `write` then takes what's in it, and `finish_file` ends it.
    pub fn start_file(&mut self, item: &Item) -> Result<()> {
        self.start(item, item.stat.size)
    }

    pub fn write(&mut self, bytes: &[u8]) -> Result<()> {
        if let Some(entry) = &mut self.current {
            entry.crc.update(bytes);
        }
        self.flush()?;
        write_at(self.file, self.offset, bytes).map_err(|e| failure(&e))?;
        self.offset += bytes.len() as u64;
        Ok(())
    }

    pub fn finish_file(&mut self) -> Result<()> {
        self.finish_entry(true)
    }

    fn start(&mut self, item: &Item, size: u64) -> Result<()> {
        let (name, st, at) = (item.zip_name, &item.stat, self.offset);
        let (wide_size, wide_offset) = (size >= ONES, at >= ONES);
        let version: u16 = if wide_size || wide_offset { 45 } else { 10 };
        let flags = if name.is_ascii() { 0 } else { UTF8 };
        let (time, date) = to_dos_time(st.modified);

        // What both the entry's header and its record in the directory say. The checksum comes once the data is in.
        let mut common = Vec::with_capacity(26);
        for field in [version, flags, 0, time, date] {
            put(&mut common, &field.to_le_bytes());
        }
        for field in [0, low(size), low(size)] {
            put(&mut common, &field.to_le_bytes());
        }
        put(&mut common, &(name.len() as u16).to_le_bytes());

        let header = &mut self.pending;
        put(header, &LOCAL.to_le_bytes());
        put(header, &common);
        put(header, &(if wide_size { 20u16 } else { 0 }).to_le_bytes());
        put(header, name);
        if wide_size {
            put_field64(header, &[size, size]);
        }

        // Its record: that, then where it starts, and its type and permissions, as Unix has them in the high half and DOS in
        // the low byte.
        let mut record = Vec::with_capacity(80 + name.len());
        put(&mut record, &CENTRAL.to_le_bytes());
        put(&mut record, &0x031E_u16.to_le_bytes()); // made on Unix, by version 3.0
        put(&mut record, &common);
        let mut wide = Vec::new();
        if wide_size {
            wide.extend([size, size]);
        }
        if wide_offset {
            wide.push(at);
        }
        let extra = if wide.is_empty() { 0 } else { 4 + 8 * wide.len() as u16 };
        for field in [extra, 0, 0, 0] {
            put(&mut record, &field.to_le_bytes()); // then no comment, on the one disk, with no hint of what's in it
        }
        put(&mut record, &(st.mode << 16 | u32::from(st.dos)).to_le_bytes());
        put(&mut record, &low(at).to_le_bytes());
        put(&mut record, name);
        if !wide.is_empty() {
            put_field64(&mut record, &wide);
        }

        self.offset += entry_sizes(name.len(), size, at).local;
        self.current = Some(Entry { at, crc: crc32fast::Hasher::new(), record });
        if self.pending.len() >= BUFFER { self.flush() } else { Ok(()) }
    }

    fn finish_entry(&mut self, has_data: bool) -> Result<()> {
        let Some(mut entry) = self.current.take() else { return Ok(()) };
        if has_data {
            let crc = entry.crc.finalize().to_le_bytes();
            self.flush()?;
            write_at(self.file, entry.at + 14, &crc).map_err(|e| failure(&e))?;
            entry.record[16..20].copy_from_slice(&crc);
        }
        self.directory.append(&mut entry.record);
        self.count += 1;
        Ok(())
    }

    /// Write the directory, and what ends a zip.
    pub fn finish(mut self) -> Result<()> {
        let start = self.offset;
        let size = self.directory.len() as u64;
        let mut end = std::mem::take(&mut self.directory);
        // 65,535 entries read as all ones, which without the ZIP64 records could mean more.
        if self.count >= 0xFFFF || size >= ONES || start >= ONES {
            put(&mut end, &END64.to_le_bytes());
            put(&mut end, &44u64.to_le_bytes());
            put(&mut end, &0x032D_u16.to_le_bytes());
            put(&mut end, &45u16.to_le_bytes());
            put(&mut end, &[0; 8]);
            for field in [self.count, self.count, size, start] {
                put(&mut end, &field.to_le_bytes());
            }
            put(&mut end, &LOCATOR64.to_le_bytes());
            put(&mut end, &[0; 4]);
            put(&mut end, &(start + size).to_le_bytes());
            put(&mut end, &1u32.to_le_bytes());
        }
        let count = self.count.min(0xFFFF) as u16;
        put(&mut end, &END.to_le_bytes());
        for field in [0, 0, count, count] {
            put(&mut end, &field.to_le_bytes());
        }
        put(&mut end, &low(size).to_le_bytes());
        put(&mut end, &low(start).to_le_bytes());
        put(&mut end, &[0; 2]);
        self.write(&end)
    }

    fn flush(&mut self) -> Result<()> {
        if !self.pending.is_empty() {
            let at = self.offset - self.pending.len() as u64;
            write_at(self.file, at, &self.pending).map_err(|e| failure(&e))?;
            self.pending.clear();
        }
        Ok(())
    }
}

fn put(out: &mut Vec<u8>, bytes: &[u8]) {
    out.extend_from_slice(bytes);
}

/// The one extra field there is: what didn't fit where it belongs.
fn put_field64(out: &mut Vec<u8>, numbers: &[u64]) {
    put(out, &1u16.to_le_bytes());
    put(out, &(8 * numbers.len() as u16).to_le_bytes());
    for n in numbers {
        put(out, &n.to_le_bytes());
    }
}

fn failure(e: &io::Error) -> Error {
    if sys::is_full(e) {
        return Error::new("write_failed", "there isn't room on the disk to zip it");
    }
    write_failure(e, "can't write its zip")
}

/// A time as a zip keeps it: an odd second rounds up, as zip does. A zip has years from 1980 to 2107, and earlier and
/// later times stop there.
fn to_dos_time(t: Time) -> (u16, u16) {
    const FIRST: (u16, u16) = (0, 1 << 5 | 1);
    const LAST: (u16, u16) = (23 << 11 | 59 << 5 | 29, 127 << 9 | 12 << 5 | 31);
    let seconds = t.seconds.saturating_add(t.seconds & 1);
    let Some(at) = DateTime::from_timestamp(seconds, 0) else { return if seconds < 0 { FIRST } else { LAST } };
    let at = at.with_timezone(&Local);
    match at.year() {
        ..1980 => FIRST,
        1980..=2107 => {
            let time = at.hour() << 11 | at.minute() << 5 | (at.second().min(59) / 2);
            let date = (at.year() as u32 - 1980) << 9 | at.month() << 5 | at.day();
            (time as u16, date as u16)
        }
        _ => LAST,
    }
}

/// The moment a zip's time means here, or `None` when it isn't a real date and time.
fn from_dos_time((time, date): (u16, u16)) -> Option<Time> {
    let (time, date) = (u32::from(time), u32::from(date));
    let day = NaiveDate::from_ymd_opt((date >> 9) as i32 + 1980, date >> 5 & 0xF, date & 0x1F)?;
    let at = day.and_hms_opt(time >> 11, time >> 5 & 0x3F, (time & 0x1F) * 2)?;
    // When clocks go forward an hour is skipped. A time in it means one an hour later.
    let there = Local.from_local_datetime(&at).earliest().or_else(|| Local.from_local_datetime(&(at + TimeDelta::hours(1))).earliest())?;
    Some(Time { seconds: there.timestamp(), nanos: 0 })
}

// Reading

/// A decrypted zip. Reading past its end is the zip's fault, and it comes back. A read that fails is the disk's.
pub(super) struct ZipFile<'a> {
    file: &'a File,
    size: u64,
}

impl<'a> ZipFile<'a> {
    pub fn new(file: &'a File) -> Result<Self> {
        let size = sys::stat(file).map_err(|e| cannot_read_back(&e))?.size;
        Ok(Self { file, size })
    }

    pub fn read(&self, at: u64, count: usize) -> Result<Vec<u8>, Stop> {
        if at.checked_add(count as u64).is_none_or(|end| end > self.size) {
            return Err(bad("a place past its end"));
        }
        let mut out = vec![0; count];
        self.fill(at, &mut out)?;
        Ok(out)
    }

    pub fn fill(&self, at: u64, buf: &mut [u8]) -> Result<()> {
        if read_at(self.file, at, buf).map_err(|e| cannot_read_back(&e))? < buf.len() {
            return Err(Error::new("read_failed", "the decrypted zip got shorter while it was being unpacked"));
        }
        Ok(())
    }
}

fn cannot_read_back(e: &io::Error) -> Error {
    Error::new("read_failed", format!("can't read the decrypted zip back: {}", os_message(e)))
}

fn bad(detail: impl Into<String>) -> Stop {
    Stop::Zip(ZipReason::NOT_UNPACKABLE.with(detail))
}

/// One entry of a folder's zip, checked.
pub(super) struct ZipEntry {
    pub kind: Kind,
    /// Its owner can run it.
    pub executes: bool,
    /// Its DOS attributes, when it was made on a disk that has them.
    pub dos: u8,
    pub crc: u32,
    pub size: u64,
    pub data_start: u64,
    /// As the zip has it, checked (see `check_name`).
    pub name: Vec<u8>,
    local_offset: u64,
    flags: u16,
    modified: (u16, u16),
}

impl ZipEntry {
    pub fn modified(&self) -> Option<Time> {
        from_dos_time(self.modified)
    }

    /// Its name's parts below the top folder.
    pub fn parts(&self) -> impl Iterator<Item = &[u8]> {
        self.name.strip_suffix(b"/").unwrap_or(&self.name).split(|c| *c == b'/').skip(1)
    }
}

fn le16(b: &[u8], at: usize) -> u16 {
    u16::from_le_bytes([b[at], b[at + 1]])
}

fn le32(b: &[u8], at: usize) -> u32 {
    u32::from(le16(b, at)) | u32::from(le16(b, at + 2)) << 16
}

fn le64(b: &[u8], at: usize) -> u64 {
    u64::from(le32(b, at)) | u64::from(le32(b, at + 4)) << 32
}

/// What's in an entry's ZIP64 field, if it has one. There may be no other extra field.
fn field64<'b>(extra: &'b [u8], what: &str) -> Result<Option<&'b [u8]>, Stop> {
    match extra {
        [] => Ok(None),
        [1, 0, a, b, field @ ..] if field.len() == usize::from(u16::from_le_bytes([*a, *b])) => Ok(Some(field)),
        _ => Err(bad(format!("{what}: an extra field other than one ZIP64 field"))),
    }
}

/// Where a zip's directory is, and how many entries it has.
struct Directory {
    count: u64,
    start: u64,
    size: u64,
}

/// Read and check a folder's zip. Every name is checked, every entry's own header must agree with the directory, and what
/// follows its data with both. `foreign`: it's from someone else, and then its names may have no control characters either.
pub(super) fn read_folder_zip(z: &ZipFile, foreign: bool, most: usize, cancel: &CancelFlag) -> Result<Vec<ZipEntry>, Stop> {
    let directory = find_directory(z, most)?;
    let mut entries = read_directory(z, &directory, foreign, cancel)?;
    check_data(z, &directory, &mut entries, cancel)?;
    Ok(entries)
}

fn find_directory(z: &ZipFile, most: usize) -> Result<Directory, Stop> {
    // The end record has no comment, so it's the last 22 bytes.
    let end_at = z.size.checked_sub(22).ok_or_else(|| bad("too short"))?;
    let end = z.read(end_at, 22)?;
    if le32(&end, 0) != END || le16(&end, 20) != 0 {
        return Err(bad("no end record, or a comment"));
    }
    let (disk, directory_disk, here, all) = (le16(&end, 4), le16(&end, 6), le16(&end, 8), le16(&end, 10));
    let (size32, start32) = (u64::from(le32(&end, 12)), u64::from(le32(&end, 16)));
    let mut found = Directory { count: all.into(), start: start32, size: size32 };
    let mut ends_at = end_at;
    // A number too big for the end record reads all ones there, and is in the ZIP64 end record before it. It can also read
    // all ones because that's what it is (Info-ZIP's zip writes 65,535 entries without ZIP64). So the locator between the
    // two says which, unless the end record's own numbers put the directory right before it. Then they're the ones, even
    // when the last name ends in bytes like a locator's.
    let all_ones = here == 0xFFFF || all == 0xFFFF || size32 == ONES || start32 == ONES;
    let fits = size32 != ONES && start32 != ONES && start32 + size32 == end_at;
    if all_ones && !fits && end_at >= 20 && le32(&z.read(end_at - 20, 4)?, 0) == LOCATOR64 {
        let locator_at = end_at - 20;
        let record_at = locator_at.checked_sub(56).ok_or_else(|| bad("no room for ZIP64 end records"))?;
        let locator = z.read(locator_at, 20)?;
        if le32(&locator, 4) != 0 || le64(&locator, 8) != record_at || le32(&locator, 16) > 1 {
            return Err(bad("the ZIP64 locator"));
        }
        let r = z.read(record_at, 56)?;
        if le32(&r, 0) != END64 || le64(&r, 4) != 44 || le32(&r, 16) != 0 || le32(&r, 20) != 0 || le64(&r, 24) != le64(&r, 32) {
            return Err(bad("the ZIP64 end record"));
        }
        found = Directory { count: le64(&r, 32), size: le64(&r, 40), start: le64(&r, 48) };
        ends_at = record_at;
        let one_disk = [disk, directory_disk].iter().all(|d| [0, 0xFFFF].contains(d));
        let agree = [here, all].iter().all(|n| *n == 0xFFFF || u64::from(*n) == found.count)
            && (size32 == ONES || size32 == found.size)
            && (start32 == ONES || start32 == found.start);
        if !one_disk || !agree {
            return Err(bad("end records that disagree"));
        }
    } else if disk != 0 || directory_disk != 0 || here != all {
        return Err(bad("more than one disk"));
    }
    if found.count == 0 || found.count > most as u64 {
        return Err(bad(format!("{} entries", found.count)));
    }
    let fills = found.start.checked_add(found.size) == Some(ends_at);
    if !fills || found.size > MAX_DIRECTORY || found.size < found.count * 46 {
        return Err(bad("a directory that doesn't fill its place"));
    }
    Ok(found)
}

fn read_directory(z: &ZipFile, directory: &Directory, foreign: bool, cancel: &CancelFlag) -> Result<Vec<ZipEntry>, Stop> {
    let all = z.read(directory.start, directory.size as usize)?;
    let mut left = &all[..];
    let mut entries: Vec<ZipEntry> = Vec::with_capacity(directory.count as usize);
    let mut top: Option<Vec<u8>> = None;
    for i in 0..directory.count {
        if i % 4096 == 0 {
            cancel.check()?;
        }
        let what = format!("entry {i}");
        let bad = |detail: &str| Err(bad(format!("{what}: {detail}")));
        if left.len() < 46 || le32(left, 0) != CENTRAL {
            return bad("no directory record");
        }
        let (r, rest) = left.split_at(46);
        let (made_by, flags, method, crc) = (le16(r, 4), le16(r, 8), le16(r, 10), le32(r, 16));
        let (packed32, size32, external, offset32) = (le32(r, 20), le32(r, 24), le32(r, 38), le32(r, 42));
        let (name_length, extra_length, comment_length) = (usize::from(le16(r, 28)), usize::from(le16(r, 30)), le16(r, 32));
        if rest.len() < name_length + extra_length {
            return bad("past the directory's end");
        }
        let (name, rest) = rest.split_at(name_length);
        let (extra, rest) = rest.split_at(extra_length);
        left = rest;
        // Stored only, and with no flags but these two. Anything encrypted or compressed isn't unpacked.
        if comment_length != 0 || flags & !(UTF8 | SIZES_AFTER) != 0 || method != 0 {
            return bad(&format!("method {method}, flags {flags}, comment {comment_length}"));
        }
        if packed32 != size32 || le16(r, 34) != 0 {
            return bad("sizes that differ, or another disk");
        }
        let (mut size, mut local_offset) = (u64::from(size32), u64::from(offset32));
        if let Some(mut field) = field64(extra, &what)? {
            // The sizes first (16 bytes), then the offset (8), and only those that read all ones in their own place. One
            // that's exactly all ones may stay there (Info-ZIP's zip moves only bigger ones), so the field's length says
            // which are here.
            if size == ONES && field.len() >= 16 {
                if le64(field, 0) != le64(field, 8) {
                    return bad("ZIP64 sizes that disagree");
                }
                size = le64(field, 0);
                field = &field[16..];
            }
            if local_offset == ONES && field.len() == 8 {
                local_offset = le64(field, 0);
                field = &[];
            }
            if !field.is_empty() {
                return bad("a ZIP64 field that doesn't fit its entry");
            }
        }
        if size > z.size {
            return bad(&format!("{size} bytes"));
        }
        let (top_length, parts) = check_name(name, flags, foreign, &what)?;

        let is_folder = name.ends_with(b"/");
        let mut kind = if is_folder { Kind::Folder } else { Kind::File };
        let mut executes = false;
        // Made on Unix (3) or macOS (19), it has its type and permissions in the high half.
        if [3, 19].contains(&(made_by >> 8)) {
            let mode = external >> 16;
            match mode & 0o170_000 {
                0 => {}
                0o040_000 if is_folder => {}
                0o100_000 if !is_folder => {}
                0o120_000 if !is_folder => kind = Kind::Link,
                _ => return bad(&format!("a type that isn't its name's, or isn't a file, folder or link ({mode:o})")),
            }
            executes = kind == Kind::File && mode & 0o100 != 0;
        }
        match kind {
            Kind::Folder if size != 0 || crc != 0 => return bad("a folder with data"),
            Kind::Link if size == 0 || size > MAX_LINK as u64 => return bad(&format!("a link {size} bytes long")),
            _ => {}
        }
        // One top folder holds everything. Its own entry, when there is one, is a folder.
        let top = top.get_or_insert_with(|| name[..top_length].to_vec());
        if name[..top_length] != **top {
            return bad("more than one top folder");
        }
        if parts == 1 && kind != Kind::Folder {
            return bad("not in a folder");
        }
        entries.push(ZipEntry {
            kind,
            executes,
            dos: external as u8,
            crc,
            size,
            data_start: 0,
            name: name.to_vec(),
            local_offset,
            flags,
            modified: (le16(r, 12), le16(r, 14)),
        });
    }
    if !left.is_empty() {
        return Err(bad("more in the directory than its entries"));
    }
    Ok(entries)
}

/// The entries' data must come in the directory's order, one right after another from the start of the file to the
/// directory: nothing hidden between them, and no two that read the same bytes.
fn check_data(z: &ZipFile, directory: &Directory, entries: &mut [ZipEntry], cancel: &CancelFlag) -> Result<(), Stop> {
    let mut cursor = 0;
    for i in 0..entries.len() {
        if i % 1024 == 0 {
            cancel.check()?;
        }
        let what = format!("entry {i}");
        let bad = |detail: &str| Err(bad(format!("{what}: {detail}")));
        let next_start = entries.get(i + 1).map_or(directory.start, |next| next.local_offset);
        let e = &mut entries[i];
        if e.local_offset != cursor {
            return bad("not where the one before it ended");
        }
        let h = z.read(cursor, 30)?;
        let (name_length, extra_length) = (usize::from(le16(&h, 26)), usize::from(le16(&h, 28)));
        if le32(&h, 0) != LOCAL || le16(&h, 6) != e.flags || le16(&h, 8) != 0 || name_length != e.name.len() {
            return bad("a header that disagrees");
        }
        let rest = z.read(cursor + 30, name_length + extra_length)?;
        let (name, extra) = rest.split_at(name_length);
        if name != e.name {
            return bad("a name that disagrees");
        }
        let wide = field64(extra, &what)?;
        if wide.is_some_and(|field| field.len() != 16) {
            return bad("a ZIP64 field of another length");
        }
        if e.flags & SIZES_AFTER == 0 {
            let agrees = |n: u32| u64::from(n) == e.size || wide.is_some() && u64::from(n) == ONES;
            let wide_agrees = wide.is_none_or(|field| le64(field, 0) == e.size && le64(field, 8) == e.size);
            if le32(&h, 14) != e.crc || !agrees(le32(&h, 18)) || !agrees(le32(&h, 22)) || !wide_agrees {
                return bad("a checksum or sizes that disagree");
            }
        }
        e.data_start = cursor + 30 + rest.len() as u64;
        let data_end = match e.data_start.checked_add(e.size) {
            Some(end) if end <= directory.start => end,
            _ => return bad("data past the directory"),
        };
        cursor = data_end;
        if e.flags & SIZES_AFTER != 0 {
            // The checksum and both sizes, after a signature that's optional. The sizes have 8 bytes each when the header
            // has a ZIP64 field. Where the next entry starts says which it is.
            let (short, long) = if wide.is_some() { (20, 24) } else { (12, 16) };
            let length = next_start.checked_sub(data_end).filter(|n| [short, long].contains(n));
            let Some(length) = length else { return bad("nothing that gives its sizes where it should be") };
            let d = z.read(data_end, length as usize)?;
            let d = if length == long {
                if le32(&d, 0) != DESCRIPTOR {
                    return bad("sizes after it without their signature");
                }
                &d[4..]
            } else {
                &d[..]
            };
            let (packed, size) = if wide.is_some() { (le64(d, 4), le64(d, 12)) } else { (u64::from(le32(d, 4)), u64::from(le32(d, 8))) };
            if le32(d, 0) != e.crc || packed != e.size || size != e.size {
                return bad("a checksum or sizes after it that disagree");
            }
            cursor = next_start;
        }
    }
    if cursor != directory.start {
        return Err(bad("bytes between the last entry and the directory"));
    }
    Ok(())
}

/// Check an entry's name. It's UTF-8, and marked so when it isn't plain ASCII. It isn't absolute, has no NUL, and no part
/// that's empty, "." or "..". From someone else it also has no backslash (Windows takes that for a slash), no direction
/// controls (they can disguise a name, an .exe as a .pdf) and no other control characters. In your own, every name is one
/// your disk had. Names are never changed: what's checked is what's made. Gives how long its first part is (the top
/// folder's name), and how many parts it has.
pub(super) fn check_name(name: &[u8], flags: u16, foreign: bool, what: &str) -> Result<(usize, usize), Stop> {
    let refuse = |detail: &str| Err(Stop::Zip(ZipReason::UNSAFE_NAME.with(format!("{what}: {detail}"))));
    if name.is_empty() || name.len() > MAX_NAME {
        return refuse(&format!("a name {} bytes long", name.len()));
    }
    let Ok(text) = std::str::from_utf8(name) else { return refuse("a name that isn't UTF-8") };
    if !name.is_ascii() && flags & UTF8 == 0 {
        return refuse("a name that isn't marked UTF-8");
    }
    if text.contains('\0') || text.starts_with('/') {
        return refuse("NUL or absolute");
    }
    if foreign && text.contains(|c: char| c == '\\' || c.is_control() || is_bidi_control(c)) {
        return refuse("a backslash, or a direction or control character");
    }
    let parts = text.strip_suffix('/').unwrap_or(text).split('/');
    let count = parts.clone().count();
    if count > MAX_DEPTH {
        return refuse(&format!("{count} parts deep"));
    }
    for part in parts.clone() {
        if matches!(part, "" | "." | "..") {
            return refuse("an empty, . or .. part");
        }
        if !fits_some_disk(part.as_bytes()) {
            return Err(Stop::Zip(ZipReason::DISK_NAME.with(format!("{what}: a part {} bytes long", part.len()))));
        }
    }
    Ok((parts.clone().next().map_or(0, str::len), count))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn reason(name: &[u8], foreign: bool, flags: u16) -> &'static str {
        match check_name(name, flags, foreign, "it") {
            Ok(_) => "",
            Err(Stop::Zip(reason)) => reason.code,
            Err(Stop::Failed(e)) => e.code,
        }
    }

    #[test]
    fn names_are_checked() {
        let own = |name: &str| reason(name.as_bytes(), false, UTF8);
        let foreign = |name: &str| reason(name.as_bytes(), true, UTF8);
        for good in ["a/b.txt", "a/", "a/b/", "a/é.txt", "a/...", "a/..b", "a/.hidden", "a/ b "] {
            assert_eq!((own(good), foreign(good)), ("", ""), "{good}");
        }
        for not_safe in ["", "/a", "a//b", "a/./b", "a/../b", "../a", "a/..", "a/b//", "/", "a/\0b"] {
            assert_eq!((own(not_safe), foreign(not_safe)), ("unsafe_name", "unsafe_name"), "{not_safe}");
        }
        for only_own in ["a/b\\c", "a/b\nc", "a/\u{202E}gpj.exe", "a/b\u{7F}", "a/b\u{85}", "a/\u{200F}b", "a/\u{061C}b"] {
            assert_eq!((own(only_own), foreign(only_own)), ("", "unsafe_name"), "{only_own:?}");
        }
        assert_eq!(reason("a/é".as_bytes(), false, 0), "unsafe_name");
        assert_eq!(reason(b"a/\xFF", false, UTF8), "unsafe_name");
        assert_eq!(reason(b"a/plain", true, 0), "");
        assert_eq!(own(&format!("a/{}", "b".repeat(255))), "");
        assert_eq!(own(&format!("a/{}", "b".repeat(256))), "disk_name");
        assert_eq!(own(&format!("a/{}", "é".repeat(255))), "");
        assert_eq!(own(&"a/".repeat(100)), "");
        assert_eq!(own(&"a/".repeat(101)), "unsafe_name");
        assert_eq!(own(&format!("a/{}", "bb/".repeat(1366))), "unsafe_name");
        assert_eq!(check_name("Tôp/b/c".as_bytes(), UTF8, true, "").ok(), Some((4, 3)));
    }

    #[test]
    fn times_are_a_zips() {
        let at = |y, mo, d, h, mi, s| {
            let t = Local.from_local_datetime(&NaiveDate::from_ymd_opt(y, mo, d).unwrap().and_hms_opt(h, mi, s).unwrap()).unwrap();
            Time { seconds: t.timestamp(), nanos: 5 }
        };
        for (y, mo, d, h, mi, s) in
            [(1980, 1, 1, 0, 0, 0), (2025, 12, 31, 23, 59, 58), (2024, 2, 29, 12, 30, 2), (2107, 12, 31, 23, 59, 58)]
        {
            let t = at(y, mo, d, h, mi, s);
            assert_eq!(from_dos_time(to_dos_time(t)), Some(Time { nanos: 0, ..t }));
        }
        assert_eq!(from_dos_time(to_dos_time(at(2025, 6, 1, 10, 0, 1))), Some(Time { nanos: 0, ..at(2025, 6, 1, 10, 0, 2) }));
        assert_eq!(to_dos_time(at(1970, 6, 1, 0, 0, 0)), (0, 0x21));
        assert_eq!(to_dos_time(Time { seconds: i64::MIN, nanos: 0 }), (0, 0x21));
        assert_eq!(to_dos_time(at(2200, 1, 1, 0, 0, 0)), to_dos_time(at(2107, 12, 31, 23, 59, 58)));
        assert_eq!(to_dos_time(Time { seconds: i64::MAX, nanos: 0 }), to_dos_time(at(2107, 12, 31, 23, 59, 58)));
        // A 31st of February, a 13th month, an hour 25.
        for (time, date) in [(0, 45 << 9 | 2 << 5 | 31), (0, 45 << 9 | 13 << 5 | 1), (0, 0), (25 << 11, 45 << 9 | 1 << 5 | 1), (30, 0x21)] {
            assert_eq!(from_dos_time((time, date)), None);
        }
    }
}
