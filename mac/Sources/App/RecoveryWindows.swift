// Recovery codes, under Recovery in FileKey's menu, out of the way: most people never need them. Show
// Recovery Code… asks for the passkey, then shows the code behind a warning the person clicks past. Decrypt with
// Recovery Code… is for a lost passkey: it takes a code, typed or pasted, for files chosen first, and checks the
// code against those files before anything is unlocked.
//
// A recovery code opens every file locked with that passkey, and nothing can cancel it. So FileKey never writes
// one anywhere (no file, not the Logs window, not the system log), keeps these windows out of screenshots and
// screen sharing as far as macOS allows, empties them when they close, and closes them when the screen locks,
// the Mac sleeps or FileKey quits. Copy puts the words on this Mac's clipboard only (not on the person's other
// devices), marked for clipboard managers as a secret to leave alone, and takes them off again after 30 seconds
// unless something else has been copied since. While the window that takes a code has the keyboard, other apps
// can't watch what's typed (secure event input, as a password field has), and what's typed there can't be
// copied, dragged or sent anywhere out of it. Apps the person lets use Accessibility can read any window's text
// through it, so these windows give it dots in place of a code, unless VoiceOver is on (see `RecoveryAccess`).
import AppKit
import Carbon.HIToolbox

// MARK: Show Recovery Code…

/// The recovery code, behind a warning: it opens after the passkey touch with the words hidden, and Show
/// Recovery Code shows them.
@MainActor
final class RecoveryCodeWindow: NSObject, NSWindowDelegate {
    let window: NSWindow
    /// Told when the window closes, and how: "done", "cancel", "close" (its close button), or why FileKey closed
    /// it (a screen lock, sleep, quitting).
    var closed: ((String) -> Void)?
    /// Show Recovery Code was pressed: the words are on screen.
    var revealed: (() -> Void)?
    /// Copy was pressed. It's given the words.
    var copy: ((String) -> Void)?
    /// Decrypt Files with This Code… was pressed (a recovery file's code only).
    var decryptWithCode: (() -> Void)?
    /// Whether the window is up: shown, and not closed since.
    private(set) var isOpen = false
    private(set) var isRevealed = false
    /// The code came from a recovery file the backup key opened, not from the passkey: the window says so, and
    /// offers Decrypt Files with This Code….
    private(set) var fromFile = false
    private var words: [String] = []
    private var passkeyCode = ""

    private let headline = NSTextField(wrappingLabelWithString: "")
    private let detail = NSTextField(wrappingLabelWithString: "")
    private let card = CardView()
    private let cells: [RecoveryWordField]
    private let note = NSTextField(wrappingLabelWithString: "")
    private let copyButton = HoverButton(title: "Copy", target: nil, action: nil)
    private let copied = NSTextField(labelWithString: "")
    private let cancelButton = HoverButton(title: "Cancel", target: nil, action: nil)
    private let showButton = HoverButton(title: "Show Recovery Code", target: nil, action: nil)
    private let doneButton = HoverButton(title: "Done", target: nil, action: nil)
    private let decryptButton = HoverButton(title: "Decrypt Files with This Code…", target: nil, action: nil)
    private let column = NSStackView()

    private static let width: CGFloat = 540
    private static let margin: CGFloat = 20
    private static var inner: CGFloat { width - 2 * margin }
    private static let wordFont = NSFont.monospacedSystemFont(ofSize: 13, weight: .regular)
    /// What a hidden word shows: the same for every word, so it gives nothing away, and as wide as the longest.
    private static let hidden = String(repeating: "•", count: 8)

    override init() {
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: Self.width, height: 400),
                          styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.title = "Recovery Code"
        window.isReleasedWhenClosed = false
        // Shown while the person is on another Space, the window comes to theirs instead of taking them to it.
        window.collectionBehavior.insert(.moveToActiveSpace)
        // Kept out of screenshots, screen recordings and screen sharing, where macOS honors it.
        window.sharingType = .none

        // 24 words in 6 rows of 4, numbered across the rows. Every cell is as wide as the longest number and word,
        // so the grid keeps its size when the words replace the dots.
        let cellWidth = ceil((" 24  wwwwwwww" as NSString).size(withAttributes: [.font: Self.wordFont]).width)
        var made: [RecoveryWordField] = []
        var rows: [[NSView]] = []
        for _ in 0..<6 {
            var row: [NSView] = []
            for _ in 0..<4 {
                let cell = RecoveryWordField(labelWithString: "")
                cell.font = Self.wordFont
                cell.translatesAutoresizingMaskIntoConstraints = false
                cell.widthAnchor.constraint(equalToConstant: cellWidth).isActive = true
                made.append(cell)
                row.append(cell)
            }
            rows.append(row)
        }
        cells = made
        super.init()
        window.delegate = self

