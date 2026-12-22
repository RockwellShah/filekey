// Unlocking a locked folder: the zip it was locked as becomes the folder again.
//
// A folder is locked as the zip FileKey makes of it (see FolderZip.swift), and the lock marks the file as holding a
// folder (the metadata extra `app.filekey.bundle` = "folder"). Unlocking such a file decrypts the zip (into a file with
// no name, or a private scratch folder; see Files.swift) and checks it whole: only then is the folder built, in a
// private folder on the destination's disk, and renamed into place, so it appears complete or not at all. A zip this can't unpack exactly as it is (a name that
// isn't safe, two items with one name, a link in a file from someone else, any layout but the ones FileKey and
// filekey.app make) comes back as the zip instead, with the reason: never a folder that differs from what was locked.
// The marker only says how to read the file. A file from someone else can carry it too, so every check applies to
// every file, and a few more to those (see `checkedPath`).
import Foundation
import zlib

extension FileOps {
    // MARK: The marker

    /// The metadata extra a folder's lock writes. Its one value, "folder", means for good: a zip of stored
    /// entries under one top folder. Another layout later gets another value. filekey.app keeps extras it
    /// doesn't know and goes on giving the .zip.
    static let bundleKey = "app.filekey.bundle"
    static let bundleFolder = Data("folder".utf8)

    /// Test only (fkcli): unlock a locked folder to its zip, as before folders came back as folders.
    static var keepBundlesZipped = false
    /// The most entries a folder's zip may have (memory for its directory). Test only (fkcli) sets it lower.
    static var maxZipEntries = 500_000
    static let maxZipDirectoryBytes: UInt64 = 128 << 20
    /// Parts in one name, the top folder's included: real folders are nowhere near this deep.
    static let maxZipDepth = 100
    static let maxZipNameBytes = 4096
    static let maxLinkBytes = 1024

    /// Whether an unlocked file holds a folder to unpack: a zip, named as one, marked by a folder lock.
    static func holdsFolder(_ m: Metadata) -> Bool {
        guard !keepBundlesZipped, m.mimeType == "application/zip", m.filename.hasSuffix(".zip"),
              let mark = m.extras.first(where: { $0.key == bundleKey }) else { return false }
        return mark.value == bundleFolder
    }

    // MARK: Why the zip came back

    /// Why a locked folder came back as its zip. `message` follows "came back as a zip because".
    public struct ZipReason: Error, Sendable, CustomStringConvertible {
        public let code: String
        public let message: String
        /// Which check it was, for fkcli and the tests. The app doesn't show it.
        public let detail: String

        init(_ code: String, _ message: String, _ detail: String = "") {
            self.code = code
            self.message = message
            self.detail = detail
        }

        func with(_ detail: String) -> ZipReason { ZipReason(code, message, detail) }
        public var description: String { detail.isEmpty ? code : "\(code): \(detail)" }

        static let unsafeName = ZipReason("unsafe_name", "a name in it isn't safe to use")
        static let sameName = ZipReason("same_name", "two of the items in it would have the same name here")
        static let links = ZipReason("links", "it came from someone else and has links in it")
        static let notUnpackable = ZipReason("not_unpackable", "FileKey can't unpack this kind of zip")
        static let checksum = ZipReason("checksum", "part of it is damaged")
        static let diskName = ZipReason("disk_name", "this disk can't hold one of the names in it")
        static let noSpace = ZipReason("no_space", "there isn't room on this disk to unpack it")
        static let quarantine = ZipReason("quarantine", "this disk can't mark the files in it as downloaded")
        static let noFolders = ZipReason("no_folders", "the folder it's in doesn't allow new folders")
    }

    // MARK: Reading the zip

    /// One entry of a folder's zip, checked.
    struct ZipEntry {
        enum Kind { case folder, file, link }
        let kind: Kind
        let ownerExecutes: Bool
        let crc: UInt32
        /// Stored, so this is both the size and the bytes it takes in the zip.
        let size: UInt64
        let localOffset: UInt64
        var dataStart: UInt64 = 0
        let flags: UInt16
        /// The name as the zip has it, checked (see `checkedPath`). Its parts are split off again where they're
        /// needed, so a zip of many deep names takes its names' memory once.
        let name: [UInt8]
        let dosTime: UInt16
        let dosDate: UInt16
    }

    /// The decrypted zip, read at given places. Reading past its end is the zip's fault (a reason); a read that
    /// fails or comes up short is the disk's (an error).
    struct ZipFile {
        let fd: Int32
        let size: UInt64

        init(fd: Int32, size: UInt64) {
            self.fd = fd
            self.size = size
        }

        /// The zip open as `fd`, as long as it is now.
        init(_ fd: Int32) throws {
            var st = stat()
            guard fstat(fd, &st) == 0 else { throw FileKeyError("read_failed", "can't read the decrypted zip back: \(posixMessage(errno))") }
            self.init(fd: fd, size: UInt64(max(0, st.st_size)))
        }

        func read(_ at: UInt64, _ count: Int) throws -> [UInt8] {
            guard count > 0 else { return [] }
            guard at <= size, UInt64(count) <= size - at else { throw ZipReason.notUnpackable.with("a place past its end") }
            var out = [UInt8](repeating: 0, count: count)
            try out.withUnsafeMutableBytes { try fill($0, at) }
            return out
        }

