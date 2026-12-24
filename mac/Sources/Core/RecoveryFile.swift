// Recovery files: a passkey's recovery code kept in an ordinary suite 0x02 file that a second passkey, the backup key,
// opens (Recovery > Set Up a Backup Key… in the app). Someone who loses their passkey opens the file with the
// backup key, and the code in it opens everything the passkey did. Nothing about the format changes: the file is an
// ordinary self-encrypted file, marked by the metadata extra "filekey.recovery-code" (SPEC 4.6.6), whose value is the
// code in its fkeyrec1 form. Its contents are text for people, with the 24 words on a line of their own, so an app
// that doesn't know the extra (filekey.app, an older FileKey for Mac) still gives them the code.
//
// FileKey for Mac never writes a recovery file's code in plain form: it builds the file in memory, writes it into a
// file with no name, checks it with a fresh answer from the backup key, and only then names it, in one step that
// never replaces a file. Decrypting one shows the code in a window instead of saving the text.
import CryptoKit
import Foundation

/// What a recovery file holds, once FileKey has checked it: the identity its code restores (the main passkey's),
/// and that code's 24 words.
public struct RecoveryFileContents: @unchecked Sendable {
    public let identity: Identity
    public let words: String
}

extension FileOps {
    /// The metadata extra that marks a recovery file. Its value is the code in its fkeyrec1 form, as UTF-8.
    public static let recoveryCodeKey = "filekey.recovery-code"
    /// The most a recovery file's contents can be. FileKey's own are well under 1 KiB.
    static let recoveryFileLimit = 4096
    /// The name stored in a recovery file, which it's saved under with .filekey added (and a number when that's taken).
    public static let recoveryFileName = "FileKey recovery code.txt"

    static let recoveryDamaged = FileKeyError("recovery_damaged", "it's a recovery file, but it's damaged")
    static let recoveryFolderRefused = FileKeyError(
        "recovery_folder", "FileKey can't save a recovery file there. Choose a folder on this Mac; you can copy the file to the drive afterward")

    /// A recovery file's contents: text for people, LF line endings, ending with one. Only the words line is fixed
    /// for good (24 lowercase words, single spaces, a line of its own); the other lines may change between versions.
    public static func recoveryFileText(words: String, passkeyCode: String) -> String {
        """
        FileKey recovery code
        For the passkey with code \(passkeyCode)

        \(words)

        To use it, open FileKey for Mac and choose Recovery > Decrypt with Recovery Code, or open the offline recovery tool at filekey.app/recover.html, and type in these 24 words.
        Then delete this file. Anyone who reads it can open everything encrypted with that passkey.

        """
    }

    /// Whether a file whose head and metadata `opened` holds is marked as a recovery file: suite 0x02, with the extra.
    /// Which key opened it doesn't matter (a passkey, or a recovery code): only someone holding that key could make it.
    public static func isRecoveryFile(_ opened: OpenedFile) -> Bool {
        opened.suite == FK.suiteSelf && opened.metadata.extras.contains { $0.key.utf8.elementsEqual(recoveryCodeKey.utf8) }
    }

    /// Open a recovery file in memory with `identity` (a backup key's), writing nothing: the code it holds. It throws as
    /// an unlock would when `identity` doesn't open it, and not_recovery_file when it opens but isn't one.
    public static func openRecoveryFile(_ url: URL, namespaces: [Namespace], identity: Identity,
                                        cancel: CancelFlag? = nil) throws -> RecoveryFileContents {
        try cancel?.check()
        try requireLocked(url)
        let src = try FileSource(url: url)
        let opened = try openHead(source: src, namespaces: namespaces, resolveIdentity: { _ in identity })
        guard isRecoveryFile(opened) else { throw FileKeyError("not_recovery_file", "\(display(url)) isn't a recovery file") }
        return try readRecoveryFile(src, opened, namespaces: namespaces, cancel: cancel)
    }

