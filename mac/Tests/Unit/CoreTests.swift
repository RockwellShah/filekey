// Unit tests of the core: the names FileKey gives and shows, what kind of file something is, recovery codes, and a
// real lock and unlock in a temp folder. Each check names the user story it's for (STORIES.md).
import AppKit
import Foundation

func coreTests() {
    shownNameTests()
    unlockedNameTests()
    storedNameTests()
    lockedNameTests()
    kindTests()
    recoveryWordTests()
    recoveryCodeTests()
    recoveryEntryTests()
    roundTripTests()
    opensAnyTests()
    zipNameTests()
    zipReasonTests()
    lockRefusalTests()
    resourceForkTests()
    forkLayoutTests()
    forkLateTests()
    lockEdgeTests()
    folderTripTests()
    networkZipTests()
    refusedPermissionTests()
    networkCleanupTests()
    ledgerFolderTests()
    progressTests()
    stopTests()
    cloudTests()
    folderLookTests()
    recoveryFileTests()
}

private let site = try! Namespace("filekey.app")
private let otherSite = try! Namespace("example.com")
private let alice = try! Identity.fromMasterPrk(Data(repeating: 0xA1, count: 32), namespace: site)
private let bob = try! Identity.fromMasterPrk(Data(repeating: 0xB0, count: 32), namespace: site)

private func bytes(_ s: String) -> Data { Data(s.utf8) }

// MARK: Names

private func shownNameTests() {
    expect("AP-67 UL-28", "a name shown in a window loses right-to-left overrides, so \"exe\" can't read as \"pdf\"",
           FileOps.displayName("photo\u{202E}fdp.exe") == "photofdp.exe")
    expect("AP-67 UL-28", "...and every other bidi control, isolate and mark",
           FileOps.displayName("a\u{202A}b\u{202B}c\u{202C}d\u{202D}e\u{2066}f\u{2067}g\u{2068}h\u{2069}i\u{200E}j\u{200F}k\u{061C}l") == "abcdefghijkl")
    expect("AP-67 UL-28", "...and control characters (a tab, a line break, DEL)",
           FileOps.displayName("a\tb\nc\u{7F}d") == "abcd")
    expect("AP-67 UL-28", "...and keeps everything else: accents, other scripts, emoji, spaces",
           FileOps.displayName("Résumé 文件 🎉 final.pdf") == "Résumé 文件 🎉 final.pdf")
}

private func unlockedNameTests() {
    expect("UL-28", "an unlocked file never starts with a dot (no hidden files like .zshrc)",
           FileOps.outputName(".zshrc") == "_zshrc" && FileOps.outputName("...hidden.txt") == "_hidden.txt")
    expect("UL-28", "...a slash or backslash in the stored name becomes _, so it can't reach another folder",
           FileOps.outputName("../../etc/passwd") == "__.._etc_passwd" && FileOps.outputName("a\\b.txt") == "a_b.txt")
    expect("UL-28", "...spaces at the ends go, and bidi and control characters too",
           FileOps.outputName("  report\u{202E}.txt \n") == "report.txt")
    expect("UL-28", "...a name that's nothing once cleaned up comes out as filekey-output",
           FileOps.outputName("") == "filekey-output" && FileOps.outputName(".") == "filekey-output"
               && FileOps.outputName("..") == "filekey-output" && FileOps.outputName("\u{202E}") == "filekey-output")
    expect("UL-28", "...a slash or a dot with an accent on it is still one to the disk, and becomes _ too",
           Array(FileOps.outputName("a/\u{0301}b.txt").utf8) == Array("a_\u{0301}b.txt".utf8)
               && Array(FileOps.outputName(".\u{0301}zshrc").utf8) == Array("_\u{0301}zshrc".utf8))
    let long = FileOps.outputName(String(repeating: "a", count: 300) + ".pdf")
    expect("UL-29", "...a name too long for the disk is shortened to 230 bytes, keeping its extension",
           long.utf8.count == 230 && long.hasSuffix(".pdf") && long.hasPrefix("aaaa"))
    let wide = FileOps.outputName(String(repeating: "é", count: 200) + ".txt")
    expect("UL-29", "...shortened by whole characters, never cutting one in half",
           wide.utf8.count <= 230 && wide.hasSuffix(".txt") && wide.dropLast(4).allSatisfy { $0 == "é" })
}

private func storedNameTests() {
    expect("LK-14", "the name stored in a locked file is composed (é, not e and an accent), as other systems expect",
           FileOps.metadataSafeName("Cafe\u{0301}.txt") == "Caf\u{00E9}.txt")
    expect("LK-14", "...with control characters and separators as _",
           FileOps.metadataSafeName("a/b\\c\td.txt") == "a_b_c_d.txt")
    expect("LK-14", "...spaces at the ends trimmed, and a name of nothing (or . or ..) stored as file",
           FileOps.metadataSafeName("  x.txt  ") == "x.txt" && FileOps.metadataSafeName("") == "file"
               && FileOps.metadataSafeName(".") == "file" && FileOps.metadataSafeName("..") == "file"
               && FileOps.metadataSafeName("   ") == "file")
    expect("LK-14", "...a space with an accent or another mark on it too, which the format's rule takes for a space all the same",
           Array(FileOps.metadataSafeName(" \u{0301}x.txt").utf8) == Array("\u{0301}x.txt".utf8)
               && Array(FileOps.metadataSafeName("  \u{FE0F}x.txt ").utf8) == Array("\u{FE0F}x.txt".utf8))
}

private func lockedNameTests() {
    expect("LK-11", "a locked file is named after the original, with .filekey added",
           FileOps.lockedName("Taxes 2025.pdf", 1) == "Taxes 2025.pdf.filekey")
    expect("LK-12", "...and when that's taken, a number goes before the extension, so nothing is replaced",
           FileOps.lockedName("Taxes 2025.pdf", 2) == "Taxes 2025 (2).pdf.filekey"
               && FileOps.lockedName("README", 3) == "README (3).filekey")
    expect("LK-11 AP-67", "...a locked file's name in Finder has no bidi controls, so x.exe.filekey can't pass for something else",
           FileOps.lockedName("x\u{202E}fdp.exe", 1) == "xfdp.exe.filekey" && FileOps.lockedName("\u{202E}", 1) == "file.filekey")
    let long = FileOps.lockedName(String(repeating: "b", count: 300) + ".pdf", 1)
    let numbered = FileOps.lockedName(String(repeating: "b", count: 300) + ".pdf", 12)
    expect("LK-13", "...a name too long for that is shortened to fit 255 bytes, keeping its extension (the full name is kept inside)",
           long.utf8.count <= 255 && long.hasSuffix(".pdf.filekey") && numbered.utf8.count <= 255 && numbered.hasSuffix(" (12).pdf.filekey"))
    expect("UL-27", "an unlocked copy whose name is taken gets the next number (the original is never replaced)",
           FileOps.numbered("a.pdf", 1) == "a.pdf" && FileOps.numbered("a.pdf", 2) == "a (2).pdf"
               && FileOps.numbered("Notes", 4) == "Notes (4)")
    expect("LK-13", "a long extension isn't kept when shortening (it would leave no name)",
           FileOps.fitting(String(repeating: "a", count: 50) + "." + String(repeating: "x", count: 20), maxBytes: 30).utf8.count == 30)
}

// MARK: What kind of file

private func lockedHeader() throws -> Data {
    let dir = scratchFolder("kind")
    let file = dir.appendingPathComponent("k.txt")
    try bytes("kind\n").write(to: file)
    let locked = try FileOps.lock(file, identity: alice)
    return try Data(contentsOf: locked).prefix(FK.headerLen)
}

private func kindTests() {
    guard let head = try? lockedHeader() else {
        expect("LK-02 UL-17", "a file locked here reads as a FileKey file", false)
        return
    }
    expect("LK-02 UL-17", "a file locked here reads as a FileKey file (locked to its own passkey)",
           classify(firstBytes: head, filename: "k.txt.filekey") == .locked(suite: FK.suiteSelf))
    expect("LK-02 UL-17", "...whatever it's named: its first bytes say what it is",
           classify(firstBytes: head, filename: "renamed.bin") == .locked(suite: FK.suiteSelf))
    expect("LK-04 UL-12", "a FileKey Vault package (FKSP) is told apart from a locked file",
           classify(firstBytes: bytes("FKSP\u{01}\u{01}\0\0rest"), filename: "v.filekey") == .vaultPackage)
    let old = bytes("an original FileKey file, with no magic at its start")
    expect("LK-05 UL-13", "a .filekey without FileKey's magic is an original FileKey (v1) file, in any case and shared form",
           classify(firstBytes: old, filename: "old.filekey") == .legacyV1 && classify(firstBytes: old, filename: "OLD.FILEKEY") == .legacyV1
               && classify(firstBytes: old, filename: "a.shared.filekey") == .legacyV1 && classify(firstBytes: old, filename: "a.shared_filekey") == .legacyV1)
    expect("LK-01 UL-11", "anything else is a plain file, to be locked",
           classify(firstBytes: old, filename: "photo.jpg") == .plain && classify(firstBytes: Data(), filename: "empty.txt") == .plain
               && classify(firstBytes: old, filename: "filekey") == .plain)
    expect("LK-05 UL-14", "a .filekey with FileKey's magic but cut short is damaged, not an original FileKey file",
           classify(firstBytes: bytes("FKEY\u{01}\u{02}"), filename: "cut.filekey") == .unsupported(code: "header_length")
               && classify(firstBytes: bytes("FKEY\u{01}\u{02}"), filename: "cut.txt") == .plain)
    expect("LK-05 UL-14", "...and so is an empty .filekey, or one cut short inside the magic; three other bytes are an original FileKey file",
           classify(firstBytes: Data(), filename: "empty.filekey") == .unsupported(code: "header_length")
               && classify(firstBytes: bytes("FKE"), filename: "fke.filekey") == .unsupported(code: "header_length")
               && classify(firstBytes: bytes("abc"), filename: "abc.filekey") == .legacyV1
               && classify(firstBytes: bytes("FKE"), filename: "fke.txt") == .plain)
    var newer = head
    newer[4] = 0x09
    var suite = head
    suite[5] = 0x07
    expect("UL-14", "a FileKey file from a newer format, or with a kind of lock this version doesn't know, is refused as such",
           classify(firstBytes: newer, filename: "n.filekey") == .unsupported(code: "format_version")
               && classify(firstBytes: suite, filename: "s.filekey") == .unsupported(code: "suite_id"))
    var flags = head
    flags[6] = 0x01
    var reserved = head
    reserved[7] = 0x01
    expect("UL-14", "...and so is one whose flags byte or reserved byte isn't zero",
           classify(firstBytes: flags, filename: "f.filekey") == .unsupported(code: "flags_nonzero")
               && classify(firstBytes: reserved, filename: "r.filekey") == .unsupported(code: "reserved_nonzero"))
}

// MARK: Recovery codes