        func fill(_ buffer: UnsafeMutableRawBufferPointer, _ at: UInt64) throws {
            guard let base = buffer.baseAddress, buffer.count > 0 else { return }
            var done = 0
            while done < buffer.count {
                let n = pread(fd, base + done, buffer.count - done, off_t(at) + off_t(done))
                if n < 0 {
                    if errno == EINTR { continue }
                    throw FileKeyError("read_failed", "can't read the decrypted zip back: \(posixMessage(errno))")
                }
                if n == 0 { throw FileKeyError("read_failed", "the decrypted zip got shorter while it was being unpacked") }
                done += n
            }
        }
    }

    static func le16(_ b: [UInt8], _ i: Int) -> UInt16 { UInt16(b[i]) | UInt16(b[i + 1]) << 8 }
    static func le32(_ b: [UInt8], _ i: Int) -> UInt32 { UInt32(le16(b, i)) | UInt32(le16(b, i + 2)) << 16 }
    static func le64(_ b: [UInt8], _ i: Int) -> UInt64 { UInt64(le32(b, i)) | UInt64(le32(b, i + 4)) << 32 }

    /// An entry's extra fields may hold the ZIP64 field (ID 1) and nothing else: where its data is, if it's there.
    private static func zip64Field(_ b: [UInt8], _ start: Int, _ count: Int, _ what: String) throws -> (start: Int, count: Int)? {
        var q = start
        let end = start + count
        var found: (start: Int, count: Int)?
        while q < end {
            guard q + 4 <= end else { throw ZipReason.notUnpackable.with("\(what): a cut-off extra field") }
            let id = le16(b, q), length = Int(le16(b, q + 2))
            guard q + 4 + length <= end, id == 1, found == nil else {
                throw ZipReason.notUnpackable.with("\(what): an extra field other than one ZIP64 field (\(id))")
            }
            found = (q + 4, length)
            q += 4 + length
        }
        return found
    }

