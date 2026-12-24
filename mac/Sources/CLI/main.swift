// fkcli: test driver for the Swift core. Takes a PRF secret as hex instead of a passkey,
// the same way the TS tests inject prf_secret. Used by Tests/interop.sh; not shipped.
//
//   fkcli vectors <vectors.json>                    identity + fingerprint + KAT files vs the TS vectors
//   fkcli selftest                                   checks of the helpers that have no TS twin
//   fkcli fingerprint <prfhex>                       prints JSON (hex, display, words, static_pk)
//   fkcli lock <prfhex> <path>                       file or folder, next to the original (prints the output path)
//   fkcli lock-fixed <prfhex> <in> <out> <salthex> <createdMs> <name> <mime>   deterministic, for byte compares
//   fkcli lock-cancel <prfhex> <path> <ms>           lock, cancelled after <ms> (prints the error code)
//   fkcli lock-mutating <prfhex> <path>              lock while the file or folder keeps changing
//   fkcli unlock <prfhex> <file>                     next to the file; prints JSON
//   fkcli make-badmeta <prfhex> <dir>                files whose metadata authenticates but breaks a rule
//   fkcli sweep                                      remove scratch folders recorded in FK_SCRATCH_LEDGER
//   fkcli scratch-leave <dir>                        a recorded scratch folder in <dir>, a file in it, left the way a
//                                                    crash leaves one (prints its path)
//   fkcli classify <file>
//   fkcli recovery-of <prfhex>                       the identity's recovery code, both forms, and its passkey code
//   fkcli recovery-encode <masterhex>                master_prk as both forms (JSON)
//   fkcli recovery-decode <code>                     either form back to master_prk (JSON), or "error <code>: ..."
//   fkcli recovery-entry < text                      how the app's recovery code window reads typed text (JSON)
//   fkcli recovery-trial <code> <file>               "opens" if the code opens the file (reads its head only)
//   fkcli recovery-file-make <main> <backup> <out>   a recovery file: <main>'s code, encrypted for <backup> (PRF hex)
//   fkcli recovery-file-read <prfhex> <file>         decrypt as the app does: a recovery file's code (JSON), or the file
//   fkcli bech32-raw <hrp> <payloadhex> m|1 [extra-words] [last-word]   a Bech32(m) string, for broken test codes
//   fkcli security-key info                          the USB security key plugged in: what it can do (JSON, no touch)
//   fkcli security-key codes [seconds]               sign in on the key with FileKey's PRF input, the way the app does:
//                                                    each filekey.app passkey on it and its passkey code (JSON). Keeps
//                                                    asking (the key blinks) until touched, or for <seconds> (60)
//   fkcli security-key create <name>                 save a new filekey.app passkey on the key (JSON)
//
// Environment: FK_SCRATCH_LEDGER=<dir> records scratch folders the way the app does; FK_FORCE_TEMP_SCRATCH=1
// stages on the boot volume (to exercise the cross-volume path); FK_NO_CLONE=1 stages in a named scratch file even on
// a disk that clones (the path other disks take); FK_SLOW_MS=<n> pauses after every chunk;
// FK_PROGRESS=1 prints each progress report to stderr as "progress <stage> <done> <total>"; FK_CANCEL_AFTER=<stage>:<n>
// presses "Lock Now" once a report of that stage (working, zipping, unpacking, copying) says n bytes or more are done.
// FK_FAIL_QUARANTINE=items|copy|all makes setting the quarantine flag fail (on an unlocked folder's items, on the copy
// to another disk, or on anything);
// FK_FAIL_WRITE=<errno>:<n> makes writing an unlocked folder's files fail with that errno once n bytes are in.
// FK_SLOW_LIST_MS=<n> pauses at each name while a folder being locked is listed (a slow disk).
// For unlock: a locked folder comes back as a folder ("folder": true, no sha256), or as its zip with "zip_reason"
// (and "zip_detail", the check that refused it); FK_KEEP_ZIPPED=1 gives the zip as before, and
// FK_MAX_ZIP_ENTRIES=<n> lowers the most entries a folder's zip may have.
// For lock and unlock: FK_CANCEL_AT=publish|copy|unpack presses "Lock Now" at that point (just before the finished
// file or folder is renamed into place, after the first chunk of a cross-volume copy, or after the first file
// an unlock unpacks); FK_HOLD_AT=<point> with FK_HOLD_DIR=<dir> waits there instead (or at published, just after
// the rename, or at destination, just before the folder it writes into is opened), saying so with a file ready-<pid>
// in <dir>, until a file named go is there (at most two minutes);
// FK_PROBE=1 prints a line to stderr at each of the first three: "probe <point> quarantine=yes|no
// new-visible=<n>", where n counts files that appeared in the destination folder since the command started
// (hidden ones aside).
// FK_PLACEHOLDER=write|replace plays another program on a disk without an exclusive rename (exFAT): right after
// FileKey's first placeholder takes the name, it writes "other" into it (into other.txt in it, for a folder), or
// puts its own file or folder with that in it there instead; write-all writes into every placeholder.
// FK_KEEPS_FOLDERS=1 plays a server that won't put a folder in an empty one's place, on such a disk.
// FK_REFUSE_MODES=1 plays a disk that refuses to change permissions, as a server that keeps to rules of its own may.
import CryptoKit
import Foundation

func fail(_ msg: String) -> Never {
    FileHandle.standardError.write(Data((msg + "\n").utf8))
    exit(1)
}