        let grid = NSGridView(views: rows)
        grid.rowSpacing = 10
        grid.columnSpacing = 16
        grid.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(grid)
        NSLayoutConstraint.activate([
            grid.centerXAnchor.constraint(equalTo: card.centerXAnchor),
            grid.topAnchor.constraint(equalTo: card.topAnchor, constant: 16),
            grid.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -16),
        ])

        headline.font = .boldSystemFont(ofSize: 13)
        detail.font = .systemFont(ofSize: 12)
        note.font = .systemFont(ofSize: 11)
        note.textColor = .secondaryLabelColor
        // The link in the note opens when clicked.
        note.isSelectable = true
        note.allowsEditingTextAttributes = true
        copied.font = .systemFont(ofSize: 11)
        copied.textColor = .secondaryLabelColor
        copied.lineBreakMode = .byTruncatingTail
        copied.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        for (button, action) in [(copyButton, #selector(pressCopy)), (cancelButton, #selector(pressCancel)),
                                 (showButton, #selector(pressShow)), (doneButton, #selector(pressDone)),
                                 (decryptButton, #selector(pressDecrypt))] {
            button.target = self
            button.action = action
        }
        cancelButton.keyEquivalent = "\u{1b}"
        // Return closes the words, not shows them: showing them is a click of its own.
        doneButton.keyEquivalent = "\r"

        let spacer = NSView()
        spacer.setContentHuggingPriority(.init(1), for: .horizontal)
        let buttons = NSStackView(views: [copyButton, copied, spacer, cancelButton, showButton, decryptButton, doneButton])
        buttons.spacing = 8
        column.orientation = .vertical
        column.alignment = .leading
        column.spacing = 12
        for v in [headline, detail, card, note, buttons] as [NSView] { column.addArrangedSubview(v) }
        column.setCustomSpacing(16, after: detail)
        column.setCustomSpacing(18, after: note)

        // A plain view the window sizes, with the column in it at the same margin on every side (see UpdateWindow).
        let root = NSView()
        window.contentView = root
        root.addSubview(column)
        for v in [column, headline, detail, card, note, buttons] as [NSView] { v.translatesAutoresizingMaskIntoConstraints = false }
        headline.preferredMaxLayoutWidth = Self.inner
        detail.preferredMaxLayoutWidth = Self.inner
        note.preferredMaxLayoutWidth = Self.inner
        NSLayoutConstraint.activate([
            column.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: Self.margin),
            column.topAnchor.constraint(equalTo: root.topAnchor, constant: Self.margin),
            column.bottomAnchor.constraint(lessThanOrEqualTo: root.bottomAnchor, constant: -Self.margin),
            column.widthAnchor.constraint(equalToConstant: Self.inner),
            headline.widthAnchor.constraint(equalToConstant: Self.inner),
            detail.widthAnchor.constraint(equalToConstant: Self.inner),
            card.widthAnchor.constraint(equalToConstant: Self.inner),
            note.widthAnchor.constraint(equalToConstant: Self.inner),
            buttons.widthAnchor.constraint(equalToConstant: Self.inner),
        ])
        window.center()
    }

    /// Open with `words` (the 24, separated by spaces) hidden behind the warning, for the passkey with this code.
    /// `fromFile`: the words came from a recovery file (Set Up a Backup Key…), not from that passkey.
    func show(words text: String, passkeyCode code: String, fromFile: Bool = false) {
        words = text.split(separator: " ").map(String.init)
        passkeyCode = code
        self.fromFile = fromFile
        isRevealed = false
        render()
        if !isOpen { _ = ScreenInUse.place(window) }
        isOpen = true
        bringForward()
        // The keyboard goes to the window, not to a button.
        window.makeFirstResponder(nil)
    }

    func bringForward() {
        guard isOpen else { return }
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
        window.orderFrontRegardless()
    }

    /// FileKey closes it (a screen lock, sleep, quitting), saying why.
    func close(by reason: String) { finish(reason) }

    /// The words were copied and come off the clipboard in `seconds`; or (nil) they aren't on it any more (taken
    /// off, or copied over).
    func noteCopied(_ seconds: Int?) {
        guard isOpen else { return }
        copied.stringValue = seconds.map { "Copied. Cleared from the clipboard in \($0) seconds." } ?? "No longer on the clipboard."
    }

    /// Copy couldn't put the words on the clipboard.
    func noteCopyFailed() {
        guard isOpen else { return }
        copied.stringValue = "Couldn't copy. Try again."
    }

    private func render() {
        let n = words.count
        if fromFile {
            headline.stringValue = isRevealed ? "The recovery code in this file" : "This file holds a recovery code"
            detail.stringValue = isRevealed
                ? "It's for passkey code \(passkeyCode). Anyone with these \(n) words can open everything encrypted with that passkey."
                : "It's for passkey code \(passkeyCode). You can decrypt your files with it without showing the words. If you show them, make sure no one can see or record your screen."
        } else if isRevealed {
            headline.stringValue = "Your recovery code"
            detail.stringValue = "Write down these \(n) words in order and keep them safe. FileKey doesn't keep a copy."
        } else {
            headline.stringValue = "Show your recovery code?"
            detail.stringValue = "Anyone with it can open everything encrypted with this passkey. Make sure no one can see or record your screen."
        }
        for (i, cell) in cells.enumerated() {
            let word = i < n ? (isRevealed ? words[i] : Self.hidden) : ""
            cell.attributedStringValue = Self.cellText(number: i + 1, word: word, hidden: !isRevealed)
            // What Accessibility gets: the cell as it shows with the words hidden.
            cell.masked = Self.cellText(number: i + 1, word: i < n ? Self.hidden : "", hidden: true).string
        }
        if fromFile {
            note.attributedStringValue = NSAttributedString(
                string: "For passkey code \(passkeyCode). FileKey forgets it when this window closes.",
                attributes: Self.noteStyle)
        } else {
            let text = NSMutableAttributedString(string: "For passkey code \(passkeyCode). If you lose that passkey, choose Recovery > Decrypt with Recovery Code in the FileKey menu, or use the ", attributes: Self.noteStyle)
            var link = Self.noteStyle
            link[.link] = URL(string: "https://filekey.app/recover.html")!
            text.append(NSAttributedString(string: "offline recovery tool", attributes: link))
            text.append(NSAttributedString(string: " on filekey.app.", attributes: Self.noteStyle))
            note.attributedStringValue = text
        }
        copyButton.isHidden = !isRevealed
        copied.isHidden = !isRevealed
        copied.stringValue = ""
        doneButton.isHidden = !isRevealed
        cancelButton.isHidden = isRevealed
        showButton.isHidden = isRevealed
        decryptButton.isHidden = !fromFile
        // Return: Decrypt Files with This Code… while the words are hidden, Done once they show.
        decryptButton.keyEquivalent = fromFile && !isRevealed ? "\r" : ""
        // As tall as the column plus the margin above and below.
        column.layoutSubtreeIfNeeded()
        window.setContentSize(NSSize(width: Self.width, height: column.fittingSize.height + 2 * Self.margin))
    }

    private static let noteStyle: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 11), .foregroundColor: NSColor.secondaryLabelColor]

    private static func cellText(number: Int, word: String, hidden: Bool) -> NSAttributedString {
        let text = NSMutableAttributedString(string: String(format: "%2d  ", number), attributes: [.font: wordFont, .foregroundColor: NSColor.tertiaryLabelColor])
        text.append(NSAttributedString(string: word, attributes: [.font: wordFont, .foregroundColor: hidden ? NSColor.tertiaryLabelColor : NSColor.labelColor]))
        return text
    }

    @objc private func pressShow() {
        guard isOpen, !isRevealed else { return }
        isRevealed = true
        render()
        window.makeFirstResponder(nil)
        revealed?()
    }

    @objc private func pressCopy() {
        guard isOpen, isRevealed else { return }
        copy?(words.joined(separator: " "))
    }

    @objc private func pressDone() { finish("done") }
    @objc private func pressDecrypt() {
        guard isOpen, fromFile else { return }
        decryptWithCode?()
    }
    @objc private func pressCancel() { finish("cancel") }

    func windowWillClose(_ notification: Notification) { finish("close") }

    /// Close, once, and empty it: nothing of the code stays in the window.
    private func finish(_ how: String) {
        guard isOpen else { return }
        isOpen = false
        isRevealed = false
        fromFile = false
        words = []
        passkeyCode = ""
        for cell in cells {
            cell.stringValue = ""
            cell.masked = ""
        }
        copied.stringValue = ""
        note.stringValue = ""
        window.orderOut(nil)
        closed?(how)
    }

    #if FILEKEY_TEST_HOOKS
    /// Test builds only: what the window shows, read back from its views, with a hash of the words in place of
    /// the words, such as `visible=yes | title=Recovery Code | state=words | words=24 | sha=1a2b… | code=B29F 9A14 |
    /// buttons=Copy,Done | fits=yes | gap=20 | ax=0`. ax: how many of the words Accessibility would give out.
    var shown: String {
        let showing = cells.compactMap { cell -> String? in
            guard let word = cell.stringValue.split(separator: " ").last.map(String.init), RecoveryCode.isWord(word) else { return nil }
            return word
        }
        let sha = showing.count == 24 ? String(sha256(Data(showing.joined(separator: " ").utf8)).hex.prefix(16)) : "none"
        let buttons = LogsWindow.buttonTitles(in: window.contentView).joined(separator: ",")
        let ax = RecoveryAccess.given(Set(words), in: window)
        return "visible=\(window.isVisible ? "yes" : "no") | title=\(window.title) | state=\(isRevealed ? "words" : "gate") | words=\(showing.count) | sha=\(sha) | code=\(passkeyCode) | buttons=\(buttons) | fits=\(fits ? "yes" : "no") | gap=\(bottomGap) | ax=\(ax)\(fromFile ? " | from=file" : "")"
    }

    /// Whether every word fits its cell and the window shows all of the column.
    private var fits: Bool {
        column.layoutSubtreeIfNeeded()
        let cellsFit = cells.allSatisfy { $0.intrinsicContentSize.width <= $0.frame.width + 0.5 }
        let content = window.contentRect(forFrameRect: window.frame)
        return cellsFit && column.fittingSize.height + 2 * Self.margin <= content.height + 0.5
    }

    /// The space, in points, between the bottom of the buttons as drawn and the bottom of the window's content.
    private var bottomGap: Int {
        guard let button = [doneButton, showButton].first(where: { !$0.isHiddenOrHasHiddenAncestor }), let box = button.superview else { return -1 }
        let drawn = box.convert(button.alignmentRect(forFrame: button.frame), to: nil)
        return Int((drawn.minY - window.contentLayoutRect.minY).rounded())
    }

    /// Press a button that shows, as a click would. Says whether it did.
    func testPress(_ title: String) -> Bool {
        guard isOpen, let button = [copyButton, cancelButton, showButton, doneButton, decryptButton].first(where: { $0.title == title }),
              !button.isHiddenOrHasHiddenAncestor else { return false }
        button.performClick(nil)
        return true
    }

    /// A picture of the window with every word replaced by dots of the same length (the font is monospaced, so
    /// the layout is the same), so a test run can look at it without the code.
    func saveMaskedSnapshot(to url: URL) -> Bool {
        let saved = cells.map(\.attributedStringValue)
        for (i, cell) in cells.enumerated() where i < words.count {
            cell.attributedStringValue = Self.cellText(number: i + 1, word: String(repeating: "•", count: isRevealed ? words[i].count : 8), hidden: !isRevealed)
        }
        defer { for (cell, text) in zip(cells, saved) { cell.attributedStringValue = text } }
        return window.saveSnapshot(to: url)
    }
    #endif
}