    /// Read a marked file's contents into memory and check them, before anything is written: at most 4 KiB,
    /// authenticated to the end; UTF-8 with LF line endings and no carriage return anywhere; the extra a strict fkeyrec1
    /// code (version 1) for this file's own site; and exactly one line of the contents that code's 24 words. Anything
    /// else: recovery_damaged. A stop still stops it, and a disk that can't read it says so (read_failed).
    static func readRecoveryFile(_ src: ByteSource, _ opened: OpenedFile, namespaces: [Namespace], cancel: CancelFlag?) throws -> RecoveryFileContents {
        guard let value = opened.metadata.extras.first(where: { $0.key.utf8.elementsEqual(recoveryCodeKey.utf8) })?.value,
              opened.metadata.originalSize <= UInt64(recoveryFileLimit),
              let code = decodeUTF8Strict(value),
              code.utf8.count == 74, code.utf8.starts(with: "\(RecoveryCode.hrp)1".utf8),
              code.utf8.allSatisfy({ !(0x41...0x5A).contains($0) })
        else { throw recoveryDamaged }
        var masterPrk: Data
        let codeSite: Namespace
        do {
            (masterPrk, codeSite) = try RecoveryCode.fromBech32m(code, namespaces: namespaces)
        } catch {
            throw recoveryDamaged
        }
        defer { wipe(&masterPrk) }
        guard codeSite.rpId == opened.namespace.rpId else { throw recoveryDamaged }
        var text = Data()
        defer { wipe(&text) }
        do {
            try readPayload(source: src, opened: opened, progress: { _ in try cancel?.check() }, write: { chunk in
                guard text.count + chunk.count <= recoveryFileLimit else { throw recoveryDamaged }
                text.append(chunk)
            })
        } catch let e as FileKeyError where e.code == "cancelled" || e.code == "read_failed" {
            throw e
        } catch {
            throw recoveryDamaged
        }
        let words = try RecoveryCode.bip39(masterPrk)
        let wordsLine = Data(words.utf8)
        // LF line endings only: a carriage return anywhere (CRLF, or a lone one) makes it damaged.
        guard decodeUTF8Strict(text) != nil, !text.contains(0x0D),
              text.split(separator: 0x0A, omittingEmptySubsequences: false).filter({ $0.elementsEqual(wordsLine) }).count == 1
        else { throw recoveryDamaged }
        return RecoveryFileContents(identity: try Identity.fromMasterPrk(masterPrk, namespace: codeSite), words: words)
    }

    /// A folder chosen for a recovery file, checked before any passkey is asked for: on a disk where FileKey writes a
    /// file with no name and then names it in one step that never replaces a file (APFS). Elsewhere (often a USB drive
    /// or a network folder) it's refused: FileKey's way of writing there can't promise that.
    public final class RecoveryFolder {
        let dest: Destination
        public var url: URL { dest.url }

        init(_ dest: Destination) { self.dest = dest }
    }

    public static func recoveryFolder(_ url: URL) throws -> RecoveryFolder {
        let fd = open(url.path, O_SEARCH | O_DIRECTORY | O_CLOEXEC)
        guard fd >= 0 else {
            let e = errno
            throw FileKeyError(e == ENOENT ? "not_found" : "open_failed", "\(display(url)): \(posixMessage(e))")
        }
        let apfs = clones(fd: fd) == true && diskKind(fd: fd) == "apfs"
        let dest = Destination(url: url, fd: fd, clones: !forceTempScratch && !testNoClone && apfs)
        guard dest.clones, !takesFilesNotFolders(fd) else { throw recoveryFolderRefused }
        return RecoveryFolder(dest)
    }

    /// A recovery file written into a file with no name in its folder, not yet named. A crash leaves nothing of it, and
    /// neither does letting go of it before it's named.
    public final class StagedRecoveryFile {
        let staged: Staged
        let folder: RecoveryFolder