    /// Read and check a folder's zip as FileKey makes them, or as filekey.app's bundles are: stored entries under one
    /// top folder, one after another from the start of the file, then the central directory and its end records with
    /// nothing between or after. Every name is checked (see `checkedPath`), every local header must agree with the
    /// directory, and every data descriptor with both. `foreign`: the file is from someone else, which also refuses
    /// control characters in names.
    static func readFolderZip(_ z: ZipFile, foreign: Bool, cancel: CancelFlag?) throws -> [ZipEntry] {
        let bad = ZipReason.notUnpackable
        // The end record, with no comment, so exactly the last 22 bytes.
        guard z.size >= 22 else { throw bad.with("too short") }
        let endAt = z.size - 22
        let end = try z.read(endAt, 22)
        guard le32(end, 0) == 0x0605_4B50, le16(end, 20) == 0 else { throw bad.with("no end record, or a comment") }
        let disk = le16(end, 4), cdDisk = le16(end, 6), here = le16(end, 8), all = le16(end, 10)
        let size32 = le32(end, 12), start32 = le32(end, 16)
        var count = UInt64(all), cdSize = UInt64(size32), cdStart = UInt64(start32), cdEnd = endAt
        // A number too big for the end record reads all ones there, and is in the ZIP64 end record, which (with no
        // extensible data) ends where its locator starts, right before the end record. A number can also read all
        // ones because that's what it is (Info-ZIP's zip writes 65,535 entries without ZIP64), so the locator says
        // which, unless the end record's own numbers put the directory right before it: then they're the ones, even
        // when the last name ends in bytes like a locator's.
        let allOnes = here == 0xFFFF || all == 0xFFFF || size32 == 0xFFFF_FFFF || start32 == 0xFFFF_FFFF
        let fits = size32 != 0xFFFF_FFFF && start32 != 0xFFFF_FFFF && UInt64(start32) + UInt64(size32) == endAt
        if allOnes, !fits, endAt >= 20, le32(try z.read(endAt - 20, 4), 0) == 0x0706_4B50 {
            guard endAt >= 20 + 56 else { throw bad.with("no room for ZIP64 end records") }
            let locatorAt = endAt - 20
            let locator = try z.read(locatorAt, 20)
            guard le32(locator, 0) == 0x0706_4B50, le32(locator, 4) == 0, le64(locator, 8) == locatorAt - 56,
                  le32(locator, 16) <= 1 else { throw bad.with("the ZIP64 locator") }
            let record = try z.read(locatorAt - 56, 56)
            guard le32(record, 0) == 0x0606_4B50, le64(record, 4) == 44, le32(record, 16) == 0, le32(record, 20) == 0,
                  le64(record, 24) == le64(record, 32) else { throw bad.with("the ZIP64 end record") }
            count = le64(record, 32)
            cdSize = le64(record, 40)
            cdStart = le64(record, 48)
            cdEnd = locatorAt - 56
            guard disk == 0 || disk == 0xFFFF, cdDisk == 0 || cdDisk == 0xFFFF,
                  here == 0xFFFF || UInt64(here) == count, all == 0xFFFF || UInt64(all) == count,
                  size32 == 0xFFFF_FFFF || UInt64(size32) == cdSize, start32 == 0xFFFF_FFFF || UInt64(start32) == cdStart else {
                throw bad.with("end records that disagree")
            }
        } else {
            guard disk == 0, cdDisk == 0, here == all else { throw bad.with("more than one disk") }
        }
        guard count > 0, count <= UInt64(maxZipEntries) else { throw bad.with("\(count) entries") }
        guard cdStart <= cdEnd, cdEnd - cdStart == cdSize, cdSize <= maxZipDirectoryBytes, cdSize >= count * 46 else {
            throw bad.with("a central directory that doesn't fill its place")
        }
        let cd = try z.read(cdStart, Int(cdSize))

        var entries: [ZipEntry] = []
        entries.reserveCapacity(Int(count))
        var top: [UInt8]?
        var p = 0
        for i in 0..<Int(count) {
            if i % 4096 == 0 { try cancel?.check() }
            let what = "entry \(i)"
            guard p + 46 <= cd.count, le32(cd, p) == 0x0201_4B50 else { throw bad.with("\(what): no directory header") }
            let madeBy = le16(cd, p + 4), flags = le16(cd, p + 8), method = le16(cd, p + 10)
            let time = le16(cd, p + 12), date = le16(cd, p + 14), crc = le32(cd, p + 16)
            let csize32 = le32(cd, p + 20), usize32 = le32(cd, p + 24)
            let n = Int(le16(cd, p + 28)), m = Int(le16(cd, p + 30)), k = Int(le16(cd, p + 32))
            let disk16 = le16(cd, p + 34), external = le32(cd, p + 38), offset32 = le32(cd, p + 42)
            let next = p + 46 + n + m + k
            guard next <= cd.count else { throw bad.with("\(what): past the directory's end") }
            // Stored only, with no flags but "sizes after the data" and "the name is UTF-8": anything encrypted, or
            // compressed, isn't unpacked.
            guard k == 0, flags & ~0x0808 == 0, method == 0 else { throw bad.with("\(what): method \(method), flags \(flags), comment \(k)") }
            // Stored, so both sizes are the same, and on the one disk.
            guard csize32 == usize32, disk16 == 0 else { throw bad.with("\(what): sizes \(csize32), \(usize32), disk \(disk16)") }
            var usize = UInt64(usize32), offset = UInt64(offset32)
            if let field = try zip64Field(cd, p + 46 + n, m, what) {
                // A number too big for its own place reads all ones there and is in this field: the sizes first (16
                // bytes), then the offset (8). One that's exactly all ones may stay where it is (Info-ZIP's zip moves
                // only bigger ones; FileKey moves those too), so the field's length says which are here, and nothing
                // else may be.
                var r = field.start
                let fieldEnd = field.start + field.count
                if usize32 == 0xFFFF_FFFF, fieldEnd - r >= 16 {
                    guard le64(cd, r) == le64(cd, r + 8) else { throw bad.with("\(what): ZIP64 sizes that disagree") }
                    usize = le64(cd, r)
                    r += 16
                }
                if offset32 == 0xFFFF_FFFF, fieldEnd - r == 8 {
                    offset = le64(cd, r)
                    r += 8
                }
                guard r == fieldEnd else { throw bad.with("\(what): a ZIP64 field that doesn't fit its entry") }
            }
            guard usize <= z.size else { throw bad.with("\(what): \(usize) bytes") }
            let name = Array(cd[(p + 46)..<(p + 46 + n)])
            let isFolderName = name.last == 0x2F
            let path = try checkedPath(name, flags: flags, foreign: foreign, what: what)

            var kind: ZipEntry.Kind = isFolderName ? .folder : .file
            var executes = false
            let host = madeBy >> 8
            if host == 3 || host == 19 { // Unix or macOS: the high half of the external attributes is the mode
                let mode = external >> 16
                switch mode & 0o170000 {
                case 0:
                    executes = !isFolderName && mode & 0o100 != 0
                case 0o040000:
                    guard isFolderName else { throw bad.with("\(what): a folder without a folder's name") }
                case 0o100000:
                    guard !isFolderName else { throw bad.with("\(what): a file with a folder's name") }
                    executes = mode & 0o100 != 0
                case 0o120000:
                    guard !isFolderName else { throw bad.with("\(what): a link with a folder's name") }
                    kind = .link
                default:
                    throw bad.with("\(what): not a file, folder or link (\(String(mode, radix: 8)))")
                }
            }
            switch kind {
            case .folder: guard usize == 0, crc == 0 else { throw bad.with("\(what): a folder with data") }
            case .link: guard usize >= 1, usize <= UInt64(maxLinkBytes) else { throw bad.with("\(what): a link \(usize) bytes long") }
            case .file: break
            }
            // One top folder holds everything; its own entry, when there is one, is a folder.
            let topName = name[0..<path.top]
            if let top {
                guard topName.elementsEqual(top) else { throw bad.with("\(what): more than one top folder") }
            } else {
                top = Array(topName)
            }
            if path.parts == 1, kind != .folder { throw bad.with("\(what): not in a folder") }
            entries.append(ZipEntry(kind: kind, ownerExecutes: executes, crc: crc, size: usize, localOffset: offset, flags: flags,
                                    name: name, dosTime: time, dosDate: date))
            p = next
        }
        guard p == cd.count else { throw bad.with("more in the directory than its entries") }

        // The entries' data, in the directory's order, one right after another from the start of the file to the
        // directory: nothing hidden between them, and no two reading the same bytes.
        var cursor: UInt64 = 0
        for i in entries.indices {
            if i % 1024 == 0 { try cancel?.check() }
            let what = "entry \(i)"
            var e = entries[i]
            guard e.localOffset == cursor else { throw bad.with("\(what): not where the one before it ended") }
            let h = try z.read(e.localOffset, 30)
            let n = Int(le16(h, 26)), m = Int(le16(h, 28))
            guard le32(h, 0) == 0x0403_4B50, le16(h, 6) == e.flags, le16(h, 8) == 0, n == e.name.count else {
                throw bad.with("\(what): a local header that disagrees")
            }
            let rest = try z.read(e.localOffset + 30, n + m)
            guard Array(rest[0..<n]) == e.name else { throw bad.with("\(what): a local name that disagrees") }
            var local64: (usize: UInt64, csize: UInt64)?
            if let field = try zip64Field(rest, n, m, what) {
                guard field.count == 16 else { throw bad.with("\(what): a local ZIP64 field of \(field.count) bytes") }
                local64 = (le64(rest, field.start), le64(rest, field.start + 8))
            }
            if e.flags & 0x0008 == 0 {
                guard le32(h, 14) == e.crc else { throw bad.with("\(what): a local checksum that disagrees") }
                let lc = UInt64(le32(h, 18)), lu = UInt64(le32(h, 22))
                if let local64 {
                    // Sizes too big for their places read all ones there and are in the field.
                    guard local64.usize == e.size, local64.csize == e.size, lc == 0xFFFF_FFFF || lc == e.size,
                          lu == 0xFFFF_FFFF || lu == e.size else { throw bad.with("\(what): local ZIP64 sizes that disagree") }
                } else {
                    guard lc == e.size, lu == e.size else { throw bad.with("\(what): local sizes that disagree") }
                }
            }
            e.dataStart = e.localOffset + 30 + UInt64(n + m)
            guard e.dataStart <= cdStart, e.size <= cdStart - e.dataStart else { throw bad.with("\(what): data past the directory") }
            let dataEnd = e.dataStart + e.size
            if e.flags & 0x0008 != 0 {
                // The sizes come after the data: CRC and both sizes, 4 bytes each, or 8 for the sizes when the local
                // header has a ZIP64 field, after an optional signature. Where the next entry starts says which.
                let nextStart = i + 1 < entries.count ? entries[i + 1].localOffset : cdStart
                let wide = local64 != nil
                guard nextStart >= dataEnd, [wide ? 20 : 12, wide ? 24 : 16].contains(nextStart - dataEnd) else {
                    throw bad.with("\(what): no data descriptor where it should be")
                }
                let d = try z.read(dataEnd, Int(nextStart - dataEnd))
                var q = 0
                if d.count == (wide ? 24 : 16) {
                    guard le32(d, 0) == 0x0807_4B50 else { throw bad.with("\(what): a data descriptor without its signature") }
                    q = 4
                }
                let c = wide ? le64(d, q + 4) : UInt64(le32(d, q + 4))
                let u = wide ? le64(d, q + 12) : UInt64(le32(d, q + 8))
                guard le32(d, q) == e.crc, c == e.size, u == e.size else { throw bad.with("\(what): a data descriptor that disagrees") }
                cursor = nextStart
            } else {
                cursor = dataEnd
            }
            entries[i] = e
        }
        guard cursor == cdStart else { throw bad.with("bytes between the last entry and the directory") }
        return entries
    }

