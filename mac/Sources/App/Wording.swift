// What FileKey says in its windows: the progress window's rows and the lines of its report and of the Logs window,
// worked out apart from the windows and the work, so the unit tests (Tests/Unit) can check them on their own.
import Foundation

enum Wording {
    /// Why a setup ended because the person said no: Cancel, or closing the window.
    static let setupCancelled = "Passkey setup was cancelled"
    /// The time limit ran out while Continue waited, so the sheet never opened: nobody clicked it, or (rarely)
    /// it was clicked but FileKey wasn't in front yet.
    static let continueNotClicked = "Continue wasn't clicked in time"
    static let neverInFront = "FileKey didn't come to the front in time"

    /// Why a key step ended without a key, in words; `what` says what didn't happen, and `limit` is how long the
    /// sheet had. A known reason goes after "because"; anything else (Apple's errors, mostly) follows as a sentence
    /// of its own.
    static func keyFailure(_ error: Error, _ what: String, limit: TimeInterval) -> String {
        let code = (error as? FileKeyError)?.code
        if code == "cancelled", (error as? FileKeyError)?.message == setupCancelled {
            return "\(what) because passkey setup was cancelled."
        }
        if code == "timeout" {
            let span = limit == 60 ? "a minute" : String(format: "%g seconds", limit)
            switch (error as? FileKeyError)?.message {
            case continueNotClicked:
                return "\(what) because the Continue button wasn't clicked within \(span)."
            case neverInFront:
                return "\(what) because the passkey prompt couldn't open within \(span)."
            default: break
            }
            return "\(what) because the passkey prompt closed after \(span) with no answer."
        }
        if code == "cancelled" || passkeyWasCancelled(error) {
            return "\(what) because the passkey prompt was cancelled."
        }
        return "\(what). \(errorSentence(error))"
    }

    /// The progress window's bottom line while a request has its turn at the passkey: what the sheet is for, and
    /// how many requests wait behind it.
    static func requestLine(_ what: String, waiting behind: Int, needsContinue: Bool) -> String {
        let more = behind == 0 ? "" : behind == 1 ? " Another one is waiting." : " \(behind) others are waiting."
        let lead = needsContinue ? "Click Continue to open the passkey prompt for" : "This passkey prompt is for"
        return "\(lead) \(what).\(more)"
    }

    /// The report's lines as the progress window shows them: the first six, then how many more there are.
    static func reportShown(_ lines: [String], limit: Int = 6) -> [String] {
        guard lines.count > limit else { return lines }
        return Array(lines.prefix(limit)) + ["…and \(lines.count - limit) more. See Logs in the FileKey menu for all of them."]
    }

    /// A passkey step's error as a sentence of its own: a capital first letter (core errors start lowercase,
    /// since most follow a file name or "because") and a full stop.
    static func errorSentence(_ error: Error) -> String {
        let text = describePasskeyError(error)
        return sentence(text.prefix(1).uppercased() + text.dropFirst())
    }

    /// One request's row: the file (and which of its files it is), what's being done to it, and how far that
    /// has got. `named` is false once the screen has locked: then it says all that without the file's name.
    static func progressRow(_ s: WorkProgress.Snapshot, mode: Mode, named: Bool = true) -> ProgressWindow.Row {
        let unnamed = s.stage == .zipping || s.stage == .unpacking ? "a folder" : "a file"
        let file = (named ? "“\(s.name)”" : unnamed) + (s.count > 1 ? " (\(s.index) of \(s.count))" : "")
        let verb = mode == .lock ? "Encrypting" : "Decrypting"
        let size = { (n: UInt64) in ByteCountFormatter.string(fromByteCount: Int64(clamping: n), countStyle: .file) }
        switch s.stage {
        case nil:
            return .init(text: "\(verb) \(file)…", fraction: nil)
        case .zipping:
            // No total yet while the folder is still being looked through.
            guard s.total > 0 else { return .init(text: "Preparing \(file) to encrypt…", fraction: nil) }
            return .init(text: "Preparing \(file) to encrypt: \(size(s.done)) of \(size(s.total))", fraction: Double(s.done) / Double(s.total))
        case .working, .copying:
            // Every byte is through: what's left is making sure it's on the disk, then giving it its name.
            if s.done >= s.total { return .init(text: "Saving \(file)…", fraction: 1) }
            let doing = s.stage == .copying ? "Copying \(file) to its folder" : "\(verb) \(file)"
            return .init(text: "\(doing): \(size(s.done)) of \(size(s.total))", fraction: Double(s.done) / Double(s.total))
        case .unpacking:
            // Every file is out (or there was nothing to count): what's left is the folders' times and the rename.
            if s.done >= s.total { return .init(text: "Saving \(file)…", fraction: 1) }
            return .init(text: "Unpacking \(file): \(size(s.done)) of \(size(s.total))", fraction: Double(s.done) / Double(s.total))
        }
    }

    static func display(_ url: URL) -> String { FileOps.displayName(url.lastPathComponent) }

