// Check for Updates…: only when the person chooses it, never on its own. One request for a small file on
// filekey.app, sent with no cookies, no cache and a plain user agent (no version or system details), then a
// small window that says what it found. Nothing is downloaded unless the person then chooses Install
// (UpdateInstall.swift), which downloads the new version from filekey.app and installs it only once it has checked
// it's a FileKey release. The new version, on its first launch after that Install, asks for the same file once more,
// the same way, for its What's new lines.
import AppKit

/// What filekey.app says the newest FileKey for Mac is. It publishes https://filekey.app/mac/latest.json:
///
///     {"version": "1.3", "build": "20270115.0900", "url": "https://filekey.app/mac/", "sha256": "<64 hex digits>",
///      "whatsNew": [{"version": "1.3", "changes": ["…", "…"]}, {"version": "1.2", "changes": ["…"]}]}
///
/// `build` is the app's CFBundleVersion, yyyymmdd.hhmm, which only goes up, so it's what is compared;
/// `version` is what people see. `url` (optional) is the download page, used only if it's on filekey.app.
/// `sha256` (optional) is the SHA-256 of the .dmg beside the file (filekey.app/mac/FileKey.dmg): without it, there's
/// nothing to check a download against, so FileKey offers the download page instead of installing.
/// `whatsNew` (optional) has the Mac page's What's new lines, by version: the update window lists those of every
/// version newer than this copy, newest first, and so does the window after an update.
struct LatestVersion: Equatable {
    let version: String
    let build: String
    let page: URL
    /// Whether the page came from the file (otherwise it's the default download page).
    let pageGiven: Bool
    /// The .dmg's SHA-256, in lowercase hex, if the file gives one.
    var sha256: String? = nil
    /// The What's new lines the file gives, by version, as it lists them.
    var whatsNew: [WhatsNew] = []
}

/// One version's lines in latest.json's What's new list: the same lines as filekey.app/mac/'s What's new.
struct WhatsNew: Equatable {
    let version: String
    let changes: [String]
}

enum UpdateResult: Equatable {
    /// This copy is the newest (or newer than what filekey.app lists).
    case current
    case newer(LatestVersion)
    /// No answer to go by. The reason is a short code for the log: no-info (filekey.app has no file),
    /// unreadable, unreachable, http-<status>, cancelled, or test-no-url.
    case failed(String)
}

enum UpdateCheck {
    static let defaultURL = URL(string: "https://filekey.app/mac/latest.json")!
    static let defaultPage = URL(string: "https://filekey.app/mac/")!
    /// The file is a few dozen bytes; anything much bigger isn't it.
    static let maxBytes = 64 * 1024

