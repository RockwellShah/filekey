// Byte helpers for the FileKey core (port of reference/src/bytes.ts).
import CryptoKit
import Foundation

/// Errors carry the same short codes as the TypeScript core's FileKeyError, so logs and tests line up.
public struct FileKeyError: Error, CustomStringConvertible, Equatable {
    public let code: String
    public let message: String

    public init(_ code: String, _ message: String = "") {
        self.code = code
        self.message = message
    }

    public var description: String { message.isEmpty ? code : "\(code): \(message)" }
}

extension Data {
    /// Strict hex decode: even length, [0-9a-fA-F] only.
    public init?(hex: String) {
        let chars = Array(hex.utf8)
        guard chars.count % 2 == 0 else { return nil }
        var out = Data(capacity: chars.count / 2)
        var i = 0
        while i < chars.count {
            guard let hi = hexNibble(chars[i]), let lo = hexNibble(chars[i + 1]) else { return nil }
            out.append(hi << 4 | lo)
            i += 2
        }
        self = out
    }

    public var hex: String { map { String(format: "%02x", $0) }.joined() }
}

private func hexNibble(_ c: UInt8) -> UInt8? {
    switch c {
    case 0x30...0x39: return c - 0x30
    case 0x61...0x66: return c - 0x61 + 10
    case 0x41...0x46: return c - 0x41 + 10
    default: return nil
    }
}

func ascii(_ s: String) -> Data { Data(s.utf8) }

/// I2OSP: big-endian encoding of `v` in exactly `n` bytes.
func be(_ v: UInt64, _ n: Int) -> Data {
    Data((0..<n).map { i in
        let shift = 8 * (n - 1 - i)
        return shift >= 64 ? 0 : UInt8(truncatingIfNeeded: v >> UInt64(shift))
    })
}

func sha256(_ d: Data) -> Data { Data(SHA256.hash(data: d)) }

func constantTimeEquals(_ a: Data, _ b: Data) -> Bool {
    guard a.count == b.count else { return false }
    var diff: UInt8 = 0
    for (x, y) in zip(a, b) { diff |= x ^ y }
    return diff == 0
}

/// a < b for two big-endian numbers of the same length, looking at every byte (no early exit on secret data).
func constantTimeLess(_ a: Data, _ b: Data) -> Bool {
    precondition(a.count == b.count)
    var less: UInt8 = 0
    var decided: UInt8 = 0
    for (x, y) in zip(a, b) {
        let xLess = UInt8(truncatingIfNeeded: (UInt16(x) &- UInt16(y)) >> 15) // 1 if x < y
        let equal = UInt8(truncatingIfNeeded: (UInt16(x ^ y) &- 1) >> 15) // 1 if x == y
        let first = (equal ^ 1) & ~decided & 1 // 1 at the first differing byte only
        less |= xLess & first
        decided |= equal ^ 1
    }
    return less == 1
}

/// True if every byte is zero, looking at every byte.
func constantTimeIsZero(_ a: Data) -> Bool {
    var acc: UInt8 = 0
    for x in a { acc |= x }
    return acc == 0
}

/// Overwrite a secret buffer this code owns before letting it go. Best effort: copies that CryptoKit or
/// the system made are out of reach, and a buffer shared with another Data would be copied, not wiped,
/// so call it only on buffers nothing else holds.
func wipe(_ d: inout Data) {
    d.withUnsafeMutableBytes { raw in
        guard let p = raw.baseAddress, raw.count > 0 else { return }
        _ = memset_s(p, raw.count, 0, raw.count)
    }
}

func wipe(_ a: inout [UInt8]) {
    a.withUnsafeMutableBytes { raw in
        guard let p = raw.baseAddress, raw.count > 0 else { return }
        _ = memset_s(p, raw.count, 0, raw.count)
    }
}

func secureRandom(_ n: Int) throws -> Data {
    var d = Data(count: n)
    let status = d.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, n, $0.baseAddress!) }
    guard status == errSecSuccess else { throw FileKeyError("rng_failed", "SecRandomCopyBytes returned \(status)") }
    return d
}

/// Decode UTF-8 exactly like the TS core's `new TextDecoder("utf-8", { fatal: true })`:
/// reject malformed input, and drop one leading byte-order mark.
func decodeUTF8Strict(_ data: Data) -> String? {
    var bytes = Array(data)
    if bytes.starts(with: [0xEF, 0xBB, 0xBF]) { bytes.removeFirst(3) }
    var scalars = String.UnicodeScalarView()
    var it = bytes.makeIterator()
    var decoder = UTF8()
    while true {
        switch decoder.decode(&it) {
        case .scalarValue(let s): scalars.append(s)
        case .emptyInput: return String(scalars)
        case .error: return nil
        }
    }
}

/// Cursor over a byte buffer; throws `truncated` like the TS Reader.
struct ByteReader {
    private let bytes: Data
    private(set) var offset = 0