// MARK: Decrypt with Recovery Code…

/// Takes a recovery code for the files chosen, typed or pasted: the 24 words or the fkeyrec1… code. It says how
/// the code stands as it's typed, then whose it is (the passkey code that goes with it, as filekey.app shows it)
/// and whether it opens the files, by opening the start of each, which writes nothing (SPEC 4.6.2's trial
/// against a known file). Unlock is on only once the code opens at least one of them.
@MainActor
final class RecoveryEntryWindow: NSObject, NSWindowDelegate, NSTextViewDelegate {
    let window: NSWindow
    /// Told when the window closes, and how: "unlock", "cancel", "close" (its close button), or why FileKey
    /// closed it (a stop, a screen lock, sleep, quitting).
    var closed: ((String) -> Void)?
    #if FILEKEY_TEST_HOOKS
    /// Test builds only: told how the code typed in stands, each time that changes (a state, and for a whole code
    /// its passkey code and how many of the files it opens), never the words.
    var changed: ((String) -> Void)?
    #endif
    private(set) var isOpen = false

    /// The request waiting for a code.
    private var waiting: CheckedContinuation<Identity, Error>?
    private var files: [URL] = []
    private var namespace: Namespace?
    /// A whole code, once it's known to open at least one of the files.
    private var ready: Identity?
    /// Goes up with every change to the text, so a check against the files for an earlier text is dropped.
    private var revision = 0
    #if FILEKEY_TEST_HOOKS
    /// Test builds with FKTestTrialHold: a trial's result waits here until trial-release, then goes to the window
    /// even if the code was changed or the window closed meanwhile, so the suite sees such a result ignored.
    let testTrialGate = TestGate()
    #endif
    /// That check, while it runs. Stopped when the text changes or the window closes, so it doesn't go on with
    /// the key the code gave.
    private var trial: Task<Void, Never>?
    private var secureInput = false

