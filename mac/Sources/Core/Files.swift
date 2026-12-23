// File-level lock and unlock, shared by the app and the test CLI.
// Results land next to the original, never overwrite anything, and only appear once complete (the web app's
// all-or-nothing Policy A, without holding the file in memory). On a disk that clones files (APFS), output is
// written into a file with no name, so nothing else can open it and a crash leaves none of it, and it gets its name
// only once the last chunk authenticates (see `Staged`). On other disks it's written into a private scratch folder
// and renamed into place. Either way, the folder it goes into is held open from the start (see `Destination`).
import CoreServices
import Foundation
import UniformTypeIdentifiers

/// Set when FileKey locks or quits: work stops at its next chunk and removes its temp files.
public final class CancelFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false

    public init() {}

    public var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }

    public func cancel() {
        lock.lock()
        cancelled = true
        lock.unlock()
    }

    func check() throws {
        if isCancelled { throw FileKeyError("cancelled", "stopped because FileKey was locked; nothing was saved") }
    }
}

public enum FileOps {
    /// How far a lock or unlock has got, reported as it goes.
    public struct Progress {
        public enum Stage: Sendable {
            /// A folder is being zipped before it's locked: `done` of the `total` bytes of the files in it.
            /// Both are 0 while the folder is still being looked through.
            case zipping
            /// Locking or unlocking: `done` of the source's `total` bytes read.
            case working
            /// The finished file is being copied onto its folder's disk, because its temp folder had to be on
            /// another one: `done` of `total` bytes copied.
            case copying
            /// A locked folder's zip, unlocked, is being unpacked into the folder: `done` of the `total` bytes of
            /// the files in it.
            case unpacking
        }

        public let stage: Stage
        public let done: UInt64
        public let total: UInt64
    }

    /// Where the app records the scratch folders in use, so the next launch can remove any that a crash or
    /// force quit left behind. nil (the CLI) keeps no record. When it is set, a scratch folder that can't be
    /// recorded is never used: the work is refused rather than risk a copy that nothing would clean up.
    public static var scratchLedger: URL?
    /// Test only (fkcli): stage on the boot volume even when the destination is elsewhere (and so never as a file
    /// with no name).
    static var forceTempScratch = false
    /// Test only (fkcli): stage in a scratch folder even on a disk that clones files.
    static var testNoClone = false
    /// Test only (fkcli): a disk without an exclusive rename won't put a folder in an empty one's place either.
    static var testKeepsFolders = false
    /// Test only (fkcli, and the test app): called with "destination" just before the folder a result goes into is
    /// opened, "publish" just before a finished file or folder is renamed or cloned into place, "cloned" once a file
    /// with no name is cloned into its private folder, before it's renamed into place from there, "published" just
    /// after it's in place (a throw then is ignored: the file is there), "placeholder" once a placeholder has the name
    /// on a disk without an exclusive rename (a throw is ignored), and "copy" after each chunk of a cross-volume copy,
    /// along with the file concerned, and its descriptor when it has no name.
    static var testCheckpoint: ((String, URL, Int32?) throws -> Void)?
    /// Test only (fkcli, and the test app): the quarantine flag can't be set, as on a disk that can't store it.
    /// "items": on the items of an unlocked folder only; "copy": on the copy to another disk only; "all": on anything.
    static var testFailQuarantine: String?
    /// Test only (fkcli): writing an unlocked folder's files fails with this errno once this many bytes are in.
    static var testFailWrite: (errno: Int32, after: UInt64)?
    /// Test only (fkcli): a pause at each name while a folder being locked is listed, as on a slow disk.
    static var testSlowListMs: UInt32 = 0
    /// Test only (unit): disks are taken for network disks, where the disk itself decides who may read a fork, and which
    /// may say one is 0 bytes long when they couldn't look (as they say here, whatever's there), and whose server keeps
    /// the times.
    static var testRemoteDisk = false
    /// Test only (fkcli, unit): changing permissions, or taking inherited access rules away, is refused, as by a server
    /// that keeps to rules of its own.
    static var testRefuseModes = false

    // MARK: Lock

    /// The checks on the item itself (not what a folder holds).
    @discardableResult
    static func checkLockable(_ url: URL) throws -> ItemType {
        let type = try itemType(url)
        switch type {
        case .folder:
            try refusePackage(url)
        case .file:
            let (handle, _) = try openRegularFile(url)
            defer { try? handle.close() }
            switch classify(firstBytes: try handle.read(upToCount: FK.headerLen) ?? Data(), filename: url.lastPathComponent) {
            case .locked, .unsupported:
                throw FileKeyError("already_locked", "\(display(url)) is already encrypted")
            case .vaultPackage:
                throw FileKeyError("vault_package", "\(display(url)) is a FileKey Vault package")
            case .legacyV1:
                throw FileKeyError("legacy_v1", "\(display(url)) was encrypted with the original FileKey")
            case .plain:
                break
            }
            if try forkHoldsMore(fd: handle.fileDescriptor, failure: { forkFailure($0, url) }) { throw forkRefusal(url) }
        }
        return type
    }

    // MARK: Resource forks

    /// Why a file with a resource fork isn't locked, after its name.
    static let forkReason = "keeps some of its data in a hidden resource fork FileKey can't keep, so it would come back incomplete"

    /// Resource types that only give a file a custom icon: the Finder's icon families. A resource fork that holds
    /// nothing else (an icon pasted in Get Info, Photoshop's icon previews, the "Icon\r" file that gives a folder its
    /// icon) loses only the icon, as a Finder tag is lost, so it doesn't stop a lock.
    static let iconResourceTypes: Set<[UInt8]> = Set(
        ["icns", "ICN#", "ICON", "icl4", "icl8", "il32", "l8mk", "ics#", "ics4", "ics8", "is32", "s8mk", "icm#", "icm4",
         "icm8", "ich#", "ich4", "ich8"]
            .map { Array($0.utf8) })

    /// Whether a resource fork, `size` bytes read through `read` (where, how many), holds anything but a custom icon:
    /// a resource of any other type, or bytes that aren't laid out as a resource fork, or that no icon accounts for.
    /// Some older Mac files keep their content there, and a lock keeps only a file's data, so FileKey refuses those. An
    /// empty fork, or one with no resources in it, holds nothing.
    static func forkHoldsMore(size: UInt64, read: (UInt64, Int) -> [UInt8]?) -> Bool {
        guard size > 0 else { return false }
        func u32(_ b: [UInt8], _ at: Int) -> UInt64 { b[at..<at + 4].reduce(0) { $0 << 8 | UInt64($1) } }
        func u16(_ b: [UInt8], _ at: Int) -> Int { Int(b[at]) << 8 | Int(b[at + 1]) }
        /// Whether `spans` (where each starts: where it ends) fill `from..<to` exactly, each right after the one before.
        func fill<T: BinaryInteger>(_ spans: [T: T], _ from: T, _ to: T) -> Bool {
            var at = from
            for (start, end) in spans.sorted(by: { $0.key < $1.key }) {
                guard start == at else { return false }
                at = end
            }
            return at == to
        }
        // The header: where the resources' data starts and where the map starts, then how long each is. Up to 240
        // bytes follow it for the system and the app, then the data and the map, one right after the other, to the
        // fork's end.
        guard let head = read(0, 16), head.count == 16 else { return true }
        let dataStart = u32(head, 0), mapStart = u32(head, 4), dataLength = u32(head, 8), mapLength = u32(head, 12)
        let dataEnd = dataStart + dataLength, mapEnd = mapStart + mapLength
        guard (16...256).contains(min(dataStart, mapStart)), dataEnd == mapStart || mapEnd == dataStart,
              max(dataEnd, mapEnd) == size, mapLength >= 30, mapLength <= 1 << 20,
              let map = read(mapStart, Int(mapLength)), map.count == Int(mapLength) else { return true }
        // The map: 28 bytes (a copy of the header, two of the Resource Manager's own fields, the fork's attributes,
        // then where the type list and the name list start), the type list right after them (how many types there are,
        // less one, then 8 bytes for each: its code, how many resources of it there are, less one, and where their
        // references start, from the type list's start), the references (12 bytes each: the resource's ID, where its
        // name starts in the name list or FFFF for none, its attributes, where its data starts in the data, and 4 bytes
        // the system uses), then the names (each a length, then its bytes).
        let list = u16(map, 24), names = u16(map, 26)
        guard list == 28, list + 2 <= map.count else { return true }
        let typesEnd = list + 2 + 8 * ((u16(map, list) + 1) & 0xFFFF)
        guard typesEnd <= names, names <= map.count else { return true }
        var refLists: [Int: Int] = [:], nameSpans: [Int: Int] = [:], dataSpans: [UInt64: UInt64] = [:]
        var resources = 0
        for at in stride(from: list + 2, to: typesEnd, by: 8) {
            guard iconResourceTypes.contains(Array(map[at..<at + 4])) else { return true }
            let count = u16(map, at + 4) + 1, refs = list + u16(map, at + 6)
            resources += count
            guard resources <= 4096, refs >= typesEnd, refs + 12 * count <= names, refLists[refs] == nil else { return true }
            refLists[refs] = refs + 12 * count
            for ref in stride(from: refs, to: refs + 12 * count, by: 12) {
                let name = u16(map, ref + 2)
                if name != 0xFFFF, nameSpans[names + name] == nil {
                    guard names + name < map.count else { return true }
                    nameSpans[names + name] = names + name + 1 + Int(map[names + name])
                }
                let offset = UInt64(map[ref + 5]) << 16 | UInt64(map[ref + 6]) << 8 | UInt64(map[ref + 7])
                if dataSpans[offset] == nil {
                    guard offset + 4 <= dataLength, let length = read(dataStart + offset, 4), length.count == 4 else { return true }
                    dataSpans[offset] = offset + 4 + u32(length, 0)
                }
            }
        }
        // Every byte past the header's room is the layout's or an icon's: the references fill the map up to the names,
        // the names fill the rest of it, and the icons (each its length, then its bytes) fill the data.
        return !(fill(refLists, typesEnd, names) && fill(nameSpans, names, map.count) && fill(dataSpans, 0, dataLength))
    }

    /// The resource fork check for the file open as `fd`. A disk that keeps no resource forks has none to check.
    /// `failure` words an errno from asking: FileKey can't tell what's in a fork it can't read, so that stops a lock.
    static func forkHoldsMore(fd: Int32, failure: (Int32) -> FileKeyError) throws -> Bool {
        let size = fgetxattr(fd, XATTR_RESOURCEFORK_NAME, nil, 0, 0, 0)
        if size < 0 {
            let e = errno
            // No fork (every disk says so this way, files macOS compresses itself among them), or a disk with none.
            if e == ENOATTR || e == ENOTSUP { return false }
            // Not allowed to read it: an access rule can deny reading a file's extended attributes, and then does so
            // whether it has a fork or not, and on exFAT and FAT a file of the person's own named "._..." can't have
            // any. On a disk of the Mac's own kinds attached to it, macOS can still say how long the fork is, and only
            // one that's there stops it. Elsewhere (a network disk) a 0 can mean it couldn't look.
            if e == EACCES || e == EPERM, ["apfs", "hfs", "exfat", "msdos"].contains(localDiskKind(fd) ?? ""),
               forkLength({ fgetattrlist(fd, &$0, $1, $2, 0) }) == 0 { return false }
            throw failure(e)
        }
        guard size > 0 else { return false }
        return forkHoldsMore(size: UInt64(size)) { at, count in
            guard at <= UInt64(UInt32.max) else { return nil }
            var bytes = [UInt8](repeating: 0, count: count)
            return fgetxattr(fd, XATTR_RESOURCEFORK_NAME, &bytes, count, UInt32(at), 0) == count ? bytes : nil
        }
    }