let args = Array(CommandLine.arguments.dropFirst())
guard let cmd = args.first else { fail("usage: see the header of Sources/CLI/main.swift") }
let ns = try! Namespace(FK.defaultRpId)
let env = ProcessInfo.processInfo.environment
if let ledger = env["FK_SCRATCH_LEDGER"] { FileOps.scratchLedger = URL(fileURLWithPath: ledger) }
if env["FK_FORCE_TEMP_SCRATCH"] == "1" { FileOps.forceTempScratch = true }
if env["FK_NO_CLONE"] == "1" { FileOps.testNoClone = true }
if env["FK_KEEPS_FOLDERS"] == "1" { FileOps.testKeepsFolders = true }
if env["FK_REFUSE_MODES"] == "1" { FileOps.testRefuseModes = true }
if env["FK_KEEP_ZIPPED"] == "1" { FileOps.keepBundlesZipped = true }
if let n = Int(env["FK_MAX_ZIP_ENTRIES"] ?? "") { FileOps.maxZipEntries = n }
if let what = env["FK_FAIL_QUARANTINE"] { FileOps.testFailQuarantine = what }
if let spec = env["FK_FAIL_WRITE"]?.split(separator: ":"), spec.count == 2, let e = Int32(spec[0]), let n = UInt64(spec[1]) {
    FileOps.testFailWrite = (e, n)
}
if let ms = UInt32(env["FK_SLOW_LIST_MS"] ?? "") { FileOps.testSlowListMs = ms }
let lockNow = CancelFlag()
let slowMs = UInt32(env["FK_SLOW_MS"] ?? "") ?? 0
let printsProgress = env["FK_PROGRESS"] == "1"
let cancelAfter: (stage: String, done: UInt64)? = env["FK_CANCEL_AFTER"].flatMap { spec in
    let parts = spec.split(separator: ":")
    guard parts.count == 2, let n = UInt64(parts[1]) else { return nil }
    return (String(parts[0]), n)
}
let slow: ((FileOps.Progress) throws -> Void)? = slowMs == 0 && !printsProgress && cancelAfter == nil ? nil : { p in
    if printsProgress { FileHandle.standardError.write(Data("progress \(p.stage) \(p.done) \(p.total)\n".utf8)) }
    if let c = cancelAfter, "\(p.stage)" == c.stage, p.done >= c.done { lockNow.cancel() }
    if slowMs > 0 { usleep(slowMs * 1000) }
}

nonisolated(unsafe) var placeholderPlayed = false
var watched: (dir: URL, names: Set<String>)?
func visibleNames(_ dir: URL) -> Set<String> {
    Set(((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []).filter { !$0.hasPrefix(".") })
}
/// Start watching the folder a lock or unlock of `item` writes into.
func watch(_ item: URL) {
    let dir = item.deletingLastPathComponent()
    watched = (dir, visibleNames(dir))
}
if env["FK_CANCEL_AT"] != nil || env["FK_PROBE"] == "1" || env["FK_PLACEHOLDER"] != nil || env["FK_HOLD_AT"] != nil {
    FileOps.testCheckpoint = { point, file, fd in
        if point == env["FK_HOLD_AT"], let dir = env["FK_HOLD_DIR"] {
            let go = URL(fileURLWithPath: dir).appendingPathComponent("go")
            FileManager.default.createFile(atPath: URL(fileURLWithPath: dir).appendingPathComponent("ready-\(getpid())").path, contents: nil)
            for _ in 0..<12_000 {
                if FileManager.default.fileExists(atPath: go.path) { break }
                usleep(10_000)
            }
        }
        if point == "placeholder" {
            if point == env["FK_CANCEL_AT"] { lockNow.cancel() }
            var isFolder: ObjCBool = false
            guard let what = env["FK_PLACEHOLDER"], !placeholderPlayed || what == "write-all",
                  FileManager.default.fileExists(atPath: file.path, isDirectory: &isFolder) else { return }
            placeholderPlayed = true
            if what == "replace" {
                try? FileManager.default.removeItem(at: file)
                if isFolder.boolValue { try? FileManager.default.createDirectory(at: file, withIntermediateDirectories: false) }
            }
            let target = isFolder.boolValue ? file.appendingPathComponent("other.txt") : file
            try? Data("other".utf8).write(to: target)
            return
        }
        if env["FK_PROBE"] == "1", ["publish", "copy", "unpack"].contains(point) {
            // On a disk that clones, a finished file has no name yet: its descriptor is what's checked.
            let quarantined = fd.map { fgetxattr($0, "com.apple.quarantine", nil, 0, 0, 0) > 0 }
                ?? (getxattr(file.path, "com.apple.quarantine", nil, 0, 0, 0) > 0)
            let new = watched.map { visibleNames($0.dir).subtracting($0.names).count } ?? -1
            FileHandle.standardError.write(Data("probe \(point) quarantine=\(quarantined ? "yes" : "no") new-visible=\(new)\n".utf8))
        }
        if point == env["FK_CANCEL_AT"] { lockNow.cancel() }
    }
}

func identity(_ hex: String) -> Identity {
    guard let prf = Data(hex: hex) else { fail("bad prf hex") }
    do { return try Identity.fromPrf(prf, namespace: ns) } catch { fail("identity: \(error)") }
}

func json(_ obj: [String: Any]) -> String {
    String(data: try! JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys]), encoding: .utf8)!
}

func fileSHA256(_ url: URL) throws -> String {
    let src = try FileSource(url: url)
    var h = SHA256()
    var off: UInt64 = 0
    while off < src.size {
        let d = try src.read(at: off, count: 1 << 20)
        // Cut short while being read (another program truncated it): an error, not an endless loop.
        guard !d.isEmpty else { throw FileKeyError("truncated", "\(url.lastPathComponent) got shorter while it was being hashed") }
        h.update(data: d)
        off += UInt64(d.count)
    }
    return Data(h.finalize()).hex
}