    init(_ data: Data) { bytes = Data(data) } // re-base slice indices to 0

    var remaining: Int { bytes.count - offset }

    mutating func take(_ n: Int) throws -> Data {
        guard n >= 0, n <= remaining else { throw FileKeyError("truncated", "unexpected end of input") }
        defer { offset += n }
        return bytes.subdata(in: offset..<offset + n)
    }

    mutating func u8() throws -> UInt8 { try take(1)[0] }
    mutating func u16() throws -> UInt16 { UInt16(try uint(2)) }
    mutating func u32() throws -> UInt32 { UInt32(try uint(4)) }
    mutating func u64() throws -> UInt64 { try uint(8) }

    private mutating func uint(_ n: Int) throws -> UInt64 {
        try take(n).reduce(0) { $0 << 8 | UInt64($1) }
    }
}

// MARK: - Byte sources

/// Random-access input, like the TS core's ByteSource: `size` is fixed when it is opened.
public protocol ByteSource {
    var size: UInt64 { get }
    func read(at offset: UInt64, count: Int) throws -> Data
}

public struct DataSource: ByteSource {
    let data: Data
    public init(_ data: Data) { self.data = Data(data) }
    public var size: UInt64 { UInt64(data.count) }
    public func read(at offset: UInt64, count: Int) throws -> Data {
        let start = Int(min(offset, size))
        let end = min(start + count, data.count)
        return data.subdata(in: start..<end)
    }
}