    /// The resource fork check for the file `leaf` in the folder open as `dirFD`, before the passkey is asked for.
    /// Most files have no fork, which macOS says without the file being opened on a disk attached to this Mac; only a
    /// file that has one is opened, to see what's in it. Every file is on a disk that doesn't say, and on a network disk,
    /// which may say 0 when it couldn't look. `failure` words an errno from opening or reading it.
    static func forkHoldsMore(_ dirFD: Int32, _ leaf: [UInt8], failure: (Int32) -> FileKeyError) throws -> Bool {
        let length = withCName(leaf) { name in forkLength { getattrlistat(dirFD, name, &$0, $1, $2, UInt(FSOPT_NOFOLLOW)) } }
        if let length, length <= 0, localDiskKind(dirFD) != nil { return false }
        let fd = withCName(leaf) { openat(dirFD, $0, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC) }
        guard fd >= 0 else { throw failure(errno) }
        defer { close(fd) }
        return try forkHoldsMore(fd: fd, failure: failure)
    }

    /// How long a file's resource fork is, as macOS says without reading it (which an access rule doesn't stop), asked
    /// through `get` as `volumeCan` asks: nil if it doesn't say. It says 0 too when it couldn't look at all.
    private static func forkLength(_ get: (inout attrlist, UnsafeMutableRawPointer, Int) -> Int32) -> off_t? {
        guard !testRemoteDisk else { return 0 }
        var request = attrlist()
        request.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
        request.commonattr = attrgroup_t(ATTR_CMN_RETURNED_ATTRS)
        request.fileattr = attrgroup_t(ATTR_FILE_RSRCLENGTH)
        // The reply, packed: its length, which attributes it has, then the fork's length.
        var reply = [UInt8](repeating: 0, count: 4 + MemoryLayout<attribute_set_t>.size + 8)
        guard reply.withUnsafeMutableBytes({ get(&request, $0.baseAddress!, $0.count) }) == 0 else { return nil }
        let returned = reply.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 4, as: attribute_set_t.self) }
        guard returned.fileattr & attrgroup_t(ATTR_FILE_RSRCLENGTH) != 0 else { return nil }
        return reply.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 4 + MemoryLayout<attribute_set_t>.size, as: off_t.self) }
    }

    /// The kind of disk (as `diskKind` names it) the file or folder open as `fd` is on, when it's attached to this Mac:
    /// there macOS itself decides who may read a fork, so a length it gives for one is sure (on APFS, HFS+, exFAT and
    /// FAT, even when FileKey isn't allowed to read it). nil for a network disk, where the disk decides (and where a
    /// file's times are the server's, see `FileSource.init(fd:)`).
    static func localDiskKind(_ fd: Int32) -> String? {
        var s = statfs()
        guard !testRemoteDisk, fstatfs(fd, &s) == 0, s.f_flags & UInt32(MNT_LOCAL) != 0 else { return nil }
        return withUnsafeBytes(of: s.f_fstypename) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
    }

    /// Give the file or folder open as `fd` the permissions `mode`. Returns 0, or the errno. On a network disk a refusal
    /// counts as done: a server may keep to access rules of its own and let nobody change permissions (a NAS or a Windows
    /// share can be set up so), and then those rules say who can read what's there, whatever FileKey asks for. `strict`:
    /// a refusal is an error there too.
    static func setMode(_ fd: Int32, _ mode: mode_t, strict: Bool = false) -> Int32 {
        let e = testRefuseModes ? EACCES : fchmod(fd, mode) == 0 ? 0 : errno
        return e != 0 && !strict && localDiskKind(fd) == nil ? 0 : e
    }

    /// The refusal for a file whose resource fork holds more than a custom icon.
    static func forkRefusal(_ url: URL) -> FileKeyError {
        FileKeyError("resource_fork", "\(display(url)) \(forkReason). Compress it in Finder first, then encrypt the zip")
    }

    /// ...and for a folder with one anywhere inside, `leaf` the file's name.
    static func forkRefusal(_ folder: URL, _ leaf: [UInt8]) -> FileKeyError {
        FileKeyError("resource_fork", containsMessage(folder, leaf, "which \(forkReason). Compress the folder in Finder first, then encrypt the zip"))
    }

    /// An errno from reading a file's resource fork, worded as other trouble opening a file is.
    static func forkFailure(_ e: Int32, _ url: URL) -> FileKeyError {
        FileKeyError("open_failed", "\(display(url)): \(posixMessage(e))")
    }

    /// Lock a file, or a folder as `Name.zip.filekey` (the same bundle form filekey.app makes), marked as holding a
    /// folder so that unlocking gives the folder back (filekey.app's unlock gives the zip).
    @discardableResult
    public static func lock(_ url: URL, identity: Identity, cancel: CancelFlag? = nil,
                            progress: ((Progress) throws -> Void)? = nil) throws -> URL {
        try cancel?.check()
        let dir = url.deletingLastPathComponent()
        guard try checkLockable(url) == .folder else {
            let src = try FileSource(url: url)
            let dest = try openDestination(dir, holding: url, src.opened)
            try waitOutCoarseTimes(of: url.path, times: src.times, cancel: cancel)
            let mime = UTType(filenameExtension: url.pathExtension)?.preferredMIMEType ?? "application/octet-stream"
            // Its resource fork is checked again once it's read, on the very file that was: one added since the first look
            // still stops the lock (on exFAT and FAT, adding one leaves the file's own times as they were).
            return try lockFile(src, storedName: metadataSafeName(url.lastPathComponent), mimeType: mime, into: dest,
                                identity: identity, cancel: cancel, progress: progress, displayName: display(url),
                                afterRead: { if try src.forkHoldsMore(failure: { forkFailure($0, url) }) { throw forkRefusal(url) } })
        }
        try progress?(Progress(stage: .zipping, done: 0, total: 0))
        // A link to a folder locks the folder it leads to. The .filekey still takes the name that was picked.
        let folder = try realFolder(url)
        // Held open from here on, so every look through it is at this very folder, even once the folder it's in has
        // been renamed or moved.
        let root = open(folder.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard root >= 0 else { throw folderFailure(errno, folder) }
        defer { close(root) }
        var held = stat()
        guard fstat(root, &held) == 0 else { throw folderFailure(errno, folder) }
        let dest = try openDestination(dir, holding: url, held)
        // The zip is FileKey's own, which nothing else changes: a file with no name on a disk that clones files (it holds
        // what's in the folder), or else in a scratch folder. Made before the folder is first looked through: making it
        // changes the folder it's made in, which is in the folder being locked when that was picked through a link in it.
        let staged = try Staged(in: dest)
        defer { staged?.finish() }
        let before = try walkFolder(folder, root: root, cancel: cancel, check: true)
        let total = before.bytes
        try progress?(Progress(stage: .zipping, done: 0, total: total))
        var work: URL?
        defer { if let work { removeScratch(work) } }
        let zipFD: Int32
        if let staged {
            zipFD = staged.fd
        } else {
            let w = try scratchDirectory(near: dir, open: dest)
            work = w
            zipFD = openat(try heldFD(w), "folder.zip", O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard zipFD >= 0 else { throw zipWriteError(errno) }
        }
        defer { if staged == nil { close(zipFD) } }
        let zipped = try zipFolder(folder, root: root, into: zipFD, cancel: cancel) { done in
            try progress?(Progress(stage: .zipping, done: done, total: total))
        }
        // The zip holds what the first walk found, and the folder has it still: each file as it was once read, its
        // status-change time too (unless it's gone back to the cloud since, which leaves what's in it as it was), and its
        // resource fork still no more than an icon (on exFAT and FAT, changing one leaves the file's own times as they were).
        var next = 0, kept = true
        let after = try walkFolder(folder, root: root, cancel: cancel) { item in
            guard item.kind == .file else { return }
            defer { next += 1 }
            if try forkHoldsMore(item.parentFD, item.leaf, failure: { itemFailure($0, item.leaf, in: folder) }) {
                throw forkRefusal(folder, item.leaf)
            }
            guard next < zipped.changes.count else { kept = false; return }
            if let t = zipped.changes[next], !isDataless(item.st), !sameTime(item.st.st_ctimespec, t) { kept = false }
        }
        // And what was picked is still this folder: its name, in the folder it's in (wherever that is by now), leads here.
        var now = stat()
        let there = fstatat(dest.fd, url.lastPathComponent, &now, 0) == 0 && now.st_dev == held.st_dev && now.st_ino == held.st_ino
        guard zipped.summary == before, after == before, kept, next == zipped.changes.count, there else {
            throw FileKeyError("source_changed", "\(display(url)) changed while it was being encrypted. Try again once it's finished changing")
        }
        return try lockFile(try FileSource(fd: zipFD), storedName: metadataSafeName(url.lastPathComponent) + ".zip", mimeType: "application/zip",
                            into: dest, identity: identity, cancel: cancel, progress: progress, mode: held.st_mode & 0o7777,
                            displayName: display(url), extras: [(bundleKey, bundleFolder)])
    }

    static func lockFile(_ src: FileSource, storedName: String, mimeType: String, into dest: Destination, identity: Identity,
                         cancel: CancelFlag?, progress: ((Progress) throws -> Void)?, mode: mode_t? = nil,
                         displayName: String, extras: [(key: String, value: Data)] = [],
                         afterRead: (() throws -> Void)? = nil) throws -> URL {
        let meta = Metadata(filename: storedName, mimeType: mimeType, createdAtUnixMs: UInt64(Date().timeIntervalSince1970 * 1000),
                            extras: extras)
        return try writeAtomically(in: dest, mode: (mode ?? src.permissions) & 0o666, cancel: cancel,
                                   name: { lockedName(storedName, $0) }, progress: progress) { write in
            do {
                try selfEncrypt(identity: identity, source: src, metadata: meta,
                                progress: { done in
                                    try cancel?.check()
                                    try progress?(Progress(stage: .working, done: done, total: src.size))
                                },
                                write: write)
            } catch let e as FileKeyError where e.code == "source_short_read" {
                // It got shorter while it was read, so it changed.
                throw FileKeyError("source_changed", "\(displayName) changed while it was being encrypted. Try again once it's finished saving")
            }
            try afterRead?()
            try src.checkUnchanged(displayName, inFolder: dest.fd)
        }
    }

    // MARK: Unlock

    public struct Unlocked {
        public let output: URL
        public let file: OpenedFile
        /// False when the destination couldn't store the quarantine flag (for a folder: on everything in it); the
        /// app says so.
        public let quarantined: Bool
        /// The output is a folder: the file held one, and its zip was unpacked.
        public var isFolder = false
        /// The file held a folder, but it came back as its zip: why.
        public var zipReason: ZipReason?
    }

    /// Check a file before any passkey prompt: a regular file with a FileKey header for one of `namespaces`.
    public static func preflightUnlock(_ url: URL, namespaces: [Namespace]) throws {
        let head = try requireLocked(url)
        let parsed = try parseHeader(Data(head.prefix(FK.headerLen)))
        guard namespaces.contains(where: { constantTimeEquals($0.tag, parsed.tag) }) else {
            throw FileKeyError("wrong_namespace", "\(display(url)) was encrypted for a different FileKey site")
        }
    }

    /// What decrypting a file gave: the decrypted copy, or, for a recovery file (RecoveryFile.swift), the code it
    /// holds, with nothing written.
    public enum Decrypted {
        case file(Unlocked)
        case recoveryFile(RecoveryFileContents)
    }

    /// Unlock a .filekey next to itself, as `decrypt` does, for a file that isn't a recovery file. A recovery file is
    /// refused (recovery_file), unwritten: its code is shown, never saved as plain text.
    public static func unlock(_ url: URL, namespaces: [Namespace], resolveIdentity: (Namespace) throws -> Identity,
                              cancel: CancelFlag? = nil, progress: ((Progress) throws -> Void)? = nil) throws -> Unlocked {
        switch try decrypt(url, namespaces: namespaces, resolveIdentity: resolveIdentity, cancel: cancel, progress: progress) {
        case .file(let unlocked):
            return unlocked
        case .recoveryFile:
            throw FileKeyError("recovery_file", "it's a recovery file, which FileKey for Mac shows instead of saving")
        }
    }

    /// Decrypt a .filekey next to itself. `resolveIdentity` runs only after the header checks pass.
    /// The result is readable by this user only (0600), whatever the locked file's permissions: who could
    /// read the encrypted file says nothing about who should read what's inside. A locked folder comes back as
    /// the folder (see Unpack.swift), or, when its zip isn't one FileKey unpacks, as the zip, saying why. What
    /// comes back gets the quarantine flag, as a download does; something from someone else that can't have it
    /// (a disk that can't store it) doesn't come back at all. A recovery file is told apart right after its
    /// metadata is authenticated, before anything is written, and gives its code instead (or recovery_damaged).
    public static func decrypt(_ url: URL, namespaces: [Namespace], resolveIdentity: (Namespace) throws -> Identity,
                               cancel: CancelFlag? = nil, progress: ((Progress) throws -> Void)? = nil) throws -> Decrypted {
        try cancel?.check()
        try requireLocked(url)
        let src = try FileSource(url: url)
        let dest = try openDestination(url.deletingLastPathComponent(), holding: url, src.opened)
        let opened = try openHead(source: src, namespaces: namespaces, resolveIdentity: resolveIdentity)
        if isRecoveryFile(opened) {
            return .recoveryFile(try readRecoveryFile(src, opened, namespaces: namespaces, cancel: cancel))
        }
        let foreign = !opened.selfEncrypted
        let quarantine = newQuarantineValue()
        let payload: (_ write: (Data) throws -> Void) throws -> Void = { write in
            try readPayload(source: src, opened: opened,
                            progress: { done in
                                try cancel?.check()
                                try progress?(Progress(stage: .working, done: done, total: src.size))
                            },
                            write: write)
        }
        let base = outputName(opened.metadata.filename)
        let folderBase = outputName(String(opened.metadata.filename.dropLast(4)))
        var reason: ZipReason?
        if let staged = try Staged(in: dest) {
            defer { staged.finish() }
            try fill(staged.fd, cancel: cancel, what: dest.path, payload)
            // Every byte is decrypted and checked: nothing is unpacked or published from a file that hasn't been.
            let marked = quarantine.map { mark(staged.fd, $0) } ?? false
            if foreign, !marked { throw noQuarantine }
            if holdsFolder(opened.metadata) {
                do {
                    let folder = try unpackFolder(try ZipFile(staged.fd), in: nil, into: dest, base: folderBase, foreign: foreign,
                                                  quarantine: marked ? quarantine : nil, cancel: cancel, progress: progress)
                    return .file(Unlocked(output: folder.url, file: opened, quarantined: folder.quarantined, isFolder: true))
                } catch let r as ZipReason {
                    reason = r
                }
            }
            let output = try staged.publish(mode: 0o600, cancel: cancel, name: { numbered(base, $0) })
            // Checked where it ended up (through the folder it's in, wherever that is now), so the app never says a file
            // is marked when it isn't.
            return .file(Unlocked(output: output, file: opened, quarantined: marked && isQuarantined(in: dest.fd, output.lastPathComponent), zipReason: reason))
        }
        let work = try scratchDirectory(near: dest.url, open: dest)
        defer { removeScratch(work) }
        let workFD = try heldFD(work)
        let marked = try writeNewFile(in: workFD, "pending", mode: 0o600, quarantine: quarantine, cancel: cancel, what: dest.path, payload)
        if foreign, !marked { throw noQuarantine }
        if holdsFolder(opened.metadata) {
            let zipFD = openat(workFD, "pending", O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
            guard zipFD >= 0 else { throw FileKeyError("read_failed", "can't read the decrypted zip back: \(posixMessage(errno))") }
            defer { close(zipFD) }
            do {
                let folder = try unpackFolder(try ZipFile(zipFD), in: work, into: dest, base: folderBase, foreign: foreign,
                                              quarantine: marked ? quarantine : nil, cancel: cancel, progress: progress)
                return .file(Unlocked(output: folder.url, file: opened, quarantined: folder.quarantined, isFolder: true))
            } catch let r as ZipReason {
                reason = r
            }
        }
        let output = try publish("pending", from: work, in: dest, mode: 0o600, cancel: cancel, name: { numbered(base, $0) },
                                 quarantine: marked ? quarantine : nil, required: foreign, progress: progress)
        return .file(Unlocked(output: output, file: opened, quarantined: marked && isQuarantined(in: dest.fd, output.lastPathComponent), zipReason: reason))
    }

    /// Why something from someone else wasn't unlocked: what's in it couldn't be marked as downloaded, which is what
    /// makes macOS check it before it opens.
    static let noQuarantine = FileKeyError("no_quarantine",
                                           "it's from someone else, and its disk can't mark what's in it as downloaded. Copy it to your Mac and decrypt it there")

    /// Whether `identity` opens `url`, checked the way SPEC 4.6.2's trial against a known file has it: the header
    /// checks, then the key step for the file's suite, then its metadata, opened and read. Reads only the start
    /// of the file and writes nothing. Throws the error `unlock` would (auth_failed for a key that doesn't open it).
    public static func trialOpen(_ url: URL, namespaces: [Namespace], identity: Identity) throws {
        try requireLocked(url)
        let src = try FileSource(url: url)
        _ = try openHead(source: src, namespaces: namespaces, resolveIdentity: { _ in identity })
    }

    /// Whether `identity` opens any of `urls` (`trialOpen`), looking no further than the first it does. nil when not one of
    /// them could be read to tell (moved since it was chosen, or damaged), which says nothing about the key. A file at a
    /// time: `cancel` stops it at the next one.
    public static func opensAny(_ urls: [URL], namespaces: [Namespace], identity: Identity, cancel: CancelFlag? = nil) throws -> Bool? {
        var read = false
        for url in urls {
            try cancel?.check()
            do {
                try trialOpen(url, namespaces: namespaces, identity: identity)
                return true
            } catch let e as FileKeyError where e.code == "auth_failed" || e.code == "hpke_setup_failed" {
                read = true
            } catch {}
        }
        return read ? false : nil
    }

    /// Throws a user-facing error unless the file is a FileKey file this build can open. Returns its first bytes.
    @discardableResult
    public static func requireLocked(_ url: URL) throws -> Data {
        let head = try readHead(url)
        switch classify(firstBytes: head, filename: url.lastPathComponent) {
        case .locked:
            return head
        case .unsupported:
            throw FileKeyError("unsupported_file", "\(display(url)) is damaged, or needs a newer version of FileKey")
        case .vaultPackage:
            throw FileKeyError("vault_package", "\(display(url)) is a FileKey Vault package. Open it in FileKey Vault")
        case .legacyV1:
            throw FileKeyError("legacy_v1", "\(display(url)) was encrypted with the original FileKey. Decrypt it at v1.filekey.app")
        case .plain:
            throw FileKeyError("not_locked", "\(display(url)) isn't a FileKey file")
        }
    }

    // MARK: Names

    /// Bidi embeddings, overrides, isolates and marks: they can make a name read differently from what it
    /// is (an .exe shown as a .pdf).
    static func isBidiControl(_ s: Unicode.Scalar) -> Bool {
        (0x202A...0x202E).contains(s.value) || (0x2066...0x2069).contains(s.value)
            || s.value == 0x061C || s.value == 0x200E || s.value == 0x200F
    }

    /// A name safe to show in the window: no bidi or other control characters that could make a message
    /// read differently from what it says.
    public static func displayName(_ name: String) -> String {
        let kept = name.unicodeScalars.filter { s in !isBidiControl(s) && s.value > 0x1f && s.value != 0x7f }
        return String(String.UnicodeScalarView(kept))
    }

    static func display(_ url: URL) -> String { displayName(url.lastPathComponent) }

    /// The stored name must pass SPEC 5.4.1 rule 2 (no controls or separators, no edge spaces, not . or ..).
    /// Stored in NFC: macOS file APIs hand names over decomposed, and other systems expect composed.
    static func metadataSafeName(_ name: String) -> String {
        var kept = String.UnicodeScalarView(name.precomposedStringWithCanonicalMapping.unicodeScalars.map { s -> Unicode.Scalar in
            (s.value <= 0x1f || s.value == 0x7f || s == "/" || s == "\\") ? "_" : s
        })
        // By scalar, as the rule goes by bytes: to String, a space with an accent on it is one character, and no space.
        while kept.first == " " { kept.removeFirst() }
        while kept.last == " " { kept.removeLast() }
        let s = String(kept)
        return (s.isEmpty || s == "." || s == "..") ? "file" : s
    }

    /// A decrypted filename is untrusted input. Same cleanup as the web app's sanitizeName (bidi controls,
    /// separators, C0 controls, trim, fallback), plus three Mac rules: the bidi marks the window drops go
    /// too, never start with a dot (no hidden or dotfiles like .zshrc), and fit in a 255-byte filename with
    /// room for " (999)", keeping the extension when a long name is shortened.
    public static func outputName(_ name: String) -> String {
        // By scalar all through: to String, a slash or a dot with an accent on it is one character, and neither.
        let kept = name.unicodeScalars.filter { s in !isBidiControl(s) && s.value > 0x1f && s.value != 0x7f }
            .map { s -> Unicode.Scalar in s == "/" || s == "\\" ? "_" : s }
        var s = String(String.UnicodeScalarView(kept)).trimmingCharacters(in: .whitespacesAndNewlines)
        if s.unicodeScalars.first == "." { s = "_" + String(s.unicodeScalars.drop(while: { $0 == "." })) }
        if s.isEmpty || s == "_" { s = "filekey-output" }
        return fitting(s, maxBytes: 230)
    }

    /// The locked file's name: "a.pdf.filekey", then "a (2).pdf.filekey". Finder shows it, so it has no
    /// bidi controls (an override could make "x.exe.filekey" read as something else). A name too long for
    /// that is shortened to fit the 255-byte limit. The full name, every character, is stored inside and
    /// comes back on unlock.
    static func lockedName(_ stored: String, _ n: Int) -> String {
        var shown = String(String.UnicodeScalarView(stored.unicodeScalars.filter { !isBidiControl($0) }))
        if shown.isEmpty { shown = "file" }
        let suffix = ".filekey"
        let full = numbered(shown, n)
        guard full.utf8.count + suffix.utf8.count > 255 else { return full + suffix }
        let room = 255 - suffix.utf8.count - (full.utf8.count - shown.utf8.count)
        return numbered(fitting(shown, maxBytes: room), n) + suffix
    }

    /// Shorten `name` to at most `maxBytes` of UTF-8 by trimming the stem, keeping a short extension.
    static func fitting(_ name: String, maxBytes: Int) -> String {
        guard name.utf8.count > maxBytes else { return name }
        let ns = name as NSString
        var ext = ns.pathExtension
        var stem = ns.deletingPathExtension
        if ext.isEmpty || stem.isEmpty || ext.utf8.count > 16 {
            ext = ""
            stem = name
        }
        let tail = ext.isEmpty ? "" : "." + ext
        while !stem.isEmpty && (stem + tail).utf8.count > maxBytes { stem.removeLast() }
        return stem.isEmpty ? "file" + tail : stem + tail
    }

    /// "a.pdf" -> "a.pdf", "a (2).pdf", "a (3).pdf" ...
    static func numbered(_ name: String, _ n: Int) -> String {
        guard n > 1 else { return name }
        let ns = name as NSString
        let ext = ns.pathExtension
        let stem = ns.deletingPathExtension
        return (ext.isEmpty || stem.isEmpty) ? "\(name) (\(n))" : "\(stem) (\(n)).\(ext)"
    }

    // MARK: Items

    enum ItemType { case file, folder }

    /// What `url` points at, following symlinks. Pipes, sockets and devices are refused.
    static func itemType(_ url: URL) throws -> ItemType {
        var st = stat()
        guard stat(url.path, &st) == 0 else {
            let e = errno
            throw FileKeyError(e == ENOENT ? "not_found" : "open_failed", "\(display(url)): \(posixMessage(e))")
        }
        switch st.st_mode & S_IFMT {
        case S_IFREG: return .file
        case S_IFDIR: return .folder
        default: throw FileKeyError("not_a_file", "\(display(url)) isn't a regular file or folder")
        }
    }

    /// Apps, Photos libraries and other packages can't be restored exactly from a zip (no extended
    /// attributes, ACLs or live-database consistency), so they're refused until that's been tested, whether
    /// selected directly or found inside a selected folder.
    static func refusePackage(_ url: URL) throws {
        if (try? url.resolvingSymlinksInPath().resourceValues(forKeys: [.isPackageKey]))?.isPackage == true {
            throw FileKeyError("package", "\(display(url)) is an app, library or other package, and FileKey can't encrypt those yet")
        }
    }

    /// The folder to zip for a selected folder: the folder itself, or the one a link leads to (a walk doesn't follow
    /// links, so it would find just the link).
    static func realFolder(_ url: URL) throws -> URL {
        guard let real = realpath(url.path, nil) else {
            let e = errno
            throw FileKeyError(e == ENOENT ? "not_found" : "open_failed", "\(display(url)): \(posixMessage(e))")
        }
        defer { free(real) }
        return URL(fileURLWithPath: String(cString: real), isDirectory: true)
    }

    static func readHead(_ url: URL) throws -> Data {
        let (handle, _) = try openRegularFile(url)
        defer { try? handle.close() }
        return try handle.read(upToCount: FK.headerLen) ?? Data()
    }

    static func posixMessage(_ e: Int32) -> String { String(cString: strerror(e)) }

    // MARK: Where results go

    /// The folder a result goes into, held open from the moment the work starts: what FileKey makes there lands in that
    /// very folder, even if something on its path is renamed, or replaced by a link to somewhere else, meanwhile.
    final class Destination {
        let url: URL
        let fd: Int32
        /// Its disk is APFS, which clones files and lets a file that's still open lose its name, so a result is
        /// written into a file with no name (see `Staged`).
        let clones: Bool

        init(url: URL, fd: Int32, clones: Bool) {
            self.url = url
            self.fd = fd
            self.clones = clones
        }

        deinit { close(fd) }

        var path: String { url.path }

        /// `name` in it, as a path, built as a plain string: URL APIs decompose Unicode (e + U+0301), and a result should
        /// carry exactly the name that was stored, the way a browser download does.
        func path(_ name: String) -> String { (path.hasSuffix("/") ? path : path + "/") + name }
    }

    /// Open `dir` as the folder `item`'s result goes into, once sure it's the folder that holds `item` (`held`: the
    /// file, or folder, as it was opened or looked at), so a folder put at that path since isn't taken for it.
    static func openDestination(_ dir: URL, holding item: URL, _ held: stat) throws -> Destination {
        try testCheckpoint?("destination", dir, nil)
        // Opened to search, not to list: everything done through it is by name, and a drop folder (one you can put
        // things in but not see into) is a place a result can still go.
        let fd = open(dir.path, O_SEARCH | O_CLOEXEC)
        guard fd >= 0 else {
            let e = errno
            throw FileKeyError(e == ENOENT ? "not_found" : "open_failed", "\(display(dir)): \(posixMessage(e))")
        }
        var st = stat()
        guard fstatat(fd, item.lastPathComponent, &st, 0) == 0, st.st_dev == held.st_dev, st.st_ino == held.st_ino else {
            close(fd)
            throw FileKeyError("moved", "it was moved, or the folder it's in was. Try again")
        }
        // Only APFS: a network disk may say it clones files, but refuse to remove the name of a file that's open.
        let apfs = clones(fd: fd) == true && diskKind(fd: fd) == "apfs"
        return Destination(url: dir, fd: fd, clones: !forceTempScratch && !testNoClone && apfs)
    }

    /// A result written without a name, on a disk that clones files: made in a private folder (0700, no access rules)
    /// in the folder it goes into, and its name taken away again at once, before anything is written in it. So nothing
    /// else can open it while it's written, nothing syncs it, and a crash leaves nothing of it behind. Once it's whole,
    /// it's cloned into a new private folder there and renamed into place from that (a clone made straight into place
    /// would take on access rules the folder gives new files, and a rename doesn't).
    final class Staged {
        let dest: Destination
        /// The file with no name, open for reading and writing.
        let fd: Int32
        private var isOpen = true

        /// nil when the destination's disk doesn't clone files, or the destination takes new files but not new folders
        /// (an access rule can say so), which leaves no private folder to make the file in: then it's made in a temp
        /// folder, as on other disks.
        init?(in dest: Destination) throws {
            guard dest.clones, !FileOps.takesFilesNotFolders(dest.fd) else { return nil }
            self.dest = dest
            let folder = try FileOps.privateDirectory(in: dest)
            defer { FileOps.removeScratch(folder) }
            let dirFD = try FileOps.heldFD(folder)
            let made = openat(dirFD, "pending", O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard made >= 0 else { throw FileKeyError("write_failed", "can't save in \(dest.path): \(posixMessage(errno))") }
            var st = stat()
            guard unlinkat(dirFD, "pending", 0) == 0, fstat(made, &st) == 0, st.st_nlink == 0 else {
                let e = errno
                close(made)
                throw FileKeyError("write_failed", "can't save in \(dest.path): \(posixMessage(e))")
            }
            fd = made
        }

        deinit { finish() }

        func finish() {
            guard isOpen else { return }
            isOpen = false
            close(fd)
        }

        /// Give the finished file `mode`, and its first free name in the destination (never replacing anything), so it
        /// appears complete or not at all. `cancel` is checked right up to the rename. `exclusiveOnly`: only the exclusive
        /// rename, with no fallback for a disk without one (see `renameExclusive`), so nothing can ever be replaced.
        func publish(mode: mode_t, cancel: CancelFlag?, name: (Int) -> String, exclusiveOnly: Bool = false) throws -> URL {
            let e = FileOps.setMode(fd, mode)
            guard e == 0 else { throw FileKeyError("write_failed", "can't set permissions: \(FileOps.posixMessage(e))") }
            let folder = try FileOps.privateDirectory(in: dest)
            defer { FileOps.removeScratch(folder) }
            let dirFD = try FileOps.heldFD(folder)
            try FileOps.testCheckpoint?("publish", dest.url, fd)
            try cancel?.check()
            guard fclonefileat(fd, dirFD, "done", 0) == 0 else {
                throw FileKeyError("write_failed", "\(dest.path): \(FileOps.posixMessage(errno))")
            }
            try FileOps.testCheckpoint?("cloned", dest.url, fd)
            var n = 1
            while n <= 999 {
                try cancel?.check()
                let to = name(n)
                let err = FileOps.renameExclusive(dirFD, "done", dest.fd, to, folder: false, toPath: dest.path(to), cancel: cancel,
                                                  exclusiveOnly: exclusiveOnly)
                if err == ECANCELED { try cancel?.check() }
                if err == 0 {
                    let out = URL(fileURLWithPath: dest.path(to))
                    try? FileOps.testCheckpoint?("published", out, nil)
                    return out
                }
                guard err == EEXIST else { throw FileKeyError("write_failed", "\(dest.path(to)): \(FileOps.posixMessage(err))") }
                n += 1
            }
            throw FileKeyError("write_failed", "no unused file name in \(dest.path)")
        }
    }

    // MARK: Writing

    /// Write via `body` into a file of its own, give it its final permissions, then give it the first free name in
    /// `dest`. Never replaces an existing file, and the result appears complete or not at all. `cancel` is checked
    /// right up to the rename (after the last chunk, after syncing, during a cross-volume copy), so a lock that lands
    /// after the last chunk still keeps the file from appearing. A cross-volume copy reports its own progress.
    static func writeAtomically(in dest: Destination, mode: mode_t, cancel: CancelFlag?, name: (Int) -> String,
                                progress: ((Progress) throws -> Void)? = nil,
                                _ body: (_ write: (Data) throws -> Void) throws -> Void) throws -> URL {
        if let staged = try Staged(in: dest) {
            defer { staged.finish() }
            try fill(staged.fd, cancel: cancel, what: dest.path, body)
            return try staged.publish(mode: mode, cancel: cancel, name: name)
        }
        let work = try scratchDirectory(near: dest.url, open: dest)
        defer { removeScratch(work) }
        try writeNewFile(in: try heldFD(work), "pending", mode: mode, cancel: cancel, what: dest.path, body)
        return try publish("pending", from: work, in: dest, mode: mode, cancel: cancel, name: name, progress: progress)
    }

    /// Rename the finished file `leaf` in the scratch folder `work` to the first free name in `dest` (never replacing
    /// anything), so it appears complete or not at all. When the scratch folder is on another disk, the file is first
    /// copied into a private folder in `dest` (reporting its own progress, and given `quarantine` when there is one),
    /// and renamed from there. `required`: the copy must take the quarantine flag, or nothing is published (something
    /// from someone else).
    static func publish(_ leaf: String, from work: URL, in dest: Destination, mode: mode_t, cancel: CancelFlag?,
                        name: (Int) -> String, quarantine: [UInt8]? = nil, required: Bool = false,
                        progress: ((Progress) throws -> Void)?) throws -> URL {
        var fromFD = try heldFD(work)
        var from = leaf
        var fromURL = work.appendingPathComponent(leaf)
        var staging: URL?
        defer { if let staging { removeScratch(staging) } }
        var n = 1, lost = 0
        while n <= 999 {
            let to = name(n)
            try testCheckpoint?("publish", fromURL, nil)
            try cancel?.check()
            let err = renameExclusive(fromFD, from, dest.fd, to, folder: false, toPath: dest.path(to), cancel: cancel)
            if err == ECANCELED { try cancel?.check() }
            if err == 0 {
                let out = URL(fileURLWithPath: dest.path(to))
                try? testCheckpoint?("published", out, nil)
                return out
            }
            switch err {
            case EEXIST:
                n += 1
            case EBUSY where lost < mostLostNames:
                lost += 1
                n += 1
            case EXDEV where staging == nil:
                // The scratch folder ended up on another volume. Copy into a private folder in the destination
                // first, then rename from there, so the result still appears all at once.
                let s = try privateDirectory(in: dest)
                staging = s
                let sFD = try heldFD(s)
                let marked = try copyFile(fromFD, from, to: sFD, "pending", at: s.appendingPathComponent("pending"), mode: mode,
                                          quarantine: quarantine, cancel: cancel, what: dest.path, progress: progress)
                if required, !marked { throw noQuarantine }
                fromFD = sFD
                from = "pending"
                fromURL = s.appendingPathComponent("pending")
            default:
                throw FileKeyError("write_failed", "\(dest.path(to)): \(posixMessage(err))")
            }
        }
        throw FileKeyError("write_failed", "no unused file name in \(dest.path)")
    }

    /// How many names FileKey's placeholders may lose (EBUSY from `renameExclusive`) before the work fails. Another program
    /// may well take one, but on a disk where FileKey can never tell a placeholder is its own, it would leave an empty
    /// file at every name there is.
    static let mostLostNames = 3

    /// Rename `from` in the folder open as `fromFD` to `to` in the folder open as `toFD`, unless something has that name
    /// already (then EEXIST): never replacing anything. On a disk without an exclusive rename (ENOTSUP), a file gets a hard
    /// link at `to`, which also fails if the name is taken, and then loses its scratch name, but only on a disk that keeps
    /// extended attributes itself: on one that keeps them in a "._" file beside each item (an NFS share), a new link
    /// doesn't get that file, so the quarantine flag would stay behind with the scratch name. A disk without both (exFAT,
    /// a network share) gets it in two steps: an empty file or folder of FileKey's own takes the name first (O_EXCL,
    /// mkdir), and the rename replaces that placeholder once it's checked to be still FileKey's and still empty. If it
    /// isn't, whoever changed it has the name, and that's EBUSY (see `mostLostNames`). Such a disk can't keep another
    /// program from writing into a file placeholder, or putting its own in its place, between that check and the rename
    /// (a folder can't be renamed over one that isn't empty), and a crash right then leaves it there, empty. A stop
    /// (`cancel`) that comes while the placeholder is made still stops it: the placeholder goes again, and that's
    /// ECANCELED. `toPath` is `to`'s path, for the tests. `exclusiveOnly`: the exclusive rename alone, ENOTSUP on a disk
    /// without it. Returns 0, or the errno.
    static func renameExclusive(_ fromFD: Int32, _ from: String, _ toFD: Int32, _ to: String, folder: Bool, toPath: String,
                                cancel: CancelFlag? = nil, exclusiveOnly: Bool = false) -> Int32 {
        if renameatx_np(fromFD, from, toFD, to, UInt32(RENAME_EXCL)) == 0 { return 0 }
        let err = errno
        guard err == ENOTSUP, !exclusiveOnly else { return err }
        if !folder, keepsAttributes(fd: toFD) == true {
            if linkat(fromFD, from, toFD, to, 0) == 0 {
                unlinkat(fromFD, from, 0)
                return 0
            }
            if errno == EEXIST { return EEXIST }
        }
        var placeholder = stat()
        if folder {
            guard mkdirat(toFD, to, 0o700) == 0 else { return errno }
            guard fstatat(toFD, to, &placeholder, AT_SYMLINK_NOFOLLOW) == 0 else {
                let e = errno
                _ = removeEntry(toFD, to, folder: true)
                return e
            }
        } else {
            let fd = openat(toFD, to, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard fd >= 0 else { return errno }
            let made = fstat(fd, &placeholder)
            let e = errno
            close(fd)
            guard made == 0 else {
                _ = removeEntry(toFD, to, folder: false)
                return e
            }
        }
        // A disk of the Mac's own kinds attached to it can say whether what's there is the very item FileKey made. A
        // network disk can't be asked that: what its server says of a file just made may change once the file is closed (a
        // WebDAV share then gives it another creation time), so there an empty item of the same kind is taken for it.
        let tellsApart = ["apfs", "hfs", "exfat", "msdos"].contains(localDiskKind(toFD) ?? "")
        func stillOurs() -> Bool {
            var now = stat()
            guard fstatat(toFD, to, &now, AT_SYMLINK_NOFOLLOW) == 0, now.st_mode & S_IFMT == placeholder.st_mode & S_IFMT,
                  folder || now.st_size == 0 else { return false }
            return !tellsApart || (now.st_dev == placeholder.st_dev && now.st_ino == placeholder.st_ino
                && now.st_birthtimespec.tv_sec == placeholder.st_birthtimespec.tv_sec
                && now.st_birthtimespec.tv_nsec == placeholder.st_birthtimespec.tv_nsec)
        }
        try? testCheckpoint?("placeholder", URL(fileURLWithPath: toPath), nil)
        if cancel?.isCancelled == true {
            if stillOurs() { _ = removeEntry(toFD, to, folder: folder) }
            return ECANCELED
        }
        guard stillOurs() else { return EBUSY }
        errno = EACCES // what `testKeepsFolders` plays
        if !(folder && testKeepsFolders), renameat(fromFD, from, toFD, to) == 0 { return 0 }
        let e = errno
        // Take the placeholder away again while it's still FileKey's (a folder only goes while it's empty).
        let free = stillOurs() && removeEntry(toFD, to, folder: folder)
        // A server that won't put a folder in an empty one's place (Windows won't) takes it once the name is free.
        if folder, free, renameat(fromFD, from, toFD, to) == 0 { return 0 }
        // Something put in the folder meanwhile, or in its place, has the name now.
        return [ENOTEMPTY, EEXIST, EISDIR, ENOTDIR].contains(e) ? EBUSY : e
    }

    /// Fill the file open as `fd` through `body`, then sync it to disk.
    static func fill(_ fd: Int32, cancel: CancelFlag?, what: String, _ body: (_ write: (Data) throws -> Void) throws -> Void) throws {
        try body { data in try writeAll(fd, data, what: what) }
        try cancel?.check()
        guard fsync(fd) == 0 else { throw FileKeyError("write_failed", "\(what): \(posixMessage(errno))") }
    }

    /// Create `leaf` in the folder open as `dirFD` (it must not exist yet) readable by this user only, fill it through
    /// `body`, sync it to disk, give it the quarantine flag's `quarantine` when there is one, then `mode`. Returns
    /// whether it took the flag.
    @discardableResult
    private static func writeNewFile(in dirFD: Int32, _ leaf: String, mode: mode_t, quarantine: [UInt8]? = nil, cancel: CancelFlag?,
                                     what: String, _ body: (_ write: (Data) throws -> Void) throws -> Void) throws -> Bool {
        let fd = openat(dirFD, leaf, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw FileKeyError("write_failed", "can't create a file for \(what): \(posixMessage(errno))") }
        var isOpen = true
        defer { if isOpen { close(fd) } }
        try fill(fd, cancel: cancel, what: what, body)
        let marked = quarantine.map { mark(fd, $0) } ?? false
        let e = setMode(fd, mode)
        guard e == 0 else { throw FileKeyError("write_failed", "can't set permissions: \(posixMessage(e))") }
        isOpen = false
        guard close(fd) == 0 else { throw FileKeyError("write_failed", "\(what): \(posixMessage(errno))") }
        return marked
    }

    private static func writeAll(_ fd: Int32, _ data: Data, what: String) throws {
        try data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            guard var p = raw.baseAddress else { return }
            var left = raw.count
            while left > 0 {
                let n = write(fd, p, left)
                if n < 0 {
                    if errno == EINTR { continue }
                    throw FileKeyError("write_failed", "\(what): \(posixMessage(errno))")
                }
                p += n
                left -= n
            }
        }
    }

    /// The cross-volume step: copy the finished file `from` in the folder open as `fromFD` to `leaf` in the one open as
    /// `dirFD` (at `to`, for the tests), in 1 MiB chunks, stopping if FileKey locks. Returns whether the copy took the
    /// quarantine flag.
    private static func copyFile(_ fromFD: Int32, _ from: String, to dirFD: Int32, _ leaf: String, at to: URL, mode: mode_t,
                                 quarantine: [UInt8]?, cancel: CancelFlag?, what: String,
                                 progress: ((Progress) throws -> Void)?) throws -> Bool {
        let input = openat(fromFD, from, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard input >= 0 else { throw FileKeyError("write_failed", "\(what): \(posixMessage(errno))") }
        defer { close(input) }
        var st = stat()
        let size = fstat(input, &st) == 0 ? UInt64(max(st.st_size, 0)) : 0
        var copied: UInt64 = 0
        return try writeNewFile(in: dirFD, leaf, mode: mode, quarantine: testFailQuarantine == "copy" ? nil : quarantine, cancel: cancel,
                                what: what) { write in
            var chunk = Data(count: 1 << 20)
            while true {
                try cancel?.check()
                let n = chunk.withUnsafeMutableBytes { read(input, $0.baseAddress, $0.count) }
                if n < 0 {
                    if errno == EINTR { continue }
                    throw FileKeyError("write_failed", "\(what): \(posixMessage(errno))")
                }
                if n == 0 { return }
                try write(chunk.prefix(n))
                copied += UInt64(n)
                try progress?(Progress(stage: .copying, done: copied, total: max(size, copied)))
                try testCheckpoint?("copy", to, nil)
            }
        }
    }

    /// An item's modification time, in seconds since 1970.
    static func modified(_ st: stat) -> Double {
        Double(st.st_mtimespec.tv_sec) + Double(st.st_mtimespec.tv_nsec) / 1e9
    }

    /// An item's status-change time, in seconds since 1970.
    static func changed(_ st: stat) -> Double {
        Double(st.st_ctimespec.tv_sec) + Double(st.st_ctimespec.tv_nsec) / 1e9
    }

    /// How coarsely the disk at `path` keeps times, when that's so coarse that a file written again in the same
    /// moment as before keeps its old times: 2 seconds on FAT (whose change time is its modification time) and exFAT,
    /// 1 on HFS+. nil for a disk with finer times (APFS), or one whose server keeps them (a network disk).
    static func coarseTimeGrain(_ path: String) -> Double? {
        var s = statfs()
        return statfs(path, &s) == 0 ? coarseTimeGrain(s) : nil
    }

    /// The same for the disk of the file open as `fd`.
    static func coarseTimeGrain(fd: Int32) -> Double? {
        var s = statfs()
        return fstatfs(fd, &s) == 0 ? coarseTimeGrain(s) : nil
    }

    private static func coarseTimeGrain(_ s: statfs) -> Double? {
        switch withUnsafeBytes(of: s.f_fstypename, { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }) {
        case "msdos", "exfat": return 2
        case "hfs": return 1
        default: return nil
        }
    }

    /// A lock tells a file changed while it was read by its times (and size), so on a disk with coarse times, one
    /// changed in the same moment as its last change would look unchanged. When something at `path` changed that
    /// recently (`times`: its modification and status-change times), this waits until a change would show, before
    /// anything is read.
    static func waitOutCoarseTimes(of path: String, times: [Double], cancel: CancelFlag?) throws {
        try waitOutCoarseTimes(times: times, cancel: cancel) { coarseTimeGrain(path) }
    }

    /// The same for the file open as `fd`.
    static func waitOutCoarseTimes(fd: Int32, times: [Double], cancel: CancelFlag?) throws {
        try waitOutCoarseTimes(times: times, cancel: cancel) { coarseTimeGrain(fd: fd) }
    }

    /// The wait itself, for a disk that keeps times as coarsely as `grain` says (asked only when it might matter).
    static func waitOutCoarseTimes(times: [Double], cancel: CancelFlag?, grain: () -> Double?) throws {
        let now = Date().timeIntervalSince1970
        // No disk keeps times more coarsely than 2 seconds, so the disk is asked only about something that changed in
        // the last few. Each time counts on its own: one far from now (a date set by hand, a clock that's off) can't be
        // waited out, and mustn't keep a recent one from being (the status-change time, which only the system sets).
        guard times.contains(where: { $0 > now - 3 && $0 < now + 3 }), let grain = grain(),
              let newest = times.filter({ $0 > now - grain - 0.1 && $0 < now + grain }).max() else { return }
        let until = (newest / grain).rounded(.down) * grain + grain + 0.1
        while Date().timeIntervalSince1970 < until {
            try cancel?.check()
            usleep(20_000)
        }
    }

    /// Whether the disk of the file or folder open as `fd` keeps extended attributes (the quarantine flag among them)
    /// itself, or nil when it doesn't say. Disks that don't (exFAT, FAT, some network disks) keep them in a "._" file
    /// beside each item, which macOS makes, changes and moves on its own.
    static func keepsAttributes(fd: Int32) -> Bool? {
        volumeCan(VOL_CAP_INT_EXTENDED_ATTR) { fgetattrlist(fd, &$0, $1, $2, 0) }
    }

    /// Whether the folder open as `fd` lets new files be made in it but not new folders, as an access rule can.
    static func takesFilesNotFolders(_ fd: Int32) -> Bool {
        faccessat(fd, ".", _WRITE_OK, 0) == 0 && faccessat(fd, ".", _APPEND_OK, 0) != 0
    }

    /// Whether the disk of the file or folder open as `fd` clones files (APFS), or nil when it doesn't say.
    static func clones(fd: Int32) -> Bool? {
        volumeCan(VOL_CAP_INT_CLONE) { fgetattrlist(fd, &$0, $1, $2, 0) }
    }

    /// The kind of disk the file or folder open as `fd` is on, as macOS names it ("apfs", "hfs", "exfat", "smbfs"...).
    static func diskKind(fd: Int32) -> String? {
        var s = statfs()
        guard fstatfs(fd, &s) == 0 else { return nil }
        return withUnsafeBytes(of: s.f_fstypename) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
    }

    /// Whether a disk has one of the interface capabilities (VOL_CAP_INT_...), asked through `get`.
    private static func volumeCan(_ capability: Int32, _ get: (inout attrlist, UnsafeMutableRawPointer, Int) -> Int32) -> Bool? {
        var request = attrlist()
        request.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
        request.volattr = attrgroup_t(ATTR_VOL_INFO) | attrgroup_t(ATTR_VOL_CAPABILITIES)
        struct Reply {
            var length: UInt32 = 0
            var capabilities = vol_capabilities_attr_t()
        }
        var reply = Reply()
        guard withUnsafeMutableBytes(of: &reply, { get(&request, $0.baseAddress!, $0.count) }) == 0 else { return nil }
        let i = Int(VOL_CAPABILITIES_INTERFACES), bit = UInt32(capability)
        let valid = withUnsafeBytes(of: reply.capabilities.valid) { $0.load(fromByteOffset: i * 4, as: UInt32.self) }
        let have = withUnsafeBytes(of: reply.capabilities.capabilities) { $0.load(fromByteOffset: i * 4, as: UInt32.self) }
        guard valid & bit != 0 else { return nil }
        return have & bit != 0
    }

    /// Whether `name` in the folder open as `dirFD` has the quarantine flag, looked at through that folder, so it's the
    /// item that was put there even if the folder has moved since.
    static func isQuarantined(in dirFD: Int32, _ name: String) -> Bool {
        let fd = openat(dirFD, name, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        return fgetxattr(fd, "com.apple.quarantine", nil, 0, 0, 0) > 0
    }

    /// Unlocked files can come from other people, so they get the same quarantine flag as a download.
    /// Returns false when the file system couldn't store it.
    static func markQuarantined(_ url: URL) -> Bool {
        if testFailQuarantine == "all" { return false }
        var u = url
        var values = URLResourceValues()
        values.quarantineProperties = [
            kLSQuarantineAgentNameKey as String: "FileKey",
            kLSQuarantineTypeKey as String: kLSQuarantineTypeOtherDownload as String,
        ]
        guard (try? u.setResourceValues(values)) != nil else { return false }
        return getxattr(url.path, "com.apple.quarantine", nil, 0, 0, 0) > 0
    }

    /// The quarantine flag's value for what an unlock gives back, as macOS makes it for a download with FileKey as the
    /// agent. It's made on an empty file of its own in the temp folder, since a file with no name can't be given it by
    /// name, and given to the results through their descriptors (see `mark`). nil when it can't be made.
    static func newQuarantineValue() -> [UInt8]? {
        if testFailQuarantine == "all" { return nil }
        let probe = FileManager.default.temporaryDirectory.appendingPathComponent("filekey-mark-\(UUID().uuidString)")
        let fd = open(probe.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return nil }
        close(fd)
        defer { unlink(probe.path) }
        guard markQuarantined(probe) else { return nil }
        return quarantineValue(probe)
    }

    /// Give the file or folder open as `fd` the quarantine flag's `value`. False when its disk can't store it.
    static func mark(_ fd: Int32, _ value: [UInt8]) -> Bool {
        if testFailQuarantine == "all" { return false }
        let set = value.withUnsafeBytes { fsetxattr(fd, "com.apple.quarantine", $0.baseAddress, $0.count, 0, 0) }
        return set == 0 && fgetxattr(fd, "com.apple.quarantine", nil, 0, 0, 0) > 0
    }

    // MARK: Scratch folders

    /// A private scratch folder on the same volume as `dir` (held open as `dest`, when it's where the output goes) when
    /// possible, so publishing is one atomic rename. It stays in the ledger until removed.
    static func scratchDirectory(near dir: URL, open dest: Destination? = nil) throws -> URL {
        if !forceTempScratch,
           let d = try? FileManager.default.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: dir, create: true) {
            // One that can't be made private isn't used: it's at the top of the disk, where a server may let in people who
            // can't open `dir`.
            if isScratchPath(d.path), let made = try? adopt(d) { return made }
            // Where macOS doesn't keep its temp folders out of sight at the top of the disk (a WebDAV share, or a disk with
            // something else in their place), it makes one in plain sight ("(A Document Being Saved By FileKey)"), which
            // the launch sweep wouldn't take for FileKey's. A hidden one of FileKey's own, in `dir`, is used instead.
            rmdir(d.path) // nothing's in it yet
            if let own = try? dest.map({ try privateDirectory(in: $0) }) ?? privateDirectory(in: dir, hidden: true) { return own }
        }
        return try privateDirectory(in: FileManager.default.temporaryDirectory, hidden: false)
    }

    /// A private folder named filekey-scratch-<UUID>, with a leading dot when it sits in a person's folder.
    static func privateDirectory(in parent: URL, hidden: Bool) throws -> URL {
        let d = parent.appendingPathComponent("\(hidden ? "." : "")filekey-scratch-\(UUID().uuidString)")
        guard mkdir(d.path, 0o700) == 0 else {
            throw FileKeyError("write_failed", "can't make a folder in \(parent.path): \(posixMessage(errno))")
        }
        return try adopt(d, besideResult: hidden)
    }

    /// A private folder in `dest` (.filekey-scratch-<UUID>, hidden), made and opened through its descriptor.
    static func privateDirectory(in dest: Destination) throws -> URL {
        let name = ".filekey-scratch-\(UUID().uuidString)"
        guard mkdirat(dest.fd, name, 0o700) == 0 else {
            throw FileKeyError("write_failed", "can't save in \(dest.path): \(posixMessage(errno))")
        }
        let fd = openat(dest.fd, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else {
            let e = errno
            unlinkat(dest.fd, name, AT_REMOVEDIR) // nothing's in it yet
            throw FileKeyError("write_failed", "can't save in \(dest.path): \(posixMessage(e))")
        }
        return try adopt(URL(fileURLWithPath: dest.path(name), isDirectory: true), fd: fd, besideResult: true)
    }

    /// The scratch folders this run made and hasn't removed yet, each held open from the moment it's made, so that
    /// removing one removes that very folder, wherever it is by then, and never another one put at its path since.
    private static let madeLock = NSLock()
    private static var made: [String: Int32] = [:]

    /// The descriptor a scratch folder this run made is held open by, until it's removed.
    static func heldFD(_ d: URL) throws -> Int32 {
        madeLock.lock()
        defer { madeLock.unlock() }
        guard let fd = made[d.path] else { throw FileKeyError("write_failed", "lost track of a temp folder") }
        return fd
    }

    /// Record a new scratch folder (open as `fd`, or else at `d`), then make it private (see `makePrivate`), before
    /// anything is written in it. If either step fails, the folder is removed and the work refused.
    private static func adopt(_ d: URL, fd given: Int32? = nil, besideResult: Bool = false) throws -> URL {
        let fd = given ?? open(d.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else {
            let e = errno
            rmdir(d.path) // nothing's in it yet
            throw FileKeyError("write_failed", "can't open a new folder in \(d.deletingLastPathComponent().path): \(posixMessage(e))")
        }
        madeLock.lock()
        made[d.path] = fd
        madeLock.unlock()
        do {
            try record(d, fd)
            try makePrivate(fd, besideResult: besideResult)
        } catch {
            removeScratch(d)
            throw error
        }
        return d
    }

    /// 0700 and no access-control entries, for the folder open as `fd`. A folder made inside one with inheritable ACL
    /// entries gets them too, and they could let other users in despite 0700. `besideResult`: it's in the folder the
    /// result goes into, and there a server that refuses either doesn't stop the work: who can open it is then up to the
    /// server's own rules, as it will be for the result.
    static func makePrivate(_ fd: Int32, besideResult: Bool = false) throws {
        var st = stat()
        guard fstat(fd, &st) == 0, st.st_mode & S_IFMT == S_IFDIR else {
            throw FileKeyError("write_failed", "can't make a private folder: \(posixMessage(errno))")
        }
        let e = st.st_mode & 0o777 == 0o700 ? 0 : setMode(fd, 0o700, strict: !besideResult)
        guard e == 0 else { throw FileKeyError("write_failed", "can't make a private folder: \(posixMessage(e))") }
        if !testRefuseModes, let empty = acl_init(0) {
            _ = acl_set_fd_np(fd, empty, ACL_TYPE_EXTENDED) // fails harmlessly on disks without ACLs
            acl_free(UnsafeMutableRawPointer(empty))
        }
        guard !hasACLEntries(fd: fd) || besideResult && localDiskKind(fd) == nil else {
            throw FileKeyError("write_failed", "can't make a private folder because it inherited access rules that couldn't be removed")
        }
    }

    static func hasACLEntries(_ path: String) -> Bool {
        hasEntries(acl_get_file(path, ACL_TYPE_EXTENDED))
    }

    static func hasACLEntries(fd: Int32) -> Bool {
        hasEntries(acl_get_fd_np(fd, ACL_TYPE_EXTENDED))
    }

    private static func hasEntries(_ acl: acl_t?) -> Bool {
        guard let acl else { return false }
        defer { acl_free(UnsafeMutableRawPointer(acl)) }
        var entry: acl_entry_t?
        return acl_get_entry(acl, ACL_FIRST_ENTRY.rawValue, &entry) == 0
    }

    /// Delete a scratch folder this run made: what's in it, through the folder itself (see `made`), then the
    /// folder. Its ledger entry goes only once that's done, not while the folder is merely out of reach (a
    /// disconnected disk), so the next launch tries again.
    static func removeScratch(_ d: URL) {
        madeLock.lock()
        let fd = made.removeValue(forKey: d.path)
        madeLock.unlock()
        guard let fd else { return }
        defer { close(fd) }
        if case .removed = removeFolder(fd, at: d.path) { unrecord(d) }
    }

    /// Remove the temp folder open as `fd`: everything in it, then the folder itself, by the name it has now (`path`,
    /// or wherever it was moved) as long as that name still leads to it. Removed when it's gone, or empty with no name
    /// leading to it; out of reach when that can't be told (a disk that went away meanwhile).
    /// On a network disk only what FileKey makes in a temp folder goes (`isScratchItem`), and if there's anything else,
    /// that stays, and the folder with it. Others can put things in it there, and a link made on the server in its place
    /// looks like an ordinary folder from here, whatever folder it leads to.
    static func removeFolder(_ fd: Int32, at path: String) -> Removal {
        guard let all = names(in: fd) else { return .outOfReach(errno) }
        if localDiskKind(fd) == nil {
            if let left = removeScratchItems(all, in: fd) { return left }
        } else {
            guard remove(all, in: fd) else { return .outOfReach(errno) }
        }
        var st = stat(), named = stat()
        guard fstat(fd, &st) == 0 else { return .outOfReach(errno) }
        let name = currentPath(fd) ?? path
        guard lstat(name, &named) == 0 else {
            return errno == ENOENT || errno == ENOTDIR ? .removed : .outOfReach(errno) // empty, and no name leads to it
        }
        guard named.st_dev == st.st_dev, named.st_ino == st.st_ino else { return .removed } // empty, and moved
        return rmdir(name) == 0 ? .removed : .outOfReach(errno)
    }

    /// Remove the items with these names, all there is in the temp folder open as `fd`, as far as FileKey made them
    /// (`isScratchItem`). nil when that was all of them, or why some are left: one that couldn't be told or removed, which
    /// never keeps the others from going, or else one that's someone else's.
    private static func removeScratchItems(_ names: [[UInt8]], in fd: Int32) -> Removal? {
        var failed: Int32?, foreign = false
        for name in names {
            guard let mine = isScratchItem(name, in: fd) else {
                failed = failed ?? errno
                continue
            }
            guard mine else {
                foreign = true
                continue
            }
            // Only "folder" is ever emptied: what's removed as a file is only removed as one, so a folder someone puts in
            // its place just then stays as it is.
            let gone = name.elementsEqual("folder".utf8) ? remove([name], in: fd) : withCName(name) { removeEntry(fd, $0, folder: false) }
            if !gone { failed = failed ?? errno }
        }
        if let failed { return .outOfReach(failed) }
        return foreign ? .notOurs : nil
    }

    /// Whether the item `name` in the temp folder open as `fd` is one FileKey makes there on a network disk, by its name
    /// and its kind: the file being written and a folder's zip, each a file; the folder being unpacked; and the "._" file
    /// beside one, where macOS keeps its extended attributes on a disk that can't. So of all the folders that could be
    /// there, only one named "folder" goes, with everything in it. (A result's clone and an update's items are never on a
    /// network disk.) nil when the disk can't say what it is.
    static func isScratchItem(_ name: [UInt8], in fd: Int32) -> Bool? {
        let sidecar = isSidecarName(name)
        let own = sidecar ? name.dropFirst(2) : name[...]
        guard ["pending", "folder.zip", "folder"].contains(where: { own.elementsEqual($0.utf8) }) else { return false }
        var st = stat()
        guard withCName(name, { fstatat(fd, $0, &st, AT_SYMLINK_NOFOLLOW) }) == 0 else {
            return errno == ENOENT ? true : nil // gone meanwhile, as a "._" file goes with its item
        }
        return st.st_mode & S_IFMT == (own.elementsEqual("folder".utf8) && !sidecar ? S_IFDIR : S_IFREG)
    }

    /// Remove the folder `name` in the folder open as `dirFD`, and everything in it, never through a link, and only
    /// while that name still leads to the folder that was emptied.
    static func removeTree(in dirFD: Int32, _ name: String) {
        let fd = openat(dirFD, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return }
        defer { close(fd) }
        guard emptyFolder(fd) else { return }
        var st = stat(), named = stat()
        guard fstat(fd, &st) == 0, fstatat(dirFD, name, &named, AT_SYMLINK_NOFOLLOW) == 0,
              named.st_dev == st.st_dev, named.st_ino == st.st_ino else { return }
        _ = unlinkat(dirFD, name, AT_REMOVEDIR)
    }

    /// Remove everything in the folder open as `fd`. True when it's empty.
    private static func emptyFolder(_ fd: Int32) -> Bool {
        guard let all = names(in: fd) else { return false }
        return remove(all, in: fd)
    }

    /// The names in the folder open as `fd`, "." and ".." left out, or nil when it can't be listed to the end.
    private static func names(in fd: Int32) -> [[UInt8]]? {
        let copy = dup(fd)
        guard copy >= 0 else { return nil }
        guard let listing = fdopendir(copy) else {
            close(copy)
            return nil
        }
        rewinddir(listing)
        var names: [[UInt8]] = []
        var listed = true
        while true {
            errno = 0
            guard let entry = readdir(listing) else {
                listed = errno == 0 // the end, or a disk that stopped answering partway
                break
            }
            let name = entryName(entry)
            if name != [0x2E], name != [0x2E, 0x2E] { names.append(name) }
        }
        closedir(listing)
        return listed ? names : nil
    }

    /// Remove the items with these names in the folder open as `fd`, folders with everything in them, each by its name
    /// in the folder holding it and never through a link, so nothing outside it goes. True when they're all gone.
    private static func remove(_ names: [[UInt8]], in fd: Int32) -> Bool {
        var gone = true
        for name in names {
            withCName(name) { c in
                var st = stat()
                guard fstatat(fd, c, &st, AT_SYMLINK_NOFOLLOW) == 0 else {
                    if errno != ENOENT { gone = false } // gone meanwhile: on exFAT, a "._" file goes with its item
                    return
                }
                if st.st_mode & S_IFMT == S_IFDIR {
                    let sub = openat(fd, c, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                    guard sub >= 0 else {
                        gone = false
                        return
                    }
                    let emptied = emptyFolder(sub)
                    close(sub)
                    if !emptied || !removeEntry(fd, c, folder: true) { gone = false }
                } else if !removeEntry(fd, c, folder: false) {
                    gone = false
                }
            }
        }
        return gone
    }

    /// The name in an entry `readdir` gave. An entry is only as long as its name, and the last one ends where the listing's
    /// memory does, so just the name is read, never the whole of `d_name`, which is declared with room for the longest.
    static func entryName(_ entry: UnsafeMutablePointer<dirent>) -> [UInt8] {
        let start = UnsafeRawPointer(entry) + MemoryLayout<dirent>.offset(of: \.d_name)!
        return Array(UnsafeRawBufferPointer(start: start, count: Int(entry.pointee.d_namlen)))
    }

    /// Remove the item named `name` in the folder open as `fd`, which was just there. exFAT lists a name stored with
    /// composed accents (é as one character) in decomposed form, and finds it that way to open or rename it, but not to
    /// remove it: one that can't be found to remove is renamed to a plain name first, then removed by that.
    private static func removeEntry(_ fd: Int32, _ name: UnsafePointer<CChar>, folder: Bool) -> Bool {
        let flag = folder ? AT_REMOVEDIR : 0
        if unlinkat(fd, name, flag) == 0 { return true }
        guard errno == ENOENT else { return false }
        let plain = ".filekey-removing-\(UUID().uuidString)"
        guard renameat(fd, name, fd, plain) == 0 else { return errno == ENOENT } // gone meanwhile after all
        return unlinkat(fd, plain, flag) == 0
    }

    /// Where the item open as `fd` is now, if its disk can say.
    private static func currentPath(_ fd: Int32) -> String? {
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        guard fcntl(fd, F_GETPATH, &buffer) != -1 else { return nil }
        return String(cString: buffer)
    }

    /// Whether the folder open as `fd` is the top of a disk (the startup disk, a USB stick): where its disk is mounted.
    static func isDiskTop(fd: Int32) -> Bool {
        var s = statfs()
        guard fstatfs(fd, &s) == 0, let path = currentPath(fd) else { return false }
        return withUnsafeBytes(of: s.f_mntonname) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) } == path
    }

    private static func ledgerEntry(_ d: URL) -> URL? {
        scratchLedger?.appendingPathComponent(String(sha256(ascii(d.path)).hex.prefix(32)))
    }

    /// Whether `name` is one `ledgerEntry` gives.
    private static func isLedgerName(_ name: String) -> Bool {
        name.utf8.count == 32 && name.utf8.allSatisfy { (0x30...0x39).contains($0) || (0x61...0x66).contains($0) }
    }

    /// More than any entry takes: a path (at most 1024 bytes), its disk's name twice over, and five numbers.
    private static let ledgerEntryLimit = 1 << 16

    /// One small file per scratch folder: "<pid> <process start> <device> <inode> <volume>\n<path>". The start time
    /// tells a later launch whether the process now using that pid is still the one that wrote the entry; the
    /// volume (`volumeIdentity`, as hex) and the inode tell it whether the folder at that path is still the one that
    /// was made, even on a disk that has come back as another device.
    private static func record(_ d: URL, _ fd: Int32) throws {
        guard let entry = ledgerEntry(d) else { return }
        var st = stat()
        guard fstat(fd, &st) == 0 else {
            throw FileKeyError("write_failed", "can't check the new folder in \(d.deletingLastPathComponent().path): \(posixMessage(errno))")
        }
        // Through the folder itself: the folder it was made in may have moved since, and `d` with it.
        let volume = volumeIdentity(fd: fd).map { Data($0.utf8).hex } ?? "-"
        let line = "\(getpid()) \(ownStart) \(UInt32(bitPattern: st.st_dev)) \(st.st_ino) \(volume)\n\(d.path)"
        do {
            // The ledger's own folder, made again if it's gone: it's empty most of the time, so something that tidies up
            // may have cleared it away since FileKey opened.
            try FileManager.default.createDirectory(at: entry.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            try Data(line.utf8).write(to: entry, options: .atomic)
        } catch {
            throw FileKeyError("ledger_failed", "FileKey can't write to its Application Support folder. \(error.localizedDescription)")
        }
    }

    private static func unrecord(_ d: URL) {
        guard let entry = ledgerEntry(d) else { return }
        try? FileManager.default.removeItem(at: entry)
    }

    /// What tells a disk from another one mounted in its place later, and stays the same when it comes back as
    /// another device: its volume UUID, or for a disk without one (some network disks), its kind and what's
    /// mounted (a server's share). nil when there's no disk there to ask.
    static func volumeIdentity(_ path: String) -> String? {
        var s = statfs()
        guard statfs(path, &s) == 0 else { return nil }
        return volumeIdentity(s)
    }

    /// The same for the disk of the file or folder open as `fd`, wherever it is by now (its path may be out of date).
    static func volumeIdentity(fd: Int32) -> String? {
        var s = statfs()
        guard fstatfs(fd, &s) == 0 else { return nil }
        return volumeIdentity(s)
    }

    /// Asked of the disk's mount point, so a path and a descriptor on the same disk give the same answer.
    private static func volumeIdentity(_ s: statfs) -> String? {
        func text<T>(_ field: T) -> String {
            withUnsafeBytes(of: field) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        }
        let on = URL(fileURLWithPath: text(s.f_mntonname), isDirectory: true)
        if let uuid = (try? on.resourceValues(forKeys: [.volumeUUIDStringKey]))?.volumeUUIDString {
            return "uuid " + uuid
        }
        return "\(text(s.f_fstypename)) \(text(s.f_mntfromname))"
    }

    private static let ownStart: UInt64 = processStart(getpid()) ?? 0

    /// Whether the process with this pid is running and is the one that started at `start` (`processStart`), not a
    /// later one given the same pid. A start of 0 (none was available) goes by the pid alone.
    static func isRunning(_ pid: pid_t, startedAt start: UInt64) -> Bool {
        guard let now = processStart(pid) else { return false }
        return start == 0 || now == start
    }

    /// When the process with this pid started (microseconds since 1970), or nil if there's none.
    static func processStart(_ pid: pid_t) -> UInt64? {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard pid > 0, sysctl(&mib, 4, &info, &size, nil, 0) == 0, size > 0 else { return nil }
        let t = info.kp_proc.p_un.__p_starttime
        return UInt64(t.tv_sec) * 1_000_000 + UInt64(t.tv_usec)
    }

    /// A ledger entry, as `record` writes it.
    struct LedgerEntry {
        let pid: pid_t
        let start: UInt64
        let device: UInt32
        let inode: UInt64
        /// The folder's disk (see `volumeIdentity`), or nil in an entry from before that was recorded.
        let volume: String?
        let path: String

        init?(_ text: String) {
            guard let newline = text.firstIndex(of: "\n") else { return nil }
            let f = text[..<newline].split(separator: " ")
            guard f.count == 4 || f.count == 5, let pid = pid_t(f[0]), pid > 0, let start = UInt64(f[1]), let device = UInt32(f[2]),
                  let inode = UInt64(f[3]) else { return nil }
            if f.count == 5, f[4] != "-" {
                guard let bytes = Data(hex: String(f[4])), let v = String(data: bytes, encoding: .utf8) else { return nil }
                volume = v
            } else {
                volume = nil
            }
            self.pid = pid
            self.start = start
            self.device = device
            self.inode = inode
            path = String(text[text.index(after: newline)...])
        }

        /// The process that wrote it is still running: that pid exists and started when it did.
        var ownerIsRunning: Bool { FileOps.isRunning(pid, startedAt: start) }

        /// Whether `path` is on the disk the folder was made on: the same volume, or for an entry without one, the
        /// same device.
        func isOnItsDisk(_ path: String) -> Bool {
            if let volume { return FileOps.volumeIdentity(path) == volume }
            var st = stat()
            return lstat(path, &st) == 0 && UInt32(bitPattern: st.st_dev) == device
        }
    }

    /// What became of a temp folder, or of the one a ledger entry records.
    enum Removal { case removed, gone, notOurs, outOfReach(Int32) }

    /// Remove the folder a ledger entry records, if it's still that folder: on the disk it was made on (by volume,
    /// not device number, which a disk can get anew when it comes back), the same inode, a folder of this user's. A
    /// network disk may give its folders other inodes when it comes back (a WebDAV share does), or say they're someone
    /// else's (an NFS server can take everyone for one user of its own), so there its path says it: the last part is a
    /// random name of FileKey's or macOS's for it (`isScratchPath`). Only FileKey's own items in it go there, though, as
    /// even that can be another folder (`removeFolder`).
    /// Gone only when its disk is there and it isn't, at its path or anywhere else on that disk (one moved with the
    /// folder it was in is found by its inode): one whose disk isn't connected, or is another disk mounted in its
    /// place, is out of reach.
    static func removeRecorded(_ r: LedgerEntry) -> Removal {
        let fd = open(r.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else {
            let e = errno
            guard [ENOENT, ENOTDIR, ELOOP].contains(e) else { return .outOfReach(e) }
            // Its disk is there when the nearest folder on its path that's still there is on it.
            var up = (r.path as NSString).deletingLastPathComponent
            var st = stat()
            while lstat(up, &st) != 0, up != "/" { up = (up as NSString).deletingLastPathComponent }
            guard r.isOnItsDisk(up) else { return .outOfReach(e) }
            if let moved = removeMoved(r, device: st.st_dev) { return moved }
            return e == ENOENT ? .gone : .notOurs
        }
        defer { close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0 else { return .outOfReach(errno) }
        guard r.isOnItsDisk(r.path) else { return r.volume == nil ? .notOurs : .outOfReach(EXDEV) }
        guard st.st_mode & S_IFMT == S_IFDIR, localDiskKind(fd) == nil || st.st_ino == r.inode && st.st_uid == getuid() else {
            // Another item has its path now: the recorded folder may have moved with the folder it was in, and
            // something been put in its place since (a copy of the folder it was in, say). That one is left alone.
            return removeMoved(r, device: st.st_dev) ?? .notOurs
        }
        return removeFolder(fd, at: r.path)
    }

    /// The recorded folder, found by its inode on its disk (open as `device` now) after it moved with the folder it
    /// was in, then removed: nil when it can't be found that way (it's gone, or the disk can't look one up by its
    /// inode), or what's there isn't it: a folder of this user's, still named as it was, named the way this code
    /// names them.
    private static func removeMoved(_ r: LedgerEntry, device: dev_t) -> Removal? {
        let fd = open("/.vol/\(device)/\(r.inode)", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0, st.st_dev == device, st.st_ino == r.inode, st.st_mode & S_IFMT == S_IFDIR,
              st.st_uid == getuid(), let now = currentPath(fd), now != r.path, isScratchPath(now),
              (now as NSString).lastPathComponent == (r.path as NSString).lastPathComponent else { return nil }
        return removeFolder(fd, at: now)
    }

    /// What a sweep did, for the app's log. `kept` entries stay in the ledger for a later launch: their
    /// folder could not be removed yet, or it sits on a disk that is not connected right now.
    public struct SweepReport: Sendable {
        public var removed = 0, gone = 0, refused = 0, kept = 0, live = 0
        public var lastErrno: Int32 = 0
        public var summary: String {
            var s = "removed=\(removed)"
            for (k, v) in [("gone", gone), ("refused", refused), ("kept", kept), ("live", live), ("errno", Int(lastErrno))] where v != 0 {
                s += " \(k)=\(v)"
            }
            return s
        }
    }

    /// Remove scratch folders an earlier run recorded and never cleaned up (a crash, a force quit, a power
    /// cut). Entries whose process is still running (the same pid with the same start time: this run, or a
    /// second copy of the app) are left alone, so it is safe to run while work is in progress. Only the
    /// folder that was recorded is removed (see `removeRecorded`), and only at a path named the way this code
    /// names them. A folder that can't be removed yet, or whose disk isn't connected, keeps its entry until it can be,
    /// and so does an entry that can't be read. Whatever else is in the ledger's folder isn't FileKey's, and stays.
    @discardableResult
    public static func sweepAbandonedScratch() -> SweepReport {
        var report = SweepReport()
        guard let ledger = scratchLedger,
              let entries = try? FileManager.default.contentsOfDirectory(at: ledger, includingPropertiesForKeys: nil) else {
            return report
        }
        for entry in entries where isLedgerName(entry.lastPathComponent) {
            var st = stat()
            guard lstat(entry.path, &st) == 0, st.st_mode & S_IFMT == S_IFREG, st.st_size <= ledgerEntryLimit else { continue }
            guard let data = try? Data(contentsOf: entry) else {
                report.kept += 1
                continue
            }
            guard let record = String(data: data, encoding: .utf8).flatMap({ LedgerEntry($0) }) else {
                // An entry too damaged to say what it was for.
                if unlink(entry.path) == 0 { report.refused += 1 }
                continue
            }
            if record.ownerIsRunning { report.live += 1; continue }
            if isScratchPath(record.path) {
                switch removeRecorded(record) {
                case .removed: report.removed += 1
                case .gone: report.gone += 1
                case .notOurs: report.refused += 1
                case .outOfReach(let e):
                    report.lastErrno = e
                    report.kept += 1
                    continue
                }
            } else {
                report.refused += 1
            }
            unlink(entry.path)
        }
        return report
    }

    static func isScratchPath(_ path: String) -> Bool {
        guard path.hasPrefix("/") else { return false }
        let url = URL(fileURLWithPath: path)
        guard !url.pathComponents.contains("..") else { return false }
        let name = url.lastPathComponent
        if name.hasPrefix("NSIRD_\(ProcessInfo.processInfo.processName)_") {
            return url.deletingLastPathComponent().lastPathComponent == "TemporaryItems"
        }
        let bare = name.hasPrefix(".") ? String(name.dropFirst()) : name
        let prefix = "filekey-scratch-"
        return bare.hasPrefix(prefix) && UUID(uuidString: String(bare.dropFirst(prefix.count))) != nil
    }
}