do {
    switch cmd {
    case "vectors":
        guard args.count == 2 else { fail("usage: fkcli vectors <vectors.json>") }
        try runVectors(URL(fileURLWithPath: args[1]))

    case "selftest":
        try runSelfTest()

    case "fingerprint":
        let id = identity(args[1])
        let fp = id.fingerprint
        print(json(["hex": fp.hex, "display": fp.display, "words": fp.words, "static_pk": id.staticPk.hex]))

    case "lock":
        guard args.count == 3 else { fail("usage: fkcli lock <prfhex> <path>") }
        let url = URL(fileURLWithPath: args[2])
        watch(url)
        print(try FileOps.lock(url, identity: identity(args[1]), cancel: lockNow, progress: slow).path)

    case "lock-fixed":
        guard args.count == 8, let salt = Data(hex: args[4]), let created = UInt64(args[5]) else { fail("usage: see header") }
        let id = identity(args[1])
        let src = try FileSource(url: URL(fileURLWithPath: args[2]))
        var out = Data()
        try selfEncrypt(identity: id, source: src, metadata: Metadata(filename: args[6], mimeType: args[7], createdAtUnixMs: created),
                        saltForTest: salt, write: { out.append($0) })
        try out.write(to: URL(fileURLWithPath: args[3]))

    case "lock-cancel":
        guard args.count == 4, let ms = Int(args[3]) else { fail("usage: fkcli lock-cancel <prfhex> <path> <ms>") }
        let flag = CancelFlag()
        DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(ms)) { flag.cancel() }
        print(try FileOps.lock(URL(fileURLWithPath: args[2]), identity: identity(args[1]), cancel: flag, progress: slow).path)

    case "lock-mutating":
        guard args.count == 3 else { fail("usage: fkcli lock-mutating <prfhex> <path>") }
        let url = URL(fileURLWithPath: args[2])
        let isFolder = (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true
        // A folder: keep appending to a file inside it while it is zipped. A file: append to it after the
        // first chunk is encrypted.
        let target = isFolder ? url.appendingPathComponent("growing.log") : url
        let stop = CancelFlag()
        func append() {
            if let h = try? FileHandle(forWritingTo: target) {
                _ = try? h.seekToEnd()
                try? h.write(contentsOf: Data("more\n".utf8))
                try? h.close()
            }
        }
        if isFolder {
            FileManager.default.createFile(atPath: target.path, contents: Data())
            Thread.detachNewThread {
                while !stop.isCancelled {
                    append()
                    usleep(2000)
                }
            }
        }
        var appended = false
        defer { stop.cancel() }
        print(try FileOps.lock(url, identity: identity(args[1]), progress: { _ in
            if !isFolder && !appended {
                appended = true
                append()
            }
        }).path)

    case "unlock":
        guard args.count == 3 else { fail("usage: fkcli unlock <prfhex> <file>") }
        let id = identity(args[1])
        let url = URL(fileURLWithPath: args[2])
        watch(url)
        let r = try FileOps.unlock(url, namespaces: [ns], resolveIdentity: { _ in id }, cancel: lockNow, progress: slow)
        print(json([
            "output": r.output.path, "name": r.file.metadata.filename, "mime": r.file.metadata.mimeType,
            "size": r.file.metadata.originalSize, "suite": Int(r.file.suite), "self": r.file.selfEncrypted,
            "sender": identityFingerprint(r.file.senderPk).hex,
            "extras": r.file.metadata.extras.map { [$0.key, $0.value.hex] },
            "quarantined": r.quarantined, "sha256": r.isFolder ? "" : (try? fileSHA256(r.output)) ?? "", // "" once moved away
            "folder": r.isFolder, "zip_reason": r.zipReason?.code ?? "", "zip_detail": r.zipReason?.detail ?? "",
        ]))

    case "make-badmeta":
        guard args.count == 3 else { fail("usage: fkcli make-badmeta <prfhex> <dir>") }
        try makeBadMetadata(identity(args[1]), into: URL(fileURLWithPath: args[2]))

    case "sweep":
        print(FileOps.sweepAbandonedScratch().summary)

    case "scratch-leave":
        guard args.count == 2 else { fail("usage: fkcli scratch-leave <dir>") }
        let d = try FileOps.privateDirectory(in: URL(fileURLWithPath: args[1]), hidden: true)
        try Data("plain".utf8).write(to: d.appendingPathComponent("pending"))
        print(d.path)
        exit(0)

    case "classify":
        let url = URL(fileURLWithPath: args[1])
        print("\(classify(firstBytes: try FileOps.readHead(url), filename: url.lastPathComponent))")

    case "recovery-of":
        guard args.count == 2 else { fail("usage: fkcli recovery-of <prfhex>") }
        let id = identity(args[1])
        print(json(["bip39": try id.recoveryWords, "bech32m": try id.recoveryBech32m, "display": id.fingerprint.display]))

    case "recovery-encode":
        guard args.count == 2, var m = Data(hex: args[1]) else { fail("usage: fkcli recovery-encode <masterhex>") }
        defer { wipe(&m) }
        print(json(["bip39": try RecoveryCode.bip39(m), "bech32m": try RecoveryCode.bech32m(m, namespace: ns)]))

    case "recovery-decode":
        guard args.count == 2 else { fail("usage: fkcli recovery-decode <code>") }
        var r = try RecoveryCode.decode(args[1], namespaces: [ns])
        defer { wipe(&r.masterPrk) }
        let display = try Identity.fromMasterPrk(r.masterPrk, namespace: r.namespace ?? ns).fingerprint.display
        print(json(["master_prk": r.masterPrk.hex, "namespace": r.namespace?.rpId ?? NSNull(), "display": display]))

    case "recovery-entry":
        // How the app's recovery code window reads what's typed or pasted in: the state, and for a whole code
        // the passkey code it belongs to. Reads stdin, so line breaks and odd characters arrive as typed.
        let text = String(decoding: FileHandle.standardInput.readDataToEndOfFile(), as: UTF8.self)
        var e = RecoveryCode.entry(text, namespaces: [ns])
        defer { if e.masterPrk != nil { wipe(&e.masterPrk!) } }
        let display = try e.masterPrk.map { try Identity.fromMasterPrk($0, namespace: e.namespace ?? ns).fingerprint.display }
        print(json(["state": e.state.tag, "display": display ?? NSNull()]))

    case "recovery-trial":
        // Whether a recovery code opens a file, the read-only check the app's window makes before Unlock.
        guard args.count == 3 else { fail("usage: fkcli recovery-trial <code> <file>") }
        var r = try RecoveryCode.decode(args[1], namespaces: [ns])
        defer { wipe(&r.masterPrk) }
        try FileOps.trialOpen(URL(fileURLWithPath: args[2]), namespaces: [ns], identity: try Identity.fromMasterPrk(r.masterPrk, namespace: r.namespace ?? ns))
        print("opens")

    case "recovery-file-make":
        // A recovery file as the app's Set Up a Backup Key… writes it: <main>'s code, encrypted for <backup>.
        guard args.count == 4 else { fail("usage: fkcli recovery-file-make <main-prfhex> <backup-prfhex> <out>") }
        try FileOps.recoveryFileBytes(main: identity(args[1]), backup: identity(args[2])).write(to: URL(fileURLWithPath: args[3]))
        print(args[3])

    case "recovery-file-read":
        // Decrypt as the app does: a recovery file gives the code it holds (nothing written); anything else is
        // decrypted next to itself, as unlock does.
        guard args.count == 3 else { fail("usage: fkcli recovery-file-read <prfhex> <file>") }
        let id = identity(args[1])
        switch try FileOps.decrypt(URL(fileURLWithPath: args[2]), namespaces: [ns], resolveIdentity: { _ in id }) {
        case .recoveryFile(let c):
            print(json(["recovery": true, "display": c.identity.fingerprint.display, "fingerprint": c.identity.fingerprint.hex,
                        "words_sha256": sha256(Data(c.words.utf8)).hex]))
        case .file(let r):
            print(json(["recovery": false, "output": r.output.path, "suite": Int(r.file.suite), "self": r.file.selfEncrypted,
                        "sha256": (try? fileSHA256(r.output)) ?? ""]))
        }

    case "bech32-raw":
        // Any prefix, payload and checksum constant, for the broken codes interop.sh feeds both cores. `words`
        // appends extra zero words to the payload's own (to test padding), `last` sets the last word's value.
        guard args.count >= 4, let payload = Data(hex: args[2]) else {
            fail("usage: fkcli bech32-raw <hrp> <payloadhex> m|1 [extra-words] [last-word]")
        }
        var words = RecoveryCode.toWords(payload)
        if args.count > 4, let extra = Int(args[4]) { words += [UInt8](repeating: 0, count: extra) }
        if args.count > 5, let last = UInt8(args[5]), !words.isEmpty { words[words.count - 1] = last }
        print(RecoveryCode.bech32Encode(hrp: args[1], words: words, constant: args[3] == "1" ? 1 : RecoveryCode.bech32mConstant))

    case "security-key":
        securityKeyCommand(Array(args.dropFirst()))

    default:
        fail("unknown command \(cmd)")
    }
} catch let e as FileKeyError {
    fail("error \(e.code): \(e.message)")
} catch {
    fail("error \(error)")
}