    /// A request with no cookies, no cache and the plain user agent "FileKey" (no version or system details), and
    /// the session it goes through, which keeps nothing: Check for Updates asks for latest.json this way, and Install
    /// downloads the .dmg this way.
    static func plainRequest(_ url: URL, wait: TimeInterval) -> URLRequest {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData, timeoutInterval: wait)
        request.setValue("FileKey", forHTTPHeaderField: "User-Agent")
        return request
    }

    /// `total` limits the whole request, not just each wait for more data, so a server sending a byte at a time can't
    /// keep the window waiting.
    static func plainSession(total: TimeInterval) -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.urlCache = nil
        config.urlCredentialStorage = nil
        config.timeoutIntervalForResource = total
        return URLSession(configuration: config)
    }

    /// Ask `url` for the newest version and compare it with `currentBuild`.
    static func fetch(from url: URL, currentBuild: String) async -> UpdateResult {
        switch await read(url, wait: 15) {
        case .success(let data): return judge(data, currentBuild: currentBuild)
        case .failure(let failure): return .failed(failure.code)
        }
    }

    /// Ask `url` for its What's new lines alone (after an update, `wait` seconds at most): none if there's no answer
    /// in time or nothing in it to show.
    static func whatsNew(from url: URL, wait: TimeInterval) async -> [WhatsNew] {
        guard case .success(let data) = await read(url, wait: wait),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [] }
        return whatsNewList(object["whatsNew"])
    }

    /// Why there's no file to go by: one of UpdateResult's failure codes.
    struct ReadFailure: Error { let code: String }

    /// The file at `url`, read the plain way (no cookies, no cache, redirects only within filekey.app), at most
    /// maxBytes and `wait` seconds.
    private static func read(_ url: URL, wait: TimeInterval) async -> Result<Data, ReadFailure> {
        let request = plainRequest(url, wait: wait)
        let session = plainSession(total: wait)
        // Once there's an answer (or a reason to stop reading), nothing more is downloaded.
        defer { session.invalidateAndCancel() }
        do {
            let (bytes, response) = try await session.bytes(for: request, delegate: StayOnFileKey())
            if let http = response as? HTTPURLResponse {
                if http.statusCode == 404 { return .failure(ReadFailure(code: "no-info")) }
                guard http.statusCode == 200 else { return .failure(ReadFailure(code: "http-\(http.statusCode)")) }
            }
            var data = Data()
            for try await byte in bytes {
                data.append(byte)
                if data.count > maxBytes { return .failure(ReadFailure(code: "unreadable")) }
            }
            return .success(data)
        } catch {
            if Task.isCancelled { return .failure(ReadFailure(code: "cancelled")) }
            switch (error as? URLError)?.code {
            case .cancelled?: return .failure(ReadFailure(code: "cancelled"))
            // Test builds read a local file; a missing one is the same as filekey.app having none.
            case .fileDoesNotExist?: return .failure(ReadFailure(code: "no-info"))
            default: return .failure(ReadFailure(code: "unreachable"))
            }
        }
    }

    /// Read the file and say whether it lists a newer build than `currentBuild`.
    static func judge(_ data: Data, currentBuild: String) -> UpdateResult {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let version = object["version"] as? String, isShowable(version),
              let build = object["build"] as? String, let remote = buildNumber(build),
              let local = buildNumber(currentBuild) else { return .failed("unreadable") }
        guard remote > local else { return .current }
        let sha256 = (object["sha256"] as? String).flatMap(sha256Hex)
        let whatsNew = whatsNewList(object["whatsNew"])
        if let text = object["url"] as? String, let url = URL(string: text), isFileKeyPage(url) {
            return .newer(LatestVersion(version: version, build: build, page: url, pageGiven: true, sha256: sha256, whatsNew: whatsNew))
        }
        return .newer(LatestVersion(version: version, build: build, page: defaultPage, pageGiven: false, sha256: sha256, whatsNew: whatsNew))
    }

    /// The most What's new lines a window lists; the Mac page has them all.
    static let maxChanges = 8

    /// latest.json's whatsNew, keeping only what makes sense: entries with a version of digits and dots, and lines
    /// short and plain enough to show. Anything else in it is left out, so a slip there never stops a check.
    static func whatsNewList(_ value: Any?) -> [WhatsNew] {
        guard let items = value as? [Any] else { return [] }
        return items.prefix(20).compactMap { item in
            guard let entry = item as? [String: Any], let version = entry["version"] as? String, versionParts(version) != nil,
                  let lines = entry["changes"] as? [Any] else { return nil }
            let changes = lines.prefix(maxChanges).compactMap { ($0 as? String).flatMap(showableLine) }
            return changes.isEmpty ? nil : WhatsNew(version: version, changes: changes)
        }
    }

    /// A What's new line as it can be shown: trimmed, at most 300 characters, with no control, invisible or
    /// direction-changing characters (so the file can't reorder what the person reads, or show a blank line); nil for
    /// anything else. Invisible covers every character Unicode says to draw as nothing, whatever its category.
    static func showableLine(_ text: String) -> String? {
        let line = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !line.isEmpty, line.count <= 300 else { return nil }
        for scalar in line.unicodeScalars {
            if scalar.properties.isDefaultIgnorableCodePoint { return nil }
            switch scalar.properties.generalCategory {
            case .control, .format, .lineSeparator, .paragraphSeparator, .privateUse, .surrogate, .unassigned: return nil
            default: continue
            }
        }
        return line
    }

    /// A version of digits and dots (1.2, 1.1.1) as numbers, which compare in order; nil for anything else.
    static func versionParts(_ text: String) -> [Int]? {
        let parts = text.split(separator: ".", omittingEmptySubsequences: false)
        guard text.count <= 32, (1...4).contains(parts.count) else { return nil }
        var numbers: [Int] = []
        for part in parts {
            guard (1...6).contains(part.count), part.allSatisfy({ ("0"..."9").contains($0) }), let n = Int(part) else { return nil }
            numbers.append(n)
        }
        return numbers
    }

    /// Whether version `a` comes before `b`: 1.9 before 1.10, and 1.2 the same as 1.2.0.
    static func versionBefore(_ a: [Int], _ b: [Int]) -> Bool {
        for i in 0..<max(a.count, b.count) {
            let x = i < a.count ? a[i] : 0, y = i < b.count ? b[i] : 0
            if x != y { return x < y }
        }
        return false
    }

    /// The What's new lines to list, newest version first: those of every version after `after` up to and including
    /// `through`, or, with no `after` (or one that isn't digits and dots), `through`'s own. A version listed twice
    /// counts once, as first listed. At most maxChanges lines.
    static func changes(_ list: [WhatsNew], after: String?, through: String) -> [String] {
        guard let top = versionParts(through) else { return [] }
        let floor = after.flatMap(versionParts)
        var picked: [(version: [Int], changes: [String])] = []
        for entry in list {
            guard let v = versionParts(entry.version), !versionBefore(top, v) else { continue }
            if let floor { guard versionBefore(floor, v) else { continue } } else { guard !versionBefore(v, top) else { continue } }
            if picked.contains(where: { !versionBefore($0.version, v) && !versionBefore(v, $0.version) }) { continue }
            picked.append((v, entry.changes))
        }
        let lines = picked.sorted { versionBefore($1.version, $0.version) }.flatMap(\.changes)
        return Array(lines.prefix(maxChanges))
    }

    /// A SHA-256 written as 64 hex digits (either case), in lowercase; nil for anything else.
    static func sha256Hex(_ text: String) -> String? {
        guard text.utf8.count == 64, text.unicodeScalars.allSatisfy({ ("0"..."9").contains($0) || ("a"..."f").contains($0) || ("A"..."F").contains($0) }) else {
            return nil
        }
        return text.lowercased()
    }

    /// yyyymmdd.hhmm as two numbers, which compare in order; nil for anything else.
    static func buildNumber(_ text: String) -> (Int, Int)? {
        let parts = text.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 2, parts[0].count == 8, parts[1].count == 4,
              parts.allSatisfy({ $0.allSatisfy { ("0"..."9").contains($0) } }),
              let day = Int(parts[0]), let time = Int(parts[1]) else { return nil }
        return (day, time)
    }

    /// A version short and plain enough to show: letters, digits, dots, dashes and spaces, so the file can't
    /// put look-alike or direction-changing characters in front of the person.
    static func isShowable(_ version: String) -> Bool {
        !version.isEmpty && version.count <= 32 && version.unicodeScalars.allSatisfy {
            ("a"..."z").contains($0) || ("A"..."Z").contains($0) || ("0"..."9").contains($0) || $0 == "." || $0 == "-" || $0 == " "
        }
    }

    /// FileKey's own site (or one of its subdomains), over HTTPS.
    static func isFileKeyPage(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "https", let host = url.host?.lowercased(), url.user == nil, url.password == nil else { return false }
        return host == "filekey.app" || host.hasSuffix(".filekey.app")
    }
}