        init(_ staged: Staged, in folder: RecoveryFolder) {
            self.staged = staged
            self.folder = folder
        }

        /// Read the file back from disk and open it with `identity` (the backup key's fresh answer): it must be a
        /// recovery file whose code restores `main`. Throws recovery_check otherwise (another key, a damaged write), or
        /// read_failed when the disk can't read it back, which says nothing about the key.
        public func check(with identity: Identity, holds main: Identity, namespaces: [Namespace]) throws {
            let src = try FileSource(fd: staged.fd)
            let contents: RecoveryFileContents
            do {
                let opened = try openHead(source: src, namespaces: namespaces, resolveIdentity: { _ in identity })
                guard FileOps.isRecoveryFile(opened) else { throw FileOps.recoveryDamaged }
                contents = try FileOps.readRecoveryFile(src, opened, namespaces: namespaces, cancel: nil)
            } catch let e as FileKeyError where e.code == "read_failed" {
                throw e
            } catch {
                throw FileKeyError("recovery_check", "the backup key's answer doesn't open the file just written (\((error as? FileKeyError)?.code ?? "other"))")
            }
            var a = contents.identity.masterPrkBytes, b = main.masterPrkBytes
            defer {
                wipe(&a)
                wipe(&b)
            }
            guard constantTimeEquals(a, b) else { throw FileKeyError("recovery_check", "the file holds another passkey's code") }
        }

        /// Give it its name in the folder: FileKey recovery code.txt.filekey, or the first numbered one that's free.
        /// One step that fails rather than replace a file, never the fallback some disks need. This is the commit
        /// point: once it returns, the file stays.
        public func publish(cancel: CancelFlag?) throws -> URL {
            try staged.publish(mode: 0o600, cancel: cancel, name: { FileOps.lockedName(FileOps.recoveryFileName, $0) }, exclusiveOnly: true)
        }

        // There's no way to let go of it early: the unnamed file closes (and, unnamed, is gone) when the last hold on
        // this goes, so work still using it off the main thread never reads a descriptor that's been closed and reused.
    }

    /// Write a recovery file holding `main`'s code, encrypted for `backup`, into a file with no name in `folder`. The
    /// words exist in plain form only in memory, and only for as long as this takes.
    public static func stageRecoveryFile(in folder: RecoveryFolder, main: Identity, backup: Identity,
                                         saltForTest: Data? = nil, createdForTest: UInt64? = nil) throws -> StagedRecoveryFile {
        guard let staged = try Staged(in: folder.dest) else { throw recoveryFolderRefused }
        do {
            let bytes = try recoveryFileBytes(main: main, backup: backup, saltForTest: saltForTest, createdForTest: createdForTest)
            try fill(staged.fd, cancel: nil, what: folder.url.path) { write in try write(bytes) }
        } catch {
            staged.finish()
            throw error
        }
        return StagedRecoveryFile(staged, in: folder)
    }

    /// A recovery file's bytes, built in memory: for the tests and fkcli, which check what the app writes.
    public static func recoveryFileBytes(main: Identity, backup: Identity, saltForTest: Data? = nil, createdForTest: UInt64? = nil) throws -> Data {
        var m = main.masterPrkBytes
        defer { wipe(&m) }
        let code = try RecoveryCode.bech32m(m, namespace: main.namespace)
        var text = Data(recoveryFileText(words: try RecoveryCode.bip39(m), passkeyCode: main.fingerprint.display).utf8)
        defer { wipe(&text) }
        let meta = Metadata(filename: recoveryFileName, mimeType: "text/plain",
                            createdAtUnixMs: createdForTest ?? UInt64(Date().timeIntervalSince1970 * 1000),
                            extras: [(recoveryCodeKey, Data(code.utf8))])
        var out = Data()
        try selfEncrypt(identity: backup, source: DataSource(text), metadata: meta, saltForTest: saltForTest, write: { out.append($0) })
        return out
    }
}