/// Open a file for reading only if it is a regular file (symlinks are followed). Never blocks:
/// a pipe or a device is refused instead of waiting for a writer.
func openRegularFile(_ url: URL) throws -> (FileHandle, stat) {
    let name = FileOps.displayName(url.lastPathComponent)
    let fd = open(url.path, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
    guard fd >= 0 else {
        let e = errno
        // A file that's gone says so with its own code, as a lock's checks do (FileOps.itemType).
        throw FileKeyError(e == ENOENT ? "not_found" : "open_failed", "\(name): \(String(cString: strerror(e)))")
    }
    var st = stat()
    guard fstat(fd, &st) == 0 else {
        let e = errno
        close(fd)
        throw FileKeyError("open_failed", "\(name): \(String(cString: strerror(e)))")
    }
    guard st.st_mode & S_IFMT == S_IFREG else {
        close(fd)
        throw FileKeyError("not_a_file", "\(name) isn't a regular file")
    }
    let flags = fcntl(fd, F_GETFL)
    if flags >= 0 { _ = fcntl(fd, F_SETFL, flags & ~O_NONBLOCK) } // ordinary blocking reads from here on
    return (FileHandle(fileDescriptor: fd, closeOnDealloc: true), st)
}

/// Whether a file is only in the cloud (iCloud Drive, or another app's cloud folder): its data comes down when it's
/// first read.
func isDataless(_ st: stat) -> Bool { st.st_flags & UInt32(SF_DATALESS) != 0 }

/// For a file only in the cloud, open as `fd` with `st` its fstat: read its first byte so its data comes down, and put
/// how it is then in `st`. Coming down changes its status-change time, so that's the one to go by from then on; one
/// that's still only partly here after that (a cloud folder that brings files down a part at a time) is still
/// `isDataless`, and its status-change time can't be gone by at all. 0, or the errno of a read that failed.
func bringDown(_ fd: Int32, _ st: inout stat) -> Int32 {
    guard isDataless(st), st.st_size > 0 else { return 0 }
    var byte: UInt8 = 0
    while pread(fd, &byte, 1, 0) < 0 {
        guard errno == EINTR else { return errno }
    }
    return fstat(fd, &st) == 0 ? 0 : errno
}

/// A file read through one handle. `size` is fixed when it is opened and reads never go past it,
/// even if the file grows afterwards (the TS ByteSource contract).
public final class FileSource: ByteSource {
    private let handle: FileHandle
    /// The file as it was when it was opened (once its data was here, for a file only in the cloud).
    let opened: stat
    /// The path it was opened by, and its name in the folder it's in: nil for a file opened by its descriptor.
    private let path: String?
    private let leaf: String?
    /// Whether its status-change time is gone by: not for a file still only partly here from the cloud (see `bringDown`).
    private let checksChangeTime: Bool
    /// Whether its times are gone by at all: not for a file FileKey has just written itself on a network disk (see
    /// `init(fd:)`).
    private let checksTimes: Bool
    public let size: UInt64

    public init(url: URL) throws {
        let (handle, first) = try openRegularFile(url)
        var st = first
        let e = bringDown(handle.fileDescriptor, &st)
        guard e == 0 else { throw FileKeyError("open_failed", "\(FileOps.displayName(url.lastPathComponent)): \(FileOps.posixMessage(e))") }
        self.handle = handle
        opened = st
        path = url.path
        leaf = url.lastPathComponent
        checksChangeTime = !isDataless(st)
        checksTimes = true
        size = UInt64(st.st_size)
    }

    /// The file open as `fd`, one FileKey has just written itself, read through a copy of the descriptor (the caller
    /// still closes its own). It has no name to check, so `checkUnchanged` looks at the file alone, and on a network disk
    /// at its size alone: file servers settle the time of a file's last write up to seconds after it (Windows and Samba
    /// both put that off), so there its times move while it's read back, with nobody having changed it.
    init(fd: Int32) throws {
        let copy = dup(fd)
        guard copy >= 0 else { throw FileKeyError("read_failed", "can't read it back: \(FileOps.posixMessage(errno))") }
        var st = stat()
        guard fstat(copy, &st) == 0 else {
            let e = errno
            close(copy)
            throw FileKeyError("read_failed", "can't read it back: \(FileOps.posixMessage(e))")
        }
        handle = FileHandle(fileDescriptor: copy, closeOnDealloc: true)
        opened = st
        path = nil
        leaf = nil
        checksChangeTime = true
        checksTimes = FileOps.localDiskKind(copy) != nil
        size = UInt64(max(0, st.st_size))
    }

    /// The file's permission bits when it was opened.
    public var permissions: mode_t { opened.st_mode & 0o7777 }

    /// Whether its resource fork holds more than a custom icon (`FileOps.forkHoldsMore`), asked of the very file read.
    func forkHoldsMore(failure: (Int32) -> FileKeyError) throws -> Bool {
        try FileOps.forkHoldsMore(fd: handle.fileDescriptor, failure: failure)
    }

    /// Whether a file, as `now`, is as it was when `opened`: the same size and modification time, and the same
    /// status-change time unless that isn't gone by (`checksChangeTime` false: a file still only partly here from the
    /// cloud). `opened` is taken once a file only in the cloud has come down, so coming down isn't a change.
    static func sameState(_ opened: stat, _ now: stat, checksChangeTime: Bool) -> Bool {
        now.st_size == opened.st_size
            && now.st_mtimespec.tv_sec == opened.st_mtimespec.tv_sec
            && now.st_mtimespec.tv_nsec == opened.st_mtimespec.tv_nsec
            && (!checksChangeTime || (now.st_ctimespec.tv_sec == opened.st_ctimespec.tv_sec
                && now.st_ctimespec.tv_nsec == opened.st_ctimespec.tv_nsec))
    }

    /// Its modification and status-change times when it was opened, in seconds since 1970.
    var times: [Double] { [FileOps.modified(opened), FileOps.changed(opened)] }

    /// Reads straight into a buffer of its own, not through FileHandle: FileHandle hands back autoreleased data, which
    /// isn't freed until the whole lock or unlock ends, so every chunk of a big file would be in memory at once.
    /// A short result means the file got shorter while it was read.
    public func read(at offset: UInt64, count: Int) throws -> Data {
        guard count > 0, offset < size else { return Data() }
        let want = Int(min(UInt64(count), size - offset))
        var out = Data(count: want)
        let fd = handle.fileDescriptor
        let got = try out.withUnsafeMutableBytes { (buffer: UnsafeMutableRawBufferPointer) -> Int in
            var done = 0
            while done < want {
                let n = pread(fd, buffer.baseAddress! + done, want - done, off_t(offset) + off_t(done))
                if n < 0 {
                    if errno == EINTR { continue }
                    throw FileKeyError("read_failed", "can't read it: \(FileOps.posixMessage(errno))")
                }
                if n == 0 { break }
                done += n
            }
            return done
        }
        if got < want { out.count = got }
        return out
    }

    /// Throws `source_changed` if the file changed since it was opened, so a lock never stores a mix of
    /// two versions or an old version. Chrome refuses such a file the same way. Two ways to change:
    /// - written in place: its size, modification time or status-change time moved. The change time
    ///   can't be set back the way a modification time can, so restoring the old dates doesn't hide it
    ///   (except in a file still only partly here from the cloud, whose change time isn't gone by).
    /// - saved over: the name now points at a different file (an editor's atomic save), while this
    ///   handle still reads the old one. The name is looked up in `folder`, the folder it was opened in held open,
    ///   wherever that folder is by now (renamed or moved, it's the same folder); without one, by its path.
    public func checkUnchanged(_ name: String, inFolder folder: Int32? = nil) throws {
        var now = stat()
        var same = fstat(handle.fileDescriptor, &now) == 0
            && (checksTimes ? Self.sameState(opened, now, checksChangeTime: checksChangeTime) : now.st_size == opened.st_size)
        if same, let path, let leaf {
            var atName = stat()
            let found = if let folder { fstatat(folder, leaf, &atName, 0) == 0 } else { stat(path, &atName) == 0 }
            same = found && atName.st_dev == opened.st_dev && atName.st_ino == opened.st_ino
        }
        guard same else {
            throw FileKeyError("source_changed", "\(name) changed while it was being encrypted. Try again once it's finished saving")
        }
    }
}