/// Follows a redirect only to FileKey's own site, so the answer (and the download) always comes from filekey.app.
final class StayOnFileKey: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest) async -> URLRequest? {
        guard let url = request.url, UpdateCheck.isFileKeyPage(url) else { return nil }
        return request
    }
}

/// The small window that says what the check found: a heading, a line under it, the What's new lines when there
/// are any, and one or two buttons. It isn't modal, so Finder's Encrypt and Decrypt with FileKey keep working while
/// it's open.
@MainActor
final class UpdateWindow: NSObject, NSWindowDelegate {
    let window: NSWindow
    private let icon = NSImageView()
    private let headline = NSTextField(wrappingLabelWithString: "")
    private let detail = NSTextField(wrappingLabelWithString: "")
    /// "What's new", and under it the lines, each after a bullet, in the gray of the line above.
    private let newTitle = NSTextField(labelWithString: "What's new")
    private let newList = NSTextField(wrappingLabelWithString: "")
    private let spinner = NSProgressIndicator()
    private let primary = HoverButton(title: "OK", target: nil, action: nil)
    private let secondary = HoverButton(title: "Cancel", target: nil, action: nil)
    private var onPrimary: (() -> Void)?
    private var onSecondary: (() -> Void)?
    /// What closing the window by its close button means: the same as the secondary button, or, with only
    /// one button, the same as that one.
    private var onClose: (() -> Void)?
    /// The headline, the line under it and the buttons, one above the other, beside the icon.
    private var column = NSStackView()
    /// Wide enough that "filekey.app doesn't list a version of FileKey for Mac yet." fits on one line.
    private static let width: CGFloat = 440
    /// The What's new list is at most this tall, so the window always fits on a laptop's screen; the Mac page has
    /// the rest.
    static let maxListHeight: CGFloat = 240
    /// The space around the content, the same on every side (under the buttons too).
    private static let margin: CGFloat = 20
    private static let iconSize: CGFloat = 56
    #if FILEKEY_TEST_HOOKS
    /// Test builds only: told each time the window shows something new.
    var changed: (() -> Void)?
    #endif

