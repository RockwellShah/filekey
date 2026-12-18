// The progress window: FileKey's window for locking and unlocking, up only when there's something to show. A
// passkey sheet appears on its own (SheetAnchor.swift), and quick work shows nothing more. Work still going after
// a second brings this window up, with a line and a bar for each request and Stop, and it closes by itself when
// the work is done. If something didn't happen (files refused, a sheet nobody answered, a file that couldn't be
// locked, or sleep or a screen lock stopping work), it comes up and says so until OK. If macOS keeps FileKey from
// the front, it comes up with Continue, and the sheet then comes down from it. A sheet opened while it's up comes
// down from it too: then the title names what the sheet is for, and the line at the bottom, below the sheet, says
// how the request was made and what waits behind it. Every line is also in the Logs window, which never opens by
// itself.
import AppKit

@MainActor
final class ProgressWindow: NSObject, NSWindowDelegate {
    /// One request at work: what it's doing, and how far it has got (nil when there's no telling yet, as
    /// while a folder is still being looked through).
    struct Row {
        let text: String
        let fraction: Double?
    }

    let window: NSWindow
    /// Told which screen the window was put on (its index in NSScreen.screens, and how many there are) and
    /// whether it moved there, each time it's brought forward.
    var placed: ((_ screen: Int, _ of: Int, _ moved: Bool) -> Void)?
    /// The person is done with what the window says: they pressed OK ("ok") or closed it ("close").
    var dismissed: ((_ how: String) -> Void)?
    /// Continue was pressed.
    var continued: (() -> Void)?
    /// Told when the window goes out of sight (other windows over all of it, or FileKey hidden) or comes back.
    var sightChanged: ((_ inSight: Bool) -> Void)?
    /// Shown while a passkey sheet waits for FileKey to come forward, which macOS sometimes won't do on its own
    /// while another app is active: a click here brings it forward, and the sheet opens then.
    private let continueButton = HoverButton(title: "Continue", target: nil, action: nil)
    /// Stops every request. Shown while any is in progress.
    let stopButton = HoverButton(title: "Stop", target: nil, action: nil)
    /// Shown once nothing is in progress, while the window reports something that didn't happen.
    private let okButton = HoverButton(title: "OK", target: nil, action: nil)
    /// Whether the window is up: brought forward, and not closed or put away since. (`window.isVisible` is
    /// also false while FileKey is hidden.)
    private(set) var isOpen = false

    private static let width: CGFloat = 480
    private static let margin: CGFloat = 20
    private static var inner: CGFloat { width - 2 * margin }
    /// While a passkey sheet is open the window is at least this tall, so the line at its bottom can show
    /// below the sheet.
    private static let heightWithSheet: CGFloat = 340
    /// The least the scrolling part is cut to, on a screen too short for all of the window.
    private static let leastScroll: CGFloat = 80
    /// The most lines the report shows; the Logs window has them all.

    private let column = NSStackView()
    // The parts that grow with what there is to show (the progress rows and the report), in a view that scrolls when
    // they'd make the window taller than the screen, so the line at the bottom and the buttons always show.
    private let scroll = NSScrollView()
    private let body = NSStackView()
    private var scrollHeight: NSLayoutConstraint!
    // How far each request at work has got: a line and a bar for each, kept and reused while work goes on.
    private let progressStack = NSStackView()
    private var progressViews: [(row: NSStackView, label: NSTextField, bar: NSProgressIndicator)] = []
    // What didn't happen.
    private let reportLabel = NSTextField(wrappingLabelWithString: "")
    private var reportCount = 0
    // What the open passkey sheet is for. Apple's sheet can't say, so this line does.
    private let requestBox = TintView()
    private let requestLabel = NSTextField(wrappingLabelWithString: "")
    private let footer: NSStackView

    override init() {
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: Self.width, height: 120),
                          styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.title = "FileKey"
        window.isReleasedWhenClosed = false
        // Shown while the person is on another Space, the window comes to theirs instead of taking them to it.
        window.collectionBehavior.insert(.moveToActiveSpace)
        let spacer = NSView()
        spacer.setContentHuggingPriority(.init(1), for: .horizontal)
        footer = NSStackView(views: [spacer, continueButton, stopButton, okButton])
        super.init()
        window.delegate = self

        progressStack.orientation = .vertical
        progressStack.alignment = .leading
        progressStack.spacing = 12
        progressStack.isHidden = true

        reportLabel.font = .systemFont(ofSize: 13)
        // Narrower than the column by a scroll bar, which takes that much of it when the report scrolls.
        reportLabel.preferredMaxLayoutWidth = Self.inner - 16
        reportLabel.isSelectable = true
        reportLabel.isHidden = true

