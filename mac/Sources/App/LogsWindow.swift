// The FileKey Logs window: what FileKey has done since it started, newest at the bottom, under a line for
// each day, with this copy's version above it. The log is kept in memory only: it is never written to disk,
// Clear empties it, a screen lock clears it, and it goes when FileKey quits. It opens only when asked for (Logs
// in the menu); locking and unlocking use the progress window.
import AppKit

@MainActor
final class LogsWindow: NSObject {
    let window: NSWindow
    private let copyButton = HoverButton(title: "Copy All", target: nil, action: nil)
    private let clearButton = HoverButton(title: "Clear", target: nil, action: nil)
    private let noteLabel = NSTextField(labelWithString: "Not saved to disk. Cleared when the screen locks or FileKey quits.")
    /// This copy's version, above the log, where it's easy to find. Clear and a screen lock leave it, and Copy All
    /// copies it first, so a log pasted into an email says which FileKey wrote it.
    private let versionLabel: NSTextField
    private let textView: NSTextView
    private let scrollView: NSScrollView
    /// The day of the log's last line: each new day's lines start under a line that names the day.
    private var lastDay: Date?

    /// Which kind of line each paragraph of the log is: a day's heading or a line of the log.
    private static let lineKind = NSAttributedString.Key("FileKeyLogLine")

    /// The line naming a copy of FileKey: "FileKey for Mac 1.2 (build 20261214.0900)".
    nonisolated static func versionLine(version: String, build: String) -> String {
        "FileKey for Mac \(version) (build \(build))"
    }

    /// This copy's version (what people see) and build (yyyymmdd.hhmm), from its Info.plist.
    nonisolated static var thisCopy: (version: String, build: String) {
        let info = Bundle.main.infoDictionary
        return (info?["CFBundleShortVersionString"] as? String ?? "?", info?["CFBundleVersion"] as? String ?? "?")
    }

