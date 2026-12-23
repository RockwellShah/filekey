// Unit tests of the app's own logic, without its windows: what the progress window, the report and the Logs window
// say (Wording.swift), and how Check for Updates reads filekey.app's answer (Updates.swift). Each check names the
// user story it's for (STORIES.md).
import AppKit
import AuthenticationServices
import CryptoKit
import Foundation
import IOKit.pwr_mgt

@MainActor
func appTests() {
    requestLineTests()
    reasonTests()
    refusalTests()
    progressRowTests()
    keyFailureTests()
    stopLineTests()
    keepAwakeTests()
    reportLockTests()
    updateTests()
    updatePageTests()
    whatsNewTests()
    whatsNewHeightTests()
    installTests()
    hoverTests()
    recoveryHintTests()
    recoveryDotsTests()
    recoveryClipboardTests()
    sheetLineTests()
    reportCapTests()
    passkeyNameTests()
    prfInputTests()
    passkeyRequestTests()
    recoveryBoxTests()
    statusIconTests()
    placementTests()
    logsCopyTests()
    progressKeyTests()
    progressFitTests()
    loginItemTests()
}

private func url(_ name: String) -> URL { URL(fileURLWithPath: "/tmp/fk-unit").appendingPathComponent(name) }

// MARK: Wording

private func requestLineTests() {
    let five = ["a.txt", "b.txt", "c.txt", "d.txt", "e.txt"].map(url)
    expect("AP-35", "a request's line in the Logs window names its files, up to three, then how many more",
           Wording.names([url("a.txt")]) == "“a.txt”" && Wording.names(Array(five.prefix(3))) == "“a.txt”, “b.txt”, “c.txt”"
               && Wording.names(five) == "“a.txt”, “b.txt”, “c.txt” and 2 more")
    expect("AP-35", "...and the way it was asked: the FileKey menu, Finder's right-click menu, or opening the file",
           Origin.menu.label == "Menu" && Origin.finder.label == "Finder" && Origin.openEvent.label == "Opened"
               && Origin.finder.route == "through the right-click menu" && Origin.openEvent.route == "by opening the file")
    expect("AP-67", "...a name is shown without bidi or control characters",
           Wording.names([url("x\u{202E}fdp.exe")]) == "“xfdp.exe”")
}

private func reasonTests() {
    func why(_ code: String, _ message: String = "", via: KeySource = .passkey) -> String {
        Wording.message(FileKeyError(code, message), via: via)
    }
    expect("UL-18 AP-72", "a file another passkey locked (or that was changed) says so",
           why("auth_failed") == "it was encrypted with a different passkey, or it has been changed" && why("hpke_setup_failed") == why("auth_failed"))
    expect("UL-18", "...with a recovery code, it says the code is for a different passkey",
           why("auth_failed", via: .recoveryCode) == "this recovery code is for a different passkey, or the file has been changed")
    expect("UL-15", "a file locked for another FileKey site says so",
           why("wrong_namespace") == "it was encrypted for a different FileKey site")
    let incomplete = ["truncated", "no_chunks", "incomplete_chunk", "size_mismatch", "size_overrun", "empty_final_mismatch"]
    expect("UL-19", "a file cut short says it's incomplete or damaged, with the reason's code",
           incomplete.allSatisfy { why($0, "the format's own words") == "the file is incomplete or damaged (\($0))" })
    // Every code reading a locked file's header and metadata can give (FileKeyCore.swift's decoders).
    let damaged = ["bad_magic", "header_length", "format_version", "suite_id", "flags_nonzero", "reserved_nonzero", "rpid_length",
                   "pk_length", "pk_prefix", "pk_invalid", "self_salt_length", "aad_length", "metadata_ct_bounds", "metadata_too_large",
                   "metadata_version", "metadata_trailing", "filename_length", "filename_control", "filename_separator", "filename_space",
                   "filename_utf8", "filename_dotdot", "mime_length", "mime_utf8", "extras_count", "extras_key_length", "extras_key_utf8",
                   "extras_value_length", "extras_duplicate", "size_too_large", "created_too_large", "empty_nonfinal_chunk"]
    expect("UL-14", "a damaged header, or a format this version doesn't know, says it may need a newer FileKey",
           damaged.allSatisfy { why($0, "the format's own words") == "it's damaged, or needs a newer version of FileKey" }
               && Set(damaged) == Wording.damagedCodes)
    expect("AP-21 AP-67", "anything else gives its own message, with bidi and control characters taken out, or its code",
           why("open_failed", "can't open “a\u{202E}b”\n") == "can't open “ab”" && why("odd_code") == "odd_code")
}

private func refusalTests() {
    let file = url("Report.pdf.filekey")
    expect("LK-03 UL-16 AP-73", "a file refused before the passkey is named once: a message that names it is used as it is",
           Wording.refusal(FileKeyError("already_locked", "Report.pdf.filekey is already encrypted"), file) == "Report.pdf.filekey is already encrypted")
    expect("LK-03 UL-16 AP-73", "...and any other gets the name in front",
           Wording.refusal(FileKeyError("wrong_namespace", "x"), file) == "Report.pdf.filekey: it was encrypted for a different FileKey site")
    expect("AP-21", "a line of the report ends with a full stop, never two",
           Wording.sentence("Locked “a”") == "Locked “a”." && Wording.sentence("Done.") == "Done." && Wording.sentence("Really?") == "Really?"
               && Wording.sentence("") == "")
}

private func progressRowTests() {
    func row(_ stage: FileOps.Progress.Stage?, _ done: UInt64, _ total: UInt64, mode: Mode = .lock, index: Int = 1, count: Int = 1,
             name: String = "Video.mov") -> ProgressWindow.Row {
        Wording.progressRow(WorkProgress.Snapshot(name: name, index: index, count: count, stage: stage, done: done, total: total), mode: mode)
    }
    let gb = row(.working, 1_200_000_000, 4_000_000_000, index: 2, count: 3)
    expect("AP-19 LK-61", "a lock's row names the file, which of the request's files it is, and how far it has got",
           gb.text.hasPrefix("Encrypting “Video.mov” (2 of 3): ") && gb.text.contains("GB of ") && abs((gb.fraction ?? 0) - 0.3) < 1e-9)
    expect("AP-19 UL-42", "...a request of one file doesn't say \"1 of 1\", and an unlock says Decrypting",
           row(.working, 5, 10, mode: .unlock).text.hasPrefix("Decrypting “Video.mov”: "))
    expect("AP-19 LK-59", "...before the work reports, the row says what it's doing, with no bar to go by",
           row(nil, 0, 0).text == "Encrypting “Video.mov”…" && row(nil, 0, 0).fraction == nil)
    expect("AP-19 LK-60", "a folder first says it's being prepared, then how much of it is zipped",
           row(.zipping, 0, 0, name: "Photos").text == "Preparing “Photos” to encrypt…" && row(.zipping, 0, 0).fraction == nil
               && row(.zipping, 50, 100, name: "Photos").text.hasPrefix("Preparing “Photos” to encrypt: ") && row(.zipping, 50, 100).fraction == 0.5)
    expect("AP-19 LK-61", "once every byte is through, the row says Saving, with a full bar",
           row(.working, 10, 10).text == "Saving “Video.mov”…" && row(.working, 10, 10).fraction == 1
               && row(.unpacking, 7, 7).text == "Saving “Video.mov”…" && row(.copying, 3, 3).fraction == 1)
    expect("AP-19 LK-61 UL-42", "a copy to another disk, and a folder being unpacked, each say so",
           row(.copying, 1, 4).text.hasPrefix("Copying “Video.mov” to its folder: ") && row(.unpacking, 1, 4, mode: .unlock, name: "Photos").text.hasPrefix("Unpacking “Photos”: "))
    func nameless(_ stage: FileOps.Progress.Stage?, _ done: UInt64, _ total: UInt64, mode: Mode = .lock, index: Int = 1, count: Int = 1) -> ProgressWindow.Row {
        Wording.progressRow(WorkProgress.Snapshot(name: "Video.mov", index: index, count: count, stage: stage, done: done, total: total), mode: mode, named: false)
    }
    let half = nameless(.working, 1, 2, index: 2, count: 3)
    expect("AP-59 LK-49 UL-59", "once the screen has locked, a row says how far the work has got without the file's name",
           half.text.hasPrefix("Encrypting a file (2 of 3): ") && half.fraction == 0.5
               && nameless(.working, 1, 2, mode: .unlock).text.hasPrefix("Decrypting a file: ") && nameless(nil, 0, 0, mode: .unlock).text == "Decrypting a file…"
               && nameless(.zipping, 0, 0).text == "Preparing a folder to encrypt…" && nameless(.unpacking, 1, 4, mode: .unlock).text.hasPrefix("Unpacking a folder: ")
               && nameless(.copying, 1, 4).text.hasPrefix("Copying a file to its folder: ") && nameless(.working, 10, 10).text == "Saving a file…")
}