    /// The parts of an entry's name, checked: UTF-8 (and marked so when it isn't plain ASCII), not absolute, no NUL,
    /// no empty, "." or ".." part, at most one "/" at the end (a folder's). In a file from someone else, also no
    /// backslash (Windows takes it for "/"), no bidi controls (they can disguise a name, an .exe as a .pdf) and no other
    /// control characters; in your own, every name is one your Mac had. Names are never changed: what's checked is
    /// what's written. Returns how long the first part (the top folder's name) is, and how many parts there are.
    static func checkedPath(_ name: [UInt8], flags: UInt16, foreign: Bool, what: String) throws -> (top: Int, parts: Int) {
        let unsafe = ZipReason.unsafeName
        guard !name.isEmpty, name.count <= maxZipNameBytes else { throw unsafe.with("\(what): a name \(name.count) bytes long") }
        guard !name.contains(0), name.first != 0x2F else { throw unsafe.with("\(what): NUL or absolute") }
        if foreign, name.contains(0x5C) { throw unsafe.with("\(what): a backslash") }
        if name.contains(where: { $0 >= 0x80 }) {
            guard flags & 0x0800 != 0, let s = decodeUTF8Strict(Data(name)) else { throw unsafe.with("\(what): a name that isn't marked UTF-8") }
            if foreign, s.unicodeScalars.contains(where: { isBidiControl($0) || $0.value < 0x20 || (0x7F...0x9F).contains($0.value) }) {
                throw unsafe.with("\(what): a bidi or control character")
            }
        } else if foreign, name.contains(where: { $0 < 0x20 || $0 == 0x7F }) {
            throw unsafe.with("\(what): a control character")
        }
        let end = name.last == 0x2F ? name.count - 1 : name.count
        let parts = name[0..<end].reduce(1) { $1 == 0x2F ? $0 + 1 : $0 }
        guard parts <= maxZipDepth else { throw unsafe.with("\(what): \(parts) parts deep") }
        var start = 0, top = 0
        for i in 0...end where i == end || name[i] == 0x2F {
            let part = name[start..<i]
            guard !part.isEmpty, !part.elementsEqual([0x2E]), !part.elementsEqual([0x2E, 0x2E]) else {
                throw unsafe.with("\(what): an empty, . or .. part")
            }
            guard nameFitsSomeDisk(part) else { throw ZipReason.diskName.with("\(what): a part \(part.count) bytes long") }
            if start == 0 { top = part.count }
            start = i + 1
        }
        return (top, parts)
    }