    private let headline = NSTextField(wrappingLabelWithString: "Enter your recovery code")
    private let detail = NSTextField(wrappingLabelWithString: "")
    private let scroll = NSScrollView()
    /// Not private: the unit tests check this very box, with the settings it gets here.
    let textView = RecoveryTextView(frame: NSRect(x: 0, y: 0, width: 480, height: 90))
    private let status = NSTextField(wrappingLabelWithString: "")
    private let cancelButton = HoverButton(title: "Cancel", target: nil, action: nil)
    private let unlockButton = HoverButton(title: "Decrypt", target: nil, action: nil)
    private let column = NSStackView()

    private static let width: CGFloat = 520
    private static let margin: CGFloat = 20
    private static var inner: CGFloat { width - 2 * margin }

    override init() {
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: Self.width, height: 300),
                          styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.title = "Decrypt with Recovery Code"
        window.isReleasedWhenClosed = false
        window.collectionBehavior.insert(.moveToActiveSpace)
        window.sharingType = .none
        super.init()
        window.delegate = self

        headline.font = .boldSystemFont(ofSize: 13)
        detail.font = .systemFont(ofSize: 12)
        detail.textColor = .secondaryLabelColor
        status.font = .systemFont(ofSize: 12)

        // A plain-text box with no help from macOS's spelling, suggestion or writing services, which would see
        // the words. Return in it presses Unlock once the code is ready; until then it starts a new line.
        let tv = textView
        tv.delegate = self
        tv.isRichText = false
        tv.importsGraphics = false
        tv.allowsUndo = false
        tv.usesFindBar = false
        tv.isContinuousSpellCheckingEnabled = false
        tv.isGrammarCheckingEnabled = false
        tv.isAutomaticSpellingCorrectionEnabled = false
        tv.isAutomaticTextCompletionEnabled = false
        tv.isAutomaticTextReplacementEnabled = false
        tv.isAutomaticQuoteSubstitutionEnabled = false
        tv.isAutomaticDashSubstitutionEnabled = false
        tv.isAutomaticDataDetectionEnabled = false
        tv.isAutomaticLinkDetectionEnabled = false
        tv.smartInsertDeleteEnabled = false
        tv.enabledTextCheckingTypes = 0
        tv.inlinePredictionType = .no
        tv.writingToolsBehavior = .none
        tv.font = .monospacedSystemFont(ofSize: 13, weight: .regular)
        tv.textContainerInset = NSSize(width: 4, height: 6)
        tv.minSize = .zero
        tv.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        tv.isVerticallyResizable = true
        tv.isHorizontallyResizable = false
        tv.autoresizingMask = [.width]
        tv.textContainer?.widthTracksTextView = true
        scroll.documentView = tv
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder

        cancelButton.target = self
        cancelButton.action = #selector(pressCancel)
        cancelButton.keyEquivalent = "\u{1b}"
        unlockButton.target = self
        unlockButton.action = #selector(pressUnlock)
        unlockButton.keyEquivalent = "\r"
        unlockButton.isEnabled = false

        let spacer = NSView()
        spacer.setContentHuggingPriority(.init(1), for: .horizontal)
        let buttons = NSStackView(views: [spacer, cancelButton, unlockButton])
        buttons.spacing = 8
        column.orientation = .vertical
        column.alignment = .leading
        column.spacing = 10
        for v in [headline, detail, scroll, status, buttons] as [NSView] { column.addArrangedSubview(v) }
        column.setCustomSpacing(14, after: detail)
        column.setCustomSpacing(16, after: status)