    /// `version` and `build` are this copy's own; the unit tests give others.
    init(version: String = LogsWindow.thisCopy.version, build: String = LogsWindow.thisCopy.build) {
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 560, height: 440),
                          styleMask: [.titled, .closable, .miniaturizable, .resizable],
                          backing: .buffered, defer: false)
        window.title = "FileKey Logs"
        window.isReleasedWhenClosed = false
        window.minSize = NSSize(width: 460, height: 300)
        // Shown while the person is on another Space, the window comes to theirs instead of taking them to it.
        window.collectionBehavior.insert(.moveToActiveSpace)
        versionLabel = NSTextField(labelWithString: LogsWindow.versionLine(version: version, build: build))
        scrollView = NSTextView.scrollableTextView()
        textView = scrollView.documentView as! NSTextView
        super.init()

        textView.isEditable = false
        textView.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        textView.textContainerInset = NSSize(width: 4, height: 6)

        versionLabel.font = .systemFont(ofSize: 12)
        versionLabel.textColor = .secondaryLabelColor
        versionLabel.isSelectable = true
        versionLabel.lineBreakMode = .byTruncatingTail
        versionLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        copyButton.target = self
        copyButton.action = #selector(copyAll)
        clearButton.target = self
        clearButton.action = #selector(clear)
        noteLabel.font = .systemFont(ofSize: 11)
        noteLabel.textColor = .secondaryLabelColor
        noteLabel.lineBreakMode = .byTruncatingTail
        noteLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let footer = NSStackView(views: [noteLabel, spacer, copyButton, clearButton])
        footer.alignment = .centerY
        footer.spacing = 8

        // The log takes whatever height is left; the version above it and the bar below it are only as tall as
        // they need to be.
        let root = NSStackView(views: [versionLabel, scrollView, footer])
        root.orientation = .vertical
        root.alignment = .leading
        root.distribution = .fill
        root.spacing = 10
        root.setCustomSpacing(6, after: versionLabel)
        root.edgeInsets = NSEdgeInsets(top: 12, left: 14, bottom: 12, right: 14)
        scrollView.setContentHuggingPriority(.init(1), for: .vertical)
        scrollView.setContentCompressionResistancePriority(.init(1), for: .vertical)
        versionLabel.setContentHuggingPriority(.defaultHigh, for: .vertical)
        footer.setContentHuggingPriority(.defaultHigh, for: .vertical)
        for v in [versionLabel, scrollView, footer] as [NSView] { v.translatesAutoresizingMaskIntoConstraints = false }
        window.contentView = root
        NSLayoutConstraint.activate([
            versionLabel.widthAnchor.constraint(lessThanOrEqualTo: root.widthAnchor, constant: -28),
            scrollView.widthAnchor.constraint(equalTo: root.widthAnchor, constant: -28),
            footer.widthAnchor.constraint(equalTo: root.widthAnchor, constant: -28),
            scrollView.heightAnchor.constraint(greaterThanOrEqualToConstant: 100),
        ])
        window.initialFirstResponder = textView
        window.center()
    }

    #if FILEKEY_TEST_HOOKS
    /// Test builds only: how the window is laid out, read back from its views, such as `visible=no | title=FileKey
    /// Logs | version=FileKey for Mac 1.2 (build 20261214.0900) | fits=yes | parts=version,log,footer | buttons=Copy
    /// All,Clear | note=shown | days=1 lines=4`: whether it's on screen, the version line above the log and whether it
    /// shows whole (now, and at the window's smallest), its parts from top to bottom, the buttons that show, whether
    /// the note about the log shows, and how many day headings and lines the log has. No line's text, which can name
    /// files.
    var shownWindow: String {
        window.contentView?.layoutSubtreeIfNeeded()
        let need = versionLabel.intrinsicContentSize
        let fits = versionLabel.frame.width + 0.5 >= need.width && versionLabel.frame.height + 0.5 >= need.height
            && need.width <= window.minSize.width - 28
        let parts = (window.contentView as? NSStackView)?.arrangedSubviews
            .filter { !$0.isHiddenOrHasHiddenAncestor }
            .map { $0 === versionLabel ? "version" : $0 === scrollView ? "log" : "footer" } ?? []
        var days = 0
        var lines = 0
        if let storage = textView.textStorage {
            let text = storage.string as NSString
            text.enumerateSubstrings(in: NSRange(location: 0, length: text.length), options: [.byParagraphs, .substringNotRequired]) { _, range, _, _ in
                guard range.length > 0 else { return }
                switch storage.attribute(LogsWindow.lineKind, at: range.location, effectiveRange: nil) as? String {
                case "day": days += 1
                case "line": lines += 1
                default: break
                }
            }
        }
        let note = noteLabel.isHiddenOrHasHiddenAncestor ? "hidden" : "shown"
        return "visible=\(window.isVisible ? "yes" : "no") | title=\(window.title) | version=\(versionLabel.stringValue) | fits=\(fits ? "yes" : "no") | parts=\(parts.joined(separator: ",")) | buttons=\(Self.buttonTitles(in: window.contentView).joined(separator: ",")) | note=\(note) | days=\(days) lines=\(lines)"
    }

    /// The titles of the buttons that show in `view`, in the order they're laid out.
    static func buttonTitles(in view: NSView?) -> [String] {
        guard let view else { return [] }
        var titles: [String] = []
        for sub in view.subviews where !sub.isHiddenOrHasHiddenAncestor {
            if let button = sub as? NSButton { titles.append(button.title) }
            titles += buttonTitles(in: sub)
        }
        return titles
    }

    /// Test builds only: press Clear, as a click would.
    func testPressClear() { clearButton.performClick(nil) }

    /// Test builds only: whether `text` is anywhere in the log.
    func testContains(_ text: String) -> Bool { textView.string.contains(text) }
    #endif

    /// Show and bring forward, even when another app is active, on the screen in use. The keyboard goes to the
    /// log, not to a button, so typing meant for another app can't press one.
    func show() {
        _ = ScreenInUse.place(window)
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
        window.orderFrontRegardless()
        window.makeFirstResponder(textView)
    }

    /// A line in the log, under the day's heading (written first when the day has changed).
    func log(_ line: String) {
        guard let storage = textView.textStorage else { return }
        let now = Date()
        if lastDay.map({ !Calendar.current.isDate($0, inSameDayAs: now) }) ?? true {
            let gap = storage.length > 0 ? "\n" : ""
            storage.append(NSAttributedString(string: "\(gap)\(LogsWindow.day.string(from: now))\n", attributes: [
                .font: NSFont.systemFont(ofSize: 11, weight: .semibold),
                .foregroundColor: NSColor.secondaryLabelColor,
                LogsWindow.lineKind: "day",
            ]))
            lastDay = now
        }
        storage.append(NSAttributedString(string: "\(LogsWindow.time.string(from: now))  \(line)\n", attributes: [
            .font: LogsWindow.lineFont,
            .foregroundColor: NSColor.labelColor,
            .paragraphStyle: LogsWindow.lineStyle,
            LogsWindow.lineKind: "line",
        ]))
        textView.scrollToEndOfDocument(nil)
    }

    private static let lineFont = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)

    /// A long line wraps under its text, not under its time.
    private static let lineStyle: NSParagraphStyle = {
        let style = NSMutableParagraphStyle()
        style.headIndent = ("00:00:00  " as NSString).size(withAttributes: [.font: lineFont]).width
        return style
    }()

    /// Where Copy All puts the log: the clipboard (the unit tests give it one of their own).
    var pasteboard = NSPasteboard.general

    /// The whole log as text, under this copy's version, for pasting into an email to FileKey, say.
    @objc func copyAll() {
        let log = textView.string
        pasteboard.clearContents()
        pasteboard.setString(versionLabel.stringValue + (log.isEmpty ? "\n" : "\n\n" + log), forType: .string)
    }

    /// Empty the log (Clear, or a screen lock).
    @objc func clear() {
        textView.textStorage?.setAttributedString(NSAttributedString())
        lastDay = nil
    }

    private static let time: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f
    }()

    private static let day: DateFormatter = {
        let f = DateFormatter()
        f.dateStyle = .full
        f.timeStyle = .none
        return f
    }()
}