    /// Whether some Mac disk can hold a name: APFS, exFAT and FAT allow 255 UTF-16 units, and HFS+ 255 once it has
    /// decomposed the name, so a name can be longer than 255 bytes, and its composed form is the one to count. A disk
    /// with a lower limit (a server's, in bytes) refuses the name when it's made, and the zip comes back.
    static func nameFitsSomeDisk<C: Collection>(_ name: C) -> Bool where C.Element == UInt8 {
        guard let s = decodeUTF8Strict(Data(name)) else { return name.count <= 255 }
        return s.precomposedStringWithCanonicalMapping.utf16.count <= 255
    }

    /// Whether a name's last part starts with "._": on disks that don't keep extended attributes themselves (exFAT,
    /// FAT), macOS keeps an item's in a file of that name beside it, which it makes and changes on its own.
    static func isSidecarName<C: BidirectionalCollection>(_ name: C) -> Bool where C.Element == UInt8 {
        let body = name.last == 0x2F ? name.dropLast() : name[...]
        let last = body.lastIndex(of: 0x2F).map { body[body.index(after: $0)...] } ?? body
        return last.starts(with: [0x2E, 0x5F])
    }

    /// The folder as a tree, every folder that holds anything included whether the zip lists it or not
    /// (filekey.app's bundles list only empty ones). Two items with one name, a file or link used as a folder, or
    /// anything inside a link, refuses the zip, and so do more than twice as many items as a zip may have entries
    /// (each name can bring up to 99 folders the zip doesn't list).
    final class ZipNode {
        var kind: ZipEntry.Kind
        var entry: Int?
        /// The children, by name (parts of the entries' names, not copies).
        var children: [ArraySlice<UInt8>: ZipNode] = [:]
        /// The children's names, in the order the zip has them.
        var order: [ArraySlice<UInt8>] = []

        init(_ kind: ZipEntry.Kind, _ entry: Int?) {
            self.kind = kind
            self.entry = entry
        }
    }

    /// The tree, and how many items it has, the top folder included.
    static func folderTree(_ entries: [ZipEntry], cancel: CancelFlag?) throws -> (root: ZipNode, items: Int) {
        let root = ZipNode(.folder, nil)
        var items = 1
        let most = 2 * maxZipEntries
        func counted() throws {
            items += 1
            guard items <= most else { throw ZipReason.notUnpackable.with("more than \(most) items") }
        }
        for (i, e) in entries.enumerated() {
            if i % 4096 == 0 { try cancel?.check() }
            // The parts below the top folder.
            let body = e.name.last == 0x2F ? e.name.dropLast() : e.name[...]
            let parts = body.split(separator: 0x2F, omittingEmptySubsequences: false).dropFirst()
            guard let last = parts.last else {
                guard root.entry == nil else { throw ZipReason.sameName.with("entry \(i): the top folder again") }
                root.entry = i
                continue
            }
            var node = root
            for part in parts.dropLast() {
                if let next = node.children[part] {
                    guard next.kind == .folder else {
                        throw (next.kind == .link ? ZipReason.unsafeName : ZipReason.sameName).with("entry \(i): inside a \(next.kind)")
                    }
                    node = next
                } else {
                    try counted()
                    let next = ZipNode(.folder, nil)
                    node.children[part] = next
                    node.order.append(part)
                    node = next
                }
            }
            if let existing = node.children[last] {
                // A folder that an earlier name inside it implied, listed now: the same folder.
                guard e.kind == .folder, existing.kind == .folder, existing.entry == nil else {
                    throw ZipReason.sameName.with("entry \(i): a name already used")
                }
                existing.entry = i
            } else {
                try counted()
                node.children[last] = ZipNode(e.kind, i)
                node.order.append(last)
            }
        }
        return (root, items)
    }

    // MARK: Building the folder