        let root = NSView()
        window.contentView = root
        root.addSubview(column)
        for v in [column, headline, detail, scroll, status, buttons] as [NSView] { v.translatesAutoresizingMaskIntoConstraints = false }
        headline.preferredMaxLayoutWidth = Self.inner
        detail.preferredMaxLayoutWidth = Self.inner
        status.preferredMaxLayoutWidth = Self.inner
        // Room for two lines of status, so the window doesn't change size as the code is typed.
        let twoLines = ceil(NSFont.systemFont(ofSize: 12).boundingRectForFont.height * 2)
        NSLayoutConstraint.activate([
            column.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: Self.margin),
            column.topAnchor.constraint(equalTo: root.topAnchor, constant: Self.margin),
            column.bottomAnchor.constraint(lessThanOrEqualTo: root.bottomAnchor, constant: -Self.margin),
            column.widthAnchor.constraint(equalToConstant: Self.inner),
            headline.widthAnchor.constraint(equalToConstant: Self.inner),
            detail.widthAnchor.constraint(equalToConstant: Self.inner),
            scroll.widthAnchor.constraint(equalToConstant: Self.inner),
            scroll.heightAnchor.constraint(equalToConstant: 96),
            status.widthAnchor.constraint(equalToConstant: Self.inner),
            status.heightAnchor.constraint(greaterThanOrEqualToConstant: twoLines),
            buttons.widthAnchor.constraint(equalToConstant: Self.inner),
        ])
        window.initialFirstResponder = tv
        window.center()
    }

    /// Ask for the code that opens `files` (named `names` for the person), and wait for it. Returns the identity
    /// the code gives once Unlock is pressed. Throws "cancelled" for Cancel or the close button, or the error
    /// `cancel` is given.
    func ask(files urls: [URL], names: String, namespace ns: Namespace) async throws -> Identity {
        precondition(waiting == nil, "one recovery code at a time")
        files = urls
        namespace = ns
        detail.stringValue = "Type or paste the 24 words, or the code that starts with fkeyrec1, to decrypt \(names)."
        textView.string = ""
        fit()
        return try await withCheckedThrowingContinuation { (c: CheckedContinuation<Identity, Error>) in
            waiting = c
            evaluate()
            if !isOpen { _ = ScreenInUse.place(window) }
            isOpen = true
            bringForward()
            window.makeFirstResponder(textView)
        }
    }

    func bringForward() {
        guard isOpen else { return }
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
        window.orderFrontRegardless()
    }

    /// FileKey ends the wait (a stop, a screen lock, sleep, quitting): the window closes and the request gets
    /// `error`.
    func cancel(_ error: Error, by reason: String) { finish(.failure(error), by: reason) }

    // MARK: The code as it's typed

    func textDidChange(_ notification: Notification) { evaluate() }

    /// Return presses Unlock once the code is ready (until then it starts a new line), Escape presses Cancel
    /// (rather than offering to complete the word), and Tab moves to the buttons.
    func textView(_ textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        switch selector {
        case #selector(NSResponder.insertNewline(_:)):
            guard unlockButton.isEnabled else { return false }
            pressUnlock()
            return true
        case #selector(NSResponder.cancelOperation(_:)), #selector(NSResponder.complete(_:)):
            pressCancel()
            return true
        case #selector(NSResponder.insertTab(_:)):
            window.selectNextKeyView(nil)
            return true
        case #selector(NSResponder.insertBacktab(_:)):
            window.selectPreviousKeyView(nil)
            return true
        default:
            return false
        }
    }

    /// Read what's typed so far and say how it stands. A whole code is then tried on the files, off the main
    /// thread (a file can be on a slow disk), and Unlock comes on if it opens any of them.
    private func evaluate() {
        revision += 1
        trial?.cancel()
        trial = nil
        ready = nil
        unlockButton.isEnabled = false
        guard let ns = namespace else { return }
        var entry = RecoveryCode.entry(textView.string, namespaces: [ns])
        guard entry.state == .valid, entry.masterPrk != nil else {
            say(Self.describe(entry.state), tone: Self.tone(entry.state))
            report(entry.state.tag)
            return
        }
        let identity = try? Identity.fromMasterPrk(entry.masterPrk!, namespace: entry.namespace ?? ns)
        wipe(&entry.masterPrk!)
        guard let identity else {
            say("Couldn't read this recovery code.", tone: .bad)
            report("unusable")
            return
        }
        let n = files.count
        say("Recovery code for passkey code \(identity.fingerprint.display). Checking it against \(n == 1 ? "the file" : "the \(n) files")…", tone: .plain)
        let rev = revision
        let urls = files
        let namespaces = [ns]
        #if FILEKEY_TEST_HOOKS
        let gate = UserDefaults.standard.bool(forKey: "FKTestTrialHold") ? testTrialGate : nil
        gate?.close()
        #endif
        trial = Task.detached(priority: .userInitiated) {
            // A file opens, or doesn't (another passkey's, or changed), or couldn't be read at all (moved since it was
            // chosen, or damaged), which says nothing about the code.
            var opens = 0, unread = 0
            for url in urls {
                #if FILEKEY_TEST_HOOKS
                if gate != nil { break }
                #endif
                if Task.isCancelled { return }
                do {
                    try FileOps.trialOpen(url, namespaces: namespaces, identity: identity)
                    opens += 1
                } catch let e as FileKeyError where e.code == "auth_failed" || e.code == "hpke_setup_failed" {
                } catch {
                    unread += 1
                }
            }
            #if FILEKEY_TEST_HOOKS
            if let gate {
                // Every file "opens", so a result that got through would turn Unlock on.
                await self.report("trial-held")
                gate.wait()
                await self.tried(rev, identity: identity, opens: urls.count, unread: 0)
                await self.report("trial-delivered")
                return
            }
            #endif
            if Task.isCancelled { return }
            await self.tried(rev, identity: identity, opens: opens, unread: unread)
        }
    }

    private func tried(_ rev: Int, identity: Identity, opens: Int, unread: Int) {
        guard rev == revision, waiting != nil else { return }
        trial = nil
        let n = files.count
        let code = identity.fingerprint.display
        if opens == 0, unread == n {
            say(n == 1 ? "This file couldn't be checked. It may have been moved, or be damaged."
                       : "These files couldn't be checked. They may have been moved, or be damaged.", tone: .bad)
        } else if opens == 0 {
            say("This is the recovery code for passkey code \(code), but it doesn't open \(n == 1 ? "this file" : "any of these files"). \(n == 1 ? "It" : "They") may have been encrypted with a different passkey.", tone: .bad)
        } else {
            ready = identity
            unlockButton.isEnabled = true
            let what = n == 1 ? "It opens this file." : opens == n ? "It opens all \(n) files." : "It opens \(opens) of the \(n) files."
            say("Recovery code for passkey code \(code). \(what)", tone: .good)
        }
        report("valid code=\(code) opens=\(opens)/\(n)\(unread > 0 ? " unread=\(unread)" : "")")
    }

    private enum Tone { case plain, good, bad }

    private func say(_ text: String, tone: Tone) {
        status.stringValue = text
        status.textColor = switch tone {
        case .plain: .secondaryLabelColor
        case .good: .systemGreen
        case .bad: .systemRed
        }
    }

    /// The line under the box, for how what's typed stands (Tests/Unit checks each).
    static func describe(_ state: RecoveryCode.EntryState) -> String {
        switch state {
        case .empty: return ""
        case .words(let n): return "\(n) of 24 words."
        case .unknownWord(let k): return "Word \(k) isn't a recovery code word. Check its spelling."
        case .tooMany(let n): return "That's \(n) words. A recovery code has 24."
        case .checksum: return "These 24 words don't match a recovery code. Check each word and the order."
        case .checksumTyping: return "These 24 words don't match a recovery code yet. If you're still typing the last one, keep going."
        case .codeLength(let n): return "\(n) of \(RecoveryCode.codeLength) characters."
        case .codeInvalid: return "This code doesn't check out. A character may be mistyped."
        case .wrongSite: return "This recovery code isn't for filekey.app."
        case .newerVersion: return "This code needs a newer FileKey. Update FileKey and try again."
        case .valid: return ""
        }
    }

    private static func tone(_ state: RecoveryCode.EntryState) -> Tone {
        switch state {
        case .unknownWord, .tooMany, .checksum, .codeInvalid, .wrongSite, .newerVersion: .bad
        default: .plain
        }
    }

    private func report(_ state: String) {
        #if FILEKEY_TEST_HOOKS
        changed?(state)
        #endif
    }

    // MARK: Closing

    @objc private func pressUnlock() {
        guard let identity = ready else { return }
        finish(.success(identity), by: "unlock")
    }

    @objc private func pressCancel() { finish(.failure(FileKeyError("cancelled", "Cancelled")), by: "cancel") }

    func windowWillClose(_ notification: Notification) { finish(.failure(FileKeyError("cancelled", "Cancelled")), by: "close") }

    /// While the window has the keyboard, other apps can't watch what's typed.
    func windowDidBecomeKey(_ notification: Notification) { setSecureInput(true) }
    func windowDidResignKey(_ notification: Notification) { setSecureInput(false) }

    /// Kept in step with the window, so every Enable has its Disable (macOS counts them).
    private func setSecureInput(_ on: Bool) {
        guard on != secureInput else { return }
        secureInput = on
        if on { _ = EnableSecureEventInput() } else { _ = DisableSecureEventInput() }
    }

    /// Close, once, and empty it: the request gets `result`, and nothing of the code stays in the window.
    private func finish(_ result: Result<Identity, Error>, by how: String) {
        guard let w = waiting else { return }
        waiting = nil
        revision += 1
        trial?.cancel()
        trial = nil
        ready = nil
        files = []
        textView.string = ""
        status.stringValue = ""
        unlockButton.isEnabled = false
        setSecureInput(false)
        isOpen = false
        window.orderOut(nil)
        closed?(how)
        w.resume(with: result)
    }

    private func fit() {
        column.layoutSubtreeIfNeeded()
        window.setContentSize(NSSize(width: Self.width, height: column.fittingSize.height + 2 * Self.margin))
    }

    #if FILEKEY_TEST_HOOKS
    /// Test builds only: what the window shows, read back from its views, never the words, such as `visible=yes |
    /// title=Decrypt with Recovery Code | unlock=off | buttons=Cancel,Decrypt | key=yes | secure=on | system=on |
    /// gap=20 | ax=0`. secure is what this window asked for; system is what macOS says is in force, for any app. ax:
    /// how many of the words typed Accessibility would give out.
    var shown: String {
        let buttons = LogsWindow.buttonTitles(in: window.contentView).joined(separator: ",")
        let typed = Set(textView.string.split(whereSeparator: { $0.isWhitespace }).map { $0.lowercased() })
        let ax = RecoveryAccess.given(typed, in: window)
        return "visible=\(window.isVisible ? "yes" : "no") | title=\(window.title) | unlock=\(unlockButton.isEnabled ? "on" : "off") | buttons=\(buttons) | key=\(window.isKeyWindow ? "yes" : "no") | secure=\(secureInput ? "on" : "off") | system=\(IsSecureEventInputEnabled() ? "on" : "off") | gap=\(bottomGap) | ax=\(ax) | status=\(status.stringValue)"
    }

    private var bottomGap: Int {
        guard let box = unlockButton.superview else { return -1 }
        let drawn = box.convert(unlockButton.alignmentRect(forFrame: unlockButton.frame), to: nil)
        return Int((drawn.minY - window.contentLayoutRect.minY).rounded())
    }

    /// Put `text` in the box as if it had been typed. Says whether the window was open.
    func testType(_ text: String) -> Bool {
        guard isOpen else { return false }
        textView.string = text
        evaluate()
        return true
    }

    /// Press Unlock or Cancel as a click would, if it shows and is on. Says whether it did.
    func testPress(_ title: String) -> Bool {
        guard isOpen, let button = [cancelButton, unlockButton].first(where: { $0.title == title }), button.isEnabled else { return false }
        button.performClick(nil)
        return true
    }

    /// A picture of the window with everything typed replaced by dots, one for each character, but the spaces and
    /// line breaks (in a monospaced font, so the layout stays much the same), so a test run can look at it
    /// without the code. Everything else goes, punctuation too: some symbols read as letters once normalized ("㍴"
    /// is "bar"). Setting the text this way doesn't count as typing, so how the code stands doesn't change.
    func saveMaskedSnapshot(to url: URL) -> Bool {
        let typed = textView.string
        textView.string = String(typed.map { c in c.unicodeScalars.allSatisfy(\.properties.isWhitespace) ? c : "•" })
        defer { textView.string = typed }
        return window.saveSnapshot(to: url)
    }
    #endif
}

