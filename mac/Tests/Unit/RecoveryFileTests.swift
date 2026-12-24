// Unit tests of recovery files (Sources/Core/RecoveryFile.swift): a passkey's recovery code kept in an ordinary
// suite 0x02 file that a backup key opens. What's inside, how a decrypt tells one apart (and writes nothing), which
// files are refused as damaged, where one can be saved, and the check before it's named. Stories BK-xx (STORIES.md).
import Foundation

private let site = try! Namespace("filekey.app")
private let otherSite = try! Namespace("example.com")
/// The main passkey, whose code goes in the file, and the backup key that opens it.
private let main = try! Identity.fromMasterPrk(Data(repeating: 0xA1, count: 32), namespace: site)
private let backup = try! Identity.fromMasterPrk(Data(repeating: 0xB0, count: 32), namespace: site)
private let stranger = try! Identity.fromMasterPrk(Data(repeating: 0xC3, count: 32), namespace: site)

/// A recovery file made with fixed inputs (main 0xA1…, backup 0xB0…, salt 0x5A…, created 1765000000000) by the first
/// version that wrote them. Every later version must still recognize it, whatever its own text says.
private let fixtureHex = recoveryFixtureHex

func recoveryFileTests() {
    recoveryTextTests()
    recoveryRecognitionTests()
    recoveryDamagedTests()
    recoveryFolderTests()
    recoveryStagingTests()
}

private func words(_ identity: Identity) -> String { (try? identity.recoveryWords) ?? "" }

/// Write `data` as `name` in a new folder; returns the file.
private func put(_ data: Data, _ name: String = "FileKey recovery code.txt.filekey", in folder: URL? = nil) throws -> URL {
    let dir = folder ?? scratchFolder("recovery")
    let url = dir.appendingPathComponent(name)
    try data.write(to: url)
    return url
}

/// A suite 0x02 file for `key` with these contents and extras: the crafted recovery files below.
private func crafted(for key: Identity = backup, text: Data, extras: [(key: String, value: Data)]) throws -> Data {
    var out = Data()
    let meta = Metadata(filename: FileOps.recoveryFileName, mimeType: "text/plain", createdAtUnixMs: 0, extras: extras)
    try selfEncrypt(identity: key, source: DataSource(text), metadata: meta, write: { out.append($0) })
    return out
}

private func codeExtra(_ identity: Identity = main) -> (key: String, value: Data) {
    (FileOps.recoveryCodeKey, Data(((try? identity.recoveryBech32m) ?? "").utf8))
}

