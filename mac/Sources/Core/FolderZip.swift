// Locking a folder: FileKey zips it itself, in the one form its unlock reads back (see Unpack.swift).
//
// The zip is stored, not compressed, like the web's bundles: what goes in is encrypted next, and big folders are
// mostly photos, video and other files that don't compress, so zipping goes at the speed of the disk. It has an entry
// for every item: the top folder first, then what's in each folder sorted by name, each folder's contents right after
// it. Links are kept as links. Names are the folder's own, marked UTF-8 when they aren't plain ASCII, as the web's
// bundles are. A number too big for its place (a size, an offset, the count) is in a ZIP64 field or record, as the
// format has it, so every zip tool reads it, and there are no other extra fields: no resource forks, extended
// attributes or ACLs (the web's bundles have none either), so there's no __MACOSX clutter when the zip is opened
// elsewhere. Times are a zip's: local time, to 2 seconds. A hard link is stored as a file of its own, so the two
// names come back as two files.
//
// A folder is walked three times: to check it, to zip it, and once more after. All three must find the same things,
// or the folder changed while it was being locked, and nothing is saved.
import CryptoKit
import Foundation
import UniformTypeIdentifiers
import zlib

extension FileOps {
    // MARK: Walking a folder

    /// Whether the file `leaf` in the folder open as `dirFD` is one macOS made to keep an item's extended attributes
    /// (an AppleDouble file: that format's mark and version, and a list of entries that all lie inside the file),
    /// not a file of the person's own with a "._" name, even one that starts the same way.
    static func isAppleDouble(_ dirFD: Int32, _ leaf: [UInt8]) -> Bool {
        let fd = withCName(leaf) { openat(dirFD, $0, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC) }
        guard fd >= 0 else { return false } // then it's read like any file, and one that can't be read says so
        defer { close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0, st.st_mode & S_IFMT == S_IFREG, st.st_size >= 26 else { return false }
        let size = UInt64(st.st_size)
        // The header: the mark, the version (2), 16 bytes of filler, and how many entries follow it.
        var head = [UInt8](repeating: 0, count: 26)
        guard pread(fd, &head, 26, 0) == 26, head[0..<8].elementsEqual([0x00, 0x05, 0x16, 0x07, 0x00, 0x02, 0x00, 0x00])
        else { return false }
        let count = Int(head[24]) << 8 | Int(head[25])
        let listEnd = 26 + 12 * count
        guard count > 0, UInt64(listEnd) <= size else { return false }
        // Each entry: its kind, then where its data starts and how long it is, which must be past the list and inside
        // the file.
        var list = [UInt8](repeating: 0, count: 12 * count)
        guard pread(fd, &list, 12 * count, 26) == 12 * count else { return false }
        func number(_ at: Int) -> UInt64 { list[at..<at + 4].reduce(0) { $0 << 8 | UInt64($1) } }
        for i in 0..<count {
            let start = number(12 * i + 4), length = number(12 * i + 8)
            guard start >= UInt64(listEnd), start + length <= size else { return false }
        }
        return true
    }

    /// An item a walk found.
    struct FolderItem {
        enum Kind { case folder, file, link }
        let kind: Kind
        /// Its name in the zip: the top folder's name, then "/" and a name for each step down, and a "/" at the end for
        /// a folder.
        let zipName: [UInt8]
        /// Its lstat when it was found.
        let st: stat
        /// The folder it's in, open while it's visited, and its name there. The top folder has neither (-1 and none).
        let parentFD: Int32
        let leaf: [UInt8]
    }

    /// What a walk found: a digest of every item (its zip name and what `digestLine` has of it), the total size of the
    /// files in it, which zipping counts up to, and how many items there are, the top folder included. The status-change
    /// time isn't in the digest: iCloud Drive sets it when it downloads a file that was only in the cloud, which zipping
    /// does, so every such folder would seem to change. Zipping goes by each file's status-change time from once it's
    /// here instead (see `zipFolder`).
    struct FolderSummary: Equatable {
        var digest = Data()
        var bytes: UInt64 = 0
        var items = 0
    }

    /// What goes into the digest for an item, after its zip name: its type and permissions, identity (device and inode),
    /// size and modification time. A folder's own size stays out: that's the disk's affair, and what's in the folder is
    /// in the digest anyway. NTFS-3G gives another size for the same folder once it has read it again, so a folder nobody
    /// had touched looked changed. On FAT and exFAT it stays as large as it was at its fullest.
    static func digestLine(_ kind: FolderItem.Kind, _ st: stat) -> String {
        let size = kind == .folder ? 0 : st.st_size
        return "\u{0}\(st.st_mode)\u{0}\(st.st_dev)\u{0}\(st.st_ino)\u{0}\(size)\u{0}\(st.st_mtimespec.tv_sec).\(st.st_mtimespec.tv_nsec)\n"
    }

    /// Check an item before any passkey prompt: a regular file that isn't already a FileKey file, or a folder that
    /// zips whole (see `walkFolder`). Throws the same errors `lock` would.
    public static func preflightLock(_ url: URL, cancel: CancelFlag? = nil) throws {
        if try checkLockable(url) == .folder {
            _ = try walkFolder(try realFolder(url), cancel: cancel, check: true)
        }
    }

    /// Walk `folder` (a real folder, from `realFolder`) and everything in it, links not followed: the folder first,
    /// then what's in each folder sorted by name (its bytes), each folder's contents right after it. On a disk that
    /// keeps extended attributes in "._" files (exFAT, FAT), the ones macOS made (AppleDouble files) are left out:
    /// they're the attributes, not the folder's files, and like every folder's attributes they stay out of its zip. A
    /// file of the person's own with such a name is kept. Anything the zip can't hold, or that
    /// FileKey's unlock couldn't give back as it was, ends the walk with an error that names it: something that isn't a
    /// file, folder or link (a socket), a name that isn't UTF-8 or is too long, folders nested too deep, more than a
    /// folder's zip may hold. So does a folder that can't be read through, so a folder never looks emptier than it is.
    /// With `check`, so do a package (an app, a library) and anything FileKey isn't allowed to open, found before a byte
    /// is read. `visit` gets each item as it's found. `root`: the folder, held open (the caller's to close), to walk
    /// wherever it is by now; without it, the folder at `folder`'s path is opened.
    static func walkFolder(_ folder: URL, root: Int32? = nil, cancel: CancelFlag?, check: Bool = false,
                           visit: ((FolderItem) throws -> Void)? = nil) throws -> FolderSummary {
        var hasher = SHA256()
        var summary = FolderSummary()
        // Where the next entry would start, and the directory's size so far: the zip's layout, for its limits.
        var offset: UInt64 = 0
        var directory: UInt64 = 0
        var keepsOnDisk: [dev_t: Bool] = [:]
        var seen = 0

        func failure(_ e: Int32, _ leaf: [UInt8]?) -> FileKeyError {
            guard let leaf else { return folderFailure(e, folder) }
            return itemFailure(e, leaf, in: folder)
        }

        func keeps(_ dev: dev_t, _ dirFD: Int32) -> Bool {
            if let known = keepsOnDisk[dev] { return known }
            let kept = keepsAttributes(fd: dirFD) != false
            keepsOnDisk[dev] = kept
            return kept
        }

        func add(_ kind: FolderItem.Kind, _ name: [UInt8], _ st: stat, _ parentFD: Int32, _ leaf: [UInt8]) throws {
            summary.items += 1
            let size: UInt64 = kind == .folder ? 0 : UInt64(max(0, st.st_size))
            let sizes = zipEntrySizes(name: name.count, size: size, at: offset)
            offset += sizes.local + size
            directory += sizes.central
            guard summary.items <= maxZipEntries, directory <= maxZipDirectoryBytes else { throw tooManyItems(folder) }
            hasher.update(data: name)
            hasher.update(data: Data(digestLine(kind, st).utf8))
            if kind == .file { summary.bytes += size }
            try visit?(FolderItem(kind: kind, zipName: name, st: st, parentFD: parentFD, leaf: leaf))
        }

        /// Everything in the folder open as `dirFD`, whose zip name is `prefix` (ending in "/"). `parts`: how many parts
        /// the names in it have.
        func walkIn(_ dirFD: Int32, _ prefix: [UInt8], _ path: String, _ dirLeaf: [UInt8]?, parts: Int) throws {
            for leaf in try listNames(dirFD, most: maxZipEntries, cancel: cancel, { failure($0, dirLeaf) }, tooMany: { tooManyItems(folder) }) {
                seen += 1
                if seen % 256 == 0 { try cancel?.check() }
                var st = stat()
                let e = withCName(leaf) { fstatat(dirFD, $0, &st, AT_SYMLINK_NOFOLLOW) == 0 ? 0 : errno }
                guard e == 0 else { throw failure(e, leaf) }
                let kind: FolderItem.Kind
                switch st.st_mode & S_IFMT {
                case S_IFREG: kind = .file
                case S_IFDIR: kind = .folder
                case S_IFLNK: kind = .link
                default: throw FileKeyError("not_a_file", containsMessage(folder, leaf, "which isn't a regular file or folder"))
                }
                if kind == .file, isSidecarName(leaf), !keeps(st.st_dev, dirFD), isAppleDouble(dirFD, leaf) { continue }
                guard decodeUTF8Strict(Data(leaf)) != nil else {
                    throw FileKeyError("unreadable_name", containsMessage(folder, leaf, "whose name FileKey can't read"))
                }
                guard nameFitsSomeDisk(leaf) else { throw FileKeyError("name_too_long", containsMessage(folder, leaf, "whose name is too long to encrypt")) }
                guard parts <= maxZipDepth else { throw FileKeyError("too_deep", containsMessage(folder, leaf, "which is nested too deep to encrypt")) }
                var name = prefix + leaf
                if kind == .folder { name.append(0x2F) }
                guard name.count <= maxZipNameBytes else {
                    throw FileKeyError("name_too_long", containsMessage(folder, leaf, "whose path is too long to encrypt"))
                }
                if kind == .link, st.st_size > maxLinkBytes {
                    throw FileKeyError("name_too_long", containsMessage(folder, leaf, "a link too long to encrypt"))
                }
                let childPath = path + "/" + String(decoding: leaf, as: UTF8.self)
                if check {
                    if kind == .folder, isPackageFolder(dirFD, leaf, path: childPath) {
                        throw FileKeyError("package", containsMessage(folder, leaf, "an app, library or other package, and FileKey can't encrypt those yet"))
                    }
                    if kind != .link {
                        let e = withCName(leaf) { faccessat(dirFD, $0, kind == .folder ? R_OK | X_OK : R_OK, 0) == 0 ? 0 : errno }
                        guard e == 0 else { throw failure(e, leaf) }
                    }
                    if kind == .file, try forkHoldsMore(dirFD, leaf, failure: { failure($0, leaf) }) { throw forkRefusal(folder, leaf) }
                }
                guard kind == .folder else {
                    try add(kind, name, st, dirFD, leaf)
                    continue
                }
                let (fd, oe) = withCName(leaf) { p -> (Int32, Int32) in
                    let fd = openat(dirFD, p, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                    return (fd, fd >= 0 ? 0 : errno)
                }
                guard fd >= 0 else { throw failure(oe, leaf) }
                defer { close(fd) }
                var opened = stat()
                guard fstat(fd, &opened) == 0, opened.st_dev == st.st_dev, opened.st_ino == st.st_ino else { throw changedError(folder) }
                try add(.folder, name, st, dirFD, leaf)
                try walkIn(fd, name, childPath, leaf, parts: parts + 1)
            }
        }

        let topName = Array(folder.lastPathComponent.utf8)
        guard !topName.isEmpty, !topName.contains(0x2F) else { throw FileKeyError("not_a_file", "FileKey can't encrypt a whole disk") }
        guard nameFitsSomeDisk(topName) else { throw FileKeyError("name_too_long", "\(display(folder))'s name is too long to encrypt") }
        if check {
            let allowed = if let root { faccessat(root, ".", R_OK | X_OK, 0) == 0 } else { access(folder.path, R_OK | X_OK) == 0 }
            if !allowed { throw failure(errno, nil) }
        }
        // A folder held open is opened again through itself, for a listing of its own: one goes on from where the last
        // through the same descriptor stopped.
        let topFD = if let root { openat(root, ".", O_RDONLY | O_DIRECTORY | O_CLOEXEC) }
            else { open(folder.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC) }
        guard topFD >= 0 else { throw failure(errno, nil) }
        defer { close(topFD) }
        var top = stat()
        guard fstat(topFD, &top) == 0 else { throw failure(errno, nil) }
        // Nor the top of any other disk: its zip would be all of the disk, and the folder it's in (/Volumes) can't
        // take the locked copy anyway.
        guard !isDiskTop(fd: topFD) else { throw FileKeyError("not_a_file", "FileKey can't encrypt a whole disk") }
        try add(.folder, topName + [0x2F], top, -1, [])
        try walkIn(topFD, topName + [0x2F], folder.path, nil, parts: 2)
        try cancel?.check()
        summary.digest = Data(hasher.finalize())
        return summary
    }

    /// Whether a folder a walk found is a package (an app, a library): what Foundation says for its path, or, for a
    /// path too long to ask by, what that goes by: an extension of a package type, or the folder's bundle bit.
    private static func isPackageFolder(_ dirFD: Int32, _ leaf: [UInt8], path: String) -> Bool {
        if path.utf8.count < Int(PATH_MAX) {
            return (try? URL(fileURLWithPath: path, isDirectory: true).resourceValues(forKeys: [.isPackageKey]))?.isPackage == true
        }
        let ext = (String(decoding: leaf, as: UTF8.self) as NSString).pathExtension
        if !ext.isEmpty, UTType(filenameExtension: ext, conformingTo: .directory)?.conforms(to: .package) == true { return true }
        var request = attrlist()
        request.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
        request.commonattr = attrgroup_t(ATTR_CMN_FNDRINFO)
        // The length, then the 32 bytes of Finder info, packed (4-byte parts keep Swift from padding them).
        struct Reply {
            var length: UInt32 = 0
            var info: (UInt32, UInt32, UInt32, UInt32, UInt32, UInt32, UInt32, UInt32) = (0, 0, 0, 0, 0, 0, 0, 0)
        }
        var reply = Reply()
        let got = withCName(leaf) { getattrlistat(dirFD, $0, &request, &reply, MemoryLayout<Reply>.size, UInt(FSOPT_NOFOLLOW)) }
        guard got == 0 else { return false }
        // A folder's Finder flags are bytes 8 and 9, big-endian; kHasBundle is 0x2000.
        let flags = withUnsafeBytes(of: reply.info) { UInt16($0[8]) << 8 | UInt16($0[9]) }
        return flags & 0x2000 != 0
    }

    /// The names in the folder open as `fd`, "." and ".." left out, sorted by their bytes. More than `most` ends the
    /// listing with `tooMany`, so a huge folder can't fill memory with names before a limit sees them. Stop is
    /// checked at every name, as listing a big folder on a slow disk can take a while.
    private static func listNames(_ fd: Int32, most: Int, cancel: CancelFlag?, _ failure: (Int32) -> FileKeyError,
                                  tooMany: () -> FileKeyError) throws -> [[UInt8]] {
        let copy = dup(fd)
        guard copy >= 0 else { throw failure(errno) }
        guard let d = fdopendir(copy) else {
            let e = errno
            close(copy)
            throw failure(e)
        }
        defer { closedir(d) }
        var names: [[UInt8]] = []
        while true {
            try cancel?.check()
            if testSlowListMs > 0 { usleep(testSlowListMs * 1000) }
            errno = 0
            guard let entry = readdir(d) else {
                let e = errno
                if e != 0 { throw failure(e) }
                break
            }
            let name = entryName(entry)
            if name != [0x2E], name != [0x2E, 0x2E] {
                guard names.count < most else { throw tooMany() }
                names.append(name)
            }
        }
        try cancel?.check()
        names.sort { $0.lexicographicallyPrecedes($1) }
        return names
    }

    /// "<folder> contains <item>, <what>": what's said about something in a folder being locked.
    static func containsMessage(_ folder: URL, _ leaf: [UInt8], _ what: String) -> String {
        "\(display(folder)) contains \(displayName(String(decoding: leaf, as: UTF8.self))), \(what)"
    }

    static func tooManyItems(_ folder: URL) -> FileKeyError {
        FileKeyError("too_many_items", "\(display(folder)) has too many items to encrypt as one folder. Encrypt the folders in it one at a time")
    }

    /// Why the folder being locked itself can't be looked through: gone or replaced (it changed), not allowed, or else.
    static func folderFailure(_ e: Int32, _ folder: URL) -> FileKeyError {
        if e == ENOENT || e == ENOTDIR || e == ELOOP { return changedError(folder) }
        if e == EACCES || e == EPERM { return FileKeyError("open_failed", "FileKey isn't allowed to open \(display(folder))") }
        return FileKeyError("open_failed", "FileKey couldn't read \(display(folder)): \(posixMessage(e))")
    }

    static func changedError(_ folder: URL) -> FileKeyError {
        FileKeyError("source_changed", "\(display(folder)) changed while it was being encrypted. Try again once it's finished changing")
    }

    /// What an errno from opening or reading `leaf`, in `folder` or a folder in it, means: gone or replaced since it was
    /// found (the folder changed), not FileKey's to open, or trouble with the disk.
    static func itemFailure(_ e: Int32, _ leaf: [UInt8], in folder: URL) -> FileKeyError {
        switch e {
        case ENOENT, ENOTDIR, ELOOP: return changedError(folder)
        case EACCES, EPERM: return FileKeyError("open_failed", containsMessage(folder, leaf, "which FileKey isn't allowed to open"))
        default: return FileKeyError("open_failed", containsMessage(folder, leaf, "which FileKey couldn't read: \(posixMessage(e))"))
        }
    }

    // MARK: Writing the zip

    /// How many bytes an entry takes in a folder's zip, given its name's length, its data's size and where it starts:
    /// its local header, and its record in the directory. A size or place too big for its 4 bytes is in a ZIP64 field:
    /// the local header's has both sizes, the directory's the sizes when they need it, then the place when it does.
    static func zipEntrySizes(name: Int, size: UInt64, at offset: UInt64) -> (local: UInt64, central: UInt64) {
        let wideSize = size >= 0xFFFF_FFFF, wideOffset = offset >= 0xFFFF_FFFF
        let extra: UInt64 = (wideSize ? 16 : 0) + (wideOffset ? 8 : 0)
        return (30 + UInt64(name) + (wideSize ? 20 : 0), 46 + UInt64(name) + (extra > 0 ? 4 + extra : 0))
    }

    /// Zip `folder` (a real folder, from `realFolder`, held open as `root` if given) into the new, empty file open as
    /// `fd` (the caller's to close), walking it as `walkFolder` does. Each file must be the one the walk found, and stay
    /// as it was until its last byte is in, or the folder changed. `written` hears how many bytes of its files are in so
    /// far, after every MiB. Returns what the walk found, for the caller to hold up against its own walks before and
    /// after, and each file's status-change time once it was read (in the walk's order; nil for one still only partly
    /// here from the cloud), which the walk after must find too, so a file changed once read is caught even with its
    /// modification time put back.
    static func zipFolder(_ folder: URL, root: Int32? = nil, into fd: Int32, cancel: CancelFlag?,
                          written: ((UInt64) throws -> Void)? = nil) throws -> (summary: FolderSummary, changes: [timespec?]) {
        var changes: [timespec?] = []
        let out = ZipOutput(fd)
        let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: 1 << 20, alignment: 16)
        defer { buffer.deallocate() }
        var directory: [UInt8] = []
        var count: UInt64 = 0
        var done: UInt64 = 0
        let summary = try walkFolder(folder, root: root, cancel: cancel) { item in
            let at = out.offset
            var crc: UInt32 = 0
            var target: [UInt8] = []
            var size: UInt64 = 0
            switch item.kind {
            case .folder:
                break
            case .file:
                size = UInt64(max(0, item.st.st_size))
            case .link:
                target = try readLink(item, in: folder)
                size = UInt64(target.count)
                crc = UInt32(truncatingIfNeeded: crc32(0, target, uInt(target.count)))
            }
            let flags: UInt16 = item.zipName.contains(where: { $0 >= 0x80 }) ? 0x0800 : 0
            let (time, date) = dosTime(item.st.st_mtimespec)
            let wideSize = size >= 0xFFFF_FFFF, wideOffset = at >= 0xFFFF_FFFF
            let version: UInt16 = wideSize || wideOffset ? 45 : 10
            let size32 = wideSize ? 0xFFFF_FFFF : UInt32(size)

            var header: [UInt8] = []
            header.reserveCapacity(50 + item.zipName.count)
            put32(&header, 0x0403_4B50)
            put16(&header, version)
            put16(&header, flags)
            put16(&header, 0) // stored
            put16(&header, time)
            put16(&header, date)
            put32(&header, crc) // a file's, once its data is in
            put32(&header, size32)
            put32(&header, size32)
            put16(&header, UInt16(item.zipName.count))
            put16(&header, wideSize ? 20 : 0)
            header += item.zipName
            if wideSize {
                put16(&header, 1)
                put16(&header, 16)
                put64(&header, size)
                put64(&header, size)
            }
            try out.add(header)
            switch item.kind {
            case .folder:
                break
            case .link:
                try out.add(target)
            case .file:
                let change: timespec?
                (crc, change) = try copyIntoZip(item, size: size, out: out, buffer: buffer, in: folder, cancel: cancel) { n in
                    done += n
                    try written?(done)
                }
                changes.append(change)
                try out.patch(crc, at: at + 14)
            }

            // Its record in the directory: as the header says, plus where the header is, and its type and permissions
            // (the high half of the external attributes, with the folder and read-only bits below, as zip has them).
            var external = UInt32(item.st.st_mode) << 16
            if item.kind == .folder { external |= 0x10 }
            if item.st.st_mode & S_IWUSR == 0 { external |= 0x01 }
            let extra: UInt16 = (wideSize ? 16 : 0) + (wideOffset ? 8 : 0)
            put32(&directory, 0x0201_4B50)
            put16(&directory, 0x031E) // made on Unix, zip 3.0
            put16(&directory, version)
            put16(&directory, flags)
            put16(&directory, 0)
            put16(&directory, time)
            put16(&directory, date)
            put32(&directory, crc)
            put32(&directory, size32)
            put32(&directory, size32)
            put16(&directory, UInt16(item.zipName.count))
            put16(&directory, extra > 0 ? 4 + extra : 0)
            put16(&directory, 0) // no comment
            put16(&directory, 0) // the one disk
            put16(&directory, 0)
            put32(&directory, external)
            put32(&directory, wideOffset ? 0xFFFF_FFFF : UInt32(at))
            directory += item.zipName
            if extra > 0 {
                put16(&directory, 1)
                put16(&directory, extra)
                if wideSize {
                    put64(&directory, size)
                    put64(&directory, size)
                }
                if wideOffset { put64(&directory, at) }
            }
            count += 1
        }

        let start = out.offset
        try directory.withUnsafeBytes { try out.write($0) }
        let size = UInt64(directory.count)
        var end: [UInt8] = []
        if count >= 0xFFFF || size >= 0xFFFF_FFFF || start >= 0xFFFF_FFFF {
            // The ZIP64 end record, then its locator, then the end record with what doesn't fit in it as all ones. Even
            // 65,535 entries get them: that count reads all ones, which without them could mean more.
            put32(&end, 0x0606_4B50)
            put64(&end, 44)
            put16(&end, 0x032D)
            put16(&end, 45)
            put32(&end, 0)
            put32(&end, 0)
            put64(&end, count)
            put64(&end, count)
            put64(&end, size)
            put64(&end, start)
            put32(&end, 0x0706_4B50)
            put32(&end, 0)
            put64(&end, start + size)
            put32(&end, 1)
        }
        put32(&end, 0x0605_4B50)
        put16(&end, 0)
        put16(&end, 0)
        put16(&end, UInt16(min(count, 0xFFFF)))
        put16(&end, UInt16(min(count, 0xFFFF)))
        put32(&end, UInt32(min(size, 0xFFFF_FFFF)))
        put32(&end, UInt32(min(start, 0xFFFF_FFFF)))
        put16(&end, 0)
        try out.add(end)
        try out.flush()
        return (summary, changes)
    }

    /// Copy a file the walk found into the zip, returning its checksum and its status-change time once read. It must be
    /// the very file the walk found, and as it was (identity, size, modification time) from before its first byte is
    /// read until after its last, its status-change time too from once its data is here (a file only in the cloud
    /// comes down first, which changes that time; for one still only partly here after that, it's nil and not gone by).
    private static func copyIntoZip(_ item: FolderItem, size: UInt64, out: ZipOutput, buffer: UnsafeMutableRawBufferPointer,
                                    in folder: URL, cancel: CancelFlag?, wrote: (UInt64) throws -> Void) throws -> (UInt32, timespec?) {
        let (fd, e) = withCName(item.leaf) { p -> (Int32, Int32) in
            // Never waits: a pipe put in the file's place would make a plain open wait for someone to write to it.
            let fd = openat(item.parentFD, p, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
            return (fd, fd >= 0 ? 0 : errno)
        }
        guard fd >= 0 else { throw itemFailure(e, item.leaf, in: folder) }
        defer { close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0, sameFile(st, item.st) else { throw changedError(folder) }
        let flags = fcntl(fd, F_GETFL)
        if flags >= 0 { _ = fcntl(fd, F_SETFL, flags & ~O_NONBLOCK) } // the file the walk found: ordinary reads
        let down = bringDown(fd, &st)
        guard down == 0 else { throw itemFailure(down, item.leaf, in: folder) }
        guard sameFile(st, item.st) else { throw changedError(folder) }
        let settled = !isDataless(st)
        // On a disk that keeps times coarsely (HFS+ keeps the status-change time to the second), a change in the same
        // moment as the file's last one wouldn't show in them, so that moment is waited out before its first byte is read.
        try waitOutCoarseTimes(fd: fd, times: [modified(st), changed(st)], cancel: cancel)
        var crc = crc32(0, nil, 0)
        var left = size
        while left > 0 {
            try cancel?.check()
            let n = Darwin.read(fd, buffer.baseAddress, Int(min(left, UInt64(buffer.count))))
            if n < 0 {
                if errno == EINTR { continue }
                throw itemFailure(errno, item.leaf, in: folder)
            }
            guard n > 0 else { throw changedError(folder) } // it got shorter
            crc = crc32(crc, buffer.baseAddress!.assumingMemoryBound(to: Bytef.self), uInt(n))
            try out.write(UnsafeRawBufferPointer(rebasing: buffer[0..<n]))
            left -= UInt64(n)
            try wrote(UInt64(n))
        }
        // Its resource fork, asked of the very file once its last byte is read: one added since the first look (or that
        // the first look couldn't see) still stops the lock, on exFAT and FAT too, where adding one leaves the file's own
        // times as they were.
        if try forkHoldsMore(fd: fd, failure: { itemFailure($0, item.leaf, in: folder) }) { throw forkRefusal(folder, item.leaf) }
        var end = stat()
        guard fstat(fd, &end) == 0, sameFile(end, item.st), !settled || sameTime(end.st_ctimespec, st.st_ctimespec) else {
            throw changedError(folder)
        }
        return (UInt32(truncatingIfNeeded: crc), settled ? end.st_ctimespec : nil)
    }

    private static func sameFile(_ a: stat, _ b: stat) -> Bool {
        a.st_dev == b.st_dev && a.st_ino == b.st_ino && a.st_mode == b.st_mode && a.st_size == b.st_size
            && sameTime(a.st_mtimespec, b.st_mtimespec)
    }

    static func sameTime(_ a: timespec, _ b: timespec) -> Bool { a.tv_sec == b.tv_sec && a.tv_nsec == b.tv_nsec }

    /// A link's target, as it is (never followed).
    private static func readLink(_ item: FolderItem, in folder: URL) throws -> [UInt8] {
        var target = [CChar](repeating: 0, count: maxLinkBytes + 1)
        let room = target.count
        let (n, e) = withCName(item.leaf) { p -> (Int, Int32) in
            let n = target.withUnsafeMutableBufferPointer { readlinkat(item.parentFD, p, $0.baseAddress, room) }
            return (n, n >= 0 ? 0 : errno)
        }
        guard n >= 0 else { throw itemFailure(e, item.leaf, in: folder) }
        guard n > 0 else { throw changedError(folder) }
        guard n <= maxLinkBytes else { throw FileKeyError("name_too_long", containsMessage(folder, item.leaf, "a link too long to encrypt")) }
        return target[0..<n].map { UInt8(bitPattern: $0) }
    }

    /// An item's modification time as a zip keeps it: local time, to 2 seconds (an odd second rounds up, as zip does),
    /// from 1980 to 2107, the years a zip can hold (earlier and later times stop there).
    static func dosTime(_ t: timespec) -> (time: UInt16, date: UInt16) {
        var sec = t.tv_sec + (t.tv_sec & 1)
        var local = tm()
        guard localtime_r(&sec, &local) != nil else { return (0, 1 << 5 | 1) }
        let year = Int(local.tm_year) + 1900
        if year < 1980 { return (0, 1 << 5 | 1) }
        if year > 2107 { return (23 << 11 | 59 << 5 | 29, 127 << 9 | 12 << 5 | 31) }
        let time = UInt16(local.tm_hour) << 11 | UInt16(local.tm_min) << 5 | UInt16(min(local.tm_sec, 59) / 2)
        let date = UInt16(year - 1980) << 9 | UInt16(local.tm_mon + 1) << 5 | UInt16(local.tm_mday)
        return (time, date)
    }

    static func zipWriteError(_ e: Int32) -> FileKeyError {
        if e == ENOSPC || e == EDQUOT { return FileKeyError("write_failed", "there isn't room on the disk to zip it") }
        return FileKeyError("write_failed", "can't write its zip: \(posixMessage(e))")
    }

    private static func put16(_ b: inout [UInt8], _ v: UInt16) {
        b.append(UInt8(v & 0xFF))
        b.append(UInt8(v >> 8))
    }

    private static func put32(_ b: inout [UInt8], _ v: UInt32) {
        put16(&b, UInt16(v & 0xFFFF))
        put16(&b, UInt16(v >> 16))
    }

    private static func put64(_ b: inout [UInt8], _ v: UInt64) {
        put32(&b, UInt32(v & 0xFFFF_FFFF))
        put32(&b, UInt32(v >> 32))
    }

    /// A folder's zip as it's written: headers gathered up to 1 MiB at a time, file data written straight through.
    final class ZipOutput {
        let fd: Int32
        private(set) var offset: UInt64 = 0
        private var pending: [UInt8] = []

        init(_ fd: Int32) {
            self.fd = fd
            pending.reserveCapacity(1 << 20)
        }

        func add(_ bytes: [UInt8]) throws {
            pending += bytes
            offset += UInt64(bytes.count)
            if pending.count >= 1 << 20 { try flush() }
        }

        /// Bytes written right away, after what's gathered.
        func write(_ bytes: UnsafeRawBufferPointer) throws {
            try flush()
            try writeAll(bytes)
            offset += UInt64(bytes.count)
        }

        func flush() throws {
            guard !pending.isEmpty else { return }
            try pending.withUnsafeBytes { try writeAll($0) }
            pending.removeAll(keepingCapacity: true)
        }

        /// A file's checksum, put in its local header once its data is in.
        func patch(_ crc: UInt32, at place: UInt64) throws {
            try flush()
            let n = withUnsafeBytes(of: crc.littleEndian) { pwrite(fd, $0.baseAddress, 4, off_t(place)) }
            guard n == 4 else { throw FileOps.zipWriteError(n < 0 ? errno : EIO) }
        }

        private func writeAll(_ bytes: UnsafeRawBufferPointer) throws {
            guard var p = bytes.baseAddress else { return }
            var left = bytes.count
            while left > 0 {
                let n = Darwin.write(fd, p, left)
                if n < 0 {
                    if errno == EINTR { continue }
                    throw FileOps.zipWriteError(errno)
                }
                p += n
                left -= n
            }
        }
    }
}