    /// Build the folder the decrypted zip `z` holds and rename it into `dest` as `base`, then `base (2)`, ... It's built
    /// in `work` (a scratch folder) when that's on the destination's disk, or else in a private folder made in the
    /// destination. Throws a ZipReason when the zip isn't one this unpacks exactly, after removing whatever it built;
    /// any other error (a stop, a disk that can't be read or written) is the unlock's. `quarantine` is the flag's
    /// value to give everything (nil when it couldn't be made). Returns the folder and whether everything in it has
    /// the flag.
    static func unpackFolder(_ z: ZipFile, in work: URL?, into dest: Destination, base: String, foreign: Bool, quarantine: [UInt8]?,
                             cancel: CancelFlag?, progress: ((Progress) throws -> Void)?) throws -> (url: URL, quarantined: Bool) {
        let entries = try readFolderZip(z, foreign: foreign, cancel: cancel)
        // Links come back exactly as they were in your own files. In one from someone else, where a link leads can't be
        // trusted, so the zip comes back instead (filekey.app's bundles never hold links).
        if foreign, entries.contains(where: { $0.kind == .link }) { throw ZipReason.links }
        let (root, items) = try folderTree(entries, cancel: cancel)
        // On a disk that keeps extended attributes in "._" files (exFAT, FAT), macOS makes one beside each item when
        // FileKey marks it, and changes it on its own: an item of the zip's with such a name would be one of those.
        if !(keepsAttributes(fd: dest.fd) ?? false), let i = entries.firstIndex(where: { isSidecarName($0.name) }) {
            throw ZipReason.diskName.with("entry \(i): a ._ name, which this disk keeps for itself")
        }
        // A folder that takes new files but not new folders (an access rule can say so) can take the zip, not the folder.
        if takesFilesNotFolders(dest.fd) { throw ZipReason.noFolders }

        // Build it on the destination's disk, so putting it in place is a rename: in the scratch folder when that's on
        // the same disk, or else in a private folder in the destination, made through its descriptor.
        var here: URL
        var staging: URL?
        defer { if let staging { removeScratch(staging) } }
        if let work, sameDisk(try heldFD(work), dest.fd) {
            here = work
        } else {
            let s = try privateDirectory(in: dest)
            staging = s
            here = s
        }
        let hereFD = try heldFD(here)
        let built = here.appendingPathComponent("folder", isDirectory: true)
        do {
            try checkRoom(for: entries, items: items, in: here, fd: hereFD)
            let unpacker = Unpacker(z, entries, built: built, quarantine: quarantine, cancel: cancel, progress: progress)
            // How much there is to unpack, before the first file is done.
            try progress?(Progress(stage: .unpacking, done: 0, total: unpacker.total))
            let topFD = try unpacker.makeFolder(Array("folder".utf8)[...], in: hereFD)
            defer { close(topFD) }
            try unpacker.fill(root, topFD)
            unpacker.finishFolder(topFD, root.entry.map { entries[$0] })
            // A file from someone else can't come back without the flag that makes macOS check it before it opens.
            if foreign, unpacker.unmarked > 0 { throw ZipReason.quarantine.with("\(unpacker.unmarked) items") }
            var lost = 0
            for n in 1...999 {
                let to = n > 1 ? "\(base) (\(n))" : base
                try testCheckpoint?("publish", built, nil)
                try cancel?.check()
                let err = renameExclusive(hereFD, "folder", dest.fd, to, folder: true, toPath: dest.path(to), cancel: cancel)
                if err == ECANCELED { try cancel?.check() }
                if err == 0 {
                    let out = URL(fileURLWithPath: dest.path(to), isDirectory: true)
                    try? testCheckpoint?("published", out, nil)
                    // The folder's own flag checked where it ended up (through the folder it's in), so the app never says
                    // it's marked when it isn't.
                    return (out, unpacker.unmarked == 0 && isQuarantined(in: dest.fd, to))
                }
                if err == EBUSY { lost += 1 }
                guard err == EEXIST || err == EBUSY && lost <= mostLostNames else {
                    throw FileKeyError("write_failed", "\(dest.path(to)): \(posixMessage(err))")
                }
            }
            throw FileKeyError("write_failed", "no unused name in \(dest.path)")
        } catch let reason as ZipReason {
            // Make room for the zip, which comes back instead.
            removeTree(in: hereFD, "folder")
            throw reason
        }
    }

    /// Whether the items open as `a` and `b` are on the same disk.
    static func sameDisk(_ a: Int32, _ b: Int32) -> Bool {
        var sa = stat(), sb = stat()
        return fstat(a, &sa) == 0 && fstat(b, &sb) == 0 && sa.st_dev == sb.st_dev
    }

    /// Refuse to start what the disk can't hold: every file rounded up to a block of the disk's (exFAT's can be 128
    /// KB), and a block for every item, the folders the zip doesn't list included. `dir` is the folder it's built in,
    /// open as `fd`.
    static func checkRoom(for entries: [ZipEntry], items: Int, in dir: URL, fd: Int32) throws {
        var s = statfs()
        let block = UInt64(max(4096, fstatfs(fd, &s) == 0 ? Int(s.f_bsize) : 0))
        let need = entries.reduce(UInt64(items) * block) { $0 + ($1.size + block - 1) / block * block }
        guard let free = freeSpace(dir), free < need else { return }
        throw ZipReason.noSpace.with("needs \(need) bytes, \(free) free")
    }