@MainActor
private func keyFailureTests() {
    let what = "Didn't encrypt “a.txt”"
    func failure(_ error: Error, limit: TimeInterval = 60) -> String { Wording.keyFailure(error, what, limit: limit) }
    let cancelled = NSError(domain: ASAuthorizationError.errorDomain, code: ASAuthorizationError.Code.canceled.rawValue)
    expect("PK-07", "a passkey prompt cancelled (Cancel or Escape) says so",
           failure(cancelled) == "Didn't encrypt “a.txt” because the passkey prompt was cancelled."
               && failure(FileKeyError("cancelled", "Stopped")) == "Didn't encrypt “a.txt” because the passkey prompt was cancelled.")
    expect("PK-08", "a prompt left for a minute says it closed with no answer",
           failure(FileKeyError("timeout", "No answer in time")) == "Didn't encrypt “a.txt” because the passkey prompt closed after a minute with no answer.")
    expect("PK-13", "...Continue not clicked in time, or FileKey never getting to the front, each say so",
           failure(FileKeyError("timeout", Wording.continueNotClicked)) == "Didn't encrypt “a.txt” because the Continue button wasn't clicked within a minute."
               && failure(FileKeyError("timeout", Wording.neverInFront)) == "Didn't encrypt “a.txt” because the passkey prompt couldn't open within a minute.")
    expect("PK-08", "...a time limit other than a minute (test builds) is given in seconds",
           failure(FileKeyError("timeout", "No answer in time"), limit: 2.5) == "Didn't encrypt “a.txt” because the passkey prompt closed after 2.5 seconds with no answer.")
    expect("PK-26", "passkey setup cancelled says so",
           failure(FileKeyError("cancelled", Wording.setupCancelled)) == "Didn't encrypt “a.txt” because passkey setup was cancelled.")
    let unlinked = NSError(domain: ASAuthorizationError.errorDomain, code: ASAuthorizationError.Code.failed.rawValue,
                           userInfo: [NSLocalizedDescriptionKey: "Application is not associated with domain"])
    expect("PK-36", "a copy of FileKey not linked to filekey.app says so, with the error's number",
           failure(unlinked) == "Didn't encrypt “a.txt”. This copy of FileKey isn't linked to filekey.app yet (error \(unlinked.code)).")
    let failed = NSError(domain: ASAuthorizationError.errorDomain, code: ASAuthorizationError.Code.failed.rawValue)
    expect("PK-36", "...any other error from Apple's sheet says the prompt couldn't finish, with its number, and to try again",
           failure(failed) == "Didn't encrypt “a.txt”. The passkey prompt couldn't finish (error 1004). Try again."
               && failure(NSError(domain: "x", code: 7)) == "Didn't encrypt “a.txt”. The passkey prompt couldn't finish (error 7). Try again.")
    expect("PK-36", "...an answer FileKey can't use says so, as a sentence of its own",
           failure(PasskeyClient.unexpectedAnswer) == "Didn't encrypt “a.txt”. The passkey prompt gave an answer FileKey can't use. Try again.")
    expect("PK-35", "a passkey that can't give FileKey its key (no PRF) says so, and where to keep one that can",
           failure(PasskeyClient.noPRF) == "Didn't encrypt “a.txt”. This passkey doesn't work with FileKey. Try one saved in Apple's Passwords app.")
}

private func stopLineTests() {
    expect("PK-21 AP-53", "Stop says what it stopped",
           Wording.stopLine(.stop, inProgress: 1, waiting: 0, waitingForCode: 0) == "Stopped 1 job in progress."
               && Wording.stopLine(.quit, inProgress: 0, waiting: 0, waitingForCode: 1) == "Stopped 1 job waiting for a recovery code.")
    expect("AP-57 AP-58", "a screen lock or sleep says that's why, the counts sharing one noun",
           Wording.stopLine(.screen, inProgress: 1, waiting: 2, waitingForCode: 0) == "The screen locked, so FileKey stopped 1 job in progress and 2 waiting for your passkey."
               && Wording.stopLine(.sleep, inProgress: 0, waiting: 1, waitingForCode: 0) == "The Mac went to sleep, so FileKey stopped 1 job waiting for your passkey.")
    expect("PK-21 AP-53", "...three kinds read as a list",
           Wording.stopLine(.stop, inProgress: 2, waiting: 1, waitingForCode: 1) == "Stopped 2 jobs in progress, 1 waiting for your passkey and 1 waiting for a recovery code.")
    expect("AP-16 BK-08", "...and what isn't a job has a line of its own, with the reason when nobody pressed Stop",
           Wording.stoppedLine(.screen, "setting up a backup key") == "The screen locked, so setting up a backup key stopped."
               && Wording.stoppedLine(.sleep, "the passkey match check") == "The Mac went to sleep, so the passkey match check stopped."
               && Wording.stoppedLine(.stop, "creating a passkey") == "Creating a passkey stopped.")
}

// MARK: Keeping the Mac awake

/// Why this process keeps an idle Mac from going to sleep, as macOS has it (what `pmset -g assertions` lists).
private func reasonsAwake() -> [String] {
    var all: Unmanaged<CFDictionary>?
    guard IOPMCopyAssertionsByProcess(&all) == kIOReturnSuccess,
          let byProcess = all?.takeRetainedValue() as? [NSNumber: [[String: Any]]] else { return [] }
    return (byProcess[NSNumber(value: getpid())] ?? [])
        .filter { $0[kIOPMAssertionTypeKey] as? String == kIOPMAssertionTypePreventUserIdleSystemSleep }
        .compactMap { $0[kIOPMAssertionNameKey] as? String }.sorted()
}

@MainActor
private func keepAwakeTests() {
    /// Whether macOS has just these reasons, or does within 2 seconds.
    func settles(on reasons: [String]) -> Bool {
        let limit = Date(timeIntervalSinceNow: 2)
        while reasonsAwake() != reasons, Date() < limit { usleep(20_000) }
        return reasonsAwake() == reasons
    }
    let before = reasonsAwake()
    let lock = Job(mode: .lock, keySource: .passkey), unlock = Job(mode: .unlock, keySource: .recoveryCode)
    lock.keepAwake()
    unlock.keepAwake()
    let both = settles(on: ["Decrypting files", "Encrypting files"])
    // A stop takes it back at once, and the work's end again, once it gets there.
    lock.letSleep()
    lock.letSleep()
    let one = settles(on: ["Decrypting files"])
    unlock.letSleep()
    let none = settles(on: [])
    expect("AP-57", "while a request's work goes on, macOS is told not to put the Mac to sleep when it's left alone, in words that name no file, and each request takes its own back when it's stopped or its work ends",
           before.isEmpty && both && one && none)
}

/// What a screen lock leaves of the progress window's report.
@MainActor
private func reportLockTests() {
    let on = Job(mode: .unlock, keySource: .passkey), over = Job(mode: .unlock, keySource: .passkey)
    func left(_ line: ReportLine) -> String? { line.afterLock(goesOn: { $0 === on }).map { "\($0.text) keep=\($0.keep)" } }
    let named = "Couldn't decrypt “a.txt.filekey”: that's another passkey's.", nameless = "Couldn't decrypt a file (auth_failed)."
    expect("AP-40 AP-59", "a screen lock leaves what didn't happen in work that goes on, without the file's name",
           left(ReportLine(text: named, nameless: nameless, job: on)) == "\(nameless) keep=true")
    expect("AP-40", "...and clears what's said of a request that's over, even one nobody has read",
           left(ReportLine(text: named, nameless: nameless, job: over)) == nil && left(ReportLine(text: named)) == nil)
    expect("AP-40", "...while a line that names no file stays as it is",
           left(ReportLine(text: "The Mac went to sleep.", keep: true)) == "The Mac went to sleep. keep=true")
    expect("AP-56 AP-59", "...and so does the news that a file was saved although its work was stopped, without its name",
           left(ReportLine(text: "Decrypted “a.txt” anyway.", nameless: "Decrypted a file anyway.", lasting: true)) == "Decrypted a file anyway. keep=true")
}

// MARK: Check for Updates

private func json(_ text: String) -> Data { Data(text.utf8) }