// MARK: vectors.json

func runVectors(_ path: URL) throws {
    var failures = 0
    func check(_ ok: Bool, _ what: String) {
        print((ok ? "PASS  " : "FAIL  ") + what)
        if !ok { failures += 1 }
    }
    let vec = try JSONSerialization.jsonObject(with: Data(contentsOf: path)) as! [String: Any]
    let ids = vec["identity"] as! [String: Any]
    var byShareKey: [String: Identity] = [:]
    for role in ["sender", "recipient"] {
        guard let v = ids[role] as? [String: Any] else { check(false, "vectors have no \(role) identity"); continue }
        let id = identity(v["prf_secret"] as! String)
        byShareKey[v["share_key"] as! String] = id
        if let m = v["master_prk"] as? String { check(id.masterPrkBytes.hex == m, "\(role): master_prk") }
        check(id.staticPk.hex == v["static_pk"] as! String, "\(role): static_pk")
        if let w = v["fingerprint"] as? String { check(id.fingerprint.words == w, "\(role): 6-word fingerprint (\(w))") }
        if let h = v["fingerprint_hex"] as? String { check(id.fingerprint.hex == h, "\(role): fingerprint hex \(h)") }
        if let words = v["recovery_bip39"] as? String {
            check((try? id.recoveryWords) == words, "\(role): recovery code, 24 words")
            check((try? RecoveryCode.fromBip39(words))?.hex == id.masterPrkBytes.hex, "\(role): the 24 words read back to master_prk")
        }
        if let code = v["recovery_bech32m"] as? String {
            check((try? id.recoveryBech32m) == code, "\(role): recovery code, fkeyrec1… form")
            let back = try? RecoveryCode.fromBech32m(code, namespaces: [ns])
            check(back?.masterPrk.hex == id.masterPrkBytes.hex && back?.namespace == ns, "\(role): the fkeyrec1… form reads back to master_prk and filekey.app")
        }
    }
    for f in vec["files"] as! [[String: Any]] {
        let name = f["name"] as! String
        guard let hex = f["file_hex"] as? String, let bytes = Data(hex: hex) else {
            print("SKIP  \(name) (vector stores no bytes over 1 KiB; interop.sh covers big files)")
            continue
        }
        guard let id = byShareKey[f["recipient_share_key"] as! String] else { check(false, "\(name): unknown recipient"); continue }
        do {
            let src = DataSource(bytes)
            let opened = try openHead(source: src, namespaces: [ns], resolveIdentity: { _ in id })
            var pt = Data()
            try readPayload(source: src, opened: opened, write: { pt.append($0) })
            let okSize = pt.count == f["plaintext_size"] as! Int
            let okHash = sha256(pt).hex.hasPrefix(f["plaintext_sha256_prefix"] as! String)
            check(okSize && okHash, "\(name): opens (suite 0x0\(opened.suite), \(pt.count) bytes)")
        } catch {
            check(false, "\(name): \(error)")
        }
    }
    print(failures == 0 ? "vectors: ALL PASS" : "vectors: \(failures) FAILURE(S)")
    if failures > 0 { exit(1) }
}

// MARK: Bad metadata

/// Files whose metadata decrypts and authenticates but breaks one SPEC 5.4.1 rule (or disagrees with the
/// payload). The interop suite checks that Swift and TS refuse each with the same code.
func makeBadMetadata(_ id: Identity, into dir: URL) throws {
    let payload = Data("hello".utf8)
    // A length or count given outright is written in place of the real one: past its limit, with nothing after it,
    // both cores refuse it at that field.
    func meta(version: UInt8 = 1, name: Data = Data("a.txt".utf8), mime: Data = Data("text/plain".utf8),
              size: UInt64 = 5, created: UInt64 = 1_700_000_000_000, extras: [(Data, Data)] = [], trailing: Data = Data(),
              nameLength: UInt64? = nil, mimeLength: UInt64? = nil, extrasCount: UInt64? = nil, valueLength: UInt64? = nil) -> Data {
        var m = Data([version])
        m.append(be(nameLength ?? UInt64(name.count), 4))
        m.append(name)
        m.append(be(mimeLength ?? UInt64(mime.count), 4))
        m.append(mime)
        m.append(be(size, 8))
        m.append(be(created, 8))
        m.append(be(extrasCount ?? UInt64(extras.count), 2))
        for (k, v) in extras {
            m.append(be(UInt64(k.count), 2))
            m.append(k)
            m.append(be(valueLength ?? UInt64(v.count), 4))
            m.append(v)
        }
        m.append(trailing)
        return m
    }
    let cases: [(String, Data)] = [
        ("version", meta(version: 2)),
        ("separator", meta(name: Data("a/b.txt".utf8))),
        ("backslash", meta(name: Data("a\\b.txt".utf8))),
        ("control", meta(name: Data("a\u{1}b.txt".utf8))),
        ("space", meta(name: Data(" a.txt".utf8))),
        ("dotdot", meta(name: Data("..".utf8))),
        ("name-utf8", meta(name: Data([0x61, 0xff, 0x62]))),
        ("mime-utf8", meta(mime: Data([0xc3, 0x28]))),
        ("dup-extras", meta(extras: [(Data("x-dup".utf8), Data([1])), (Data("x-dup".utf8), Data([2]))])),
        ("empty-extras-key", meta(extras: [(Data(), Data([1]))])),
        ("trailing", meta(trailing: Data([0]))),
        ("size-too-large", meta(size: 1 << 53)),
        ("created-too-large", meta(created: 1 << 53)),
        ("overrun", meta(size: 3)),
        ("short", meta(size: 9)),
        ("name-length", meta(name: Data(), nameLength: 65_536)),
        ("mime-length", meta(mime: Data(), mimeLength: 257)),
        ("extras-count", meta(extrasCount: 257)),
        ("extras-value-length", meta(extras: [(Data("x".utf8), Data())], valueLength: 65_537)),
        ("extras-key-utf8", meta(extras: [(Data([0xff]), Data([1]))])),
    ]
    for (label, m) in cases {
        var out = Data()
        try selfEncrypt(identity: id, source: DataSource(payload), metadataPlaintext: m, write: { out.append($0) })
        try out.write(to: dir.appendingPathComponent("bad-\(label).filekey"))
    }
    print(cases.map(\.0).joined(separator: " "))
}