    /// Room on `dir`'s disk, counting what macOS would clear for it (purgeable space), when it says. A network disk that
    /// says it has none may only not know (a server needn't tell, as a WebDAV share's), so that counts as not saying: one
    /// that's really full is found out as the folder is written.
    static func freeSpace(_ dir: URL) -> UInt64? {
        if let v = (try? dir.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?.volumeAvailableCapacityForImportantUsage, v > 0 {
            return UInt64(v)
        }
        var s = statfs()
        guard statfs(dir.path, &s) == 0 else { return nil }
        let (free, tooBig) = UInt64(s.f_bavail).multipliedReportingOverflow(by: UInt64(s.f_bsize))
        guard !tooBig, free > 0 || s.f_flags & UInt32(MNT_LOCAL) != 0 else { return nil }
        return free
    }

    /// The quarantine flag's value on `url`, to give to everything in a folder.
    static func quarantineValue(_ url: URL) -> [UInt8]? {
        let n = getxattr(url.path, "com.apple.quarantine", nil, 0, 0, XATTR_NOFOLLOW)
        guard n > 0 else { return nil }
        var value = [UInt8](repeating: 0, count: n)
        guard getxattr(url.path, "com.apple.quarantine", &value, n, 0, XATTR_NOFOLLOW) == n else { return nil }
        return value
    }

    /// `bytes` as a C string, for the calls that take a name. The caller has made sure there's no NUL in it.
    static func withCName<T, C: Collection>(_ bytes: C, _ body: (UnsafePointer<CChar>) -> T) -> T where C.Element == UInt8 {
        (Array(bytes) + [0]).withUnsafeBufferPointer { p in
            p.baseAddress!.withMemoryRebound(to: CChar.self, capacity: p.count) { body($0) }
        }
    }

    /// Builds the folder, everything relative to folders it made and holds open, one name at a time, and never
    /// through a link: folders are opened with O_NOFOLLOW, and every item is new (O_EXCL), so a name the disk takes
    /// as one already made (A and a where case doesn't count, or two spellings of one accented name) refuses the
    /// zip. Files are written in 1 MiB chunks and checked against their CRC, then get their permissions (0600, or
    /// 0700 when the zip says the owner can run them), the quarantine flag and their time, and are synced; folders
    /// are 0700 and get their time once everything in them is made; links are made last in each folder.
    final class Unpacker {
        let z: ZipFile
        let entries: [ZipEntry]
        let built: URL
        let quarantine: [UInt8]?
        let cancel: CancelFlag?
        let progress: ((Progress) throws -> Void)?
        let total: UInt64
        var done: UInt64 = 0
        /// Items that didn't take the quarantine flag.
        var unmarked = 0
        let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: 1 << 20, alignment: 16)
        let calendar: Calendar = {
            var c = Calendar(identifier: .gregorian)
            c.timeZone = .current // zip keeps local times
            return c
        }()

        init(_ z: ZipFile, _ entries: [ZipEntry], built: URL, quarantine: [UInt8]?, cancel: CancelFlag?,
             progress: ((Progress) throws -> Void)?) {
            self.z = z
            self.entries = entries
            self.built = built
            self.quarantine = quarantine
            self.cancel = cancel
            self.progress = progress
            total = entries.reduce(0) { $0 + ($1.kind == .folder ? 0 : $1.size) }
        }

        deinit { buffer.deallocate() }

        /// Make everything in `node` inside the folder open as `dirFD`.
        func fill(_ node: ZipNode, _ dirFD: Int32) throws {
            var links: [(ArraySlice<UInt8>, ZipEntry)] = []
            for name in node.order {
                guard let child = node.children[name] else { continue }
                try cancel?.check()
                if child.kind == .folder {
                    let fd = try makeFolder(name, in: dirFD)
                    defer { close(fd) }
                    try fill(child, fd)
                    finishFolder(fd, child.entry.map { entries[$0] })
                } else if let index = child.entry {
                    if child.kind == .link { links.append((name, entries[index])) } else { try writeFile(name, entries[index], in: dirFD) }
                }
            }
            for (name, e) in links { try makeLink(name, e, in: dirFD) }
        }

        func makeFolder(_ name: ArraySlice<UInt8>, in dirFD: Int32) throws -> Int32 {
            guard FileOps.withCName(name, { mkdirat(dirFD, $0, 0o700) }) == 0 else { throw failure(errno, "can't make a folder") }
            let fd = FileOps.withCName(name) { openat(dirFD, $0, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC) }
            guard fd >= 0 else { throw FileKeyError("write_failed", "can't open a folder it made: \(posixMessage(errno))") }
            let e = FileOps.setMode(fd, 0o700)
            guard e == 0 else {
                close(fd)
                throw FileKeyError("write_failed", "can't set a folder's permissions: \(posixMessage(e))")
            }
            mark(fd)
            return fd
        }

        /// A folder's time, once everything in it is made (making something in a folder changes its time).
        func finishFolder(_ fd: Int32, _ e: ZipEntry?) {
            guard let e, let t = time(e) else { return }
            _ = futimens(fd, [t, t])
        }

        func writeFile(_ name: ArraySlice<UInt8>, _ e: ZipEntry, in dirFD: Int32) throws {
            let fd = FileOps.withCName(name) { openat(dirFD, $0, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600) }
            guard fd >= 0 else { throw failure(errno, "can't make a file") }
            var isOpen = true
            defer { if isOpen { close(fd) } }
            var crc = crc32(0, nil, 0)
            var at = e.dataStart
            var left = e.size
            while left > 0 {
                try cancel?.check()
                let n = Int(min(left, UInt64(buffer.count)))
                let chunk = UnsafeMutableRawBufferPointer(rebasing: buffer[0..<n])
                if let f = FileOps.testFailWrite, done + UInt64(n) > f.after { throw failure(f.errno, "can't write a file") }
                try z.fill(chunk, at)
                crc = crc32(crc, chunk.baseAddress!.assumingMemoryBound(to: Bytef.self), uInt(n))
                try writeAll(fd, UnsafeRawBufferPointer(chunk))
                at += UInt64(n)
                left -= UInt64(n)
                done += UInt64(n)
                try progress?(Progress(stage: .unpacking, done: done, total: total))
            }
            guard UInt32(truncatingIfNeeded: crc) == e.crc else { throw ZipReason.checksum.with("a file") }
            let refused = FileOps.setMode(fd, e.ownerExecutes ? 0o700 : 0o600)
            guard refused == 0 else { throw FileKeyError("write_failed", "can't set a file's permissions: \(posixMessage(refused))") }
            mark(fd)
            if let t = time(e) { _ = futimens(fd, [t, t]) }
            guard fsync(fd) == 0 else { throw failure(errno, "can't save a file") }
            isOpen = false
            guard close(fd) == 0 else { throw failure(errno, "can't save a file") }
            try testCheckpoint?("unpack", built, nil)
        }

        func makeLink(_ name: ArraySlice<UInt8>, _ e: ZipEntry, in dirFD: Int32) throws {
            try cancel?.check()
            let target = try z.read(e.dataStart, Int(e.size))
            guard UInt32(truncatingIfNeeded: crc32(0, target, uInt(target.count))) == e.crc else { throw ZipReason.checksum.with("a link") }
            guard !target.contains(0) else { throw ZipReason.unsafeName.with("a link to a name with NUL in it") }
            let made = FileOps.withCName(target) { t in FileOps.withCName(name) { symlinkat(t, dirFD, $0) } }
            guard made == 0 else { throw failure(errno, "can't make a link") }
            if let t = time(e) { _ = FileOps.withCName(name) { utimensat(dirFD, $0, [t, t], AT_SYMLINK_NOFOLLOW) } }
            done += e.size
            try progress?(Progress(stage: .unpacking, done: done, total: total))
        }

        private func writeAll(_ fd: Int32, _ data: UnsafeRawBufferPointer) throws {
            guard var p = data.baseAddress else { return }
            var left = data.count
            while left > 0 {
                let n = write(fd, p, left)
                if n < 0 {
                    if errno == EINTR { continue }
                    throw failure(errno, "can't write a file")
                }
                p += n
                left -= n
            }
        }

        /// The quarantine flag, set through the item's own descriptor.
        private func mark(_ fd: Int32) {
            if FileOps.testFailQuarantine != nil {
                unmarked += 1
                return
            }
            let set = quarantine?.withUnsafeBytes { fsetxattr(fd, "com.apple.quarantine", $0.baseAddress, $0.count, 0, 0) == 0 }
            if set != true { unmarked += 1 }
        }

        /// What a failure to make or write something means: a name the disk took as one already made, a name it can't
        /// hold or no room left are the zip's (it comes back instead); anything else is the unlock's error.
        private func failure(_ e: Int32, _ what: String) -> Error {
            switch e {
            case EEXIST: return ZipReason.sameName.with(what)
            case ENAMETOOLONG, EILSEQ, EINVAL: return ZipReason.diskName.with("\(what): \(posixMessage(e))")
            case ENOSPC, EDQUOT: return ZipReason.noSpace.with(what)
            default: return FileKeyError("write_failed", "\(what): \(posixMessage(e))")
            }
        }

        /// The zip's time for an entry (local time, to 2 seconds), or nil when it isn't a real date and time (a 31st
        /// of February would otherwise become a day in March).
        func time(_ e: ZipEntry) -> timespec? {
            let year = Int(e.dosDate >> 9) + 1980, month = Int(e.dosDate >> 5 & 0xF), day = Int(e.dosDate & 0x1F)
            let hour = Int(e.dosTime >> 11), minute = Int(e.dosTime >> 5 & 0x3F), second = Int(e.dosTime & 0x1F) * 2
            let leap = year % 4 == 0 && (year % 100 != 0 || year % 400 == 0)
            let days = [31, leap ? 29 : 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31]
            guard (1...12).contains(month), (1...days[month - 1]).contains(day), hour < 24, minute < 60, second < 60,
                  let date = calendar.date(from: DateComponents(year: year, month: month, day: day, hour: hour, minute: minute, second: second))
            else { return nil }
            return timespec(tv_sec: Int(date.timeIntervalSince1970), tv_nsec: 0)
        }
    }
}