private func updateTests() {
    let here = "20261126.1346"
    let file = json(#"{"version": "0.2.0", "build": "20261201.0900", "url": "https://filekey.app/mac/"}"#)
    expect("AP-48", "a newer build on filekey.app is offered, with its version and its page",
           UpdateCheck.judge(file, currentBuild: here)
               == .newer(LatestVersion(version: "0.2.0", build: "20261201.0900", page: URL(string: "https://filekey.app/mac/")!, pageGiven: true)))
    expect("AP-49", "...the same build, or an older one, is up to date",
           UpdateCheck.judge(json(#"{"version": "0.1.0", "build": "20261126.1346"}"#), currentBuild: here) == .current
               && UpdateCheck.judge(json(#"{"version": "0.0.9", "build": "20251231.2359"}"#), currentBuild: here) == .current)
    func offered(_ build: String) -> Bool {
        UpdateCheck.judge(json(#"{"version": "0.1.1", "build": ""# + build + #""}"#), currentBuild: here)
            == .newer(LatestVersion(version: "0.1.1", build: build, page: UpdateCheck.defaultPage, pageGiven: false))
    }
    func upToDate(_ build: String) -> Bool {
        UpdateCheck.judge(json(#"{"version": "0.1.1", "build": ""# + build + #""}"#), currentBuild: here) == .current
    }
    expect("AP-48 AP-49", "...builds compare by day, then time",
           offered("20261126.1347") && offered("20261127.0000") && upToDate("20261126.1345") && upToDate("20261125.2359")
               && UpdateCheck.buildNumber("20261126.1346").map { $0 == (20261126, 1346) } == true)
    let unreadable = UpdateResult.failed("unreadable")
    expect("AP-50", "a file that isn't what it should be is unreadable, not an update: bad JSON, a build in another form, no version",
           [#"not json"#, #"{"version": "1.0", "build": "2026120.0900"}"#, #"{"version": "1.0", "build": "20261201-0900"}"#,
            #"{"version": "1.0", "build": "20261201.09001"}"#, #"{"build": "20261201.0900"}"#, #"{"version": "1.0", "build": 20261201}"#,
            #"["20261201.0900"]"#].allSatisfy { UpdateCheck.judge(json($0), currentBuild: here) == unreadable })
    expect("AP-50", "...and so is a version that could mislead: look-alike or direction-changing characters, or too long",
           !UpdateCheck.isShowable("1.0\u{202E}") && !UpdateCheck.isShowable("１.0") && !UpdateCheck.isShowable(String(repeating: "1", count: 33))
               && !UpdateCheck.isShowable("") && UpdateCheck.isShowable("0.2.0 beta-1")
               && UpdateCheck.judge(json(#"{"version": "1.0‮", "build": "20261201.0900"}"#), currentBuild: here) == unreadable)
}

private func updatePageTests() {
    func page(_ link: String) -> URL? {
        let text = #"{"version": "0.2.0", "build": "20261201.0900", "url": ""# + link + #""}"#
        guard case .newer(let v) = UpdateCheck.judge(json(text), currentBuild: "20261126.1346") else { return nil }
        return v.pageGiven ? v.page : nil
    }
    expect("AP-48", "the download page is used only when it's on filekey.app (or a subdomain), over HTTPS",
           page("https://filekey.app/mac/") != nil && page("https://beta.filekey.app/mac") != nil)
    expect("AP-48", "...anywhere else, the default page (filekey.app/mac/) is offered instead",
           ["http://filekey.app/mac/", "https://evilfilekey.app/", "https://filekey.app.example.com/", "https://user@filekey.app/",
            "https://example.com/?filekey.app", "javascript:alert(1)", "file:///Applications"].allSatisfy { page($0) == nil }
               && { if case .newer(let v) = UpdateCheck.judge(json(#"{"version": "0.2.0", "build": "20261201.0900", "url": "https://example.com/"}"#), currentBuild: "20261126.1346") { return v.page == UpdateCheck.defaultPage } else { return false } }())
}

// MARK: What's new

private func whatsNewTests() {
    let list = UpdateCheck.whatsNewList([
        ["version": "1.3", "changes": ["Three A", "Three B"]],
        ["version": "1.2", "changes": ["Two"]],
        ["version": "1.1.1", "changes": ["One one"]],
        ["version": "1.1", "changes": ["One"]],
    ] as [Any])
    expect("AP-82", "the update window lists the lines of every version newer than this copy, up to the one offered, newest first",
           UpdateCheck.changes(list, after: "1.1", through: "1.3") == ["Three A", "Three B", "Two", "One one"]
               && UpdateCheck.changes(list, after: "1.2", through: "1.3") == ["Three A", "Three B"])
    expect("AP-82", "...none for a new build of this very version, and none past the version offered",
           UpdateCheck.changes(list, after: "1.3", through: "1.3").isEmpty
               && UpdateCheck.changes(list, after: "1.1.1", through: "1.2") == ["Two"])
    expect("AP-83", "after an update from a copy that didn't say which version it was (1.2 and earlier), only the new version's own lines",
           UpdateCheck.changes(list, after: nil, through: "1.3") == ["Three A", "Three B"]
               && UpdateCheck.changes(list, after: "0.9 beta", through: "1.2") == ["Two"])
    expect("AP-82", "versions compare number by number: 1.10 comes after 1.9, and 1.2 is 1.2.0",
           UpdateCheck.changes(UpdateCheck.whatsNewList([["version": "1.10", "changes": ["Ten"]], ["version": "1.9", "changes": ["Nine"]]] as [Any]),
                               after: "1.8", through: "1.10") == ["Ten", "Nine"]
               && UpdateCheck.changes(list, after: "1.2.0", through: "1.3.0") == ["Three A", "Three B"]
               && UpdateCheck.versionParts("1.2") == [1, 2] && UpdateCheck.versionParts("1.2.") == nil && UpdateCheck.versionParts("1.x") == nil
               && UpdateCheck.versionParts("") == nil && UpdateCheck.versionParts("1.2 beta") == nil)
    let many = (1...12).map { "Line \($0)" }
    expect("AP-82", "...at most 8 lines, the newest kept, and a version listed twice counts once, as first listed",
           UpdateCheck.changes(UpdateCheck.whatsNewList([["version": "2.0", "changes": Array(many[0..<6])], ["version": "1.9", "changes": Array(many[6..<12])]] as [Any]),
                               after: "1.0", through: "2.0") == Array(many[0..<8])
               && UpdateCheck.changes(UpdateCheck.whatsNewList([["version": "1.3", "changes": ["First"]], ["version": "1.3.0", "changes": ["Second"]]] as [Any]),
                                      after: "1.2", through: "1.3") == ["First"])
    let messy = UpdateCheck.whatsNewList([
        "not an entry", ["changes": ["no version"]], ["version": "1.x", "changes": ["bad version"]], ["version": "1.4", "changes": "not a list"],
        ["version": "1.3", "changes": ["  Kept, trimmed  ", "", "Bad \u{202E}direction", "Bad\nbreak", String(repeating: "x", count: 301), 7, "Zero\u{200B}width"]],
        ["version": "1.2", "changes": [String(repeating: "y", count: 300)]],
    ] as [Any])
    expect("AP-82", "a line that could mislead or is too long is left out (control, invisible or direction-changing characters, over 300 characters), and so is an entry that isn't a version with lines",
           messy == [WhatsNew(version: "1.3", changes: ["Kept, trimmed"]), WhatsNew(version: "1.2", changes: [String(repeating: "y", count: 300)])]
               && UpdateCheck.whatsNewList("not a list").isEmpty && UpdateCheck.whatsNewList(nil).isEmpty)
    expect("AP-82", "...and so is one with any character Unicode says to draw as nothing, whatever its kind (a combining grapheme joiner, a Hangul filler, a soft hyphen), alone or inside the line; quotes and apostrophes are fine",
           ["\u{034F}", "\u{3164}", "Hidden\u{034F}joiner", "Hangul\u{3164}filler", "Soft\u{00AD}hyphen"].allSatisfy { UpdateCheck.showableLine($0) == nil }
               && UpdateCheck.showableLine("Plain, with “quotes” and it's \"fine\"") == "Plain, with “quotes” and it's \"fine\"")
    let file = json(#"{"version": "1.3", "build": "20270115.0900", "whatsNew": [{"version": "1.3", "changes": ["New"]}]}"#)
    let odd = json(#"{"version": "1.3", "build": "20270115.0900", "whatsNew": {"1.3": "New"}}"#)
    expect("AP-82", "latest.json's whatsNew comes with the version offered, and one that isn't a list doesn't stop the check",
           UpdateCheck.judge(file, currentBuild: "20261215.0808")
               == .newer(LatestVersion(version: "1.3", build: "20270115.0900", page: UpdateCheck.defaultPage, pageGiven: false, whatsNew: [WhatsNew(version: "1.3", changes: ["New"])]))
               && UpdateCheck.judge(odd, currentBuild: "20261215.0808")
               == .newer(LatestVersion(version: "1.3", build: "20270115.0900", page: UpdateCheck.defaultPage, pageGiven: false)))
}

@MainActor
private func whatsNewHeightTests() {
    let long = String(repeating: "Encrypt files with your passkey. ", count: 9).trimmingCharacters(in: .whitespaces)
    let kept = UpdateWindow.fitting(Array(repeating: long, count: 8))
    let short = ["Short one.", "Short two.", "Short three."]
    expect("AP-82", "the list stops before it would be taller than 240 points, so the window always fits on the screen, and keeps at least the newest line",
           long.count <= 300 && kept.count >= 1 && kept.count < 8 && UpdateWindow.listHeight(kept) <= UpdateWindow.maxListHeight
               && UpdateWindow.listHeight(Array(kept + [long])) > UpdateWindow.maxListHeight
               && UpdateWindow.fitting(short) == short && UpdateWindow.fitting([long]) == [long] && UpdateWindow.fitting([]).isEmpty)
}

// MARK: Buttons and the pointer

@MainActor
private func hoverTests() {
    func button(_ title: String, isDefault: Bool = false) -> HoverButton {
        let b = HoverButton(title: title, target: nil, action: nil)
        if isDefault { b.keyEquivalent = "\r" }
        return b
    }
    func inLabelColor(_ b: NSButton) -> Bool {
        b.attributedTitle.length > 0 && (b.attributedTitle.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor) == NSColor.labelColor
    }
    let gray = button("Not Now"), accent = button("Install", isDefault: true)
    expect("AP-84", "FileKey's buttons are ones that answer the pointer, plain until it comes over them",
           type(of: gray) == HoverButton.self && gray.look == "plain" && !gray.pointerOver && gray.bezelColor == nil)
    guard #available(macOS 26, *) else {
        gray.pointer(over: true)
        expect("AP-84", "...on macOS 15 they keep macOS's own look", gray.look == "plain" && gray.bezelColor == nil)
        return
    }
    gray.pointer(over: true)
    accent.pointer(over: true)
    expect("AP-84", "on macOS 26, with the pointer over it, a button takes a shade: the default one a darker accent color, its title still white, any other a darker gray with its title in the usual text color",
           gray.look == "gray" && gray.bezelColor != nil && inLabelColor(gray) && gray.title == "Not Now"
               && accent.look == "accent" && accent.bezelColor != nil && !inLabelColor(accent) && accent.title == "Install")
    gray.pointer(over: false)
    accent.pointer(over: false)
    expect("AP-84", "...and its own look again once the pointer leaves",
           gray.look == "plain" && gray.bezelColor == nil && gray.attributedTitle == button("Not Now").attributedTitle
               && accent.look == "plain" && accent.bezelColor == nil && accent.attributedTitle == button("Install", isDefault: true).attributedTitle)
    let later = button("Continue")
    later.isEnabled = false
    later.pointer(over: true)
    let stayedPlain = later.look == "plain" && later.bezelColor == nil
    later.isEnabled = true
    expect("AP-84", "a button that can't be pressed takes no shade, and takes it once it can be, with the pointer still over it",
           stayedPlain && later.look == "gray")
    later.title = "Try Again"
    let retitled = later.look == "gray" && inLabelColor(later) && later.title == "Try Again"
    later.keyEquivalent = "\r"
    expect("AP-84", "...a new title keeps the shade, in the usual text color, and becoming the default button changes it to the accent one",
           retitled && later.look == "accent" && !inLabelColor(later))
}

// MARK: Install

/// What a test waited for: set off the main thread, read on it once that's done.
private final class Waited<T>: @unchecked Sendable { var result: Result<T, Error>? }

/// Run `body` off the main thread (the checks run on it) and wait here for it to end.
private func waitFor<T>(_ body: @escaping @Sendable () async throws -> T) -> Result<T, Error> {
    let box = Waited<T>()
    let done = DispatchSemaphore(value: 0)
    Task.detached {
        do { box.result = .success(try await body()) } catch { box.result = .failure(error) }
        done.signal()
    }
    done.wait()
    return box.result!
}

/// The InstallFailure code an install step failed with: nil if it didn't fail, "other" for another kind of error.
private func installCode<T>(_ result: Result<T, Error>) -> String? {
    guard case .failure(let error) = result else { return nil }
    return (error as? InstallFailure)?.code ?? "other"
}

private func installCode(_ body: () throws -> Void) -> String? {
    do {
        try body()
        return nil
    } catch {
        return (error as? InstallFailure)?.code ?? "other"
    }
}

private func installTests() {
    let hex = String(repeating: "aB", count: 32)
    let listed = UpdateCheck.judge(json(#"{"version": "1.1", "build": "20261203.0900", "sha256": ""# + hex + #""}"#), currentBuild: "20261202.2059")
    expect("AP-76", "latest.json's sha256 (64 hex digits, either case) is read, in lowercase, and the .dmg is FileKey.dmg beside latest.json",
           listed == .newer(LatestVersion(version: "1.1", build: "20261203.0900", page: UpdateCheck.defaultPage, pageGiven: false, sha256: hex.lowercased()))
               && UpdateInstall.dmgURL(beside: UpdateCheck.defaultURL) == URL(string: "https://filekey.app/mac/FileKey.dmg")!)
    expect("AP-81", "...anything else there is left out, and with no sha256 FileKey offers Download instead of Install",
           [String(hex.dropLast()), hex + "0", String(repeating: "g", count: 64), "", " " + String(hex.dropFirst())].allSatisfy { UpdateCheck.sha256Hex($0) == nil }
               && UpdateInstall.blocker(sha256: nil, bundle: URL(fileURLWithPath: "/Applications/FileKey.app")) == "no-sha")
    func place(_ path: String, _ readOnly: Bool, _ swaps: Bool, _ writable: (String) -> Bool, ownDisk: Bool = true, guarded: [String] = []) -> String? {
        UpdateInstall.placementProblem(bundlePath: path, readOnlyVolume: readOnly, ownDisk: ownDisk, guarded: guarded, swaps: swaps, writable: writable)
    }
    // And for real: an app this account can change, on this Mac's own disk (which swaps).
    let placed = scratchFolder("place").appendingPathComponent("FileKey.app")
    try? FileManager.default.createDirectory(at: placed, withIntermediateDirectories: true)
    expect("AP-81", "FileKey doesn't install where it can't replace itself: where macOS runs a downloaded app until it's moved, a read-only disk, a disk that can't swap two items in one step, or where this account can't write",
           place("/private/var/folders/x/AppTranslocation/ABC/d/FileKey.app", false, true, { _ in true }) == "translocated"
               && place("/Volumes/FileKey/FileKey.app", true, true, { _ in true }) == "read-only"
               && place("/Applications/FileKey.app", false, false, { _ in true }) == "no-swap"
               && place("/Applications/FileKey.app", false, true, { $0 != "/Applications" }) == "not-writable"
               && place("/Applications/FileKey.app", false, true, { $0 != "/Applications/FileKey.app" }) == "not-writable"
               && place("/Applications/FileKey.app", false, true, { _ in true }) == nil
               && UpdateInstall.placementProblem(of: placed) == nil)
    let home = "/Users/someone"
    let guarded = ["Desktop", "Documents", "Downloads", "Library/Mobile Documents", "Library/CloudStorage"].map { "\(home)/\($0)" }
    expect("AP-81", "...nor where macOS asks before an app changes anything, which would hold the swap up: the Desktop, Documents and Downloads folders, iCloud Drive and other cloud storage (letter case aside), or any disk but the Mac's own",
           place("\(home)/Documents/Apps/FileKey.app", false, true, { _ in true }, guarded: guarded) == "protected"
               && place("\(home)/desktop/FileKey.app", false, true, { _ in true }, guarded: guarded) == "protected"
               && place("\(home)/Downloads/FileKey.app", false, false, { _ in false }, guarded: guarded) == "protected"
               && place("\(home)/Library/CloudStorage/Dropbox/FileKey.app", false, true, { _ in true }, guarded: guarded) == "protected"
               && place("/Volumes/Stick/FileKey.app", false, true, { _ in true }, ownDisk: false) == "protected"
               && place("\(home)/Documents/FileKey.app", true, true, { _ in true }, guarded: guarded) == "read-only"
               && place("\(home)/Documents Old/FileKey.app", false, true, { _ in true }, guarded: guarded) == nil
               && place("\(home)/Applications/FileKey.app", false, true, { _ in true }, guarded: guarded) == nil)
    let real = UpdateInstall.guardedFolders()
    let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first?.path ?? "?"
    expect("AP-81", "...those folders are this Mac account's own, and the Mac's own disk is the one with Applications and the home folder",
           real.contains(documents) && ["/Desktop", "/Downloads", "/Library/Mobile Documents", "/Library/CloudStorage"].allSatisfy { end in real.contains { $0.hasSuffix(end) } }
               && UpdateInstall.onSameDisk(placed.path, asAnyOf: ["/Applications", NSHomeDirectory()])
               && !UpdateInstall.onSameDisk("/dev", asAnyOf: ["/Applications", NSHomeDirectory()])
               && !UpdateInstall.onSameDisk(placed.appendingPathComponent("gone").path, asAnyOf: ["/Applications"]))
    expect("AP-77", "an app that needs a newer macOS than this Mac's, or doesn't say which in a form FileKey can read, isn't installed",
           UpdateInstall.runsOn("15.0") && UpdateInstall.runsOn("11") && UpdateInstall.runsOn("15.0.1") && !UpdateInstall.runsOn("99.0")
               && !UpdateInstall.runsOn("15.0.0.1") && !UpdateInstall.runsOn("fifteen") && !UpdateInstall.runsOn(""))

    // The swap, with two folders standing in for the installed copy and the new one.
    let base = scratchFolder("swap")
    let installed = base.appendingPathComponent("FileKey.app")
    let new = base.appendingPathComponent("new/FileKey.app")
    func mark(_ app: URL, _ text: String) {
        try? FileManager.default.createDirectory(at: app, withIntermediateDirectories: true)
        try? Data(text.utf8).write(to: app.appendingPathComponent("which"))
    }
    func which(_ app: URL) -> String { (try? String(contentsOf: app.appendingPathComponent("which"), encoding: .utf8)) ?? "none" }
    mark(installed, "old")
    mark(new, "new")
    let old = try? UpdateInstall.swap(installed, with: new)
    let missing = installCode { _ = try UpdateInstall.swap(installed, with: base.appendingPathComponent("gone/FileKey.app")) }
    expect("AP-76", "the new version takes the installed copy's place in one step, and the old copy ends up where the new one was",
           which(installed) == "new" && old == new && which(new) == "old")
    expect("AP-81", "...and a swap that can't happen changes nothing", missing == "replace" && which(installed) == "new")

    // The real thing: FileKey's own release .dmg, from the download page's folder.
    guard let path = ProcessInfo.processInfo.environment["FK_UNIT_DMG"], let dmgData = FileManager.default.contents(atPath: path) else {
        return expect("AP-77", "the release .dmg to check against (FK_UNIT_DMG) is there", false)
    }
    let dmg = URL(fileURLWithPath: path)
    let digest = sha256(dmgData).hex
    let got = waitFor { try await UpdateInstall.download(dmg, digest: digest) }
    let wrong = waitFor { try await UpdateInstall.download(dmg, digest: String(repeating: "0", count: 64)) }
    let big = waitFor { try await UpdateInstall.download(dmg, digest: digest, limit: 1024) }
    let none = waitFor { try await UpdateInstall.download(dmg.deletingLastPathComponent().appendingPathComponent("missing.dmg"), digest: digest) }
    expect("AP-76 AP-77", "a download is kept only if its SHA-256 is the one latest.json lists; one too big, or not there, is a failed download",
           (try? got.get()) == dmgData && installCode(wrong) == "checksum" && installCode(big) == "download" && installCode(none) == "download")

    let folder = scratchFolder("unpack")
    var unpacked: URL?
    let unpackCode = installCode { unpacked = try UpdateInstall.unpack(dmg, into: folder) }
    guard let app = unpacked, unpackCode == nil else {
        return expect("AP-77", "the app is copied out of the release .dmg (\(unpackCode ?? "?"))", false)
    }
    let info = Bundle(url: app)?.infoDictionary ?? [:]
    let build = info["CFBundleVersion"] as? String ?? "?"
    let version = info["CFBundleShortVersionString"] as? String ?? "?"
    let left = (try? FileManager.default.contentsOfDirectory(atPath: FileManager.default.temporaryDirectory.path)) ?? []
    expect("AP-77", "the app is copied out of the .dmg without the quarantine flag, and the .dmg is detached after, its mount point gone",
           getxattr(app.path, "com.apple.quarantine", nil, 0, 0, 0) < 0 && !left.contains { $0.hasPrefix("FileKey-update-") }
               && !UpdateInstall.mountPoints().contains { $0.contains("/FileKey-update-") })
    func checked(_ app: URL, version: String = version, build: String = build, newerThan current: String = "20260101.0000") -> String? {
        installCode { try UpdateInstall.check(app, version: version, build: build, newerThan: current) }
    }
    expect("AP-77", "FileKey's own release passes the check: its Developer ID, notarized by Apple, this app's ID, the very version and build listed, newer",
           UpdateInstall.meets(app) && checked(app) == nil)
    expect("AP-77", "...but not when it isn't the very version and build listed, or isn't newer than this copy",
           checked(app, build: "20991231.2359") == "version" && checked(app, version: "9.9") == "version" && checked(app, newerThan: build) == "version")
    // A copy changed after signing, and one signed again by someone else under the same name.
    let changed = folder.appendingPathComponent("changed/FileKey.app")
    let resigned = folder.appendingPathComponent("resigned/FileKey.app")
    for copy in [changed, resigned] {
        try? FileManager.default.createDirectory(at: copy.deletingLastPathComponent(), withIntermediateDirectories: true)
        _ = UpdateInstall.run("/usr/bin/ditto", [app.path, copy.path])
    }
    if let handle = try? FileHandle(forWritingTo: changed.appendingPathComponent("Contents/Info.plist")) {
        _ = try? handle.seekToEnd()
        try? handle.write(contentsOf: Data("\n".utf8))
        try? handle.close()
    }
    let signed = UpdateInstall.run("/usr/bin/codesign", ["--force", "--sign", "-", resigned.path])
    expect("AP-77", "...nor a copy changed after it was signed, or signed again by anyone else (even under FileKey's name), nor another developer's app",
           signed == 0 && checked(changed) == "signature" && checked(resigned) == "signature"
               && !UpdateInstall.meets(URL(fileURLWithPath: "/System/Applications/Calculator.app")))
    expect("AP-81", "a copy that isn't a FileKey release itself (a development build) never installs one; a release where it can be replaced does",
           UpdateInstall.blocker(sha256: hex, bundle: resigned) == "not-release" && UpdateInstall.blocker(sha256: hex, bundle: app) == nil)

    // What an install stopped by a crash leaves: its .dmg open at a mount point named for its process. The next launch
    // puts away those whose process is gone, and leaves the rest alone.
    let ended = Process()
    ended.executableURL = URL(fileURLWithPath: "/usr/bin/true")
    try? ended.run()
    ended.waitUntilExit()
    let gone = ended.processIdentifier
    let uuid = UUID().uuidString
    let mine = UpdateInstall.mountName()
    let owner = UpdateInstall.mountOwner(mine)
    expect("AP-79", "a mount point's name says which process opened the .dmg and when it started, and nothing else is taken for one",
           owner?.pid == getpid() && owner?.start == FileOps.processStart(getpid()) && owner?.start != 0
               && UpdateInstall.mountOwner("FileKey-update-\(gone)-5-\(uuid)").map { $0.pid == gone && $0.start == 5 } == true
               && UpdateInstall.mountOwner("FileKey-update-\(gone)-\(uuid)") == nil && UpdateInstall.mountOwner("FileKey-update-0-5-\(uuid)") == nil
               && UpdateInstall.mountOwner("FileKey-update-12-5-x") == nil && UpdateInstall.mountOwner("Other-update-12-5-\(uuid)") == nil)
    let mounts = scratchFolder("mounts")
    let open = mounts.appendingPathComponent("FileKey-update-\(gone)-1-\(UUID().uuidString)")
    let empty = mounts.appendingPathComponent("FileKey-update-\(gone)-1-\(UUID().uuidString)")
    // A process given the pid of one that's gone: the pid is running, but it started at another time.
    let reused = mounts.appendingPathComponent("FileKey-update-\(getpid())-1-\(UUID().uuidString)")
    let live = mounts.appendingPathComponent(mine)
    let other = mounts.appendingPathComponent("FileKey-update-notes")
    for d in [open, empty, reused, live, other] { try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true) }
    let attached = UpdateInstall.run("/usr/bin/hdiutil", ["attach", "-quiet", "-readonly", "-nobrowse", "-noautoopen", "-mountpoint", open.path, dmg.path])
    let mountedBefore = UpdateInstall.mountPoints().contains { $0.hasSuffix(open.lastPathComponent) }
    let swept = UpdateInstall.sweepMounts(in: mounts)
    let exists = { (d: URL) in FileManager.default.fileExists(atPath: d.path) }
    expect("AP-79", "the launch puts away a .dmg an install left open, and its mount point, once the process that opened it is gone (even if another has its pid now), and leaves this process's and anything else alone",
           attached == 0 && mountedBefore && swept == 3 && !UpdateInstall.mountPoints().contains { $0.hasSuffix(open.lastPathComponent) }
               && !exists(open) && !exists(empty) && !exists(reused) && exists(live) && exists(other))
    if UpdateInstall.mountPoints().contains(where: { $0.hasSuffix(open.lastPathComponent) }) {
        _ = UpdateInstall.run("/usr/bin/hdiutil", ["detach", "-quiet", "-force", open.path])
    }

    let near = scratchFolder("near")
    var staged: UpdateInstall.Staged?
    let stageCode = installCode { staged = try UpdateInstall.stage(dmgData, near: near, version: version, build: build, newerThan: "20260101.0000") }
    let garbage = installCode { _ = try UpdateInstall.stage(Data("not a disk image".utf8), near: near, version: version, build: build, newerThan: "20260101.0000") }
    var here = stat(), there = stat(), folderStat = stat()
    let sameDisk = staged.map { stat(near.path, &here) == 0 && stat($0.app.path, &there) == 0 && here.st_dev == there.st_dev } ?? false
    let privateFolder = staged.map { stat($0.folder.path, &folderStat) == 0 && folderStat.st_mode & 0o777 == 0o700 } ?? false
    expect("AP-76 AP-77", "the checked app waits in a private temp folder on the installed copy's disk; a download that isn't a disk image with FileKey in it is unreadable",
           stageCode == nil && staged.map { FileManager.default.fileExists(atPath: $0.app.appendingPathComponent("Contents/Info.plist").path) } == true
               && sameDisk && privateFolder && garbage == "unreadable")
    if let staged {
        FileOps.removeScratch(staged.folder)
        expect("AP-79", "...and that temp folder goes when the install stops", !FileManager.default.fileExists(atPath: staged.folder.path))
    }
}

// MARK: Recovery codes

@MainActor
private func recoveryHintTests() {
    let say = RecoveryEntryWindow.describe
    expect("RC-13", "the line under the recovery code box counts words, and a code's characters, as they're typed",
           say(.empty) == "" && say(.words(5)) == "5 of 24 words." && say(.codeLength(30)) == "30 of 74 characters.")
    expect("RC-13", "...names a word not in the list by its place, and says what to check",
           say(.unknownWord(2)) == "Word 2 isn't a recovery code word. Check its spelling.")
    expect("RC-13", "...says when there are too many words, or 24 that don't fit together (and that a last word may still be on its way)",
           say(.tooMany(25)) == "That's 25 words. A recovery code has 24."
               && say(.checksum) == "These 24 words don't match a recovery code. Check each word and the order."
               && say(.checksumTyping).hasSuffix("If you're still typing the last one, keep going."))
    expect("RC-13", "...and says a code is mistyped, for another site, or from a newer FileKey",
           say(.codeInvalid) == "This code doesn't check out. A character may be mistyped."
               && say(.wrongSite) == "This recovery code isn't for filekey.app."
               && say(.newerVersion) == "This code needs a newer FileKey. Update FileKey and try again." && say(.valid) == "")
}

@MainActor
private func recoveryDotsTests() {
    let code = "abandon ability é 🎉"
    expect("RC-07", "an app reading the recovery windows through Accessibility gets a dot for each character of the code, not the code",
           RecoveryAccess.dots(code).allSatisfy { $0 == "•" } && !RecoveryAccess.dots(code).contains("abandon"))
    expect("RC-07", "...one dot per UTF-16 unit, so lengths and ranges still line up",
           (RecoveryAccess.dots(code) as NSString).length == (code as NSString).length
               && RecoveryAccess.dots(code, NSRange(location: 2, length: 3)) == "•••")
    expect("RC-07", "...and a range outside the text gives nothing",
           RecoveryAccess.dots(code, NSRange(location: 50, length: 1)) == nil && RecoveryAccess.dots(code, NSRange(location: NSNotFound, length: 0)) == nil
               && RecoveryAccess.part("•••", NSRange(location: 1, length: 5)) == nil && RecoveryAccess.part("•••", NSRange(location: 1, length: 2)) == "••")
}

@MainActor
private func recoveryClipboardTests() {
    // A clipboard of the test's own, never the real one.
    let pb = NSPasteboard(name: NSPasteboard.Name("app.filekey.mac.unit.\(UUID().uuidString)"))
    defer { pb.releaseGlobally() }
    let clipboard = RecoveryClipboard(pasteboard: pb)
    var ended: [String] = []
    clipboard.ended = { ended.append($0) }
    let copied = clipboard.copy("dummy words for the test", for: 30)
    let items = pb.pasteboardItems ?? []
    expect("RC-04", "Copy puts the recovery code on the clipboard as one item holding the text and the marker that tells clipboard managers it's a secret",
           copied && pb.string(forType: .string) == "dummy words for the test" && items.count == 1
               && items.first.map { $0.types.contains(.string) && $0.types.contains(RecoveryClipboard.concealed) } == true)
    clipboard.clear(because: "test")
    expect("RC-04", "...and takes it off again (as when its time is up, or the window closes): the clipboard is empty",
           pb.string(forType: .string) == nil && ended == ["cleared by=test"])
    clipboard.copy("dummy words for the test", for: 30)
    pb.clearContents()
    pb.setString("something the person copied", forType: .string)
    clipboard.clear(because: "timeout")
    expect("RC-04", "...but leaves what the person copied since in place",
           pb.string(forType: .string) == "something the person copied" && ended.last == "left by=timeout")
    clipboard.clear(because: "again")
    expect("RC-04", "...and with no copy of its own there, does nothing", ended.count == 2)
}

// MARK: The sheet's bottom line, the report's length, the passkey name box, the PRF input, the recovery code box

private func sheetLineTests() {
    let what = "encrypting “a.txt”, started \(Origin.finder.route)"
    expect("PK-20 AP-20", "the progress window's bottom line says what the passkey prompt is for, and how it was asked",
           Wording.requestLine(what, waiting: 0, needsContinue: false) == "This passkey prompt is for encrypting “a.txt”, started through the right-click menu.")
    expect("PK-20 AP-20", "...and how many requests wait behind it",
           Wording.requestLine(what, waiting: 1, needsContinue: false).hasSuffix("right-click menu. Another one is waiting.")
               && Wording.requestLine(what, waiting: 3, needsContinue: false).hasSuffix("right-click menu. 3 others are waiting."))
    expect("PK-12 AP-25", "...and while Continue waits, it says to click Continue to open the prompt",
           Wording.requestLine("showing your recovery code", waiting: 0, needsContinue: true) == "Click Continue to open the passkey prompt for showing your recovery code.")
}

private func reportCapTests() {
    let lines = (1...8).map { "Not encrypted: f\($0).txt is already encrypted." }
    let shown = Wording.reportShown(lines)
    expect("AP-23", "the report shows at most six lines, then how many more there are and where to see them all",
           shown.count == 7 && Array(shown.prefix(6)) == Array(lines.prefix(6))
               && shown.last == "…and 2 more. See Logs in the FileKey menu for all of them.")
    expect("AP-23", "...and six or fewer as they are",
           Wording.reportShown(Array(lines.prefix(6))) == Array(lines.prefix(6)) && Wording.reportShown([]).isEmpty)
}

@MainActor
private func passkeyNameTests() {
    let long = String(repeating: "n", count: 50)
    expect("PK-30", "the passkey name box keeps a name on one line: line breaks, tabs and other control characters become spaces",
           PasskeySetupWindow.cleanName("Work\nMac\u{7}\tkey\r\n") == "Work Mac  key ") // CR LF is one character
    expect("PK-30", "...and at most 40 characters, counting an emoji or an accented letter as one",
           PasskeySetupWindow.cleanName(long) == String(repeating: "n", count: 40)
               && PasskeySetupWindow.cleanName(String(repeating: "é👍", count: 25)).count == 40)
}

private func prfInputTests() {
    expect("PK-33", "the passkey is asked for FileKey's key with filekey.app's own input: SHA-256 of \"FILEKEY-v1/prf-input/identity\"",
           FK.prfInputSalt == Data(SHA256.hash(data: Data("FILEKEY-v1/prf-input/identity".utf8))))
}

/// What the sheet is asked for, read back from the requests FileKey hands macOS (the app passes filekey.app's rpId).
@MainActor
private func passkeyRequestTests() {
    let rp = FK.defaultRpId
    let any = (try? PasskeyClient.assertionRequests(rpId: rp, salt1: FK.prfInputSalt)) ?? []
    let platform = any.first as? ASAuthorizationPlatformPublicKeyCredentialAssertionRequest
    expect("PK-01 PK-33", "a sign-in asks for a passkey of filekey.app's, user verification required, for its PRF of filekey.app's input as it is (no second input)",
           rp == "filekey.app" && platform?.relyingPartyIdentifier == rp && platform?.userVerificationPreference == .required
               && platform?.prf?.inputValues?.saltInput1 == FK.prfInputSalt && platform?.prf?.inputValues.map { $0.saltInput2 == nil } == true
               && platform?.allowedCredentials.isEmpty == true)
    expect("PK-01 SK-12", "...offers any of the site's passkeys, and never a security key (FileKey asks those itself)",
           any.count == 1 && !any.contains { $0 is ASAuthorizationSecurityKeyPublicKeyCredentialAssertionRequest })
    let quick = (try? PasskeyClient.assertionRequests(rpId: rp, salt1: FK.prfInputSalt, quickLook: true)) ?? []
    let look = quick.first as? ASAuthorizationPlatformPublicKeyCredentialAssertionRequest
    expect("PK-37", "a lock's look for a passkey on this Mac asks for this Mac's passkeys alone (no security key), the same way: user verification required, filekey.app's input as it is",
           quick.count == 1 && look?.relyingPartyIdentifier == rp && look?.userVerificationPreference == .required
               && look?.prf?.inputValues?.saltInput1 == FK.prfInputSalt && look?.allowedCredentials.isEmpty == true)
    let made = Data([7, 7, 7, 7, 1])
    let only = (try? PasskeyClient.assertionRequests(rpId: rp, salt1: FK.prfInputSalt, only: made)) ?? []
    let alone = only.first as? ASAuthorizationPlatformPublicKeyCredentialAssertionRequest
    expect("PK-24", "the sign-in for a passkey just saved offers that passkey alone, and no security key",
           only.count == 1 && alone?.allowedCredentials.map(\.credentialID) == [made] && alone?.userVerificationPreference == .required
               && alone?.prf?.inputValues?.saltInput1 == FK.prfInputSalt)
    let a = try? PasskeyClient.registrationRequest(rpId: rp, name: "FileKey · Test")
    let b = try? PasskeyClient.registrationRequest(rpId: rp, name: "FileKey · Test")
    expect("PK-24 PK-31", "a new passkey is saved for filekey.app under the name given, with user verification and a check that it can make a PRF key",
           a?.relyingPartyIdentifier == rp && a?.name == "FileKey · Test" && a?.displayName == "FileKey · Test"
               && a?.userVerificationPreference == .required && a?.prf?.shouldCheckForSupport == true)
    expect("PK-24 PK-31", "...each under a new random account id, so it never replaces a passkey already there",
           a?.userID.count == 16 && b?.userID.count == 16 && a?.userID != b?.userID)
    let backup = try? PasskeyClient.registrationRequest(rpId: rp, name: "FileKey Backup · Test", prfSalt: FK.prfInputSalt)
    // With input values, macOS still says whether it can make a key at all (shouldCheckForSupport stays true), which
    // the save's answer is checked for.
    expect("BK-03", "a backup key's save asks for its PRF key too, with the raw input a sign-in uses, and whether it can make one, under its own name and a new random account id, with user verification",
           backup?.prf?.inputValues?.saltInput1 == FK.prfInputSalt && backup?.prf?.inputValues?.saltInput2 == nil
               && backup?.prf?.shouldCheckForSupport == true && backup?.name == "FileKey Backup · Test"
               && backup?.userVerificationPreference == .required && backup?.userID.count == 16 && backup?.userID != a?.userID)
}

@MainActor
private func recoveryBoxTests() {
    // The box in Decrypt with Recovery Code…'s own window, as that window sets it up.
    let entry = RecoveryEntryWindow()
    let box = entry.textView
    expect("RC-21", "the recovery code box takes plain text with no help from spelling, grammar, completion, text replacement, data detection, inline predictions or Writing Tools, and keeps no undo",
           !box.isRichText && !box.importsGraphics && !box.allowsUndo && !box.usesFindBar && !box.isContinuousSpellCheckingEnabled
               && !box.isGrammarCheckingEnabled && !box.isAutomaticSpellingCorrectionEnabled && !box.isAutomaticTextCompletionEnabled
               && !box.isAutomaticTextReplacementEnabled && !box.isAutomaticQuoteSubstitutionEnabled && !box.isAutomaticDashSubstitutionEnabled
               && !box.isAutomaticDataDetectionEnabled && !box.isAutomaticLinkDetectionEnabled && !box.smartInsertDeleteEnabled
               && box.enabledTextCheckingTypes == 0 && box.inlinePredictionType == .no && box.writingToolsBehavior == .none)
    expect("RC-07 RC-21", "...and its window asks to be left out of screenshots and screen sharing (sharingType none)",
           entry.window.sharingType == .none)
    box.string = "abandon ability"
    box.setSelectedRange(NSRange(location: 0, length: 7))
    let copy = NSMenuItem(title: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
    let cut = NSMenuItem(title: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
    expect("RC-21", "the recovery code box has no Copy or Cut, and gives nothing to drag or to the Services menu",
           !box.validateUserInterfaceItem(copy) && !box.validateUserInterfaceItem(cut) && box.writablePasteboardTypes.isEmpty)
    let click = NSEvent.mouseEvent(with: .rightMouseDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0,
                                   context: nil, eventNumber: 0, clickCount: 1, pressure: 1)
    expect("RC-21", "...and its right-click menu has only Paste and Select All",
           click.flatMap { box.menu(for: $0) }?.items.map(\.title) == ["Paste", "Select All"])
    let press = NSEvent.mouseEvent(with: .leftMouseDragged, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0,
                                   context: nil, eventNumber: 0, clickCount: 1, pressure: 1)
    expect("RC-21", "...and a drag of what's selected in it doesn't start",
           press.map { !box.dragSelection(with: $0, offset: .zero, slideBack: false) } == true)
    entry.window.close()
}

private func statusIconTests() {
    let waiting = Wording.statusIcon(waiting: true, busy: true)
    expect("PK-17 AP-14", "while a request has its turn at the passkey, the menu bar icon is a fingerprint, labelled for Accessibility",
           waiting.symbol == "touchid" && waiting.label == "FileKey, waiting for your passkey"
               && Wording.statusIcon(waiting: true, busy: false) == waiting)
    let working = Wording.statusIcon(waiting: false, busy: true), idle = Wording.statusIcon(waiting: false, busy: false)
    expect("PK-17 AP-14", "...otherwise the lock: “FileKey, working” while work goes on, “FileKey” when idle",
           working.symbol == "lock.fill" && working.label == "FileKey, working" && idle.symbol == "lock.fill" && idle.label == "FileKey"
               && NSImage(systemSymbolName: waiting.symbol, accessibilityDescription: nil) != nil
               && NSImage(systemSymbolName: idle.symbol, accessibilityDescription: nil) != nil)
}

@MainActor private func placementTests() {
    let left = NSRect(x: 0, y: 0, width: 1000, height: 800), right = NSRect(x: 1000, y: -200, width: 2000, height: 1200)
    // A sixth of the way across the free space on the screen it left, and a tenth of the way up.
    let moved = ScreenInUse.moving(NSRect(x: 100, y: 50, width: 400, height: 300), from: left, to: right)
    expect("AP-29", "a window moved to the screen in use keeps its place: as far across and up the new screen as it was on the old",
           moved.size == NSSize(width: 400, height: 300) && abs(moved.minX - (1000 + 1600.0 / 6)) < 0.01 && abs(moved.minY - (-200 + 90)) < 0.01)
    let lost = ScreenInUse.moving(NSRect(x: -5000, y: 0, width: 400, height: 300), from: nil, to: right)
    expect("AP-29", "...one on no screen goes a little above the middle of it",
           lost.minX == 1000 + 800 && lost.minY == -200 + 900 * 0.6)
    let big = ScreenInUse.moving(NSRect(x: 0, y: 0, width: 2500, height: 1500), from: nil, to: right)
    expect("AP-29", "...and one bigger than the screen is made to fit it",
           big == right)
}

@MainActor private func logsCopyTests() {
    let logs = LogsWindow(version: "9.9", build: "20991231.2359")
    let board = NSPasteboard(name: NSPasteboard.Name("app.filekey.mac.unit.\(getpid())"))
    defer { board.releaseGlobally() }
    logs.pasteboard = board
    board.clearContents()
    board.setString("something else", forType: .string)
    logs.log("Finder: encrypt “a.txt”")
    logs.log("Encrypted a.txt → a.txt.filekey (0.1s)")
    logs.copyAll()
    let text = board.string(forType: .string) ?? ""
    let lines = text.components(separatedBy: "\n")
    expect("AP-39", "Copy All puts the whole log on the clipboard as plain text, in place of what was there: this copy's version, a blank line, then the day's heading and every line",
           lines.count == 6 && lines[0] == "FileKey for Mac 9.9 (build 20991231.2359)" && lines[1].isEmpty
               && lines[3].hasSuffix("  Finder: encrypt “a.txt”") && lines[4].hasSuffix("  Encrypted a.txt → a.txt.filekey (0.1s)") && lines[5].isEmpty
               && (board.types ?? []).contains(.string) && (board.types ?? []).allSatisfy { [.string, .init("NSStringPboardType")].contains($0) }
               && !text.contains("something else"))
    logs.clear()
    logs.copyAll()
    expect("AP-39", "...and once Clear has emptied the log, just the version",
           board.string(forType: .string) == "FileKey for Mac 9.9 (build 20991231.2359)\n")
}

@MainActor private func progressKeyTests() {
    let progress = ProgressWindow()
    progress.showReport(["Didn't encrypt “a.txt” because the passkey prompt was cancelled."])
    progress.setButtons(stop: false, ok: true)
    func views(_ v: NSView?) -> [NSView] { guard let v else { return [] }; return [v] + v.subviews.flatMap(views) }
    let all = views(progress.window.contentView)
    let shown = all.compactMap { $0 as? NSButton }.filter { !$0.isHiddenOrHasHiddenAncestor }
    let stop = all.compactMap { $0 as? NSButton }.first { $0.title == "Stop" }
    expect("AP-28", "with a report up, OK is the one button showing and Return presses it; Stop has no key of its own",
           shown.map(\.title) == ["OK"] && shown.first?.keyEquivalent == "\r" && stop?.keyEquivalent == "")
    expect("AP-28", "...and the window has nowhere to type: no text field takes the keyboard",
           !all.contains { ($0 as? NSTextField)?.isEditable == true || ($0 as? NSTextView)?.isEditable == true }
               && all.allSatisfy { !($0 is NSTextField) || !$0.acceptsFirstResponder })
}

@MainActor private func progressFitTests() {
    let progress = ProgressWindow()
    func views(_ v: NSView?) -> [NSView] { guard let v else { return [] }; return [v] + v.subviews.flatMap(views) }
    /// Whether the button is all inside the window's content, where it can be seen.
    func inView(_ title: String) -> Bool {
        progress.window.contentView?.layoutSubtreeIfNeeded()
        guard let content = progress.window.contentView,
              let b = views(content).compactMap({ $0 as? NSButton }).first(where: { $0.title == title && !$0.isHiddenOrHasHiddenAncestor })
        else { return false }
        return content.bounds.contains(b.convert(b.bounds, to: content))
    }
    let long = String(repeating: "a long file name ", count: 12)
    progress.showProgress((1...30).map { ProgressWindow.Row(text: "Encrypting “\(long)\($0)”: 1 MB of 4 MB", fraction: 0.25) })
    progress.showReport((1...8).map { "Couldn't decrypt “\(long)\($0)”, “\(long)b” and “\(long)c”: nobody answered the passkey sheet in time." })
    progress.setButtons(stop: true, ok: false)
    let crowded = progress.fitsScreen
    expect("AP-11 AP-23", "with more progress rows and report lines than the screen holds, the window stays on the screen, they scroll, and Stop still shows",
           crowded.onScreen && crowded.scrolls && inView("Stop"))
    if let dir = ProcessInfo.processInfo.environment["FK_UNIT_SNAPSHOTS"] { snapshot(progress.window, to: "\(dir)/progress-crowded.png") }
    progress.showProgress([])
    progress.showReport(["Didn't encrypt “a.txt” because the passkey prompt was cancelled."])
    progress.setButtons(stop: false, ok: true)
    let calm = progress.fitsScreen
    expect("AP-23", "...and with one line, nothing scrolls: the window is just tall enough for it and OK",
           calm.onScreen && !calm.scrolls && inView("OK") && progress.window.frame.height < 200)
    if let dir = ProcessInfo.processInfo.environment["FK_UNIT_SNAPSHOTS"] { snapshot(progress.window, to: "\(dir)/progress-calm.png") }
}

// MARK: Open at Login

/// When a launch turns Open at Login on, and what a pick of it in the menu does. Only the decisions: the unit tests
/// never call macOS's Login Items.
private func loginItemTests() {
    let apps = "/Applications/FileKey.app"
    let translocated = "/private/var/folders/xy/abc123/T/AppTranslocation/5A3C1E2B-0D4F-4C6A-9E8B-7F1D2C3B4A5E/d/FileKey.app"
    let image = "/Volumes/FileKey/FileKey.app"
    expect("AP-74", "the first launch from a lasting place (Applications) turns Open at Login on",
           LoginItem.launchDefault(alreadySet: false, bundlePath: apps, readOnlyVolume: false) == .turnOn)
    expect("AP-74", "...once: not again after it's been turned on or the person has chosen",
           LoginItem.launchDefault(alreadySet: true, bundlePath: apps, readOnlyVolume: false) == .leave("set"))
    expect("AP-74", "...not from the temporary spot macOS runs a downloaded app from until it's moved",
           LoginItem.launchDefault(alreadySet: false, bundlePath: translocated, readOnlyVolume: false) == .leave("translocated"))
    expect("AP-74", "...nor from the disk image (a read-only volume)",
           LoginItem.launchDefault(alreadySet: false, bundlePath: image, readOnlyVolume: true) == .leave("read-only"))
    expect("AP-74", "...and once the person has chosen, that stands wherever FileKey runs from",
           LoginItem.launchDefault(alreadySet: true, bundlePath: translocated, readOnlyVolume: false) == .leave("set")
               && LoginItem.launchDefault(alreadySet: true, bundlePath: image, readOnlyVolume: true) == .leave("set"))
    expect("AP-75", "picking Open at Login turns it off while it's on, and on while it's off or macOS reports no entry",
           LoginItem.pick(from: .on) == .turnOff && LoginItem.pick(from: .off) == .turnOn && LoginItem.pick(from: .unavailable) == .turnOn)
    expect("AP-75", "...and while it waits for the person to allow it, opens Login Items in System Settings",
           LoginItem.pick(from: .needsApproval) == .openSettings)
    func after(_ pick: LoginItem.Pick, _ failure: String?, _ state: LoginItemState) -> LoginItem.Outcome {
        LoginItem.outcome(of: pick, failure: failure, after: state)
    }
    expect("AP-75", "after a pick: turned on or off as asked, nothing more; asked to wait for approval, Login Items in System Settings",
           after(.turnOn, nil, .on) == .done && after(.turnOff, nil, .off) == .done
               && after(.turnOn, nil, .needsApproval) == .openSettings && after(.openSettings, nil, .needsApproval) == .openSettings)
    expect("AP-75", "...Login Items too when macOS answers with an error but leaves it waiting for approval (the person turned FileKey off there)",
           after(.turnOn, "SMAppServiceErrorDomain#9", .needsApproval) == .openSettings)
    expect("AP-75", "...and saying it didn't happen only when macOS answered with an error and the state isn't what was asked for",
           after(.turnOn, "e#1", .off) == .couldNotTurnOn && after(.turnOn, "e#1", .unavailable) == .couldNotTurnOn
               && after(.turnOff, "e#1", .on) == .couldNotTurnOff
               && after(.turnOn, "e#1", .on) == .done && after(.turnOff, "e#1", .off) == .done && after(.turnOn, nil, .off) == .done)
    expect("AP-74", "a launch's turning it on is settled once it worked, or it's on or waiting for approval whatever macOS answered; otherwise the next launch tries again",
           LoginItem.settled(failure: nil, after: .on) && LoginItem.settled(failure: "e#1", after: .on)
               && LoginItem.settled(failure: "e#9", after: .needsApproval) && LoginItem.settled(failure: nil, after: .needsApproval)
               && !LoginItem.settled(failure: "e#1", after: .off) && !LoginItem.settled(failure: "e#1", after: .unavailable))
}

/// The window's content drawn into a PNG at `path`, the way it would show (FK_UNIT_SNAPSHOTS, to look at a layout).
@MainActor private func snapshot(_ window: NSWindow, to path: String) {
    guard let view = window.contentView else { return }
    view.layoutSubtreeIfNeeded()
    guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
    view.cacheDisplay(in: view.bounds, to: rep)
    try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
}