// MARK: Self test

/// Checks for the pieces with no TypeScript twin to compare against: constant-time helpers, name fitting,
/// scratch-path validation, reads that stay inside the size seen at open, change detection, pipes, the
/// scratch ledger and its sweep, private temp folders, and the namespace guards.
func runSelfTest() throws {
    alarm(60) // a regression that blocks (say, on a pipe) fails loudly instead of hanging the suite
    var failures = 0
    func check(_ ok: Bool, _ what: String) {
        print((ok ? "PASS  " : "FAIL  ") + what)
        if !ok { failures += 1 }
    }
    func code(_ body: () throws -> Void) -> String? {
        do {
            try body()
            return nil
        } catch let e as FileKeyError {
            return e.code
        } catch {
            return "\(error)"
        }
    }

    // Constant-time helpers against plain comparisons.
    var agree = true
    let fixed: [([UInt8], [UInt8])] = [([0], [0]), ([0], [255]), ([255], [0]), ([1, 255], [2, 0]), ([2, 0], [1, 255]),
                                         ([7, 7, 7], [7, 7, 8]), ([7, 7, 8], [7, 7, 7]), ([0, 0, 0, 0], [0, 0, 0, 0])]
    var pairs = fixed.map { (Data($0.0), Data($0.1)) }
    for _ in 0..<50_000 {
        let n = Int.random(in: 1...6)
        let a = Data((0..<n).map { _ in UInt8.random(in: 0...255) })
        var b = a
        for _ in 0..<Int.random(in: 0...2) { b[Int.random(in: 0..<n)] = UInt8.random(in: 0...255) }
        pairs.append((a, b))
    }
    for (a, b) in pairs {
        if constantTimeLess(a, b) != a.lexicographicallyPrecedes(b) { agree = false }
        if constantTimeIsZero(a) != a.allSatisfy({ $0 == 0 }) { agree = false }
    }
    check(agree, "constant-time less-than and is-zero agree with plain comparisons (\(pairs.count) pairs)")
    var secret = Data(repeating: 0xab, count: 64)
    wipe(&secret)
    check(secret.count == 64 && constantTimeIsZero(secret), "wipe() zeroes a buffer in place")

    // Names.
    let longPdf = FileOps.outputName(String(repeating: "a", count: 300) + ".pdf")
    check(longPdf.hasSuffix(".pdf") && longPdf.utf8.count <= 230, "a 304-byte name keeps .pdf when shortened (\(longPdf.utf8.count) bytes)")
    let emoji = FileOps.outputName(String(repeating: "📄", count: 80) + ".txt")
    check(emoji.hasSuffix(".txt") && emoji.utf8.count <= 230 && emoji.dropLast(4).allSatisfy { $0 == "📄" },
          "multi-byte names are shortened on character boundaries")
    var fits = true
    for n in [1, 2, 10, 999] {
        for base in [String(repeating: "b", count: 255), String(repeating: "c", count: 250) + ".jpeg", String(repeating: "é", count: 127) + ".x"] {
            let ln = FileOps.lockedName(base, n)
            if ln.utf8.count > 255 || !ln.hasSuffix(".filekey") { fits = false }
            if n > 1 && !ln.contains(" (\(n))") { fits = false }
        }
    }
    check(fits, "locked names always fit in 255 bytes and keep the copy number")
    check(FileOps.lockedName(String(repeating: "c", count: 250) + ".jpeg", 2).hasSuffix(" (2).jpeg.filekey"), "a shortened locked name keeps its extension")
    check(FileOps.lockedName("a.pdf", 1) == "a.pdf.filekey" && FileOps.lockedName("a.pdf", 3) == "a (3).pdf.filekey", "short names are untouched")
    check(FileOps.displayName("invoice\u{202E}fdp.exe") == "invoicefdp.exe" && FileOps.displayName("a\u{2066}b\nc") == "abc",
          "names shown in the window drop bidi and control characters")
    check(FileOps.lockedName("photo\u{202E}gnp.exe", 1) == "photognp.exe.filekey" && FileOps.lockedName("\u{202E}", 1) == "file.filekey",
          "locked files' names drop bidi controls (the name stored inside keeps them)")
    check(FileOps.outputName("a\u{200F}b\u{061C}c\u{200E}.txt") == "abc.txt", "unlocked files' names drop bidi marks too, like the window")

    // Scratch paths the launch sweep may remove.
    let uuid = UUID().uuidString
    let accepted = [
        "/private/var/folders/xy/abc/T/TemporaryItems/NSIRD_fkcli_AbC123",
        "/Users/someone/Desktop/.filekey-scratch-\(uuid)",
        "/private/var/folders/xy/abc/T/filekey-scratch-\(uuid)",
    ]
    let refused = [
        "relative/.filekey-scratch-\(uuid)",
        "/Users/someone/.filekey-scratch-not-a-uuid",
        "/Users/someone/../.filekey-scratch-\(uuid)",
        "/tmp/NSIRD_fkcli_x",
        "/var/T/TemporaryItems/NSIRD_OtherApp_x",
        "/Users/someone/Desktop",
        "/",
    ]
    check(accepted.allSatisfy(FileOps.isScratchPath) && !refused.contains(where: FileOps.isScratchPath),
          "the sweep only touches paths named the way FileKey names its scratch folders")

    // Reads stay inside the size seen at open; changes are caught; pipes are refused without blocking.
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("fk-selftest-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: dir) }
    let grow = dir.appendingPathComponent("grow.bin")
    try Data(repeating: 7, count: 100).write(to: grow)
    let src = try FileSource(url: grow)
    let h = try FileHandle(forWritingTo: grow)
    _ = try h.seekToEnd()
    try h.write(contentsOf: Data(repeating: 9, count: 50))
    try h.close()
    let tail = try src.read(at: 90, count: 100)
    let atEnd = try src.read(at: 100, count: 10)
    let pastEnd = try src.read(at: 500, count: 10)
    check(src.size == 100 && tail.count == 10 && atEnd.isEmpty && pastEnd.isEmpty,
          "reads stop at the size seen when the file was opened (no crash past the end)")
    check(code { try src.checkUnchanged("grow.bin") } == "source_changed", "a file that grew while open is caught (source_changed)")
    let still = try FileSource(url: grow)
    check(code { try still.checkUnchanged("grow.bin") } == nil, "an unchanged file passes")
    let saved = dir.appendingPathComponent("saved.txt")
    try Data("version 1".utf8).write(to: saved)
    let held = try FileSource(url: saved)
    try Data("version 2".utf8).write(to: saved, options: .atomic) // a new file renamed onto the name, as editors save
    check(code { try held.checkUnchanged("saved.txt") } == "source_changed", "a file saved over by an editor while it's read is caught")
    let inPlace = dir.appendingPathComponent("inplace.bin")
    try Data(repeating: 1, count: 4096).write(to: inPlace)
    var first = stat()
    stat(inPlace.path, &first)
    let reading = try FileSource(url: inPlace)
    usleep(20_000)
    let w = try FileHandle(forWritingTo: inPlace)
    try w.write(contentsOf: Data(repeating: 2, count: 4096))
    try w.close()
    let times = [first.st_atimespec, first.st_mtimespec]
    let restored = utimensat(AT_FDCWD, inPlace.path, times, 0) == 0
    var later = stat()
    stat(inPlace.path, &later)
    check(restored && later.st_size == first.st_size && later.st_mtimespec.tv_sec == first.st_mtimespec.tv_sec
          && later.st_mtimespec.tv_nsec == first.st_mtimespec.tv_nsec && code { try reading.checkUnchanged("inplace.bin") } == "source_changed",
          "a same-size change with its modification time put back is caught (the status-change time moves anyway)")

    let fifo = dir.appendingPathComponent("pipe.filekey")
    check(mkfifo(fifo.path, 0o600) == 0, "made a named pipe")
    let t0 = Date()
    check(code { _ = try FileSource(url: fifo) } == "not_a_file", "a named pipe is refused when opened")
    check(code { try FileOps.preflightLock(fifo) } == "not_a_file" && code { try FileOps.preflightUnlock(fifo, namespaces: [ns]) } == "not_a_file",
          "a named pipe is refused before any passkey prompt")
    check(Date().timeIntervalSince(t0) < 2, "...without waiting for a writer")

    // A package is refused; a FileKey file is refused for locking before any prompt.
    let pkg = dir.appendingPathComponent("Thing.app/Contents")
    try FileManager.default.createDirectory(at: pkg, withIntermediateDirectories: true)
    check(code { try FileOps.preflightLock(dir.appendingPathComponent("Thing.app")) } == "package", "packages (apps, libraries) are refused")

    // Also before any prompt: a folder FileKey can go into but not list, a folder holding something a zip can't
    // hold, and a link to a folder, which is checked as the folder it leads to (here, one with a package in it).
    let pre = dir.appendingPathComponent("preflight")
    let shut = pre.appendingPathComponent("Shut"), holder = pre.appendingPathComponent("Holder")
    let target = pre.appendingPathComponent("Target"), link = pre.appendingPathComponent("Link")
    for folder in [shut, holder, target.appendingPathComponent("Inner.app/Contents")] {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
    chmod(shut.path, 0o311)
    let shutCode = code { try FileOps.preflightLock(shut) }
    chmod(shut.path, 0o755)
    check(shutCode == "open_failed", "a folder FileKey can go into but not list is refused before any passkey prompt")
    check(mkfifo(holder.appendingPathComponent("p").path, 0o600) == 0 && code { try FileOps.preflightLock(holder) } == "not_a_file",
          "...and so is a folder holding a named pipe")
    check(code { try FileOps.preflightLock(link) } == "package", "...and a link to a folder with a package inside")
    try FileManager.default.createDirectory(at: pre.appendingPathComponent("Hid/._stash/Tool.app/Contents"), withIntermediateDirectories: true)
    check(code { try FileOps.preflightLock(pre.appendingPathComponent("Hid")) } == "package",
          "...and a folder with a package in a folder whose name starts with ._ (Foundation doesn't look in there)")

    // The ledger: whose entry is still in use, and which folder an entry means.
    let me = FileOps.processStart(getpid()) ?? 0
    check(me > 0 && FileOps.LedgerEntry("\(getpid()) \(me) 1 2\n/x")?.ownerIsRunning == true
          && FileOps.LedgerEntry("\(getpid()) \(me + 1) 1 2\n/x")?.ownerIsRunning == false,
          "a ledger entry is in use only while its pid runs with the same start time (a reused pid doesn't count)")
    let finished = Process()
    finished.executableURL = URL(fileURLWithPath: "/usr/bin/true")
    try finished.run()
    finished.waitUntilExit()
    let deadPid = finished.processIdentifier
    check(FileOps.LedgerEntry("\(deadPid) 5 1 2\n/x")?.ownerIsRunning == false && FileOps.LedgerEntry("12\n/x") == nil,
          "...a finished process's entries are abandoned, and entries in another format are refused")
    let ledgerDir = dir.appendingPathComponent("ledger")
    try FileManager.default.createDirectory(at: ledgerDir, withIntermediateDirectories: false)
    let savedLedger = FileOps.scratchLedger
    FileOps.scratchLedger = ledgerDir
    defer { FileOps.scratchLedger = savedLedger }
    let victim = dir.appendingPathComponent(".filekey-scratch-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: victim, withIntermediateDirectories: false)
    var vst = stat()
    lstat(victim.path, &vst)
    let entryFile = ledgerDir.appendingPathComponent(String(repeating: "e", count: 32)) // a name as FileKey gives one
    func plant(inode: UInt64) throws {
        try Data("\(deadPid) 5 \(UInt32(bitPattern: vst.st_dev)) \(inode)\n\(victim.path)".utf8).write(to: entryFile)
    }
    try plant(inode: vst.st_ino + 1)
    let other = FileOps.sweepAbandonedScratch()
    let spared = FileManager.default.fileExists(atPath: victim.path)
    try plant(inode: vst.st_ino)
    let same = FileOps.sweepAbandonedScratch()
    check(other.refused == 1 && other.removed == 0 && spared && same.removed == 1 && !FileManager.default.fileExists(atPath: victim.path),
          "the sweep removes only the very folder that was recorded (same inode), not another one made at that path since")

    // Entries name the folder's disk (its volume), which stays the same when the disk comes back as another device. A
    // folder whose disk isn't there, or has another disk in its place, keeps its entry; one whose disk is there and
    // that isn't is gone, however much of its path went with it.
    let noDisk = "uuid 00000000-0000-0000-0000-000000000000"
    func plantEntry(_ path: String, device: UInt32, inode: UInt64, volume: String?) throws {
        try Data("\(deadPid) 5 \(device) \(inode) \(volume.map { Data($0.utf8).hex } ?? "-")\n\(path)".utf8).write(to: entryFile)
    }
    func entryLeft() -> Bool { FileManager.default.fileExists(atPath: entryFile.path) }
    check(FileOps.LedgerEntry("1 2 3 4 \(Data("uuid X".utf8).hex)\n/x")?.volume == "uuid X" && FileOps.LedgerEntry("1 2 3 4 -\n/x")?.volume == nil
          && FileOps.LedgerEntry("1 2 3 4\n/x")?.volume == nil && FileOps.LedgerEntry("1 2 3 4 zz\n/x") == nil,
          "ledger entries name the folder's disk, or don't (\"-\", or entries from before), and a broken one is refused")
    let back = dir.appendingPathComponent(".filekey-scratch-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: back, withIntermediateDirectories: false)
    try Data("plain".utf8).write(to: back.appendingPathComponent("pending"))
    var bst = stat()
    lstat(back.path, &bst)
    let here = FileOps.volumeIdentity(back.path)
    try plantEntry(back.path, device: UInt32(bitPattern: bst.st_dev) &+ 1, inode: bst.st_ino, volume: noDisk)
    let elsewhere = FileOps.sweepAbandonedScratch()
    let untouched = entryLeft() && FileManager.default.fileExists(atPath: back.appendingPathComponent("pending").path)
    try plantEntry(back.path, device: UInt32(bitPattern: bst.st_dev) &+ 1, inode: bst.st_ino, volume: here)
    let returned = FileOps.sweepAbandonedScratch()
    check(here?.hasPrefix("uuid ") == true && elsewhere.kept == 1 && elsewhere.removed == 0 && untouched
          && returned.removed == 1 && !FileManager.default.fileExists(atPath: back.path) && !entryLeft(),
          "the sweep keeps an entry whose folder's disk isn't the one there now, folder untouched, and removes the folder once its disk is back, as another device")
    try plantEntry(dir.appendingPathComponent("went/with/it/.filekey-scratch-\(UUID().uuidString)").path,
                   device: UInt32(bitPattern: bst.st_dev), inode: 5, volume: here)
    let gone = FileOps.sweepAbandonedScratch()
    let goneDropped = !entryLeft()
    try plantEntry("/Volumes/no-such-disk-\(UUID().uuidString)/.filekey-scratch-\(UUID().uuidString)", device: 1, inode: 5, volume: noDisk)
    let away = FileOps.sweepAbandonedScratch()
    let awayKept = entryLeft()
    try? FileManager.default.removeItem(at: entryFile)
    check(gone.gone == 1 && goneDropped && away.kept == 1 && awayKept,
          "...an entry whose folder's disk is there and the folder isn't (nor some of its path) is dropped, and one whose disk isn't connected is kept")

    // Cleanup removes the folder that was made: moved away meanwhile, it's removed where it went, and another one
    // put at its path is left alone.
    let moving = try FileOps.privateDirectory(in: dir, hidden: true)
    try Data("plain".utf8).write(to: moving.appendingPathComponent("pending"))
    let movedTo = dir.appendingPathComponent("moved-away")
    try FileManager.default.moveItem(at: moving, to: movedTo)
    try FileManager.default.createDirectory(at: moving, withIntermediateDirectories: false)
    try Data("theirs".utf8).write(to: moving.appendingPathComponent("theirs.txt"))
    FileOps.removeScratch(moving)
    let theirs = (try? String(contentsOf: moving.appendingPathComponent("theirs.txt"), encoding: .utf8)) == "theirs"
    let ledgerClear = (try FileManager.default.contentsOfDirectory(atPath: ledgerDir.path)).isEmpty
    check(!FileManager.default.fileExists(atPath: movedTo.path) && theirs && ledgerClear,
          "a temp folder moved away while in use is removed where it went, and another folder put at its path is left alone")

    // Temp folders: never used unrecorded, and never with access rules inherited from where they're made.
    let place = dir.appendingPathComponent("place")
    try FileManager.default.createDirectory(at: place, withIntermediateDirectories: false)
    let notAFolder = dir.appendingPathComponent("not-a-folder")
    try Data().write(to: notAFolder)
    FileOps.scratchLedger = notAFolder
    let unrecorded = code { _ = try FileOps.privateDirectory(in: place, hidden: true) }
    let placeEmpty = (try FileManager.default.contentsOfDirectory(atPath: place.path)).isEmpty
    check(unrecorded == "ledger_failed" && placeEmpty,
          "a temp folder that can't be recorded in the ledger is removed and the work refused")
    let cleared = dir.appendingPathComponent("cleared/Scratch")
    FileOps.scratchLedger = cleared
    let again = try FileOps.privateDirectory(in: place, hidden: true)
    let entriesThen = try FileManager.default.contentsOfDirectory(atPath: cleared.path).count
    FileOps.removeScratch(again)
    let entriesAfter = try FileManager.default.contentsOfDirectory(atPath: cleared.path).count
    FileOps.scratchLedger = ledgerDir
    check(entriesThen == 1 && entriesAfter == 0 && !FileManager.default.fileExists(atPath: again.path),
          "a ledger folder that was cleared away since FileKey opened is made again, and the work goes on, recorded")
    let chmodACL = Process()
    chmodACL.executableURL = URL(fileURLWithPath: "/bin/chmod")
    chmodACL.arguments = ["+a", "everyone allow list,search,read,file_inherit,directory_inherit", place.path]
    try chmodACL.run()
    chmodACL.waitUntilExit()
    let ordinary = place.appendingPathComponent("ordinary")
    try FileManager.default.createDirectory(at: ordinary, withIntermediateDirectories: false)
    let scratch = try FileOps.privateDirectory(in: place, hidden: true)
    var sst = stat()
    lstat(scratch.path, &sst)
    check(chmodACL.terminationStatus == 0 && FileOps.hasACLEntries(ordinary.path) && !FileOps.hasACLEntries(scratch.path) && sst.st_mode & 0o777 == 0o700,
          "a temp folder made where access rules are inherited drops them (0700, no ACL entries)")
    FileOps.removeScratch(scratch)
    let ledgerEmpty = (try FileManager.default.contentsOfDirectory(atPath: ledgerDir.path)).isEmpty
    check(!FileManager.default.fileExists(atPath: scratch.path) && ledgerEmpty,
          "...and once removed, its ledger entry goes too")

    // The same site listed twice is one namespace (as the TS core's NamespaceSet), not a collision.
    let zeros = DataSource(Data(repeating: 0, count: 64))
    check(code { _ = try openHead(source: zeros, namespaces: [ns, try Namespace(FK.defaultRpId)], resolveIdentity: { _ in fatalError() }) } != "namespace_tag_collision",
          "the same RP ID configured twice isn't a tag collision")

    // Two configured namespaces with the same 4-byte tag: find a real collision, then make sure it's refused.
    var seen: [Data: String] = [:]
    var pair: (Namespace, Namespace)?
    for i in 0..<2_000_000 {
        let n = try Namespace("n\(i).test")
        if let other = seen[n.tag] {
            pair = (try Namespace(other), n)
            break
        }
        seen[n.tag] = n.rpId
    }
    if let (a, b) = pair {
        let junk = DataSource(Data(repeating: 0, count: 64))
        check(code { _ = try openHead(source: junk, namespaces: [ns, a, b], resolveIdentity: { _ in fatalError() }) } == "namespace_tag_collision",
              "namespaces that share a tag (\(a.rpId), \(b.rpId)) are refused")
    } else {
        check(false, "found a namespace tag collision to test with")
    }

    print(failures == 0 ? "selftest: ALL PASS" : "selftest: \(failures) FAILURE(S)")
    if failures > 0 { exit(1) }
}

// MARK: security-key

/// Prints what the session shows, and asks for a PIN on the terminal (never on a pipe).
@MainActor
final class CLIPrompter: SecurityKeyPrompter {
    func securityKey(showing step: SecurityKeyStep) {
        FileHandle.standardError.write(Data("step \(step)\n".utf8))
    }

    func securityKeyPIN(_ ask: SecurityKeyPINAsk, minimum: Int) async -> String? {
        guard isatty(0) == 1 else {
            FileHandle.standardError.write(Data("pin needed (\(ask)), but stdin isn't a terminal\n".utf8))
            return nil
        }
        let prompt = "Security key PIN (\(ask)): "
        // Off the main actor: the session's touch notices keep coming while the terminal waits.
        return await withCheckedContinuation { continuation in
            DispatchQueue.global().async {
                var buffer = [CChar](repeating: 0, count: 128)
                defer { buffer.withUnsafeMutableBytes { _ = memset_s($0.baseAddress, $0.count, 0, $0.count) } }
                let p = readpassphrase(prompt, &buffer, buffer.count, 0)
                continuation.resume(returning: p.map { String(cString: $0) })
            }
        }
    }

    func securityKeyPick(_ names: [String]) async -> Int? { 0 }

    func securityKeyTouched() {}
}

func securityKeyCommand(_ rest: [String]) -> Never {
    // A PIN prompt cut off by the time limit leaves the terminal's echo off: put it back before leaving.
    var terminal = termios()
    let isTerminal = isatty(0) == 1 && tcgetattr(0, &terminal) == 0
    let saved = terminal
    func restoreTerminal() {
        guard isTerminal else { return }
        var t = saved
        tcsetattr(0, TCSANOW, &t)
    }
    Task { @MainActor in
        let prompter = CLIPrompter()
        let session = SecurityKeySession(prompter: prompter)
        @MainActor func finish(_ out: [String: Any]) -> Never {
            var o = out
            o["log"] = session.log
            print(json(o))
            exit(0)
        }
        do {
            switch rest.first {
            case "info":
                let i = try await session.info()
                finish(["versions": i.versions, "extensions": i.extensions, "options": i.options,
                        "pin_uv_protocols": i.pinUvAuthProtocols, "min_pin": i.minPINLength,
                        "firmware": i.firmwareVersion ?? -1, "aaguid": i.aaguid.hex,
                        "uv_attempts": i.preferredUVAttempts ?? -1, "force_pin_change": i.forcePINChange])
            case "codes":
                session.deadline = Date().addingTimeInterval(TimeInterval(rest.count > 1 ? Int(rest[1]) ?? 60 : 60))
                let answers = try await session.signIn(rpId: FK.defaultRpId, salt1: FK.prfInputSalt)
                var list: [[String: Any]] = []
                for a in answers {
                    let fp = try Identity.fromPrf(a.first, namespace: ns).fingerprint
                    list.append(["credential_id": a.credentialID.hex, "name": a.name ?? "", "code": fp.display, "words": fp.words])
                }
                finish(["passkeys": list])
            case "create":
                guard rest.count == 2 else { fail("usage: fkcli security-key create <name>") }
                session.deadline = Date().addingTimeInterval(120)
                let made = try await session.create(rpId: FK.defaultRpId, name: rest[1])
                finish(["credential_id": made.credentialID.hex, "prf": made.prf, "product": made.product])
            default:
                fail("usage: fkcli security-key info | codes [seconds] | create <name>")
            }
        } catch let e as FileKeyError {
            restoreTerminal()
            FileHandle.standardError.write(Data("log \(session.log)\n".utf8))
            fail("error \(e.code): \(e.message)")
        } catch {
            restoreTerminal()
            FileHandle.standardError.write(Data("log \(session.log)\n".utf8))
            fail("error \(error)")
        }
    }
    dispatchMain()
}