        requestLabel.font = .systemFont(ofSize: 12)
        requestLabel.preferredMaxLayoutWidth = Self.inner - 20
        requestLabel.translatesAutoresizingMaskIntoConstraints = false
        requestBox.wantsLayer = true
        requestBox.addSubview(requestLabel)
        NSLayoutConstraint.activate([
            requestLabel.leadingAnchor.constraint(equalTo: requestBox.leadingAnchor, constant: 10),
            requestLabel.trailingAnchor.constraint(equalTo: requestBox.trailingAnchor, constant: -10),
            requestLabel.topAnchor.constraint(equalTo: requestBox.topAnchor, constant: 8),
            requestLabel.bottomAnchor.constraint(equalTo: requestBox.bottomAnchor, constant: -8),
        ])
        requestBox.isHidden = true

        continueButton.isHidden = true
        continueButton.target = self
        continueButton.action = #selector(pressContinue)
        stopButton.isHidden = true
        okButton.isHidden = true
        okButton.keyEquivalent = "\r"
        okButton.target = self
        okButton.action = #selector(pressOK)
        footer.orientation = .horizontal
        footer.alignment = .centerY
        footer.spacing = 8

        body.orientation = .vertical
        body.alignment = .leading
        body.spacing = 16
        for v in [progressStack, reportLabel] as [NSView] { body.addArrangedSubview(v) }
        let document = FlippedView()
        for v in [document, body, scroll] as [NSView] { v.translatesAutoresizingMaskIntoConstraints = false }
        document.addSubview(body)
        scroll.documentView = document
        scroll.drawsBackground = false
        scroll.borderType = .noBorder
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scrollHeight = scroll.heightAnchor.constraint(equalToConstant: 0)
        NSLayoutConstraint.activate([
            body.leadingAnchor.constraint(equalTo: document.leadingAnchor),
            body.trailingAnchor.constraint(equalTo: document.trailingAnchor),
            body.topAnchor.constraint(equalTo: document.topAnchor),
            body.bottomAnchor.constraint(equalTo: document.bottomAnchor),
            document.leadingAnchor.constraint(equalTo: scroll.contentView.leadingAnchor),
            document.topAnchor.constraint(equalTo: scroll.contentView.topAnchor),
            document.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor),
            scrollHeight,
        ])

        column.orientation = .vertical
        column.alignment = .leading
        column.spacing = 16
        for v in [scroll, requestBox, footer] as [NSView] { column.addArrangedSubview(v) }

        // A plain view the window sizes, with the column pinned to its bottom: when the window is taller than
        // what it shows (while a sheet is open), the space is at the top, under the sheet.
        let root = NSView()
        window.contentView = root
        column.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(column)
        let top = column.topAnchor.constraint(greaterThanOrEqualTo: root.topAnchor, constant: Self.margin)
        top.priority = .defaultHigh
        NSLayoutConstraint.activate([
            column.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: Self.margin),
            column.widthAnchor.constraint(equalToConstant: Self.inner),
            column.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -Self.margin),
            top,
        ])
        for v in [scroll, requestBox, footer] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            v.widthAnchor.constraint(equalTo: column.widthAnchor).isActive = true
        }
        for v in [progressStack, reportLabel] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            v.widthAnchor.constraint(equalTo: body.widthAnchor).isActive = true
        }
        fit()
        window.center()
    }

    /// The title names what the open sheet is for (it stays in view above the sheet); nil is plain "FileKey".
    func setTitle(_ title: String?) {
        window.title = title ?? "FileKey"
    }

    /// Say what the open passkey sheet is for; nil hides the line.
    func showRequest(_ text: String?) {
        requestLabel.stringValue = text ?? ""
        requestBox.isHidden = text == nil
        fit()
    }

    /// One row per request at work, in order; none hides the area.
    func showProgress(_ rows: [Row]) {
        while progressViews.count < rows.count {
            let label = NSTextField(labelWithString: "")
            label.font = .systemFont(ofSize: 13)
            label.lineBreakMode = .byTruncatingMiddle
            label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            let bar = NSProgressIndicator()
            bar.style = .bar
            bar.minValue = 0
            bar.maxValue = 1
            bar.isIndeterminate = false
            let row = NSStackView(views: [label, bar])
            row.orientation = .vertical
            row.alignment = .leading
            row.spacing = 6
            for v in [row, label, bar] as [NSView] { v.translatesAutoresizingMaskIntoConstraints = false }
            progressStack.addArrangedSubview(row)
            NSLayoutConstraint.activate([
                row.widthAnchor.constraint(equalTo: progressStack.widthAnchor),
                label.widthAnchor.constraint(equalTo: row.widthAnchor),
                bar.widthAnchor.constraint(equalTo: row.widthAnchor),
            ])
            progressViews.append((row, label, bar))
        }
        for (i, v) in progressViews.enumerated() {
            guard i < rows.count else {
                v.row.isHidden = true
                v.bar.stopAnimation(nil)
                continue
            }
            v.row.isHidden = false
            v.label.stringValue = rows[i].text
            if let fraction = rows[i].fraction {
                if v.bar.isIndeterminate {
                    v.bar.stopAnimation(nil)
                    v.bar.isIndeterminate = false
                }
                v.bar.doubleValue = fraction
            } else {
                v.bar.isIndeterminate = true
                v.bar.startAnimation(nil)
            }
        }
        progressStack.isHidden = rows.isEmpty
        fit()
    }

    /// What didn't happen, one line each, oldest first; none hides the area. Past six lines, the rest are counted,
    /// not shown (`Wording.reportShown`).
    func showReport(_ lines: [String]) {
        reportCount = lines.count
        let shown = Wording.reportShown(lines)
        let style = NSMutableParagraphStyle()
        style.paragraphSpacing = 6
        reportLabel.attributedStringValue = NSAttributedString(string: shown.joined(separator: "\n"), attributes: [
            .font: NSFont.systemFont(ofSize: 13),
            .foregroundColor: NSColor.labelColor,
            .paragraphStyle: style,
        ])
        reportLabel.isHidden = lines.isEmpty
        fit()
    }

    /// Stop while anything is in progress; otherwise OK while there's something to report. Continue while a
    /// passkey sheet waits for FileKey to come forward.
    func setButtons(stop: Bool, ok: Bool, proceed: Bool = false) {
        continueButton.isHidden = !proceed
        stopButton.isHidden = !stop
        okButton.isHidden = !ok
        footer.isHidden = !stop && !ok && !proceed
        fit()
    }

    /// Bring the window forward on the screen in use, for progress, a report, or a passkey sheet coming down from
    /// it. While another app is active, AppKit orders a window of FileKey's "front conditionally", and
    /// macOS can put it beneath that app's windows, so it's also ordered front regardless. (Opening a sheet
    /// orders it conditionally again, which is why a passkey sheet waits for FileKey to be in front.) The
    /// keyboard goes to the window itself, not to a button, so a key typed for another app can't press Stop;
    /// not while a sheet hangs from it, though, since the sheet has the keyboard then.
    func present() {
        if let p = ScreenInUse.place(window) { placed?(p.screen, p.of, p.moved) }
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
        window.orderFrontRegardless()
        if window.attachedSheet == nil { window.makeFirstResponder(nil) }
        isOpen = true
    }

    /// Put the window on top of other apps' windows, on the screen in use, without bringing FileKey forward (macOS
    /// may not let it come forward). The keyboard stays where it is. It's up again even if it was closed meanwhile.
    func putOnTop() {
        if let p = ScreenInUse.place(window) { placed?(p.screen, p.of, p.moved) }
        window.orderFrontRegardless()
        isOpen = true
    }

    /// Whether any of the window can be seen.
    var inSight: Bool { window.occlusionState.contains(.visible) }

    func windowDidChangeOcclusionState(_ notification: Notification) {
        sightChanged?(inSight)
    }

    /// Close the window because nothing is left in it (FileKey's own close, not the person's).
    func putAway() {
        isOpen = false
        window.orderOut(nil)
    }

    /// The close button. Work in progress goes on (Show Progress in the menu brings the window back).
    func windowWillClose(_ notification: Notification) {
        isOpen = false
        dismissed?("close")
    }

    @objc private func pressOK() {
        dismissed?("ok")
    }

    @objc private func pressContinue() {
        continued?()
    }

    /// Size the window to what it shows, at least `heightWithSheet` tall while a sheet is open (not while
    /// Continue waits: the sheet isn't open then), keeping its top edge where it is (the sheet hangs from it)
    /// and its bottom on the screen. What doesn't fit on the screen scrolls.
    private func fit() {
        scroll.isHidden = progressStack.isHidden && reportLabel.isHidden
        body.layoutSubtreeIfNeeded()
        let wanted = body.fittingSize.height
        scrollHeight.constant = wanted
        column.layoutSubtreeIfNeeded()
        var height = column.fittingSize.height + 2 * Self.margin
        if let area = (window.screen ?? NSScreen.main)?.visibleFrame {
            let titleBar = window.frame.height - window.contentRect(forFrameRect: window.frame).height
            let most = area.height - titleBar
            if height > most, !scroll.isHidden {
                scrollHeight.constant = max(Self.leastScroll, wanted - (height - most))
                column.layoutSubtreeIfNeeded()
                height = column.fittingSize.height + 2 * Self.margin
            }
        }
        if !requestBox.isHidden, continueButton.isHidden { height = max(height, Self.heightWithSheet) }
        let content = window.contentRect(forFrameRect: window.frame)
        guard abs(content.height - height) >= 1 || abs(content.width - Self.width) >= 1 else { return }
        var frame = window.frameRect(forContentRect: NSRect(x: content.minX, y: content.maxY - height, width: Self.width, height: height))
        if let area = (window.screen ?? NSScreen.main)?.visibleFrame, frame.minY < area.minY {
            frame.origin.y = min(area.minY, area.maxY - frame.height)
        }
        window.setFrame(frame, display: true)
    }

    #if FILEKEY_TEST_HOOKS
    /// Test builds only: how the window looks, read back from its views for Tests/services.sh, such as
    /// `open=yes | title=Lock “*” | parts=request,footer | buttons=Stop | report=0`: whether it's up, its
    /// title, its parts from top to bottom, the buttons that show, and how many lines it reports. File names
    /// (the text between the quotes) are left out, so the line can go to the system log.
    var shown: String {
        let parts = ([progressStack, reportLabel, requestBox, footer] as [NSView]).filter { !$0.isHiddenOrHasHiddenAncestor }.map { v -> String in
            if v === progressStack { return "progress" }
            if v === reportLabel { return "report" }
            if v === requestBox { return "request" }
            return "footer"
        }
        let buttons = [continueButton, stopButton, okButton].filter { !$0.isHiddenOrHasHiddenAncestor }.map(\.title)
        // FileKey's own count of whether it's up, checked against AppKit's: "mismatch" if they disagree (a window
        // left on screen after FileKey put it away, say). While the whole app is hidden no window shows, so then
        // only the count is given.
        let open = isOpen == window.isVisible || NSApp.isHidden ? (isOpen ? "yes" : "no") : "mismatch"
        return "open=\(open) | title=\(Self.masked(window.title)) | parts=\(parts.joined(separator: ",")) | buttons=\(buttons.joined(separator: ",")) | report=\(reportCount)"
    }

    /// Test builds only: what the progress area shows, such as `rows=1 | Locking “*”: 1.2 MB of 4 MB bar=29`
    /// (`bar=busy` while there's no telling how far).
    var shownProgress: String {
        let rows = progressStack.isHidden ? [] : progressViews.filter { !$0.row.isHidden }
        let parts = rows.map { " | \(Self.masked($0.label.stringValue)) bar=\($0.bar.isIndeterminate ? "busy" : String(Int($0.bar.doubleValue * 100)))" }
        return "rows=\(rows.count)" + parts.joined()
    }

    /// The text with everything from its first opening quote to its last closing quote replaced by `*`.
    private static func masked(_ text: String) -> String {
        var text = text
        if let open = text.firstIndex(of: "“"), let close = text.lastIndex(of: "”"), open < close {
            text.replaceSubrange(text.index(after: open)..<close, with: "*")
        }
        return text
    }

    /// Test builds only: whether the report it shows has `text` in it.
    func testReportContains(_ text: String) -> Bool { !reportLabel.isHidden && reportLabel.stringValue.contains(text) }

    /// Test builds only: press Continue, OK or Stop as a click would, if it shows. Says whether it did.
    func testPress(_ title: String) -> Bool {
        guard let button = [continueButton, stopButton, okButton].first(where: { $0.title == title }), !button.isHiddenOrHasHiddenAncestor else { return false }
        button.performClick(nil)
        return true
    }

    /// Test builds only: the close button, as a click would, if the window is up. Says whether it was.
    func testClose() -> Bool {
        guard isOpen, let close = window.standardWindowButton(.closeButton) else { return false }
        close.performClick(nil)
        return true
    }
    #endif

    /// Whether the window is all on its screen, and whether its progress rows and report scroll (there's more of them
    /// than shows).
    var fitsScreen: (onScreen: Bool, scrolls: Bool) {
        let area = (window.screen ?? NSScreen.main)?.visibleFrame ?? .infinite
        let onScreen = window.frame.height <= area.height + 0.5 && window.frame.minY >= area.minY - 0.5
        return (onScreen, !scroll.isHidden && body.fittingSize.height > scroll.frame.height + 0.5)
    }
}

/// A view whose content starts at its top, for a view that scrolls.
final class FlippedView: NSView {
    override var isFlipped: Bool { true }
}