private func recoveryWordTests() {
    let key = Data((0..<32).map { UInt8($0 * 7 & 0xFF) })
    guard let words = try? RecoveryCode.bip39(key) else {
        expect("RC-03 RC-23", "a key becomes 24 words", false)
        return
    }
    let list = words.split(separator: " ")
    expect("RC-03 RC-23", "a key becomes 24 words from the BIP39 English list, and they give the same key back",
           list.count == 24 && list.allSatisfy { RecoveryCode.isWord(String($0)) } && (try? RecoveryCode.fromBip39(words)) == key)
    expect("RC-03 RC-23", "...with any spaces or line breaks between them",
           (try? RecoveryCode.fromBip39("  " + list.joined(separator: "\n\t ") + " \n")) == key)
    var swapped = list.map(String.init)
    swapped.swapAt(0, 1)
    expect("RC-03 RC-23", "...and words out of order, too few or not in the list are refused",
           errorCode { _ = try RecoveryCode.fromBip39(swapped.joined(separator: " ")) } == "bip39_invalid"
               && errorCode { _ = try RecoveryCode.fromBip39(list.dropLast().joined(separator: " ")) } == "bip39_word_count"
               && errorCode { _ = try RecoveryCode.fromBip39((list.dropLast() + ["zzzz"]).joined(separator: " ")) } == "bip39_invalid")
    expect("RC-03 RC-23", "the all-zero key's words are the standard ones (abandon x23, art)",
           (try? RecoveryCode.bip39(Data(count: 32))) == Array(repeating: "abandon", count: 23).joined(separator: " ") + " art")
}

private func recoveryCodeTests() {
    let key = Data((0..<32).map { UInt8(255 - $0) })
    guard let code = try? RecoveryCode.bech32m(key, namespace: site) else {
        expect("RC-14 RC-23", "a key becomes a fkeyrec1 code", false)
        return
    }
    let back = try? RecoveryCode.fromBech32m(code, namespaces: [site])
    expect("RC-14 RC-23", "a key becomes a 74-character fkeyrec1 code that gives the same key back, and names its site",
           code.hasPrefix("fkeyrec1") && code.count == RecoveryCode.codeLength && back?.masterPrk == key && back?.namespace == site)
    expect("RC-14 RC-23", "...read as either form by decode: the code names its site, the words none",
           (try? RecoveryCode.decode(code.uppercased(), namespaces: [site]))?.namespace == site
               && (try? RecoveryCode.decode(RecoveryCode.bip39(key), namespaces: [site])).map { $0.masterPrk == key && $0.namespace == nil } == true)
    expect("RC-14 RC-23", "...a code for another site is refused (wrong_namespace)",
           errorCode { _ = try RecoveryCode.fromBech32m(code, namespaces: [otherSite]) } == "wrong_namespace")
    var typo = Array(code)
    typo[20] = typo[20] == "q" ? "p" : "q"
    expect("RC-14 RC-23", "...and one with a character changed is refused, as is something that's neither form",
           errorCode { _ = try RecoveryCode.fromBech32m(String(typo), namespaces: [site]) } == "bech32m_decode"
               && errorCode { _ = try RecoveryCode.decode("hello there", namespaces: [site]) } == "unknown_recovery_format")
}

private func recoveryEntryTests() {
    func state(_ text: String, _ spaces: [Namespace] = [site]) -> RecoveryCode.EntryState {
        RecoveryCode.entry(text, namespaces: spaces).state
    }
    let key = Data((0..<32).map { UInt8($0 ^ 0x5A) })
    let words = (try? RecoveryCode.bip39(key)) ?? ""
    let list = words.split(separator: " ").map(String.init)
    let code = (try? RecoveryCode.bech32m(key, namespace: site)) ?? ""
    expect("RC-13", "while a code is typed in: nothing yet, then how many words so far",
           state("") == .empty && state("   ") == .empty && state(list.prefix(5).joined(separator: " ")) == .words(5))
    expect("RC-13", "...a last word still being typed doesn't count as wrong",
           state(list.prefix(3).joined(separator: " ") + " " + String(list[3].prefix(2))) == .words(3))
    expect("RC-13", "...a word not in the list is named by its place (word 2)",
           state(list[0] + " qqqq " + list[2]) == .unknownWord(2))
    expect("RC-13", "...more than 24 words, and 24 that don't fit together, each say so",
           state((list + [list[0]]).joined(separator: " ")) == .tooMany(25)
               && state(Array(repeating: "abandon", count: 24).joined(separator: " ")) == .checksum)
    expect("RC-13 RC-14", "...24 words that fit, typed in any case, numbered or on separate lines, are a whole code with the key",
           RecoveryCode.entry(list.enumerated().map { "\($0 + 1). \($1.uppercased())" }.joined(separator: "\n"), namespaces: [site]).masterPrk == key)
    expect("RC-13", "...a fkeyrec1 code part way: how many characters so far (74 in a whole one)",
           state(String(code.prefix(30))) == .codeLength(30))
    expect("RC-13", "...a whole code, even with spaces in it, is valid; for another site, or mistyped, it says so",
           state(code.prefix(40) + " " + code.dropFirst(40)) == .valid && state(code, [otherSite]) == .wrongSite
               && state(String(code.dropLast()) + (code.last == "q" ? "p" : "q")) == .codeInvalid)
    expect("RC-13 RC-10", "...and no state names a word, so the log can say how it stands",
           [state(""), state(list[0] + " qqqq"), state(code)].allSatisfy { !list.contains(where: $0.tag.contains) })
}

// MARK: A lock and an unlock

private func roundTripTests() {
    let dir = scratchFolder("trip")
    let file = dir.appendingPathComponent("Notes.txt")
    let text = bytes("the quick brown fox\n")
    do {
        try text.write(to: file)
        chmod(file.path, 0o644)
        let locked = try FileOps.lock(file, identity: alice)
        var st = stat()
        stat(locked.path, &st)
        let lockedBytes = try Data(contentsOf: locked)
        expect("LK-01 LK-11 LK-15", "a locked file is saved next to the original as Notes.txt.filekey, keeping its read and write bits",
               locked.lastPathComponent == "Notes.txt.filekey" && st.st_mode & 0o7777 == 0o644 && FileManager.default.fileExists(atPath: file.path))
        expect("LK-01", "...the original is left exactly as it was, and the locked file starts with FileKey's mark and doesn't hold the text",
               (try? Data(contentsOf: file)) == text && lockedBytes.prefix(4) == bytes("FKEY") && lockedBytes.range(of: text) == nil)
        let again = try FileOps.lock(file, identity: alice)
        expect("LK-12", "locking it again makes Notes (2).txt.filekey and replaces nothing",
               again.lastPathComponent == "Notes (2).txt.filekey" && (try? Data(contentsOf: locked)) == lockedBytes
                   && (try? Data(contentsOf: file)) == text && (try? Data(contentsOf: again)).map { $0 != lockedBytes } == true)
        let out = try FileOps.unlock(locked, namespaces: [site], resolveIdentity: { _ in alice })
        stat(out.output.path, &st)
        expect("UL-26 UL-27 UL-30", "unlocking it gives the same bytes back, as Notes (2).txt beside the original, readable only by you (0600)",
               out.output.lastPathComponent == "Notes (2).txt" && (try? Data(contentsOf: out.output)) == text && st.st_mode & 0o7777 == 0o600)
        expect("UL-31", "...and the unlocked copy is marked as downloaded (quarantine), so macOS checks it before it opens",
               out.quarantined && getxattr(out.output.path, "com.apple.quarantine", nil, 0, 0, 0) > 0)
        let before = try FileManager.default.contentsOfDirectory(atPath: dir.path).sorted()
        expect("UL-18 PK-34 AP-72", "a file locked with another passkey is refused (auth_failed), and nothing is written",
               errorCode { _ = try FileOps.unlock(locked, namespaces: [site], resolveIdentity: { _ in bob }) } == "auth_failed"
                   && (try? FileManager.default.contentsOfDirectory(atPath: dir.path).sorted()) == before)
        expect("UL-15", "a file locked for another FileKey site is refused before any passkey is asked for (wrong_namespace)",
               errorCode { try FileOps.preflightUnlock(locked, namespaces: [otherSite]) } == "wrong_namespace")
        expect("UL-11", "...and so is a file that isn't a FileKey file",
               errorCode { try FileOps.preflightUnlock(file, namespaces: [site]) } != nil)
        expect("LK-02 AP-69", "a .filekey can't be locked again",
               errorCode { _ = try FileOps.lock(locked, identity: alice) } != nil
                   && !FileManager.default.fileExists(atPath: dir.appendingPathComponent("Notes.txt.filekey.filekey").path))
    } catch {
        expect("LK-01", "a file locks and unlocks in a temp folder (\(error))", false)
    }
}

// MARK: A locked folder's zip, unlocked

/// The code of the ZipReason `body` throws: nil if it throws none, "other" for another kind of error.
private func zipReason(_ body: () throws -> Void) -> String? {
    do {
        try body()
        return nil
    } catch let r as FileOps.ZipReason {
        return r.code
    } catch {
        return "other"
    }
}

/// Whether a key opens any of some files, as a recovery file's code and a backup key are tried on them.
private func opensAnyTests() {
    let dir = scratchFolder("opens")
    func locked(_ name: String, for identity: Identity) throws -> URL {
        let file = dir.appendingPathComponent(name)
        try bytes(name).write(to: file)
        return try FileOps.lock(file, identity: identity)
    }
    func alices(_ urls: [URL], cancel: CancelFlag? = nil) -> String {
        do {
            switch try FileOps.opensAny(urls, namespaces: [site], identity: alice, cancel: cancel) {
            case true?: return "opens"
            case false?: return "doesn't"
            case nil: return "can't tell"
            }
        } catch {
            return (error as? FileKeyError)?.code ?? "\(error)"
        }
    }
    do {
        let hers = try locked("hers.txt", for: alice), his = try locked("his.txt", for: bob)
        let moved = dir.appendingPathComponent("moved.filekey"), cut = dir.appendingPathComponent("cut.filekey")
        try Data(contentsOf: hers).prefix(60).write(to: cut)
        expect("BK-10 BK-12", "a recovery file's code or a backup key opens some files when it opens one of them",
               alices([hers]) == "opens" && alices([his, hers]) == "opens" && alices([moved, hers]) == "opens")
        expect("BK-10 BK-12", "...and not when each one it could try is another passkey's",
               alices([his]) == "doesn't" && alices([moved, his]) == "doesn't")
        expect("BK-10 BK-12", "...while files that can't be read (moved since, or damaged) say nothing about it",
               alices([moved]) == "can't tell" && alices([moved, cut]) == "can't tell")
        let flag = CancelFlag()
        flag.cancel()
        expect("BK-10", "...and a stop ends it before the next file", alices([hers], cancel: flag) == "cancelled")
    } catch {
        expect("BK-10", "files can be locked in a temp folder (\(error))", false)
    }
}