/// The screen in use, and moving a window onto it.
@MainActor
enum ScreenInUse {
    /// On a Mac with several displays, a window (and so a passkey sheet) would otherwise open wherever it was
    /// last left, maybe on a display nobody is looking at, where a sheet waits unseen until its minute runs out.
    /// So it goes to the screen in use if it isn't there already: to the same place on it, as far across and up
    /// the free area as it was on the screen it left (or a little above the middle if it was on none), and no
    /// bigger than that screen. Says which screen (its index in NSScreen.screens, and how many there are) and
    /// whether the window moved; nil when there are no screens.
    static func place(_ window: NSWindow) -> (screen: Int, of: Int, moved: Bool)? {
        let screens = NSScreen.screens
        guard let target = index(screens) else { return nil }
        let from = screenIndex(of: window.frame, among: screens)
        let moved = from != target
        if moved {
            window.setFrame(moving(window.frame, from: from.map { screens[$0].visibleFrame }, to: screens[target].visibleFrame), display: false)
        }
        return (target, screens.count, moved)
    }

    /// Where a window whose frame is `frame` goes on a screen whose free area is `area`: as far across and up it
    /// as it was on the free area `old` it left (a little above the middle if it was on none), and no bigger.
    static func moving(_ frame: NSRect, from old: NSRect?, to area: NSRect) -> NSRect {
        let size = NSSize(width: min(frame.width, area.width), height: min(frame.height, area.height))
        var across: CGFloat = 0.5
        var up: CGFloat = 0.6
        if let old {
            if old.width > frame.width { across = min(max((frame.minX - old.minX) / (old.width - frame.width), 0), 1) }
            if old.height > frame.height { up = min(max((frame.minY - old.minY) / (old.height - frame.height), 0), 1) }
        }
        let origin = NSPoint(x: area.minX + (area.width - size.width) * across, y: area.minY + (area.height - size.height) * up)
        return NSRect(origin: origin, size: size)
    }

    /// The screen in use: the one with the pointer, since the person has just clicked something (a file in
    /// Finder, the menu bar icon, the Dock icon). Its index in `screens`, or nil when there are none.
    static func index(_ screens: [NSScreen]) -> Int? {
        guard !screens.isEmpty else { return nil }
        #if FILEKEY_TEST_HOOKS
        // Test builds only: Tests/services.sh picks the screen, so a run doesn't depend on where the pointer is.
        if let n = UserDefaults.standard.object(forKey: "FKTestScreen") as? Int, screens.indices.contains(n) { return n }
        #endif
        let pointer = NSEvent.mouseLocation
        if let i = screens.firstIndex(where: { NSMouseInRect(pointer, $0.frame, false) }) { return i }
        if let main = NSScreen.main, let i = screens.firstIndex(of: main) { return i }
        return 0
    }

    /// The screen most of `frame` is on, or nil when it's on none (its display was disconnected, say).
    private static func screenIndex(of frame: NSRect, among screens: [NSScreen]) -> Int? {
        var best: (index: Int, area: CGFloat)?
        for (i, s) in screens.enumerated() {
            let r = s.frame.intersection(frame)
            let area = r.isNull ? 0 : r.width * r.height
            if area > (best?.area ?? 0) { best = (i, area) }
        }
        return best?.index
    }
}

#if FILEKEY_TEST_HOOKS
extension NSWindow {
    /// Test builds only: draw the window's content into a PNG at `url`, the way it would show on screen (no
    /// screen recording needed), so a run can look at the layout.
    func saveSnapshot(to url: URL) -> Bool {
        guard let view = contentView else { return false }
        view.layoutSubtreeIfNeeded()
        guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return false }
        view.cacheDisplay(in: view.bounds, to: rep)
        guard let png = rep.representation(using: .png, properties: [:]) else { return false }
        return (try? png.write(to: url)) != nil
    }
}
#endif

/// A rounded, tinted background that follows light and dark mode.
final class TintView: NSView {
    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() {
        layer?.cornerRadius = 8
        layer?.backgroundColor = NSColor.controlAccentColor.withAlphaComponent(0.12).cgColor
    }
}