private func names(in dir: URL) -> [String] {
    ((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []).sorted()
}

// MARK: What's inside

private func recoveryTextTests() {
    let w = words(main)
    let text = FileOps.recoveryFileText(words: w, passkeyCode: main.fingerprint.display)
    let lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
    expect("BK-05", "a recovery file's text has the 24 words on exactly one line of their own, separated by single spaces",
           lines.filter { $0 == w }.count == 1 && w.split(separator: " ").count == 24 && !w.contains("  "))
    expect("BK-05", "...LF line endings, ending with one, and no carriage returns",
           text.hasSuffix("\n") && !text.contains("\r"))
    expect("BK-05", "...names the passkey by its code and says how to use the words and to delete the file after",
           text.contains("For the passkey with code \(main.fingerprint.display)") && text.contains("Decrypt with Recovery Code")
               && text.contains("filekey.app/recover.html") && text.contains("delete this file"))
}

// MARK: Telling one apart

private func recoveryRecognitionTests() {
    guard let bytes = try? FileOps.recoveryFileBytes(main: main, backup: backup), let file = try? put(bytes) else {
        expect("BK-05", "a recovery file can be made", false)
        return
    }
    let dir = file.deletingLastPathComponent()
    let before = names(in: dir)
    let decrypted = try? FileOps.decrypt(file, namespaces: [site], resolveIdentity: { _ in backup })
    if case .recoveryFile(let c)? = decrypted {
        expect("BK-09", "decrypting a recovery file with the backup key gives the code it holds: the main passkey's",
               c.identity.staticPk == main.staticPk && c.words == words(main))
    } else {
        expect("BK-09", "decrypting a recovery file with the backup key gives the code it holds: the main passkey's", false)
    }
    expect("BK-09", "...and writes nothing: no file appears beside it", names(in: dir) == before)
    expect("BK-05 BK-09", "it's an ordinary suite 0x02 file, which only the backup key opens (the main passkey can't)",
           classify(firstBytes: bytes, filename: file.lastPathComponent) == .locked(suite: FK.suiteSelf)
               && errorCode { _ = try FileOps.decrypt(file, namespaces: [site], resolveIdentity: { _ in main }) } == "auth_failed")
    let viaCode = try? Identity.fromMasterPrk(backup.masterPrkBytes, namespace: site)
    if let viaCode, case .recoveryFile(let c)? = try? FileOps.decrypt(file, namespaces: [site], resolveIdentity: { _ in viaCode }) {
        expect("BK-09", "...opened with the backup key's own recovery code, it's still told apart",
               c.identity.staticPk == main.staticPk)
    } else {
        expect("BK-09", "...opened with the backup key's own recovery code, it's still told apart", false)
    }
    expect("BK-09", "plain unlock (fkcli, filekey.app's way) refuses a recovery file rather than save its words",
           errorCode { _ = try FileOps.unlock(file, namespaces: [site], resolveIdentity: { _ in backup }) } == "recovery_file"
               && names(in: dir) == before)
    // Decrypt with Backup Key…'s read: in memory, with the backup key's answer.
    expect("BK-12", "Decrypt with Backup Key… opens a recovery file in memory with the backup key: the main passkey's code, and nothing written",
           (try? FileOps.openRecoveryFile(file, namespaces: [site], identity: backup))?.identity.staticPk == main.staticPk
               && names(in: dir) == before)
    expect("BK-12", "...the main passkey can't open it there either",
           errorCode { _ = try FileOps.openRecoveryFile(file, namespaces: [site], identity: main) } == "auth_failed")
    let notRecovery = scratchFolder("not-recovery")
    let note = notRecovery.appendingPathComponent("note.txt")
    if (try? Data("note".utf8).write(to: note)) != nil, let lockedNote = try? FileOps.lock(note, identity: backup) {
        let was = names(in: notRecovery)
        expect("BK-12", "...and an ordinary file isn't taken for one (not_recovery_file), with nothing written",
               errorCode { _ = try FileOps.openRecoveryFile(lockedNote, namespaces: [site], identity: backup) } == "not_recovery_file"
                   && names(in: notRecovery) == was)
    } else {
        expect("BK-12", "...and an ordinary file isn't taken for one (not_recovery_file), with nothing written", false)
    }
    let ordinary = scratchFolder("ordinary")
    // (Each check below fails, rather than goes missing, if what it needs can't be made.)
    let plain = ordinary.appendingPathComponent("notes.txt")
    if (try? Data("notes".utf8).write(to: plain)) != nil, let locked = try? FileOps.lock(plain, identity: backup),
       case .file(let u)? = try? FileOps.decrypt(locked, namespaces: [site], resolveIdentity: { _ in backup }) {
        expect("BK-09", "an ordinary file decrypts as before", (try? Data(contentsOf: u.output)) == Data("notes".utf8))
    } else {
        expect("BK-09", "an ordinary file decrypts as before", false)
    }
    // The fixture: made by the first version that wrote recovery files.
    if let fixture = Data(hex: fixtureHex), let f = try? put(fixture),
       case .recoveryFile(let c)? = try? FileOps.decrypt(f, namespaces: [site], resolveIdentity: { _ in backup }) {
        expect("BK-05", "the fixed recovery file the first version wrote is still recognized, with its code",
               c.identity.staticPk == main.staticPk && c.words == words(main))
    } else {
        expect("BK-05", "the fixed recovery file the first version wrote is still recognized, with its code", false)
    }
}

// MARK: Damaged ones

private func recoveryDamagedTests() {
    let w = words(main)
    let good = Data(FileOps.recoveryFileText(words: w, passkeyCode: main.fingerprint.display).utf8)
    let cases: [(String, () throws -> Data)] = [
        ("an extra that isn't a code", { try crafted(text: good, extras: [(FileOps.recoveryCodeKey, Data("fkeyrec1notacode".utf8))]) }),
        ("an extra in capitals", { try crafted(text: good, extras: [(FileOps.recoveryCodeKey, Data(((try? main.recoveryBech32m) ?? "").uppercased().utf8))]) }),
        ("an extra for another site", {
            let other = try Identity.fromMasterPrk(main.masterPrkBytes, namespace: otherSite)
            return try crafted(text: good, extras: [codeExtra(other)])
        }),
        ("no line of the words", { try crafted(text: Data("FileKey recovery code\n".utf8), extras: [codeExtra()]) }),
        ("the words line twice", { try crafted(text: good + Data((w + "\n").utf8), extras: [codeExtra()]) }),
        ("another passkey's words", { try crafted(text: Data((words(stranger) + "\n").utf8), extras: [codeExtra()]) }),
        ("CRLF line endings", { try crafted(text: Data(String(decoding: good, as: UTF8.self).replacingOccurrences(of: "\n", with: "\r\n").utf8), extras: [codeExtra()]) }),
        ("a CRLF line beside a good words line", { try crafted(text: Data("FileKey recovery code\r\n".utf8) + Data((w + "\n").utf8), extras: [codeExtra()]) }),
        ("a lone carriage return beside a good words line", { try crafted(text: good + Data("note\rmore\n".utf8), extras: [codeExtra()]) }),
        ("contents over 4 KiB", { try crafted(text: good + Data(repeating: 0x20, count: 4100), extras: [codeExtra()]) }),
        ("contents that aren't UTF-8", { try crafted(text: good + Data([0xFF, 0xFE]), extras: [codeExtra()]) }),
    ]
    for (what, make) in cases {
        guard let data = try? make(), let file = try? put(data) else {
            expect("BK-11", "a recovery file with \(what) is refused as damaged", false)
            continue
        }
        let dir = file.deletingLastPathComponent()
        let before = names(in: dir)
        let code = errorCode { _ = try FileOps.decrypt(file, namespaces: [site], resolveIdentity: { _ in backup }) }
        expect("BK-11", "a recovery file with \(what) is refused as damaged, and nothing is written",
               code == "recovery_damaged" && names(in: dir) == before)
    }
    // A cut-short file is damaged too, however it's cut.
    if let bytes = try? FileOps.recoveryFileBytes(main: main, backup: backup), let file = try? put(bytes.dropLast(5)) {
        let dir = file.deletingLastPathComponent()
        let before = names(in: dir)
        expect("BK-11", "a recovery file cut short is refused, and nothing is written",
               errorCode { _ = try FileOps.decrypt(file, namespaces: [site], resolveIdentity: { _ in backup }) } == "recovery_damaged"
                   && names(in: dir) == before)
    } else {
        expect("BK-11", "a recovery file cut short is refused, and nothing is written", false)
    }
    // The extra in a file someone else could have made (suite 0x01) isn't looked at; that's checked in interop.

    // A disk that stops answering partway says nothing about the file.
    if let bytes = try? FileOps.recoveryFileBytes(main: main, backup: backup) {
        let source = FailingSource(data: bytes)
        let code = errorCode {
            let opened = try openHead(source: source, namespaces: [site], resolveIdentity: { _ in backup })
            source.fails = true
            _ = try FileOps.readRecoveryFile(source, opened, namespaces: [site], cancel: nil)
        }
        expect("BK-11", "a recovery file its disk can't read isn't called damaged", code == "read_failed")
    } else {
        expect("BK-11", "a recovery file its disk can't read isn't called damaged", false)
    }
}

/// A file whose disk stops answering once `fails` is set.
private final class FailingSource: ByteSource {
    let data: Data
    var fails = false
    init(data: Data) { self.data = data }
    var size: UInt64 { UInt64(data.count) }
    func read(at offset: UInt64, count: Int) throws -> Data {
        if fails { throw FileKeyError("read_failed", "can't read it: Input/output error") }
        return try DataSource(data).read(at: offset, count: count)
    }
}

// MARK: Where one is saved

private func recoveryFolderTests() {
    let dir = scratchFolder("recovery-folder")
    expect("BK-06", "a folder on this Mac's disk (APFS) can take a recovery file", (try? FileOps.recoveryFolder(dir)) != nil)
    FileOps.testNoClone = true
    let refused = errorCode { _ = try FileOps.recoveryFolder(dir) }
    FileOps.testNoClone = false
    expect("BK-06", "...one where FileKey can't write with no name and name it without risk of replacing a file is refused up front",
           refused == "recovery_folder")
    expect("BK-06", "...as is a folder that isn't there",
           errorCode { _ = try FileOps.recoveryFolder(dir.appendingPathComponent("missing")) } == "not_found")
}

// MARK: Writing, checking, naming

private func recoveryStagingTests() {
    let dir = scratchFolder("recovery-stage")
    guard let folder = try? FileOps.recoveryFolder(dir), let staged = try? FileOps.stageRecoveryFile(in: folder, main: main, backup: backup) else {
        expect("BK-06", "a recovery file can be staged", false)
        return
    }
    expect("BK-06", "a staged recovery file has no name yet: nothing shows in the folder", names(in: dir).isEmpty)
    expect("BK-07", "the check opens what was written, read back, with the backup key's answer, and finds the main passkey's code",
           (try? staged.check(with: backup, holds: main, namespaces: [site])) != nil)
    expect("BK-07", "...another key's answer fails the check",
           errorCode { try staged.check(with: stranger, holds: main, namespaces: [site]) } == "recovery_check")
    expect("BK-07", "...and so does a file that holds another passkey's code",
           errorCode { try staged.check(with: backup, holds: stranger, namespaces: [site]) } == "recovery_check")
    let published = try? staged.publish(cancel: nil)
    expect("BK-06", "once checked, it's named FileKey recovery code.txt.filekey",
           published?.lastPathComponent == "FileKey recovery code.txt.filekey" && names(in: dir) == ["FileKey recovery code.txt.filekey"])
    if let published, case .recoveryFile(let c)? = try? FileOps.decrypt(published, namespaces: [site], resolveIdentity: { _ in backup }) {
        expect("BK-06 BK-09", "...and decrypting it gives the main passkey's code", c.identity.staticPk == main.staticPk)
    } else {
        expect("BK-06 BK-09", "...and decrypting it gives the main passkey's code", false)
    }
    let unreadable = scratchFolder("recovery-unreadable")
    if let f = try? FileOps.recoveryFolder(unreadable), let s = try? FileOps.stageRecoveryFile(in: f, main: main, backup: backup) {
        // Open only to write from here on, so reading it back fails, as on a disk that stops answering.
        let other = open(unreadable.appendingPathComponent("other").path, O_WRONLY | O_CREAT, 0o600)
        ftruncate(other, 1000)
        dup2(other, s.staged.fd)
        close(other)
        expect("BK-07", "...while a disk that can't read it back says so: that's not the key's doing",
               errorCode { try s.check(with: backup, holds: main, namespaces: [site]) } == "read_failed")
    } else {
        expect("BK-07", "...while a disk that can't read it back says so: that's not the key's doing", false)
    }
    let firstBytes = published.flatMap { try? Data(contentsOf: $0) }
    if let again = try? FileOps.stageRecoveryFile(in: folder, main: main, backup: backup) {
        let second = try? again.publish(cancel: nil)
        expect("BK-06", "a second one takes the next free name and leaves the first exactly as it was",
               firstBytes != nil && second?.lastPathComponent == "FileKey recovery code (2).txt.filekey"
                   && published.flatMap { try? Data(contentsOf: $0) } == firstBytes)
    } else {
        expect("BK-06", "a second one takes the next free name and leaves the first exactly as it was", false)
    }
    let cancelled = scratchFolder("recovery-cancel")
    if let f = try? FileOps.recoveryFolder(cancelled) {
        var s = try? FileOps.stageRecoveryFile(in: f, main: main, backup: backup)
        let made = s != nil
        s = nil
        expect("BK-08", "one let go of before it's named leaves nothing in the folder", made && s == nil && names(in: cancelled).isEmpty)
    } else {
        expect("BK-08", "one let go of before it's named leaves nothing in the folder", false)
    }
    let stopped = scratchFolder("recovery-stop")
    if let f = try? FileOps.recoveryFolder(stopped), let s = try? FileOps.stageRecoveryFile(in: f, main: main, backup: backup) {
        let flag = CancelFlag()
        flag.cancel()
        let code = errorCode { _ = try s.publish(cancel: flag) }
        expect("BK-08", "a stop before it's named keeps it from being named", code == "cancelled" && names(in: stopped).isEmpty)
    } else {
        expect("BK-08", "a stop before it's named keeps it from being named", false)
    }
}