/// The box a recovery code is typed into. Nothing typed there can leave it: no Copy or Cut (a copy would sit on
/// the clipboard with nothing to take it off again), no dragging the text out, and nothing for the Services menu.
/// Its right-click menu has only Paste and Select All.
final class RecoveryTextView: NSTextView {
    override func copy(_ sender: Any?) {}
    override func cut(_ sender: Any?) {}
    override var writablePasteboardTypes: [NSPasteboard.PasteboardType] { [] }

    override func validateUserInterfaceItem(_ item: NSValidatedUserInterfaceItem) -> Bool {
        if item.action == #selector(copy(_:)) || item.action == #selector(cut(_:)) { return false }
        return super.validateUserInterfaceItem(item)
    }

    override func dragSelection(with event: NSEvent, offset mouseOffset: NSSize, slideBack: Bool) -> Bool { false }

    override func menu(for event: NSEvent) -> NSMenu? {
        let menu = NSMenu()
        menu.addItem(withTitle: "Paste", action: #selector(paste(_:)), keyEquivalent: "")
        menu.addItem(withTitle: "Select All", action: #selector(selectAll(_:)), keyEquivalent: "")
        for item in menu.items { item.target = self }
        return menu
    }

    // Accessibility gets a dot for each character typed, unless VoiceOver is on (see `RecoveryAccess`).
    override func accessibilityValue() -> String? {
        RecoveryAccess.readable ? super.accessibilityValue() : RecoveryAccess.dots(string)
    }

    override func accessibilitySelectedText() -> String? {
        RecoveryAccess.readable ? super.accessibilitySelectedText() : RecoveryAccess.dots(string, selectedRange())
    }

    override func accessibilityString(for range: NSRange) -> String? {
        RecoveryAccess.readable ? super.accessibilityString(for: range) : RecoveryAccess.dots(string, range)
    }

    override func accessibilityAttributedString(for range: NSRange) -> NSAttributedString? {
        guard !RecoveryAccess.readable else { return super.accessibilityAttributedString(for: range) }
        return RecoveryAccess.dots(string, range).map { NSAttributedString(string: $0) }
    }

    override func accessibilityRTF(for range: NSRange) -> Data? {
        RecoveryAccess.readable ? super.accessibilityRTF(for: range) : nil
    }
}

/// A word of the recovery code in Show Recovery Code…'s window. Accessibility gets `masked` (the cell as it shows
/// with the words hidden) instead, unless VoiceOver is on (see `RecoveryAccess`).
final class RecoveryWordField: NSTextField {
    var masked = ""

    override func accessibilityValue() -> String? {
        RecoveryAccess.readable ? super.accessibilityValue() : masked
    }

    override func accessibilityNumberOfCharacters() -> Int {
        RecoveryAccess.readable ? super.accessibilityNumberOfCharacters() : (masked as NSString).length
    }

    override func accessibilityString(for range: NSRange) -> String? {
        RecoveryAccess.readable ? super.accessibilityString(for: range) : RecoveryAccess.part(masked, range)
    }

    override func accessibilityAttributedString(for range: NSRange) -> NSAttributedString? {
        guard !RecoveryAccess.readable else { return super.accessibilityAttributedString(for: range) }
        return RecoveryAccess.part(masked, range).map { NSAttributedString(string: $0) }
    }

    override func accessibilityRTF(for range: NSRange) -> Data? {
        RecoveryAccess.readable ? super.accessibilityRTF(for: range) : nil
    }
}

/// What the recovery windows give Accessibility. Any app the person has let use it (a writing assistant, a window
/// manager, a launcher) can read every window's text through it, and screenshots being blocked doesn't stop that.
/// So, unless VoiceOver is on (its users need the words read out), these windows give it a dot for each character
/// of a code in place of the code, one for each UTF-16 unit, so that ranges and lengths still line up.
@MainActor
enum RecoveryAccess {
    static var readable: Bool { NSWorkspace.shared.isVoiceOverEnabled }

    static func dots(_ text: String) -> String {
        String(repeating: "•", count: (text as NSString).length)
    }

    /// Dots for `range` of `text`, or nil when the range isn't in it.
    static func dots(_ text: String, _ range: NSRange) -> String? {
        let n = (text as NSString).length
        guard range.location != NSNotFound, range.location >= 0, range.length >= 0, range.location + range.length <= n else { return nil }
        return String(repeating: "•", count: range.length)
    }

    /// `range` of `text` (already dots), or nil when the range isn't in it.
    static func part(_ text: String, _ range: NSRange) -> String? {
        let n = (text as NSString).length
        guard range.location != NSNotFound, range.location >= 0, range.length >= 0, range.location + range.length <= n else { return nil }
        return (text as NSString).substring(with: range)
    }

    #if FILEKEY_TEST_HOOKS
    /// Test builds only: how many of `secrets` (lowercased) Accessibility gives out from `window`, read the way an app
    /// reads a window through it: every element's value, title, label and text, all the way down, with VoiceOver as
    /// it is now.
    static func given(_ secrets: Set<String>, in window: NSWindow) -> Int {
        guard !secrets.isEmpty else { return 0 }
        var found = 0
        var stack: [Any] = window.accessibilityChildren() ?? []
        var visited = 0
        while let item = stack.popLast(), visited < 5000 {
            visited += 1
            var texts: [String] = []
            func add(_ value: Any?) {
                if let s = value as? String { texts.append(s) } else if let a = value as? NSAttributedString { texts.append(a.string) }
            }
            if let view = item as? NSView {
                add(view.accessibilityValue())
                add(view.accessibilityTitle())
                add(view.accessibilityLabel())
                add(view.accessibilitySelectedText())
                let n = view.accessibilityNumberOfCharacters()
                if n > 0 {
                    add(view.accessibilityString(for: NSRange(location: 0, length: n)))
                    add(view.accessibilityAttributedString(for: NSRange(location: 0, length: n)))
                }
                stack.append(contentsOf: view.accessibilityChildren() ?? [])
            } else if let element = item as? NSAccessibilityElement {
                add(element.accessibilityValue())
                add(element.accessibilityTitle())
                add(element.accessibilityLabel())
                stack.append(contentsOf: element.accessibilityChildren() ?? [])
            }
            for text in texts {
                for token in text.split(whereSeparator: { $0.isWhitespace }) where secrets.contains(token.lowercased()) { found += 1 }
            }
        }
        return found
    }
    #endif
}

/// The clipboard for the recovery code's Copy: this Mac only, marked as a secret, and taken off again after a
/// while unless something else has been copied since.
@MainActor
final class RecoveryClipboard {
    let pasteboard: NSPasteboard
    /// Told what became of a copy: "cleared by=<why>", or "left by=<why>" when something else had been copied
    /// over it.
    var ended: ((String) -> Void)?
    /// The clipboard's change count just after the copy. Anything copied since changes it.
    private var copiedAt: Int?
    private var timer: Task<Void, Never>?
    /// The nspasteboard.org marker that clipboard managers read as "a password or other secret: don't keep it".
    static let concealed = NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType")

    init(pasteboard: NSPasteboard) { self.pasteboard = pasteboard }

    /// Whether a copy is on the clipboard still: not taken off yet, and nothing else copied over it.
    var holdsCopy: Bool { copiedAt != nil && pasteboard.changeCount == copiedAt }

    /// Put `text` on the clipboard for `seconds`. False if it couldn't be put there (then nothing of it is).
    @discardableResult
    func copy(_ text: String, for seconds: Int) -> Bool {
        // The text and the secret marker go on together, as one item, so nothing that reads the clipboard ever finds
        // the code there without the marker.
        let item = NSPasteboardItem()
        guard item.setData(Data(), forType: Self.concealed), item.setString(text, forType: .string) else { return false }
        // This Mac only: not on the person's other devices through Universal Clipboard.
        pasteboard.prepareForNewContents(with: .currentHostOnly)
        guard pasteboard.writeObjects([item]) else {
            pasteboard.clearContents()
            return false
        }
        copiedAt = pasteboard.changeCount
        timer?.cancel()
        timer = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(seconds) * 1_000_000_000)
            guard !Task.isCancelled else { return }
            self?.clear(because: "timeout")
        }
        return true
    }

    /// Take the copy off the clipboard now, if it's still there. Nothing happens if there's no copy.
    func clear(because why: String) {
        timer?.cancel()
        timer = nil
        guard let at = copiedAt else { return }
        copiedAt = nil
        if pasteboard.changeCount == at {
            pasteboard.clearContents()
            ended?("cleared by=\(why)")
        } else {
            ended?("left by=\(why)")
        }
    }
}

/// A rounded card in the text background color with a hairline border, in light and dark mode: where the recovery
/// code's words are written.
final class CardView: NSView {
    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        layer?.cornerRadius = 8
        layer?.borderWidth = 1
        layer?.borderColor = NSColor.separatorColor.cgColor
        layer?.backgroundColor = NSColor.textBackgroundColor.cgColor
    }
}