    /// Up to three names in quotes, then how many more.
    static func names(_ urls: [URL]) -> String {
        let shown = urls.prefix(3).map { "“\(display($0))”" }.joined(separator: ", ")
        return urls.count > 3 ? "\(shown) and \(urls.count - 3) more" : shown
    }

    /// Why `url` was refused before the key step, naming it: the checks' own messages name the item, and
    /// anything else gets its name in front.
    static func refusal(_ error: Error, _ url: URL) -> String {
        if let e = error as? FileKeyError, FileOps.displayName(e.message).contains(display(url)) { return FileOps.displayName(e.message) }
        return "\(display(url)): \(message(error))"
    }

    /// `text` ending with a full stop, as a line of the report does.
    static func sentence(_ text: String) -> String {
        guard let last = text.last, !".!?".contains(last) else { return text }
        return text + "."
    }

    /// Why `error` happened, for a line of the report. The core's messages can hold names and paths, so they go
    /// through displayName (no bidi or control characters).
    static func message(_ error: Error, via source: KeySource = .passkey) -> String {
        guard let e = error as? FileKeyError else { return FileOps.displayName(error.localizedDescription) }
        switch e.code {
        case "auth_failed", "hpke_setup_failed":
            if source == .recoveryCode {
                return "this recovery code is for a different passkey, or the file has been changed"
            }
            if source == .backupKey {
                return "the code in your recovery file is for a different passkey, or the file has been changed"
            }
            return "it was encrypted with a different passkey, or it has been changed"
        case "wrong_namespace":
            return "it was encrypted for a different FileKey site"
        case "truncated", "no_chunks", "incomplete_chunk", "size_mismatch", "size_overrun", "empty_final_mismatch":
            return "the file is incomplete or damaged (\(e.code))"
        case _ where damagedCodes.contains(e.code):
            return "it's damaged, or needs a newer version of FileKey"
        default:
            return FileOps.displayName(e.message.isEmpty ? e.code : e.message)
        }
    }

    /// What reading a locked file's header and metadata can refuse once its first bytes passed: a damaged file, or
    /// a format this build doesn't know. Their messages are the format's own, for the TypeScript core's tests.
    static let damagedCodes: Set<String> = [
        "bad_magic", "header_length", "format_version", "suite_id", "flags_nonzero", "reserved_nonzero", "rpid_length",
        "pk_length", "pk_prefix", "pk_invalid", "self_salt_length", "aad_length", "metadata_ct_bounds", "metadata_too_large",
        "metadata_version", "metadata_trailing", "filename_length", "filename_control", "filename_separator", "filename_space",
        "filename_utf8", "filename_dotdot", "mime_length", "mime_utf8", "extras_count", "extras_key_length", "extras_key_utf8",
        "extras_value_length", "extras_duplicate", "size_too_large", "created_too_large", "empty_nonfinal_chunk",
    ]

    /// The menu bar icon: a fingerprint while a request has its turn at the passkey (its sheet, Continue or the
    /// setup window), otherwise the lock. Its Accessibility label says which, and whether work is under way.
    static func statusIcon(waiting: Bool, busy: Bool) -> (symbol: String, label: String) {
        waiting ? ("touchid", "FileKey, waiting for your passkey") : ("lock.fill", busy ? "FileKey, working" : "FileKey")
    }

    /// What a stop says of something that isn't a job ("creating a passkey", say), which `stopLine` doesn't count.
    static func stoppedLine(_ reason: AppController.StopReason, _ what: String) -> String {
        switch reason {
        case .sleep: "The Mac went to sleep, so \(what) stopped."
        case .screen: "The screen locked, so \(what) stopped."
        case .stop, .quit, .test: "\(what.prefix(1).uppercased())\(what.dropFirst()) stopped."
        }
    }

    /// What a stop stopped, as its line in the Logs window (and, for sleep and a screen lock, the report): "The
    /// screen locked, so FileKey stopped 1 job in progress and 2 waiting for your passkey." The first count says
    /// what it counts; the ones after it share that noun ("1 job waiting for your passkey" on its own).
    static func stopLine(_ reason: AppController.StopReason, inProgress: Int, waiting: Int, waitingForCode: Int) -> String {
        var what: [String] = []
        func add(_ n: Int, _ state: String) {
            guard n > 0 else { return }
            what.append(what.isEmpty ? "\(n) job\(n == 1 ? "" : "s") \(state)" : "\(n) \(state)")
        }
        add(inProgress, "in progress")
        add(waiting, "waiting for your passkey")
        add(waitingForCode, "waiting for a recovery code")
        let start: String = switch reason {
        case .sleep: "The Mac went to sleep, so FileKey stopped"
        case .screen: "The screen locked, so FileKey stopped"
        case .stop, .quit, .test: "Stopped"
        }
        let all = what.count > 2 ? what.dropLast().joined(separator: ", ") + " and " + what.last! : what.joined(separator: " and ")
        return "\(start) \(all)."
    }
}
