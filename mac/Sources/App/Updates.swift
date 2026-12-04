// Check for Updates…: only when the person chooses it, never on its own. One request for a small file on
// filekey.app, sent with no cookies, no cache and a plain user agent (no version or system details), then a
// small window that says what it found. Nothing is downloaded unless the person then chooses Install
// (UpdateInstall.swift), which downloads the new version from filekey.app and installs it only once it has checked
// it's a FileKey release.
import AppKit

/// What filekey.app says the newest FileKey for Mac is. It publishes https://filekey.app/mac/latest.json:
///
///     {"version": "1.1", "build": "20261203.0900", "url": "https://filekey.app/mac/", "sha256": "<64 hex digits>"}
///
/// `build` is the app's CFBundleVersion, yyyymmdd.hhmm, which only goes up, so it's what is compared;
/// `version` is what people see. `url` (optional) is the download page, used only if it's on filekey.app.
/// `sha256` (optional) is the SHA-256 of the .dmg beside the file (filekey.app/mac/FileKey.dmg): without it, there's
/// nothing to check a download against, so FileKey offers the download page instead of installing.
struct LatestVersion: Equatable {
    let version: String
    let build: String
    let page: URL
    /// Whether the page came from the file (otherwise it's the default download page).
    let pageGiven: Bool
    /// The .dmg's SHA-256, in lowercase hex, if the file gives one.
    var sha256: String? = nil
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
        let request = plainRequest(url, wait: 15)
        let session = plainSession(total: 15)
        // Once there's an answer (or a reason to stop reading), nothing more is downloaded.
        defer { session.invalidateAndCancel() }
        do {
            let (bytes, response) = try await session.bytes(for: request, delegate: StayOnFileKey())
            if let http = response as? HTTPURLResponse {
                if http.statusCode == 404 { return .failed("no-info") }
                guard http.statusCode == 200 else { return .failed("http-\(http.statusCode)") }
            }
            var data = Data()
            for try await byte in bytes {
                data.append(byte)
                if data.count > maxBytes { return .failed("unreadable") }
            }
            return judge(data, currentBuild: currentBuild)
        } catch {
            if Task.isCancelled { return .failed("cancelled") }
            switch (error as? URLError)?.code {
            case .cancelled?: return .failed("cancelled")
            // Test builds read a local file; a missing one is the same as filekey.app having none.
            case .fileDoesNotExist?: return .failed("no-info")
            default: return .failed("unreachable")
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
        if let text = object["url"] as? String, let url = URL(string: text), isFileKeyPage(url) {
            return .newer(LatestVersion(version: version, build: build, page: url, pageGiven: true, sha256: sha256))
        }
        return .newer(LatestVersion(version: version, build: build, page: defaultPage, pageGiven: false, sha256: sha256))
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

/// The small window that says what the check found: a heading, a line under it, and one or two buttons. It
/// isn't modal, so Finder's Encrypt and Decrypt with FileKey keep working while it's open.
@MainActor
final class UpdateWindow: NSObject, NSWindowDelegate {
    let window: NSWindow
    private let icon = NSImageView()
    private let headline = NSTextField(wrappingLabelWithString: "")
    private let detail = NSTextField(wrappingLabelWithString: "")
    private let spinner = NSProgressIndicator()
    private let primary = NSButton(title: "OK", target: nil, action: nil)
    private let secondary = NSButton(title: "Cancel", target: nil, action: nil)
    private var onPrimary: (() -> Void)?
    private var onSecondary: (() -> Void)?
    /// What closing the window by its close button means: the same as the secondary button, or, with only
    /// one button, the same as that one.
    private var onClose: (() -> Void)?
    /// The headline, the line under it and the buttons, one above the other, beside the icon.
    private var column = NSStackView()
    /// Wide enough that "filekey.app doesn't list a version of FileKey for Mac yet." fits on one line.
    private static let width: CGFloat = 440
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
        let text = NSStackView(views: [headline, detail, buttons])
        text.orientation = .vertical
        text.alignment = .leading
        text.spacing = 8
        text.setCustomSpacing(14, after: detail)
        column = text
        // The window sizes its content view; the icon and the text sit inside it with the same margin on every
        // side, and show() makes the window as tall as the text needs. (The content view used to be a stack view
        // sizing itself, and the window came out short by the bottom margin, leaving the buttons on its edge.)
        let root = NSView()
        window.contentView = root
        root.addSubview(icon)
        root.addSubview(text)
        for v in [icon, headline, detail, buttons, text] as [NSView] { v.translatesAutoresizingMaskIntoConstraints = false }
        let m = Self.margin
        let textWidth = Self.width - m - Self.iconSize - 14 - m
        // Wrapping labels work out their height for this width, not for whatever width they had before.
        headline.preferredMaxLayoutWidth = textWidth
        detail.preferredMaxLayoutWidth = textWidth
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
            buttons.widthAnchor.constraint(equalToConstant: textWidth),
        ])
    }

    /// While the check runs: a spinner and Cancel. The person has just chosen Check for Updates, so the window
    /// comes forward with the keyboard.
    func showChecking(cancel: @escaping () -> Void) {
        show(headline: "Checking for updates…", detail: "Checking filekey.app for the latest version.",
             primary: nil, secondary: ("Cancel", cancel), busy: true, takeKeyboard: true)
    }

    /// While an install runs: a spinner and Cancel. It takes the keyboard only if FileKey is the app in front.
    func showWorking(headline: String, detail: String, cancel: @escaping () -> Void) {
        show(headline: headline, detail: detail, primary: nil, secondary: ("Cancel", cancel), busy: true, takeKeyboard: NSApp.isActive)
    }

    /// What the check found, with one button (OK) or two (an action and a way out). If the person has gone to
    /// another app meanwhile, the window shows on top without taking the keyboard, so what they type there
    /// (Return, say) can't press its buttons.
    func showResult(headline: String, detail: String, primary: (String, () -> Void), secondary: (String, () -> Void)? = nil) {
        show(headline: headline, detail: detail, primary: primary, secondary: secondary, busy: false, takeKeyboard: NSApp.isActive)
    }

    func bringForward() {
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
    }

    /// Close it as its close button would.
    func close() {
        if window.isVisible { window.performClose(nil) }
    }

    private func show(headline text: String, detail more: String, primary first: (String, () -> Void)?, secondary second: (String, () -> Void)?, busy: Bool, takeKeyboard: Bool) {
        headline.stringValue = text
        detail.stringValue = more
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
    /// is up to date | buttons=OK | spinner=no | gap=20 | detail=You have version 1.1 (build …).`, the line under the
    /// headline last.
    var shown: String {
        let buttons = LogsWindow.buttonTitles(in: window.contentView).joined(separator: ",")
        let busy = spinner.isHiddenOrHasHiddenAncestor ? "no" : "yes"
        return "visible=\(window.isVisible ? "yes" : "no") | headline=\(headline.stringValue) | buttons=\(buttons) | spinner=\(busy) | gap=\(bottomGap) | detail=\(detail.stringValue)"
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