private func zipNameTests() {
    func check(_ name: String, foreign: Bool = false, utf8Flag: Bool = true) -> String? {
        zipReason { _ = try FileOps.checkedPath(Array(name.utf8), flags: utf8Flag ? 0x0800 : 0, foreign: foreign, what: "entry") }
    }
    let parts = try? FileOps.checkedPath(Array("Photos/2025/a.jpg".utf8), flags: 0, foreign: false, what: "entry")
    expect("UL-43", "a folder's zip is unpacked only when every name in it stays inside the folder: a plain name is fine",
           parts.map { $0.top == 6 && $0.parts == 3 } == true && check("Photos/") == nil)
    expect("UL-43", "...a name that climbs out (..), starts at the top of the disk (/), or has an empty or . part sends the zip back",
           ["../evil", "Photos/../../evil", "/etc/evil", "Photos//a", "Photos/./a", "."].allSatisfy { check($0) == "unsafe_name" })
    expect("UL-43 UL-45", "...and so does a NUL, a name too deep, or one too long for any disk (disk_name)",
           check("a\u{0}b") == "unsafe_name" && check(Array(repeating: "d", count: 101).joined(separator: "/")) == "unsafe_name"
               && check("Photos/" + String(repeating: "x", count: 256)) == "disk_name")
    expect("UL-43", "...a name with letters beyond ASCII must say it's UTF-8",
           check("Photos/é.jpg") == nil && check("Photos/é.jpg", utf8Flag: false) == "unsafe_name")
    expect("UL-50", "in a file from someone else, a backslash, a bidi control or a control character sends the zip back",
           check("a\\b.txt", foreign: true) == "unsafe_name" && check("x\u{202E}fdp.exe", foreign: true) == "unsafe_name"
               && check("a\u{1}b", foreign: true) == "unsafe_name" && check("a\tb", foreign: true) == "unsafe_name")
    expect("UL-41", "...while your own names come back as your Mac had them (a backslash, a bidi control)",
           check("a\\b.txt") == nil && check("x\u{202E}fdp.exe") == nil)
    expect("UL-45 LK-20", "a ._ file (where some disks keep an item's extra details) is told apart by its last part only",
           FileOps.isSidecarName(Array("Photos/._a.jpg".utf8)) && FileOps.isSidecarName(Array("._x".utf8))
               && FileOps.isSidecarName(Array("a/._b/".utf8)) && !FileOps.isSidecarName(Array("a/b._c".utf8))
               && !FileOps.isSidecarName(Array("._a/b".utf8)))
    expect("UL-29 UL-45", "a name fits some Mac disk when its composed form is 255 UTF-16 units at most, even past 255 bytes",
           FileOps.nameFitsSomeDisk(Array(String(repeating: "\u{00E9}", count: 200).utf8))
               && !FileOps.nameFitsSomeDisk(Array(String(repeating: "x", count: 256).utf8)))
}

private func zipReasonTests() {
    let all: [FileOps.ZipReason] = [.unsafeName, .sameName, .links, .notUnpackable, .checksum, .diskName, .noSpace, .quarantine, .noFolders]
    expect("AP-24 UL-43 UL-44 UL-45 UL-49", "each reason a folder comes back as its zip has its own code",
           Set(all.map(\.code)).count == all.count)
    expect("AP-24 UL-43 UL-44 UL-45 UL-49", "...and words that read after \"came back as a zip because\": lowercase (but for FileKey's name), with no full stop of their own",
           all.allSatisfy { r in (r.message.first.map { $0.isLowercase } == true || r.message.hasPrefix("FileKey ")) && !r.message.hasSuffix(".") })
    expect("AP-24 UL-43 UL-44 UL-45 UL-49", "...with no code or detail in what's shown (the detail is for the tests)",
           all.allSatisfy { !$0.message.contains("_") } && FileOps.ZipReason.links.with("x").message == FileOps.ZipReason.links.message)
    let words: [(FileOps.ZipReason, String, String)] = [
        (.unsafeName, "unsafe_name", "a name in it isn't safe to use"),
        (.sameName, "same_name", "two of the items in it would have the same name here"),
        (.links, "links", "it came from someone else and has links in it"),
        (.notUnpackable, "not_unpackable", "FileKey can't unpack this kind of zip"),
        (.checksum, "checksum", "part of it is damaged"),
        (.diskName, "disk_name", "this disk can't hold one of the names in it"),
        (.noSpace, "no_space", "there isn't room on this disk to unpack it"),
        (.quarantine, "quarantine", "this disk can't mark the files in it as downloaded"),
        (.noFolders, "no_folders", "the folder it's in doesn't allow new folders"),
    ]
    expect("AP-24 UL-43 UL-44 UL-45 UL-49", "...each code with its own words, none swapped",
           words.count == all.count && words.allSatisfy { $0.0.code == $0.1 && $0.0.message == $0.2 })
}

// MARK: What can't be locked