    override init() {
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: Self.width, height: 150),
                          styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.title = "FileKey Updates"
        window.isReleasedWhenClosed = false
        window.collectionBehavior.insert(.moveToActiveSpace)
        super.init()
        window.delegate = self

        icon.image = NSApp.applicationIconImage
        icon.imageScaling = .scaleProportionallyUpOrDown
        headline.font = .boldSystemFont(ofSize: 13)
        detail.font = .systemFont(ofSize: 12)
        detail.textColor = .secondaryLabelColor
        newTitle.font = .boldSystemFont(ofSize: 12)
        newTitle.textColor = .labelColor
        spinner.style = .spinning
        spinner.controlSize = .small
        primary.keyEquivalent = "\r"
        secondary.keyEquivalent = "\u{1b}"
        primary.target = self
        primary.action = #selector(pressPrimary)
        secondary.target = self
        secondary.action = #selector(pressSecondary)

        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let buttons = NSStackView(views: [spinner, spacer, secondary, primary])
        buttons.spacing = 8
        let text = NSStackView(views: [headline, detail, newTitle, newList, buttons])
        text.orientation = .vertical
        text.alignment = .leading
        text.spacing = 8
        // With no What's new lines, both parts are hidden and drop out of the stack, so the buttons sit 14 points
        // under the line under the headline, as they always have.
        text.setCustomSpacing(14, after: detail)
        text.setCustomSpacing(6, after: newTitle)
        text.setCustomSpacing(16, after: newList)
        column = text
        // The window sizes its content view; the icon and the text sit inside it with the same margin on every
        // side, and show() makes the window as tall as the text needs. (The content view used to be a stack view
        // sizing itself, and the window came out short by the bottom margin, leaving the buttons on its edge.)
        let root = NSView()
        window.contentView = root
        root.addSubview(icon)
        root.addSubview(text)
        for v in [icon, headline, detail, newTitle, newList, buttons, text] as [NSView] { v.translatesAutoresizingMaskIntoConstraints = false }
        let m = Self.margin
        let textWidth = Self.textWidth
        // Wrapping labels work out their height for this width, not for whatever width they had before.
        headline.preferredMaxLayoutWidth = textWidth
        detail.preferredMaxLayoutWidth = textWidth
        newList.preferredMaxLayoutWidth = textWidth
        NSLayoutConstraint.activate([
            icon.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: m),
            icon.topAnchor.constraint(equalTo: root.topAnchor, constant: m),
            icon.widthAnchor.constraint(equalToConstant: Self.iconSize),
            icon.heightAnchor.constraint(equalToConstant: Self.iconSize),
            icon.bottomAnchor.constraint(lessThanOrEqualTo: root.bottomAnchor, constant: -m),
            text.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 14),
            text.topAnchor.constraint(equalTo: root.topAnchor, constant: m),
            text.trailingAnchor.constraint(lessThanOrEqualTo: root.trailingAnchor, constant: -m),
            text.bottomAnchor.constraint(lessThanOrEqualTo: root.bottomAnchor, constant: -m),
            text.widthAnchor.constraint(equalToConstant: textWidth),
            headline.widthAnchor.constraint(equalToConstant: textWidth),
            detail.widthAnchor.constraint(equalToConstant: textWidth),
            newList.widthAnchor.constraint(equalToConstant: textWidth),
            buttons.widthAnchor.constraint(equalToConstant: textWidth),
        ])
    }

    /// While the check runs: a spinner and Cancel. The person has just chosen Check for Updates, so the window
    /// comes forward with the keyboard.
    func showChecking(cancel: @escaping () -> Void) {
        show(headline: "Checking for updates…", detail: "Checking filekey.app for the latest version.", changes: [],
             primary: nil, secondary: ("Cancel", cancel), busy: true, takeKeyboard: true)
    }

    /// While an install runs: a spinner and Cancel. It takes the keyboard only if FileKey is the app in front.
    func showWorking(headline: String, detail: String, cancel: @escaping () -> Void) {
        show(headline: headline, detail: detail, changes: [], primary: nil, secondary: ("Cancel", cancel), busy: true, takeKeyboard: NSApp.isActive)
    }

    /// What the check found, with What's new lines (if any) and one button (OK) or two (an action and a way out). If
    /// the person has gone to another app meanwhile, the window shows on top without taking the keyboard, so what
    /// they type there (Return, say) can't press its buttons.
    func showResult(headline: String, detail: String, changes: [String] = [], primary: (String, () -> Void), secondary: (String, () -> Void)? = nil) {
        show(headline: headline, detail: detail, changes: changes, primary: primary, secondary: secondary, busy: false, takeKeyboard: NSApp.isActive)
    }

    func bringForward() {
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
    }

    /// Close it as its close button would.
    func close() {
        if window.isVisible { window.performClose(nil) }
    }

    private func show(headline text: String, detail more: String, changes: [String], primary first: (String, () -> Void)?, secondary second: (String, () -> Void)?, busy: Bool, takeKeyboard: Bool) {
        headline.stringValue = text
        detail.stringValue = more
        let lines = Self.fitting(changes)
        newTitle.isHidden = lines.isEmpty
        newList.isHidden = lines.isEmpty
        newList.attributedStringValue = Self.bulleted(lines)
        primary.isHidden = first == nil
        primary.title = first?.0 ?? "OK"
        onPrimary = first?.1
        secondary.isHidden = second == nil
        secondary.title = second?.0 ?? "Cancel"
        onSecondary = second?.1
        onClose = second?.1 ?? first?.1
        spinner.isHidden = !busy
        if busy { spinner.startAnimation(nil) } else { spinner.stopAnimation(nil) }
        // As tall as the text (or the icon, if that's taller) plus the margin above and below.
        column.layoutSubtreeIfNeeded()
        let height = max(column.fittingSize.height, Self.iconSize) + 2 * Self.margin
        window.setContentSize(NSSize(width: Self.width, height: height))
        if !window.isVisible { placeOnScreenInUse() }
        if takeKeyboard { bringForward() } else { window.orderFrontRegardless() }
        #if FILEKEY_TEST_HOOKS
        changed?()
        #endif
    }

    /// The width of the text beside the icon.
    static var textWidth: CGFloat { width - margin - iconSize - 14 - margin }

    /// As many of `changes` (newest first) as fit in maxListHeight, and always the first.
    static func fitting(_ changes: [String]) -> [String] {
        var kept: [String] = []
        for line in changes {
            if !kept.isEmpty && listHeight(kept + [line]) > maxListHeight { break }
            kept.append(line)
        }
        return kept
    }

    /// How tall the list of `changes` is, laid out in the text's width.
    static func listHeight(_ changes: [String]) -> CGFloat {
        ceil(bulleted(changes).boundingRect(with: NSSize(width: textWidth, height: .greatestFiniteMagnitude),
                                            options: [.usesLineFragmentOrigin, .usesFontLeading]).height)
    }

    /// The What's new lines, one paragraph each: a bullet, then the line, which wraps under itself rather than under
    /// the bullet.
    private static func bulleted(_ changes: [String]) -> NSAttributedString {
        let paragraph = NSMutableParagraphStyle()
        paragraph.tabStops = [NSTextTab(textAlignment: .left, location: 12)]
        paragraph.headIndent = 12
        paragraph.paragraphSpacing = 5
        return NSAttributedString(string: changes.map { "•\t\($0)" }.joined(separator: "\n"), attributes: [
            .font: NSFont.systemFont(ofSize: 12), .foregroundColor: NSColor.secondaryLabelColor, .paragraphStyle: paragraph])
    }

    /// A little above the middle of the screen with the pointer.
    private func placeOnScreenInUse() {
        let screens = NSScreen.screens
        guard let i = ScreenInUse.index(screens) else { return window.center() }
        let area = screens[i].visibleFrame
        let size = window.frame.size
        window.setFrameOrigin(NSPoint(x: area.midX - size.width / 2, y: area.minY + (area.height - size.height) * 0.6))
    }

    @objc private func pressPrimary() { finish(onPrimary) }
    @objc private func pressSecondary() { finish(onSecondary) }

    /// Run a button's action once, then close without running the close action too.
    private func finish(_ action: (() -> Void)?) {
        onClose = nil
        window.orderOut(nil)
        action?()
    }

    func windowWillClose(_ notification: Notification) {
        let action = onClose
        onClose = nil
        action?()
    }

    #if FILEKEY_TEST_HOOKS
    /// Test builds only: what the window shows, read back from its views, such as `visible=yes | headline=FileKey
    /// is up to date | buttons=OK | spinner=no | gap=20 | new=none | detail=You have version 1.1 (build …).`, the line
    /// under the headline last. `new` is the What's new lines as shown, with " / " between them, or none.
    var shown: String {
        let buttons = LogsWindow.buttonTitles(in: window.contentView).joined(separator: ",")
        let busy = spinner.isHiddenOrHasHiddenAncestor ? "no" : "yes"
        let lines = newList.isHiddenOrHasHiddenAncestor || newTitle.stringValue != "What's new" ? "none"
            : newList.stringValue.components(separatedBy: "\n").map { $0.hasPrefix("•\t") ? String($0.dropFirst(2)) : "?" + $0 }.joined(separator: " / ")
        return "visible=\(window.isVisible ? "yes" : "no") | headline=\(headline.stringValue) | buttons=\(buttons) | spinner=\(busy) | gap=\(bottomGap) | new=\(lines) | detail=\(detail.stringValue)"
    }

    /// Test builds only: press the shown button titled `title`, as a click would. False if none is shown.
    func testPress(_ title: String) -> Bool {
        guard window.isVisible, let button = [primary, secondary].first(where: { !$0.isHidden && $0.title == title }) else { return false }
        button.performClick(nil)
        return true
    }

    /// Test builds only: the space, in points, between the bottom of the buttons as they're drawn and the bottom
    /// of the window's visible content area, measured in the window itself (so it also catches the content being
    /// cut off by a window that's too short).
    private var bottomGap: Int {
        guard let button = [primary, secondary].first(where: { !$0.isHiddenOrHasHiddenAncestor }), let box = button.superview else { return -1 }
        let drawn = box.convert(button.alignmentRect(forFrame: button.frame), to: nil)
        return Int((drawn.minY - window.contentLayoutRect.minY).rounded())
    }
    #endif
}