private func lockRefusalTests() {
    let dir = scratchFolder("refuse")
    func path(_ name: String) -> URL { dir.appendingPathComponent(name) }
    func code(_ name: String) -> String? { errorCode { try FileOps.preflightLock(path(name)) } }
    do {
        try bytes("plain\n").write(to: path("plain.txt"))
        let locked = try FileOps.lock(path("plain.txt"), identity: alice)
        try bytes("FKSP\u{01}\u{01}\0\0a vault package").write(to: path("vault.filekey"))
        try bytes("an original FileKey file").write(to: path("old.filekey"))
        try FileManager.default.createDirectory(at: path("Tool.app/Contents"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: path("Work/Tools.app/Contents"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: path("Fine/Sub"), withIntermediateDirectories: true)
        try bytes("x").write(to: path("Fine/Sub/a.txt"))
        mkfifo(path("pipe").path, 0o600)
        expect("LK-01 LK-16", "a plain file and a folder of plain files can be locked",
               code("plain.txt") == nil && code("Fine") == nil)
        expect("LK-02 AP-69", "a file that's already locked is refused (under another name too: LK-02's checks)",
               code(locked.lastPathComponent) == "already_locked")
        expect("LK-04 LK-05 AP-69", "a FileKey Vault package and an original FileKey (v1) file are each refused, saying which",
               code("vault.filekey") == "vault_package" && code("old.filekey") == "legacy_v1")
        expect("LK-07 LK-08 AP-70", "an app (or another package) is refused, alone or inside a folder being locked",
               code("Tool.app") == "package" && code("Work") == "package")
        expect("LK-06 LK-10", "something that isn't a file or folder (a pipe) is refused, and so is a name that isn't there",
               code("pipe") == "not_a_file" && code("missing.txt") == "not_found")
        let refusal = fileKeyError { try FileOps.preflightLock(path("vault.filekey")) }
        expect("LK-03", "...the reason names the item, so the report can say which one",
               refusal?.message.contains("vault.filekey") == true)
    } catch {
        expect("LK-02", "lock refusals can be set up in a temp folder (\(error))", false)
    }
}

// MARK: Resource forks

private func be16(_ v: UInt16) -> [UInt8] { [UInt8(v >> 8), UInt8(v & 0xFF)] }
private func be32(_ v: UInt32) -> [UInt8] { [UInt8(v >> 24), UInt8(v >> 16 & 0xFF), UInt8(v >> 8 & 0xFF), UInt8(v & 0xFF)] }

/// A resource fork laid out as the Resource Manager lays one out (as Tests/forkcraft.py makes them): the header, 240
/// bytes left for the system and the app, each resource's data, then the map.
private func makeFork(_ resources: [(type: String, id: Int16)]) -> [UInt8] {
    var data: [UInt8] = []
    var order: [String] = []
    var byType: [String: [(id: Int16, at: Int)]] = [:]
    for (i, r) in resources.enumerated() {
        let body = Array("resource \(i)".utf8)
        if byType[r.type] == nil { order.append(r.type) }
        byType[r.type, default: []].append((r.id, data.count))
        data += be32(UInt32(body.count)) + body
    }
    var typeList = be16(UInt16(truncatingIfNeeded: order.count - 1))
    var refs: [UInt8] = []
    let firstRef = 2 + 8 * order.count
    for t in order {
        let items = byType[t]!
        typeList += Array(t.utf8) + be16(UInt16(items.count - 1)) + be16(UInt16(firstRef + refs.count))
        for item in items {
            refs += be16(UInt16(bitPattern: item.id)) + be16(0xFFFF) + [0]
            refs += [UInt8(item.at >> 16 & 0xFF), UInt8(item.at >> 8 & 0xFF), UInt8(item.at & 0xFF), 0, 0, 0, 0]
        }
    }
    let map = [UInt8](repeating: 0, count: 24) + be16(28) + be16(UInt16(28 + typeList.count + refs.count)) + typeList + refs
    let header = be32(256) + be32(UInt32(256 + data.count)) + be32(UInt32(data.count)) + be32(UInt32(map.count))
    return header + [UInt8](repeating: 0, count: 240) + data + map
}

/// What the check makes of a fork held in memory.
private func holdsMore(_ fork: [UInt8]) -> Bool {
    FileOps.forkHoldsMore(size: UInt64(fork.count)) { at, count in
        guard at + UInt64(count) <= UInt64(fork.count) else { return nil }
        return Array(fork[Int(at)..<Int(at) + count])
    }
}

/// Gives the file at `url` this resource fork, as an old Mac app (or Finder's Get Info icon paste) would.
private func setFork(_ url: URL, _ fork: [UInt8]) -> Bool {
    fork.withUnsafeBytes { setxattr(url.path, XATTR_RESOURCEFORK_NAME, $0.baseAddress, fork.count, 0, 0) == 0 }
}

private func resourceForkTests() {
    let icon = makeFork([("icns", -16455)])
    let text = makeFork([("TEXT", 128)])
    expect("LK-63", "a fork with no resources is 286 bytes, as Finder leaves one, and holds nothing; neither does no fork at all",
           makeFork([]).count == 286 && !holdsMore(makeFork([])) && !holdsMore([]))
    expect("LK-63 LK-20", "a fork that holds only a custom icon (icns), or the older icon families, holds nothing a lock would lose but the icon",
           !holdsMore(icon) && !holdsMore(makeFork([("ICN#", -16455), ("icl8", -16455), ("icl4", -16455), ("ics#", -16455), ("ics8", -16455), ("ics4", -16455)])))
    expect("LK-63", "a fork with text in it holds data, and so does one with an icon and something else (styl)",
           holdsMore(text) && holdsMore(makeFork([("icns", -16455), ("styl", 128)])))
    var mapPastEnd = icon
    mapPastEnd.removeLast()
    var tooManyTypes = icon
    tooManyTypes[icon.count - 22] = 0x00
    tooManyTypes[icon.count - 21] = 0x04 // five types, in a map that has room for one
    var listPastMap = icon
    let mapAt = Int(UInt32(icon[4]) << 24 | UInt32(icon[5]) << 16 | UInt32(icon[6]) << 8 | UInt32(icon[7]))
    listPastMap[mapAt + 24] = 0xFF
    listPastMap[mapAt + 25] = 0xF0
    var shortMap = icon
    shortMap[15] = 20 // a map said to be 20 bytes: too short for one
    expect("LK-63", "a fork that isn't laid out as one holds data, whatever it claims: bytes that aren't a fork, a header cut short, a map past its end or too short, more types than the map holds, a type list past the map",
           holdsMore(Array("not a resource fork, just bytes".utf8)) && holdsMore(Array(icon.prefix(10))) && holdsMore(mapPastEnd)
               && holdsMore(shortMap) && holdsMore(tooManyTypes) && holdsMore(listPastMap))
    let dir = scratchFolder("forks")
    func path(_ name: String) -> URL { dir.appendingPathComponent(name) }
    func code(_ name: String) -> String? { errorCode { try FileOps.preflightLock(path(name)) } }
    do {
        try bytes("old notes\n").write(to: path("notes.txt"))
        try bytes("a picture\n").write(to: path("pic.png"))
        try FileManager.default.createDirectory(at: path("Old/sub"), withIntermediateDirectories: true)
        try bytes("a\n").write(to: path("Old/a.txt"))
        try bytes("old\n").write(to: path("Old/sub/old.txt"))
        try FileManager.default.createDirectory(at: path("Pics"), withIntermediateDirectories: true)
        try Data().write(to: path("Pics/Icon\r"))
        try bytes("b\n").write(to: path("Pics/b.txt"))
        try FileManager.default.createSymbolicLink(atPath: path("link.txt").path, withDestinationPath: "notes.txt")
        guard setFork(path("notes.txt"), text), setFork(path("pic.png"), icon), setFork(path("Old/sub/old.txt"), text),
              setFork(path("Pics/Icon\r"), icon) else {
            expect("LK-63", "resource forks can be written in a temp folder", false)
            return
        }
        let single = fileKeyError { try FileOps.preflightLock(path("notes.txt")) }
        expect("LK-63", "a file whose resource fork holds data is refused before the passkey, saying why and what to do",
               single?.code == "resource_fork" && single?.message == "notes.txt keeps some of its data in a hidden resource fork FileKey can't keep, so it would come back incomplete. Compress it in Finder first, then encrypt the zip")
        let folder = fileKeyError { try FileOps.preflightLock(path("Old")) }
        expect("LK-63", "...and so is a folder with such a file anywhere inside, naming it and saying to compress the folder",
               folder?.code == "resource_fork" && folder?.message == "Old contains old.txt, which keeps some of its data in a hidden resource fork FileKey can't keep, so it would come back incomplete. Compress the folder in Finder first, then encrypt the zip")
        expect("LK-63", "...and a link to such a file (a lock follows it to the file)", code("link.txt") == "resource_fork")
        let before = try FileManager.default.contentsOfDirectory(atPath: dir.path).sorted()
        let lockedFile = errorCode { _ = try FileOps.lock(path("notes.txt"), identity: alice) }
        let lockedFolder = errorCode { _ = try FileOps.lock(path("Old"), identity: alice) }
        let after = try FileManager.default.contentsOfDirectory(atPath: dir.path).sorted()
        expect("LK-63", "...and the lock itself refuses them too, writing nothing",
               lockedFile == "resource_fork" && lockedFolder == "resource_fork" && after == before)
        expect("LK-63 LK-20", "a file whose fork holds only a custom icon can be locked, and so can a folder with a custom icon of its own (an \"Icon\\r\" file)",
               code("pic.png") == nil && code("Pics") == nil)
    } catch {
        expect("LK-63", "resource forks can be tried in a temp folder (\(error))", false)
    }
}

/// `fork` with the big-endian 32-bit number at `at` set to `value`.
private func setting(_ fork: [UInt8], _ at: Int, _ value: Int) -> [UInt8] {
    var f = fork
    f.replaceSubrange(at..<at + 4, with: be32(UInt32(value)))
    return f
}

/// Where a fork's data and map start and how long each is, from its header.
private func forkHeader(_ fork: [UInt8]) -> (dataStart: Int, mapStart: Int, dataLength: Int, mapLength: Int) {
    func u32(_ at: Int) -> Int { Int(fork[at]) << 24 | Int(fork[at + 1]) << 16 | Int(fork[at + 2]) << 8 | Int(fork[at + 3]) }
    return (u32(0), u32(4), u32(8), u32(12))
}

/// `fork` (made by `makeFork`, so its map is last) with its first resource named `name`, laid out as the Resource
/// Manager lays a name out: its length, then its bytes, at the start of the name list, which ends the map.
private func naming(_ fork: [UInt8], _ name: String) -> [UInt8] {
    let h = forkHeader(fork)
    let types = (Int(fork[h.mapStart + 28]) << 8 | Int(fork[h.mapStart + 29])) + 1
    let firstRef = h.mapStart + 28 + 2 + 8 * types
    var f = setting(fork, 12, h.mapLength + 1 + name.utf8.count)
    f.replaceSubrange(firstRef + 2..<firstRef + 4, with: be16(0))
    return f + [UInt8(name.utf8.count)] + Array(name.utf8)
}

/// The check is strict about the layout, as the Resource Manager writes one: every byte past the header's room is the
/// layout's or an icon's, so nothing else can hide in a fork that claims to hold only icons.
private func forkLayoutTests() {
    let icon = makeFork([("icns", -16455)])
    let h = forkHeader(icon) // the data (one icon: its length, then 10 bytes) at 256, then the 50-byte map
    let map = h.mapStart
    var refsOutside = icon
    refsOutside.replaceSubrange(map + 36..<map + 38, with: be16(0xFFFF))
    var listInHeader = icon
    listInHeader.replaceSubrange(map + 24..<map + 26, with: be16(16))
    var hidden = icon
    hidden.insert(contentsOf: Array("hidden!!".utf8), at: h.dataStart + h.dataLength)
    hidden = setting(setting(hidden, 4, h.mapStart + 8), 8, h.dataLength + 8)
    let longIcon = setting(icon, h.dataStart, 1000)
    var gap = icon
    gap.insert(contentsOf: [UInt8](repeating: 0, count: 44), at: h.dataStart)
    gap = setting(setting(gap, 0, h.dataStart + 44), 4, h.mapStart + 44)
    let overlap = setting(icon, 4, h.dataStart)
    var nameOutside = icon
    nameOutside.replaceSubrange(map + 40..<map + 42, with: be16(0))
    let named = naming(icon, "Custom Icon")
    var nameSlack = setting(named, 12, forkHeader(named).mapLength + 1)
    nameSlack.append(0)
    var shared = makeFork([("icns", -16455), ("ICN#", -16455)])
    let sharedMap = forkHeader(shared).mapStart // its second type's references said to be the first type's
    shared.replaceSubrange(sharedMap + 44..<sharedMap + 46, with: Array(shared[sharedMap + 36..<sharedMap + 38]))
    var listAfterGap = icon // its type list moved on 8 bytes, which no layout accounts for
    listAfterGap.insert(contentsOf: Array("payload!".utf8), at: map + 28)
    listAfterGap.replaceSubrange(map + 24..<map + 28, with: be16(36) + be16(UInt16(h.mapLength + 8)))
    listAfterGap = setting(listAfterGap, 12, h.mapLength + 8)
    expect("LK-63", "a fork that claims only icons holds more when its layout is off: references outside the map, a type list inside the map's own header or after a gap in it, bytes after the map, bytes in the data no icon accounts for, an icon longer than the data, a gap before the data, the map over the data, a name outside the map, bytes after the names, two types sharing one list of references",
           holdsMore(refsOutside) && holdsMore(listInHeader) && holdsMore(icon + [1, 2, 3]) && holdsMore(hidden)
               && holdsMore(longIcon) && holdsMore(gap) && holdsMore(overlap) && holdsMore(nameOutside)
               && holdsMore(nameSlack) && holdsMore(shared) && holdsMore(listAfterGap))
    let icons4096 = makeFork(Array(repeating: (type: "icns", id: Int16(-16455)), count: 4096))
    let icons4097 = makeFork(Array(repeating: (type: "icns", id: Int16(-16455)), count: 4097))
    expect("LK-63", "an icon with a name, laid out right, still holds only an icon; so do 4096 icons, but 4097 are refused",
           !holdsMore(named) && !holdsMore(icons4096) && holdsMore(icons4097))
    let family = makeFork([("ICN#", -16455), ("icl8", -16455), ("il32", -16455), ("l8mk", -16455), ("ics#", -16455),
                           ("ics8", -16455), ("is32", -16455), ("s8mk", -16455)])
    let deep = makeFork([("il32", -16455), ("l8mk", -16455), ("is32", -16455), ("s8mk", -16455)])
    expect("LK-63", "an older icon family with its 32-bit icons and masks (il32, l8mk, is32, s8mk), or those alone, holds only an icon",
           !holdsMore(family) && !holdsMore(deep))
}

/// Gives `url` a custom icon the way Finder's Get Info paste does (NSWorkspace writes the fork), or takes it away.
private func setIcon(_ url: URL, _ on: Bool) -> Bool {
    let image = NSImage(size: NSSize(width: 64, height: 64), flipped: false) { r in NSColor.systemBlue.setFill(); r.fill(); return true }
    return NSWorkspace.shared.setIcon(on ? image : nil, forFile: url.path, options: [])
}

/// How long a file's resource fork is: -1 for none.
private func forkSize(_ url: URL) -> Int { getxattr(url.path, XATTR_RESOURCEFORK_NAME, nil, 0, 0, 0) }

/// Real icons from macOS, forks added once a lock has looked, and forks FileKey isn't allowed to read.
private func forkLateTests() {
    let dir = scratchFolder("forks-late")
    func path(_ name: String) -> URL { dir.appendingPathComponent(name) }
    func listing() -> [String] { ((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []).sorted() }
    func preflight(_ name: String) -> FileKeyError? { fileKeyError { try FileOps.preflightLock(path(name)) } }
    func deny(_ url: URL) -> Bool {
        let rule = Process()
        rule.executableURL = URL(fileURLWithPath: "/bin/chmod")
        rule.arguments = ["+a", "everyone deny readextattr", url.path]
        guard (try? rule.run()) != nil else { return false }
        rule.waitUntilExit()
        return rule.terminationStatus == 0
    }
    let text = makeFork([("TEXT", 128)])
    do {
        try bytes("real icon\n").write(to: path("real.txt"))
        try FileManager.default.createDirectory(at: path("Real"), withIntermediateDirectories: true)
        try bytes("r\n").write(to: path("Real/r.txt"))
        let iconSet = setIcon(path("real.txt"), true) && setIcon(path("Real"), true)
        let realSize = forkSize(path("real.txt"))
        let realOK = preflight("real.txt") == nil && preflight("Real") == nil
        let removed = setIcon(path("real.txt"), false)
        expect("LK-63 LK-20", "a custom icon macOS itself gives a file or a folder (as Finder's Get Info paste does) locks, and so does the empty fork it leaves once the icon is taken away",
               iconSet && realSize > 286 && realOK && removed && forkSize(path("real.txt")) == 286 && preflight("real.txt") == nil)

        try bytes("plain until it's read\n").write(to: path("late.txt"))
        let before = listing()
        var added = false
        let late = fileKeyError {
            _ = try FileOps.lock(path("late.txt"), identity: alice, progress: { p in
                if p.stage == .working, !added { added = setFork(path("late.txt"), text) }
            })
        }
        expect("LK-63", "a fork with data added to a file after a lock first looked (here, while it's read) still stops it, saying why, with nothing written",
               added && late?.code == "resource_fork" && late?.message.hasPrefix("late.txt keeps some of its data") == true && listing() == before)

        try FileManager.default.createDirectory(at: path("Race"), withIntermediateDirectories: true)
        try Data(repeating: 0x61, count: 100_000).write(to: path("Race/a.bin"))
        try bytes("b\n").write(to: path("Race/b.txt"))
        let before2 = listing()
        var addedB = false
        let race = fileKeyError {
            _ = try FileOps.lock(path("Race"), identity: alice, progress: { p in
                if p.stage == .zipping, p.done > 0, !addedB { addedB = setFork(path("Race/b.txt"), text) }
            })
        }
        expect("LK-63", "...and so does one added to a file in a folder while an earlier file is zipped, naming it",
               addedB && race?.code == "resource_fork" && race?.message.hasPrefix("Race contains b.txt, which keeps some of its data") == true
                   && listing() == before2)

        try FileManager.default.createDirectory(at: path("Race2"), withIntermediateDirectories: true)
        try bytes("a\n").write(to: path("Race2/a.txt"))
        try Data(repeating: 0x62, count: 3_000_000).write(to: path("Race2/b.bin"))
        let iconOnly = setFork(path("Race2/a.txt"), makeFork([("icns", -16455)]))
        let before5 = listing()
        var changedA = false
        let race2 = fileKeyError {
            _ = try FileOps.lock(path("Race2"), identity: alice, progress: { p in
                if p.stage == .zipping, p.done > 2, !changedA { changedA = setFork(path("Race2/a.txt"), text) }
            })
        }
        expect("LK-63", "...and so does a fork that gets data once its file is zipped, naming it (it's looked at once more when the whole folder is)",
               iconOnly && changedA && race2?.code == "resource_fork"
                   && race2?.message.hasPrefix("Race2 contains a.txt, which keeps some of its data") == true && listing() == before5)

        try bytes("old\n").write(to: path("denied.txt"))
        try bytes("plain\n").write(to: path("allowed.txt"))
        try FileManager.default.createDirectory(at: path("Denied"), withIntermediateDirectories: true)
        try bytes("old\n").write(to: path("Denied/old.txt"))
        try FileManager.default.createDirectory(at: path("Allowed"), withIntermediateDirectories: true)
        try bytes("plain\n").write(to: path("Allowed/plain.txt"))
        guard setFork(path("denied.txt"), text), setFork(path("Denied/old.txt"), text), deny(path("denied.txt")),
              deny(path("allowed.txt")), deny(path("Denied/old.txt")), deny(path("Allowed/plain.txt")) else {
            expect("LK-63", "access rules can be set in a temp folder", false)
            return
        }
        let single = preflight("denied.txt"), inFolder = preflight("Denied")
        let before3 = listing()
        let lockedDenied = errorCode { _ = try FileOps.lock(path("denied.txt"), identity: alice) }
        let untouched = listing() == before3
        expect("LK-63", "a file whose fork FileKey isn't allowed to read (an access rule) isn't locked, alone or in a folder, saying so, with nothing written",
               single?.code == "open_failed" && single?.message == "denied.txt: Permission denied"
                   && inFolder?.code == "open_failed" && inFolder?.message == "Denied contains old.txt, which FileKey isn't allowed to open"
                   && lockedDenied == "open_failed" && untouched)
        let lockedFile = try FileOps.lock(path("allowed.txt"), identity: alice)
        let lockedFolder = try FileOps.lock(path("Allowed"), identity: alice)
        expect("LK-63", "...but one with no fork under the same rule locks, alone and in a folder (macOS still says there's no fork)",
               preflight("allowed.txt") == nil && preflight("Allowed") == nil
                   && FileManager.default.fileExists(atPath: lockedFile.path) && FileManager.default.fileExists(atPath: lockedFolder.path))

        // On a network disk, which may say a fork is 0 bytes long when it couldn't look (so it says here, whatever's
        // there), every file is opened to see, before the passkey and once the folder's zipped.
        try FileManager.default.createDirectory(at: path("Remote"), withIntermediateDirectories: true)
        try bytes("old\n").write(to: path("Remote/old.txt"))
        try FileManager.default.createDirectory(at: path("Race3"), withIntermediateDirectories: true)
        try bytes("a\n").write(to: path("Race3/a.txt"))
        try Data(repeating: 0x62, count: 3_000_000).write(to: path("Race3/b.bin"))
        let remoteForks = setFork(path("Remote/old.txt"), text) && setFork(path("Race3/a.txt"), makeFork([("icns", -16455)]))
        FileOps.testRemoteDisk = true
        let remoteSingle = preflight("allowed.txt"), remoteDenied = preflight("Allowed"), remoteFork = preflight("Remote")
        let before4 = listing()
        var changed3 = false
        let race3 = fileKeyError {
            _ = try FileOps.lock(path("Race3"), identity: alice, progress: { p in
                if p.stage == .zipping, p.done > 2, !changed3 { changed3 = setFork(path("Race3/a.txt"), text) }
            })
        }
        FileOps.testRemoteDisk = false
        expect("LK-63", "...but not on a network disk, which may not say: there it isn't locked either, alone or in a folder, saying so before the passkey",
               remoteSingle?.code == "open_failed" && remoteSingle?.message == "allowed.txt: Permission denied"
                   && remoteDenied?.code == "open_failed" && remoteDenied?.message == "Allowed contains plain.txt, which FileKey isn't allowed to open")
        expect("LK-63", "...and there a fork the disk says is empty is looked at anyway: before the passkey, and once the folder's zipped, nothing written",
               remoteForks && remoteFork?.code == "resource_fork"
                   && remoteFork?.message.hasPrefix("Remote contains old.txt, which keeps some of its data") == true
                   && changed3 && race3?.code == "resource_fork"
                   && race3?.message.hasPrefix("Race3 contains a.txt, which keeps some of its data") == true && listing() == before4)
    } catch {
        expect("LK-63", "late forks can be tried in a temp folder (\(error))", false)
    }
}

// MARK: What lock itself refuses, and what a locked copy is called and may do

/// A Unix socket at `url` (bound from its folder, as socket paths are short), left there once closed.
private func makeSocket(at url: URL) -> Bool {
    let fd = socket(AF_UNIX, SOCK_STREAM, 0)
    guard fd >= 0 else { return false }
    defer { close(fd) }
    var addr = sockaddr_un()
    addr.sun_family = sa_family_t(AF_UNIX)
    let name = Array(url.lastPathComponent.utf8CString)
    guard name.count <= MemoryLayout.size(ofValue: addr.sun_path) else { return false }
    withUnsafeMutableBytes(of: &addr.sun_path) { raw in
        for (i, c) in name.enumerated() { raw[i] = UInt8(bitPattern: c) }
    }
    addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
    let saved = FileManager.default.currentDirectoryPath
    guard FileManager.default.changeCurrentDirectoryPath(url.deletingLastPathComponent().path) else { return false }
    defer { FileManager.default.changeCurrentDirectoryPath(saved) }
    return withUnsafePointer(to: &addr) { p in
        p.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) == 0 }
    }
}

/// Whether the item at `url` has access rules (ACL entries) of its own.
private func hasACL(_ url: URL) -> Bool {
    guard let acl = acl_get_file(url.path, ACL_TYPE_EXTENDED) else { return false }
    acl_free(UnsafeMutableRawPointer(acl))
    return true
}

private func mode(_ url: URL) -> mode_t {
    var st = stat()
    return stat(url.path, &st) == 0 ? st.st_mode & 0o7777 : 0
}

private func lockEdgeTests() {
    let dir = scratchFolder("edges")
    func path(_ name: String) -> URL { dir.appendingPathComponent(name) }
    func listing(_ d: URL) -> [String] { ((try? FileManager.default.contentsOfDirectory(atPath: d.path)) ?? []).sorted() }
    func refusal(_ name: String) -> FileKeyError? { fileKeyError { try FileOps.preflightLock(path(name)) } }
    /// What the lock itself throws for `name`, and whether the folder was left as it was.
    func lockRefusal(_ name: String) -> (code: String?, untouched: Bool) {
        let before = listing(dir)
        let code = errorCode { _ = try FileOps.lock(path(name), identity: alice) }
        return (code, listing(dir) == before)
    }
    func unlocked(_ url: URL) throws -> FileOps.Unlocked {
        try FileOps.unlock(url, namespaces: [site], resolveIdentity: { _ in alice })
    }
    do {
        // Already locked, by what's in it: under another name, and with a header this version can't read.
        try bytes("plain\n").write(to: path("plain.txt"))
        let locked = try FileOps.lock(path("plain.txt"), identity: alice)
        let data = try Data(contentsOf: locked)
        try data.write(to: path("renamed.bin"))
        var newer = data
        newer[5] = 7
        try newer.write(to: path("newer.dat"))
        expect("LK-02", "a locked file under another name is refused, by what's in it: \"renamed.bin is already encrypted\"",
               refusal("renamed.bin").map { $0.code == "already_locked" && $0.message == "renamed.bin is already encrypted" } == true)
        expect("LK-02", "...and so is one with a header this version can't read (an unknown kind of lock)",
               refusal("newer.dat")?.code == "already_locked")
        let again = lockRefusal("renamed.bin"), newerAgain = lockRefusal("newer.dat")
        expect("LK-02", "...the lock itself refuses both too, writing nothing",
               again.code == "already_locked" && again.untouched && newerAgain.code == "already_locked" && newerAgain.untouched)

        try bytes("FKSP\u{01}\u{01}\0\0a vault package").write(to: path("v.bin"))
        let vault = lockRefusal("v.bin")
        expect("LK-04", "a FileKey Vault package under any name is refused: \"v.bin is a FileKey Vault package\", nothing written",
               refusal("v.bin")?.message == "v.bin is a FileKey Vault package" && vault.code == "vault_package" && vault.untouched)

        for name in ["a.FILEKEY", "b.shared_filekey", "c.Shared.FileKey"] { try bytes("an original FileKey file").write(to: path(name)) }
        try bytes("FKEY\u{01}\u{02}").write(to: path("cut.filekey"))
        let old = lockRefusal("a.FILEKEY")
        expect("LK-05", "an original FileKey file, named .filekey, .shared_filekey or .shared.filekey in any case, is refused, nothing written",
               ["a.FILEKEY", "b.shared_filekey", "c.Shared.FileKey"].allSatisfy { refusal($0)?.code == "legacy_v1" }
                   && refusal("a.FILEKEY")?.message == "a.FILEKEY was encrypted with the original FileKey" && old.code == "legacy_v1" && old.untouched)
        expect("LK-05", "...but a .filekey with FileKey's magic, cut short in its header, is damaged: refused as already encrypted",
               refusal("cut.filekey")?.code == "already_locked")

        // Not a file or folder.
        let socketMade = makeSocket(at: path("s.sock"))
        expect("LK-06", "a socket is refused: \"s.sock isn't a regular file or folder\", nothing written",
               socketMade && refusal("s.sock")?.message == "s.sock isn't a regular file or folder" && lockRefusal("s.sock").code == "not_a_file"
                   && lockRefusal("s.sock").untouched)
        expect("LK-06", "...and so is a device (/dev/null)",
               fileKeyError { try FileOps.preflightLock(URL(fileURLWithPath: "/dev/null")) }.map { $0.code == "not_a_file" && $0.message == "null isn't a regular file or folder" } == true)

        try FileManager.default.createDirectory(at: path("Thing.app/Contents"), withIntermediateDirectories: true)
        expect("LK-07", "an app is refused: \"Thing.app is an app, library or other package, and FileKey can't encrypt those yet\"",
               refusal("Thing.app")?.message == "Thing.app is an app, library or other package, and FileKey can't encrypt those yet"
                   && lockRefusal("Thing.app").code == "package")
        try FileManager.default.createDirectory(at: path("Work/deep/Inner.app/Contents"), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: path("WorkLink").path, withDestinationPath: "Work")
        let inner = "Work contains Inner.app, an app, library or other package, and FileKey can't encrypt those yet"
        expect("LK-08", "a folder with an app deep inside is refused, naming it: \"\(inner)\"",
               refusal("Work").map { $0.code == "package" && $0.message == inner } == true)
        expect("LK-08", "...picked through a link to it too, and the lock itself writes nothing",
               refusal("WorkLink")?.code == "package" && lockRefusal("Work").untouched && lockRefusal("WorkLink").untouched)

        expect("LK-09", "the startup disk (/) is refused at once: \"FileKey can't encrypt a whole disk\"",
               fileKeyError { try FileOps.preflightLock(URL(fileURLWithPath: "/")) }.map { $0.code == "not_a_file" && $0.message == "FileKey can't encrypt a whole disk" } == true)

        try bytes("secret\n").write(to: path("secret.txt"))
        chmod(path("secret.txt").path, 0)
        let unreadable = lockRefusal("secret.txt")
        chmod(path("secret.txt").path, 0o600)
        expect("LK-10", "a file FileKey isn't allowed to read is refused: \"secret.txt: Permission denied\", nothing written",
               { chmod(path("secret.txt").path, 0); defer { chmod(path("secret.txt").path, 0o600) }; return refusal("secret.txt") }()
                   .map { $0.code == "open_failed" && $0.message == "secret.txt: Permission denied" } == true
                   && unreadable.code == "open_failed" && unreadable.untouched)
        let gone = fileKeyError { _ = try FileOps.lock(path("gone.txt"), identity: alice) }
        expect("LK-10", "...and one that's gone: \"gone.txt: No such file or directory\", from the check and from the lock",
               refusal("gone.txt")?.message == "gone.txt: No such file or directory" && gone?.code == "not_found"
                   && gone?.message == "gone.txt: No such file or directory")

        // Names.
        try bytes("KEY=1\n").write(to: path(".env"))
        let dotted = try FileOps.lock(path(".env"), identity: alice)
        expect("LK-11", "a name that starts with a dot (.env) locks to .env.filekey, hidden like the original",
               dotted.lastPathComponent == ".env.filekey")
        expect("LK-11", "...a name that's nothing once its bidi controls are gone gives file.filekey",
               FileOps.lockedName("\u{202E}\u{2066}", 1) == "file.filekey")
        let names = dir.appendingPathComponent("names", isDirectory: true)
        try FileManager.default.createDirectory(at: names, withIntermediateDirectories: true)
        let odd = names.appendingPathComponent("a\tb.txt ")
        try bytes("tab\n").write(to: odd)
        let oddLocked = try FileOps.lock(odd, identity: alice)
        try FileManager.default.removeItem(at: odd)
        let oddOut = try unlocked(oddLocked)
        expect("LK-14", "\"a<tab>b.txt \" is stored as \"a_b.txt\", and both the .filekey and the unlocked copy are named from that",
               oddLocked.lastPathComponent == "a_b.txt.filekey" && oddOut.output.lastPathComponent == "a_b.txt")

        // Never replacing what's there: with every number taken, nothing is replaced.
        let full = dir.appendingPathComponent("full", isDirectory: true)
        try FileManager.default.createDirectory(at: full, withIntermediateDirectories: true)
        try bytes("x\n").write(to: full.appendingPathComponent("x.bin"))
        for n in 1...999 { try bytes("taken \(n)").write(to: full.appendingPathComponent(FileOps.lockedName("x.bin", n))) }
        let noName = fileKeyError { _ = try FileOps.lock(full.appendingPathComponent("x.bin"), identity: alice) }
        let kept = (1...999).allSatisfy { n in
            (try? Data(contentsOf: full.appendingPathComponent(FileOps.lockedName("x.bin", n)))) == bytes("taken \(n)")
        }
        expect("LK-12", "with x.bin.filekey to x (999).bin.filekey all there, the lock fails (no unused file name) and replaces none of them",
               noName?.code == "write_failed" && noName?.message.hasPrefix("no unused file name in ") == true && kept
                   && listing(full).count == 1000)

        // Permissions and access rules.
        let perms = dir.appendingPathComponent("perms", isDirectory: true)
        try FileManager.default.createDirectory(at: perms, withIntermediateDirectories: true)
        try bytes("#!/bin/sh\n").write(to: perms.appendingPathComponent("tool.sh"))
        chmod(perms.appendingPathComponent("tool.sh").path, 0o4755)
        try FileManager.default.createDirectory(at: perms.appendingPathComponent("Private/sub"), withIntermediateDirectories: true)
        try bytes("p\n").write(to: perms.appendingPathComponent("Private/sub/p.txt"))
        chmod(perms.appendingPathComponent("Private").path, 0o700)
        let tool = try FileOps.lock(perms.appendingPathComponent("tool.sh"), identity: alice)
        let privateFolder = try FileOps.lock(perms.appendingPathComponent("Private"), identity: alice)
        expect("LK-15", "a 4755 file locks to a 0644 .filekey (no execute or special bits), and a 0700 folder to a 0600 one",
               mode(tool) == 0o644 && mode(privateFolder) == 0o600)
        let inherit = dir.appendingPathComponent("inherit", isDirectory: true)
        try FileManager.default.createDirectory(at: inherit, withIntermediateDirectories: true)
        let rule = Process()
        rule.executableURL = URL(fileURLWithPath: "/bin/chmod")
        rule.arguments = ["+a", "everyone allow read,write,file_inherit,directory_inherit", inherit.path]
        try rule.run()
        rule.waitUntilExit()
        try bytes("i\n").write(to: inherit.appendingPathComponent("i.txt"))
        try FileManager.default.createDirectory(at: inherit.appendingPathComponent("F"), withIntermediateDirectories: true)
        let inheritedFile = try FileOps.lock(inherit.appendingPathComponent("i.txt"), identity: alice)
        let inheritedFolder = try FileOps.lock(inherit.appendingPathComponent("F"), identity: alice)
        expect("LK-15", "in a folder whose access rules pass to new items, a locked file's and a locked folder's .filekey take none on",
               rule.terminationStatus == 0 && hasACL(inherit) && hasACL(inherit.appendingPathComponent("i.txt"))
                   && !hasACL(inheritedFile) && !hasACL(inheritedFolder))

        // A link or an alias to a file.
        let links = dir.appendingPathComponent("links", isDirectory: true)
        try FileManager.default.createDirectory(at: links.appendingPathComponent("elsewhere"), withIntermediateDirectories: true)
        let target = links.appendingPathComponent("elsewhere/Real.txt")
        try bytes("the real file\n").write(to: target)
        try FileManager.default.createSymbolicLink(atPath: links.appendingPathComponent("Link.txt").path, withDestinationPath: "elsewhere/Real.txt")
        let viaLink = try FileOps.lock(links.appendingPathComponent("Link.txt"), identity: alice)
        try FileManager.default.createDirectory(at: links.appendingPathComponent("out"), withIntermediateDirectories: true)
        try FileManager.default.moveItem(at: viaLink, to: links.appendingPathComponent("out/Link.txt.filekey"))
        let linkOut = try unlocked(links.appendingPathComponent("out/Link.txt.filekey"))
        expect("LK-27", "a symbolic link to a file locks the file it leads to, as Link.txt.filekey beside the link",
               viaLink.deletingLastPathComponent().path == links.path && viaLink.lastPathComponent == "Link.txt.filekey"
                   && (try? Data(contentsOf: linkOut.output)) == bytes("the real file\n"))
        let bookmark = try target.bookmarkData(options: .suitableForBookmarkFile, includingResourceValuesForKeys: nil, relativeTo: nil)
        let alias = links.appendingPathComponent("Alias")
        try URL.writeBookmarkData(bookmark, to: alias)
        let aliasBytes = try Data(contentsOf: alias)
        let viaAlias = try FileOps.lock(alias, identity: alice)
        try FileManager.default.moveItem(at: viaAlias, to: links.appendingPathComponent("out/Alias.filekey"))
        let aliasOut = try unlocked(links.appendingPathComponent("out/Alias.filekey"))
        expect("LK-27", "...while a Finder alias isn't followed: it locks as the alias file it is",
               viaAlias.lastPathComponent == "Alias.filekey" && (try? Data(contentsOf: aliasOut.output)) == aliasBytes && aliasBytes != bytes("the real file\n"))
    } catch {
        expect("LK-02", "lock's own refusals and names can be tried in a temp folder (\(error))", false)
    }
}

// MARK: Folders, progress and Stop

/// Every item under `root`: its path from there, and a file's bytes or a link's target ("dir" for a folder).
private func tree(_ root: URL) -> [String: String] {
    var out: [String: String] = [:]
    let fm = FileManager.default
    guard let all = fm.subpaths(atPath: root.path) else { return out }
    for rel in all {
        let path = root.appendingPathComponent(rel).path
        if let target = try? fm.destinationOfSymbolicLink(atPath: path) {
            out[rel] = "link:" + target
        } else if (try? fm.attributesOfItem(atPath: path)[.type] as? FileAttributeType) == .typeDirectory {
            out[rel] = "dir"
        } else {
            out[rel] = (try? Data(contentsOf: URL(fileURLWithPath: path))).map { $0.base64EncodedString() } ?? "?"
        }
    }
    return out
}

private func folderTripTests() {
    let dir = scratchFolder("folder")
    let folder = dir.appendingPathComponent("Trip")
    let fm = FileManager.default
    do {
        try fm.createDirectory(at: folder.appendingPathComponent("Sub/Deeper"), withIntermediateDirectories: true)
        try fm.createDirectory(at: folder.appendingPathComponent("Empty"), withIntermediateDirectories: true)
        try bytes("top\n").write(to: folder.appendingPathComponent("a.txt"))
        try bytes("hidden\n").write(to: folder.appendingPathComponent(".hidden"))
        try Data((0..<200_000).map { UInt8($0 % 251) }).write(to: folder.appendingPathComponent("Sub/Deeper/big.bin"))
        try bytes("").write(to: folder.appendingPathComponent("Sub/empty.txt"))
        try fm.createSymbolicLink(atPath: folder.appendingPathComponent("Sub/link").path, withDestinationPath: "../a.txt")
        let before = tree(folder)
        let locked = try FileOps.lock(folder, identity: alice)
        expect("LK-16", "a folder locks as one file, Trip.zip.filekey, next to it, and the folder stays",
               locked.lastPathComponent == "Trip.zip.filekey" && tree(folder) == before)
        let out = try FileOps.unlock(locked, namespaces: [site], resolveIdentity: { _ in alice })
        expect("UL-38 UL-27", "...and unlocks to the folder (beside the original, as Trip (2)), every file, hidden file, empty folder and link as it was",
               out.isFolder && out.zipReason == nil && out.output.lastPathComponent == "Trip (2)" && tree(out.output) == before)
        var st = stat()
        stat(out.output.appendingPathComponent("Sub/Deeper/big.bin").path, &st)
        let fileMode = st.st_mode & 0o7777
        stat(out.output.appendingPathComponent("Sub").path, &st)
        expect("UL-30", "...private: its folders 0700 and its files 0600",
               fileMode == 0o600 && st.st_mode & 0o7777 == 0o700)
    } catch {
        expect("LK-16", "a folder locks and unlocks in a temp folder (\(error))", false)
    }
}

/// A folder's zip on a network disk: file servers settle the time of a file's last write up to seconds after it, so the
/// zip's moves while FileKey reads it back. Here the Mac's own disk plays one, and the test moves the zip's time.
private func networkZipTests() {
    let dir = scratchFolder("network")
    let folder = dir.appendingPathComponent("Fo"), ledger = dir.appendingPathComponent("ledger")
    /// Lock the folder with its zip in a temp folder, as on a disk that doesn't clone files, and move the zip's time once
    /// some of it has been read back.
    func lock(remote: Bool) -> (locked: URL?, code: String?, moved: Bool) {
        FileOps.scratchLedger = ledger // where to find the temp folder
        FileOps.testNoClone = true
        FileOps.testRemoteDisk = remote
        defer {
            FileOps.scratchLedger = nil
            FileOps.testNoClone = false
            FileOps.testRemoteDisk = false
        }
        var locked: URL?, moved = false
        let code = errorCode {
            locked = try FileOps.lock(folder, identity: alice, progress: { p in
                guard p.stage == .working, p.done > 0, !moved else { return }
                let later = timeval(tv_sec: time(nil) + 2, tv_usec: 0)
                for entry in try FileManager.default.contentsOfDirectory(at: ledger, includingPropertiesForKeys: nil) {
                    guard let record = FileOps.LedgerEntry(try String(contentsOf: entry, encoding: .utf8)) else { continue }
                    if utimes(record.path + "/folder.zip", [later, later]) == 0 { moved = true }
                }
            })
        }
        return (locked, code, moved)
    }
    do {
        try FileManager.default.createDirectory(at: ledger, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("sub"), withIntermediateDirectories: true)
        try Data(repeating: 0x61, count: 3 * FK.chunkSize).write(to: folder.appendingPathComponent("sub/x.bin"))
        let before = tree(folder)
        let local = lock(remote: false)
        let nothing = (try FileManager.default.contentsOfDirectory(atPath: dir.path)).sorted() == ["Fo", "ledger"]
        let remote = lock(remote: true)
        var back: URL?
        if let locked = remote.locked {
            try FileManager.default.moveItem(at: folder, to: dir.appendingPathComponent("original"))
            back = try FileOps.unlock(locked, namespaces: [site], resolveIdentity: { _ in alice }).output
        }
        expect("LK-41", "a folder locks on a network disk, whose server settles the time of its zip's last write while FileKey reads the zip back, and unlocks whole",
               remote.moved && remote.code == nil && back.map { tree($0) == before } == true)
        expect("LK-41", "...while on a disk attached to the Mac, where only a change moves it, the same is refused, with nothing saved",
               local.moved && local.code == "source_changed" && local.locked == nil && nothing)
        let left = try FileManager.default.contentsOfDirectory(atPath: ledger.path)
        expect("LK-41", "...and no temp folder is left either way", left.isEmpty)
    } catch {
        expect("LK-41", "a folder can be locked with its zip in a temp folder (\(error))", false)
    }
}

/// A server may refuse to change permissions and keep to access rules of its own (a NAS or a Windows share can be set up
/// so). Here the Mac's own disk plays one, with temp folders as on a disk that doesn't clone files, and refuses too as a
/// disk attached to the Mac, which has to take them.
private func refusedPermissionTests() {
    let dir = scratchFolder("modes")
    let fm = FileManager.default
    let file = dir.appendingPathComponent("x.txt"), folder = dir.appendingPathComponent("Fo"), out = dir.appendingPathComponent("out")
    func names(_ d: URL) -> [String] { ((try? fm.contentsOfDirectory(atPath: d.path)) ?? []).sorted() }
    func refusing<T>(remote: Bool, _ body: () throws -> T) rethrows -> T {
        FileOps.testNoClone = true
        FileOps.testRefuseModes = true
        FileOps.testRemoteDisk = remote
        defer {
            FileOps.testNoClone = false
            FileOps.testRefuseModes = false
            FileOps.testRemoteDisk = false
        }
        return try body()
    }
    func unlock(_ url: URL) throws -> URL { try FileOps.unlock(url, namespaces: [site], resolveIdentity: { _ in alice }).output }
    do {
        try fm.createDirectory(at: folder.appendingPathComponent("sub"), withIntermediateDirectories: true)
        try fm.createDirectory(at: out, withIntermediateDirectories: true)
        try bytes("one\n").write(to: file)
        try bytes("two\n").write(to: folder.appendingPathComponent("sub/run.sh"))
        chmod(folder.appendingPathComponent("sub/run.sh").path, 0o755)
        let before = tree(folder), items = names(dir)

        let own = refusing(remote: false) {
            (fileKeyError { _ = try FileOps.lock(file, identity: alice) }, fileKeyError { _ = try FileOps.lock(folder, identity: alice) })
        }
        expect("LK-15", "a disk of the Mac's own that won't take a locked copy's permissions fails the lock, a file's and a folder's, with nothing saved",
               own.0?.code == "write_failed" && own.0?.message == "can't set permissions: Permission denied"
                   && own.1?.code == "write_failed" && names(dir) == items)
        let made = try? refusing(remote: true) { () -> (file: URL, folder: URL) in
            for url in [file, folder] {
                let locked = try FileOps.lock(url, identity: alice)
                try fm.moveItem(at: locked, to: out.appendingPathComponent(locked.lastPathComponent))
            }
            return (try unlock(out.appendingPathComponent("x.txt.filekey")), try unlock(out.appendingPathComponent("Fo.zip.filekey")))
        }
        expect("LK-41 UL-56", "...while on a network disk whose server refuses, a file and a folder lock and unlock whole, nothing else left",
               made.flatMap { try? Data(contentsOf: $0.file) } == bytes("one\n") && made.map { tree($0.folder) } == before
                   && names(out) == ["Fo", "Fo.zip.filekey", "x.txt", "x.txt.filekey"] && names(dir) == items)

        // A temp folder others could open, first by its permissions (0755), then by an access rule that lets everyone in.
        // On a disk of the Mac's own, at the top of a network one, and beside the result there: what stops it, if anything.
        let shared = dir.appendingPathComponent("shared")
        try fm.createDirectory(at: shared, withIntermediateDirectories: true)
        func refusals() -> [String?] {
            let fd = open(shared.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
            defer { close(fd) }
            return [(false, true), (true, false), (true, true)].map { remote, besideResult in
                refusing(remote: remote) { fileKeyError { try FileOps.makePrivate(fd, besideResult: besideResult) } }?.message
            }
        }
        chmod(shared.path, 0o755)
        let byMode = refusals()
        chmod(shared.path, 0o700)
        let rule = Process()
        rule.executableURL = URL(fileURLWithPath: "/bin/chmod")
        rule.arguments = ["+a", "everyone allow list,search", shared.path]
        try rule.run()
        rule.waitUntilExit()
        let byRule = refusals()
        let refused = "can't make a private folder: Permission denied"
        let inherited = "can't make a private folder because it inherited access rules that couldn't be removed"
        let modeOK = byMode == [refused, refused, nil], ruleOK = byRule == [inherited, inherited, nil]
        expect("LK-36", "a temp folder that can't be made private isn't used, whether its permissions or its access rules stay, except beside the result on a network disk",
               modeOK && ruleOK && rule.terminationStatus == 0 && hasACL(shared))
    } catch {
        expect("LK-15", "a disk that refuses permissions can be tried in a temp folder (\(error))", false)
    }
}

/// The launch cleanup on a network disk, where others can put things in a temp folder FileKey left, and where a link made on
/// the server in its place looks like an ordinary folder. Here the Mac's own disk plays one.
private func networkCleanupTests() {
    let dir = scratchFolder("leftovers")
    let ledger = dir.appendingPathComponent("ledger")
    let fm = FileManager.default
    func names(_ d: URL) -> [String] { ((try? fm.contentsOfDirectory(atPath: d.path)) ?? []).sorted() }
    let everything = ["pending", "._pending", "folder.zip", "folder/sub/a.txt"]
    /// A launch's cleanup.
    func sweep() -> String {
        FileOps.scratchLedger = ledger
        FileOps.testRemoteDisk = true
        defer {
            FileOps.scratchLedger = nil
            FileOps.testRemoteDisk = false
        }
        return FileOps.sweepAbandonedScratch().summary
    }
    /// Change an item's access rules, with chmod's own words.
    func rules(_ item: URL, _ change: [String]) throws -> Bool {
        let chmod = Process()
        chmod.executableURL = URL(fileURLWithPath: "/bin/chmod")
        chmod.arguments = change + [item.path]
        try chmod.run()
        chmod.waitUntilExit()
        return chmod.terminationStatus == 0
    }
    /// A temp folder as a crash could leave it, holding `items` (`shut` is one that can't be looked at); then a launch's
    /// cleanup.
    func cleanUp(_ items: [String], shut: String? = nil) throws -> (folder: URL, summary: String) {
        let left = dir.appendingPathComponent(".filekey-scratch-\(UUID().uuidString)")
        for item in items {
            let file = left.appendingPathComponent(item)
            try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try bytes("x").write(to: file)
        }
        if let shut, try !rules(left.appendingPathComponent(shut), ["+a", "everyone deny readattr"]) { throw FileKeyError("chmod") }
        // Another launch's entry (process 1 isn't FileKey), for a folder with another number then.
        let volume = FileOps.volumeIdentity(left.path).map { Data($0.utf8).hex } ?? "-"
        try bytes("1 1 1 1 \(volume)\n\(left.path)").write(to: ledger.appendingPathComponent(String(repeating: "e", count: 32)))
        return (left, sweep())
    }
    do {
        try fm.createDirectory(at: ledger, withIntermediateDirectories: true)
        let own = try cleanUp(everything)
        expect("UL-61", "a temp folder a crash left on a network disk goes with all FileKey makes in one, whatever number the server gives it now",
               own.summary == "removed=1" && !fm.fileExists(atPath: own.folder.path) && names(ledger).isEmpty)
        let shared = try cleanUp(everything + ["done", "notes.txt", "theirs/b.txt"])
        expect("UL-61", "...but anything else in it stays (what FileKey only makes on this Mac's disks too), and the folder with it, as that's someone else's",
               shared.summary == "removed=0 refused=1" && names(shared.folder) == ["done", "notes.txt", "theirs"]
                   && names(shared.folder.appendingPathComponent("theirs")) == ["b.txt"] && names(ledger).isEmpty)
        // The server won't say what one of them is.
        let part = try cleanUp(everything, shut: "folder.zip")
        let kept = names(part.folder) == ["folder.zip"] && names(ledger).count == 1
        expect("UL-61", "...and one that can't be looked at doesn't keep the rest, unencrypted files included, from going",
               part.summary == "removed=0 kept=1 errno=13" && kept)
        let open = try rules(part.folder.appendingPathComponent("folder.zip"), ["-N"])
        expect("UL-61", "...it goes at a later launch, once it can be, and the folder with it",
               open && kept && sweep() == "removed=1" && !fm.fileExists(atPath: part.folder.path) && names(ledger).isEmpty)
        // Someone's own folder in its place, with names FileKey uses for other kinds of items.
        let alike = try cleanUp(["pending/a.txt", "done/b.txt", "folder.zip/c.txt", "._folder/d.txt", "folder"])
        expect("UL-61", "...and so does an item with a name of FileKey's that isn't the kind it makes: only what's in a folder named \"folder\" goes",
               alike.summary == "removed=0 refused=1" && names(alike.folder) == ["._folder", "done", "folder", "folder.zip", "pending"]
                   && ["pending/a.txt", "done/b.txt", "folder.zip/c.txt", "._folder/d.txt"].allSatisfy {
                       fm.fileExists(atPath: alike.folder.appendingPathComponent($0).path)
                   })
    } catch {
        expect("UL-61", "a leftover temp folder can be made in a temp folder (\(error))", false)
    }
}

/// What the launch cleanup makes of the ledger's own folder: records, named as FileKey names them, and anything else.
private func ledgerFolderTests() {
    let dir = scratchFolder("records")
    let ledger = dir.appendingPathComponent("ledger"), fm = FileManager.default
    /// A name FileKey gives a record: 32 hex digits.
    func recordName(_ digit: String) -> URL { ledger.appendingPathComponent(String(repeating: digit, count: 32)) }
    do {
        try fm.createDirectory(at: ledger.appendingPathComponent("theirs"), withIntermediateDirectories: true)
        try bytes("mine").write(to: dir.appendingPathComponent("outside.txt"))
        try bytes("mine").write(to: ledger.appendingPathComponent("notes.txt"))
        try bytes("1 1 1 1 -\n/x").write(to: ledger.appendingPathComponent("a copy")) // reads as a record, but isn't one
        try bytes("mine").write(to: ledger.appendingPathComponent("theirs/a.txt"))
        try fm.createDirectory(at: recordName("a"), withIntermediateDirectories: false)
        try bytes("mine").write(to: recordName("a").appendingPathComponent("b.txt"))
        try fm.createSymbolicLink(at: recordName("b"), withDestinationURL: dir.appendingPathComponent("outside.txt"))
        try bytes("cut sho").write(to: recordName("c"))
        let shut = recordName("d")
        try bytes("1 1 1 1 -\n/x").write(to: shut)
        chmod(shut.path, 0)
        FileOps.scratchLedger = ledger
        defer { FileOps.scratchLedger = nil }
        let report = FileOps.sweepAbandonedScratch()
        let left = Set(try fm.contentsOfDirectory(atPath: ledger.path))
        expect("LK-55", "in the ledger's folder the sweep takes only FileKey's records: files, folders and links that aren't stay as they are",
               left.isSuperset(of: ["notes.txt", "a copy", "theirs", recordName("a").lastPathComponent, recordName("b").lastPathComponent])
                   && fm.fileExists(atPath: ledger.appendingPathComponent("theirs/a.txt").path)
                   && fm.fileExists(atPath: recordName("a").appendingPathComponent("b.txt").path)
                   && fm.fileExists(atPath: dir.appendingPathComponent("outside.txt").path))
        expect("LK-55 LK-57", "...one too damaged to read as a record goes, and one that can't be read yet is kept for a later launch",
               report.summary == "removed=0 refused=1 kept=1" && !left.contains(recordName("c").lastPathComponent)
                   && left.contains(shut.lastPathComponent))
    } catch {
        expect("LK-55", "a ledger folder can be made in a temp folder (\(error))", false)
    }
}

private func progressTests() {
    let dir = scratchFolder("progress")
    let file = dir.appendingPathComponent("big.bin")
    let size = 5 * FK.chunkSize + 123
    var seen: [FileOps.Progress] = []
    do {
        try Data(count: size).write(to: file)
        _ = try FileOps.lock(file, identity: alice, progress: { seen.append($0) })
        let work = seen.filter { $0.stage == .working }
        expect("LK-59", "a lock reports how far it has got as it goes: more each time, out of the file's size, up to all of it",
               work.count >= 5 && zip(work, work.dropFirst()).allSatisfy { $0.done <= $1.done }
                   && work.allSatisfy { $0.total == UInt64(size) } && work.last?.done == UInt64(size))
        seen = []
        let folder = dir.appendingPathComponent("Fo")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data(count: 3 * FK.chunkSize).write(to: folder.appendingPathComponent("x.bin"))
        _ = try FileOps.lock(folder, identity: alice, progress: { seen.append($0) })
        let firstWork = seen.firstIndex { $0.stage == .working } ?? 0
        expect("LK-60", "...a folder first says it's being looked through (nothing to count yet), then zipped, then locked",
               seen.first.map { $0.stage == .zipping && $0.total == 0 } == true
                   && seen.contains { $0.stage == .zipping && $0.total == UInt64(3 * FK.chunkSize) }
                   && firstWork > 0 && seen[..<firstWork].allSatisfy { $0.stage == .zipping })
    } catch {
        expect("LK-59", "a lock reports its progress (\(error))", false)
    }
}

private func stopTests() {
    let dir = scratchFolder("stop")
    let file = dir.appendingPathComponent("long.bin")
    let flag = CancelFlag()
    do {
        try Data(count: 8 * FK.chunkSize).write(to: file)
        let code = errorCode {
            _ = try FileOps.lock(file, identity: alice, cancel: flag, progress: { p in
                if p.stage == .working, p.done > 0 { flag.cancel() }
            })
        }
        expect("LK-45 AP-55", "Stop during a lock ends it at the next chunk (cancelled), and nothing is saved: no .filekey, nothing left behind",
               code == "cancelled" && (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) == ["long.bin"])
        let locked = try FileOps.lock(file, identity: alice)
        let again = CancelFlag()
        let ucode = errorCode {
            _ = try FileOps.unlock(locked, namespaces: [site], resolveIdentity: { _ in alice }, cancel: again, progress: { p in
                if p.done > 0 { again.cancel() }
            })
        }
        expect("UL-57 AP-55", "...and so does Stop during an unlock: only the original and the locked file are there",
               ucode == "cancelled" && (try? FileManager.default.contentsOfDirectory(atPath: dir.path).sorted()) == ["long.bin", "long.bin.filekey"])
        let early = CancelFlag()
        early.cancel()
        expect("LK-45 UL-57", "...a request stopped before its work starts writes nothing at all",
               errorCode { _ = try FileOps.lock(file, identity: alice, cancel: early) } == "cancelled"
                   && errorCode { _ = try FileOps.unlock(locked, namespaces: [site], resolveIdentity: { _ in alice }, cancel: early) } == "cancelled"
                   && (try? FileManager.default.contentsOfDirectory(atPath: dir.path).sorted()) == ["long.bin", "long.bin.filekey"])
    } catch {
        expect("LK-45", "Stop can be tried in a temp folder (\(error))", false)
    }
}

// MARK: A file only in the cloud

/// The rules for a file that comes down from the cloud as it's read, on made-up file states (a real one takes a cloud
/// folder's own software: checklist 14).
private func cloudTests() {
    var here = stat()
    here.st_size = 4096
    here.st_mtimespec = timespec(tv_sec: 1_700_000_000, tv_nsec: 5)
    here.st_ctimespec = timespec(tv_sec: 1_700_000_100, tv_nsec: 7)
    var cloud = here
    cloud.st_flags |= UInt32(SF_DATALESS)
    expect("LK-32", "a file only in the cloud is told apart by its dataless flag, so it's brought down before anything goes by its times",
           isDataless(cloud) && !isDataless(here))
    var edited = here
    edited.st_ctimespec.tv_sec += 1 // written in place, its modification time put back
    var grown = here
    grown.st_size += 1
    var touched = here
    touched.st_mtimespec.tv_nsec += 1
    expect("LK-32 LK-30", "once it's here, a change made in place is caught, even with its modification time put back (its status-change time moved)",
           FileSource.sameState(here, here, checksChangeTime: true) && !FileSource.sameState(here, edited, checksChangeTime: true)
               && !FileSource.sameState(here, grown, checksChangeTime: true) && !FileSource.sameState(here, touched, checksChangeTime: true))
    expect("LK-32", "...but one still only partly here goes by its size and modification time alone (README known gap)",
           FileSource.sameState(here, edited, checksChangeTime: false) && !FileSource.sameState(here, grown, checksChangeTime: false)
               && !FileSource.sameState(here, touched, checksChangeTime: false))
    let dir = scratchFolder("cloud")
    let file = dir.appendingPathComponent("here.txt")
    do {
        try bytes("already here\n").write(to: file)
        let source = try FileSource(url: file)
        var st = stat()
        stat(file.path, &st)
        expect("LK-32", "a file that's already here opens as it is, and reads as unchanged with its status-change time gone by",
               FileSource.sameState(source.opened, st, checksChangeTime: true) && (try? source.checkUnchanged("here.txt")) != nil)
    } catch {
        expect("LK-32", "a file that's already here can be opened in a temp folder (\(error))", false)
    }
}

// MARK: A folder looked at again

/// What counts as a change between two looks at a folder, on made-up states.
private func folderLookTests() {
    var first = stat()
    first.st_ino = 7
    first.st_size = 4096
    first.st_mtimespec = timespec(tv_sec: 1_700_000_000, tv_nsec: 5)
    var resized = first
    resized.st_size = 0
    var touched = first
    touched.st_mtimespec.tv_nsec += 1
    let line = FileOps.digestLine
    expect("LK-30", "a folder whose own size is another one on the next look (NTFS-3G does that) hasn't changed, while a file or a link of another size has, and so has a folder with another time",
           line(.folder, first) == line(.folder, resized) && line(.file, first) != line(.file, resized)
               && line(.link, first) != line(.link, resized) && line(.folder, first) != line(.folder, touched))
}
