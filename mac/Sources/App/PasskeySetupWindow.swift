// The passkey setup window. Someone who has just installed FileKey and locks a file has no passkey for it yet, and
// Apple's passkey sheet on its own would only ask them to sign in with one. So the first lock on a Mac opens this
// window first: Create Passkey, or Use Existing Passkey for someone who already uses FileKey (on filekey.app or
// another device). The passkey sheets come down from it, and once the lock is done it says how it went and offers
// the new passkey's recovery code. A box above the buttons holds the new passkey's name. Create Passkey… in
// FileKey's menu opens it too.
//
// The window shows what it's handed, one screen at a time, and says which button was pressed. AppController
// decides what each screen says and what comes next. The welcome window on FileKey's first launch is another one
// of these, with a screen of its own.
import AppKit

@MainActor
final class PasskeySetupWindow: NSObject, NSWindowDelegate, NSTextFieldDelegate {
    /// What a button means: what `ask` returns when it's pressed. Closing the window answers `.cancel`. The
    /// welcome window's buttons are `lockFiles` and `ok`.
    enum Choice: String { case create, existing, cancel, done, recovery, again, lockFiles = "lock-files", ok }

    struct Button {
        /// `preferred` takes Return, `cancel` takes Escape, and `leading` sits at the left, apart from the rest.
        enum Role { case plain, preferred, cancel, leading }
        let title: String
        let choice: Choice
        var role = Role.plain
    }

    /// One screen of the window. `state` names it in the log and in the tests, which never see the text (it
    /// names files).
    struct Screen {
        var state: String
        var title: String
        var headline: String
        var detail: String
        var note = ""
        var buttons: [Button] = []
        /// The buttons show but can't be pressed, and the window can't be closed: a passkey sheet is on it, or
        /// it waits for one, or for the lock to finish.
        var waiting = false
        /// The passkey name box shows, under the text: the name a new passkey gets. It keeps what was typed from
        /// screen to screen (a new setup starts it again with `startName`), and `waiting` greys it out.
        var showsName = false
    }

    /// The most a passkey name can have, in characters: passkey pickers and password managers cut long ones short.
    static let nameLimit = 40

    let window: NSWindow
    /// Told when the window closes, and how: the choice that closed it, "close" (its close button), or why
    /// FileKey closed it (a stop, a screen lock, quitting).
    var closed: ((String) -> Void)?
    /// Told once the window is off the screen, which waits for a passkey sheet still on it to go first.
    var away: (() -> Void)?
    /// Told each time it shows a screen with a different state.
    var shownState: ((String) -> Void)?
    /// Whether the window is up: shown, and not closed since.
    private(set) var isOpen = false
    /// The state of the screen it shows ("" while closed).
    private(set) var state = ""
    private var answer: CheckedContinuation<Choice, Never>?
    private var closer: Task<Void, Never>?
    private var buttons: [(button: NSButton, choice: Choice)] = []

    private let icon = NSImageView()
    private let headline = NSTextField(wrappingLabelWithString: "")
    private let detail = NSTextField(wrappingLabelWithString: "")
    private let note = NSTextField(wrappingLabelWithString: "")
    private let nameLabel = NSTextField(labelWithString: "Passkey name:")
    private let nameField = NSTextField(string: "")
    private let nameRow = NSStackView()
    private let buttonRow = NSStackView()
    private let body = NSStackView()

    private static let width: CGFloat = 520
    private static let margin: CGFloat = 20
    private static let iconSize: CGFloat = 64
    private static let gap: CGFloat = 16
    private static var inner: CGFloat { width - 2 * margin }
    private static var textWidth: CGFloat { inner - iconSize - gap }

    override init() {
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: Self.width, height: 200),
                          styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        // Tab (with keyboard navigation on) goes from the name box to the buttons of the screen showing, which
        // each screen replaces.
        window.autorecalculatesKeyViewLoop = true
        // Shown while the person is on another Space, the window comes to theirs instead of taking them to it.
        window.collectionBehavior.insert(.moveToActiveSpace)
        super.init()
        window.delegate = self

        // The app's icon at the left, as an alert has it: the window can appear while the person is in Finder,
        // and this says which app is asking.
        icon.image = NSApp.applicationIconImage
        icon.imageScaling = .scaleProportionallyUpOrDown
        headline.font = .boldSystemFont(ofSize: 13)
        detail.font = .systemFont(ofSize: 12)
        note.font = .systemFont(ofSize: 11)
        note.textColor = .secondaryLabelColor
        let text = NSStackView()
        text.orientation = .vertical
        text.alignment = .leading
        text.spacing = 8
        for label in [headline, detail, note] {
            label.preferredMaxLayoutWidth = Self.textWidth
            text.addArrangedSubview(label)
        }
        // The name box, last in the text, just above Create Passkey: one line, already filled in.
        nameLabel.font = .systemFont(ofSize: 12)
        nameLabel.setContentHuggingPriority(.required, for: .horizontal)
        nameLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        nameField.font = .systemFont(ofSize: 13)
        nameField.usesSingleLineMode = true
        nameField.cell?.wraps = false
        nameField.cell?.isScrollable = true
        nameField.delegate = self
        nameField.setAccessibilityLabel("Passkey name")
        nameRow.orientation = .horizontal
        nameRow.alignment = .firstBaseline
        nameRow.spacing = 8
        nameRow.distribution = .fill
        nameRow.addArrangedSubview(nameLabel)
        nameRow.addArrangedSubview(nameField)
        text.addArrangedSubview(nameRow)
        let top = NSStackView(views: [icon, text])
        top.orientation = .horizontal
        top.alignment = .top
        top.spacing = Self.gap
        buttonRow.orientation = .horizontal
        buttonRow.spacing = 8
        body.orientation = .vertical
        body.alignment = .leading
        body.spacing = 20
        body.addArrangedSubview(top)
        body.addArrangedSubview(buttonRow)

        // A plain view the window sizes, with the body in it at the same margin on every side (see UpdateWindow).
        let root = NSView()
        window.contentView = root
        root.addSubview(body)
        for v in [body, top, text, icon, headline, detail, note, nameRow, nameLabel, nameField, buttonRow] as [NSView] { v.translatesAutoresizingMaskIntoConstraints = false }
        NSLayoutConstraint.activate([
            body.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: Self.margin),
            body.topAnchor.constraint(equalTo: root.topAnchor, constant: Self.margin),
            body.bottomAnchor.constraint(lessThanOrEqualTo: root.bottomAnchor, constant: -Self.margin),
            body.widthAnchor.constraint(equalToConstant: Self.inner),
            icon.widthAnchor.constraint(equalToConstant: Self.iconSize),
            icon.heightAnchor.constraint(equalToConstant: Self.iconSize),
            headline.widthAnchor.constraint(equalToConstant: Self.textWidth),
            detail.widthAnchor.constraint(equalToConstant: Self.textWidth),
            note.widthAnchor.constraint(equalToConstant: Self.textWidth),
            nameRow.widthAnchor.constraint(equalToConstant: Self.textWidth),
            buttonRow.widthAnchor.constraint(equalToConstant: Self.inner),
        ])
        window.center()
    }

    /// Show `screen`, opening the window on the screen in use if it isn't open, and bring it forward. Nothing
    /// waits for a press.
    func show(_ screen: Screen) {
        closer?.cancel()
        closer = nil
        let fresh = !isOpen || state != screen.state
        render(screen)
        if !isOpen {
            _ = ScreenInUse.place(window)
            isOpen = true
        }
        if state != screen.state {
            state = screen.state
            shownState?(screen.state)
        }
        bringForward()
        // A new screen starts with nothing typed into: the keyboard goes to the buttons (Return for the preferred
        // one, Escape for Cancel), not to the name box, which AppKit would otherwise pick as the window opens.
        if fresh { window.makeFirstResponder(nil) }
    }

    /// A new setup's name box: `name` in it, and shown as a hint once it's emptied, since an empty box means that
    /// name.
    func startName(_ name: String) {
        nameField.stringValue = name
        nameField.placeholderString = name
    }

    /// What the name box holds, on one line and trimmed: "" when it's empty.
    var passkeyName: String {
        Self.cleanName(nameField.stringValue).trimmingCharacters(in: .whitespaces)
    }

    /// A passkey name on one line, of at most `nameLimit` characters.
    static func cleanName(_ text: String) -> String { String(oneLine(text).prefix(nameLimit)) }

    /// Text on one line: line breaks and other control characters become spaces.
    private static func oneLine(_ text: String) -> String {
        String(text.map { c in
            c.isNewline || c.unicodeScalars.contains { $0.properties.generalCategory == .control } ? Character(" ") : c
        })
    }

    /// The name box keeps to `cleanName` as it's typed in or pasted into. What's cut short is what was just typed
    /// or pasted (the text before the cursor), never the end of the name, so typing in a full box adds nothing.
    func controlTextDidChange(_ obj: Notification) {
        guard (obj.object as? NSTextField) === nameField else { return }
        let text = nameField.stringValue
        guard Self.cleanName(text) != text else { return }
        guard let cursor = (nameField.currentEditor() as? NSTextView)?.selectedRange().location else {
            nameField.stringValue = Self.cleanName(text)
            return
        }
        let at = String.Index(utf16Offset: min(cursor, text.utf16.count), in: text)
        let after = String(Self.oneLine(String(text[at...])).prefix(Self.nameLimit))
        let before = String(Self.oneLine(String(text[..<at])).prefix(Self.nameLimit - after.count))
        nameField.stringValue = before + after
        guard let editor = nameField.currentEditor() as? NSTextView else { return }
        editor.setSelectedRange(NSRange(location: before.utf16.count, length: 0))
        // Undo would now work on text that isn't there.
        editor.undoManager?.removeAllActions()
    }

    /// Show `screen` and wait for a press. Closing the window, or FileKey closing it, answers `.cancel`. A screen
    /// that was waiting for a press when this one came gets `.cancel` too.
    func ask(_ screen: Screen) async -> Choice {
        give(.cancel)
        show(screen)
        return await withCheckedContinuation { answer = $0 }
    }

    func bringForward() {
        guard isOpen else { return }
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
        window.orderFrontRegardless()
    }

    /// FileKey closes it (the setup is over, a stop, a screen lock, quitting), saying why.
    func close(by reason: String) { finish(reason) }

    func windowWillClose(_ notification: Notification) { finish("close") }

    @objc private func pressed(_ sender: NSButton) {
        guard isOpen, let choice = buttons.first(where: { $0.button === sender })?.choice else { return }
        // Whatever is being typed in the name box counts: done editing, it's the box's value.
        window.makeFirstResponder(nil)
        give(choice)
    }

    private func give(_ choice: Choice) {
        let waiting = answer
        answer = nil
        waiting?.resume(returning: choice)
    }

    /// Close, once. Never while a passkey sheet is still on the window (put away, it would take the sheet out of
    /// sight with it): it goes once the sheet has, unless it's shown again first.
    private func finish(_ how: String) {
        guard isOpen else { return }
        isOpen = false
        state = ""
        give(.cancel)
        if window.attachedSheet == nil {
            window.orderOut(nil)
        } else {
            closer = Task { [weak self] in
                while let me = self, !Task.isCancelled, !me.isOpen {
                    if me.window.attachedSheet == nil {
                        me.closer = nil
                        me.window.orderOut(nil)
                        me.away?()
                        return
                    }
                    try? await Task.sleep(nanoseconds: 100_000_000)
                }
            }
        }
        closed?(how)
        if closer == nil { away?() }
    }

    private func render(_ screen: Screen) {
        window.title = screen.title
        headline.stringValue = screen.headline
        detail.stringValue = screen.detail
        detail.isHidden = screen.detail.isEmpty
        note.stringValue = screen.note
        note.isHidden = screen.note.isEmpty
        // Typing in the box ends (and counts) before it greys out or goes.
        if screen.waiting || !screen.showsName, nameField.currentEditor() != nil { window.makeFirstResponder(nil) }
        nameRow.isHidden = !screen.showsName
        nameField.isEnabled = !screen.waiting
        window.standardWindowButton(.closeButton)?.isEnabled = !screen.waiting

        // The buttons: the leading ones at the left, the rest at the right in the order given (the preferred one
        // last, as macOS has it).
        for v in buttonRow.arrangedSubviews {
            buttonRow.removeArrangedSubview(v)
            v.removeFromSuperview()
        }
        buttons = []
        func make(_ b: Button) -> NSButton {
            let button = NSButton(title: b.title, target: self, action: #selector(pressed(_:)))
            switch b.role {
            case .preferred: button.keyEquivalent = "\r"
            case .cancel: button.keyEquivalent = "\u{1b}"
            case .plain, .leading: break
            }
            button.isEnabled = !screen.waiting
            buttons.append((button, b.choice))
            return button
        }
        for b in screen.buttons where b.role == .leading { buttonRow.addArrangedSubview(make(b)) }
        let spacer = NSView()
        spacer.setContentHuggingPriority(.init(1), for: .horizontal)
        buttonRow.addArrangedSubview(spacer)
        for b in screen.buttons where b.role != .leading { buttonRow.addArrangedSubview(make(b)) }

        // As tall as the body plus the margin above and below, its top edge where it was.
        body.layoutSubtreeIfNeeded()
        let content = NSSize(width: Self.width, height: body.fittingSize.height + 2 * Self.margin)
        var frame = window.frame
        let size = window.frameRect(forContentRect: NSRect(origin: .zero, size: content)).size
        frame.origin.y += frame.height - size.height
        frame.size = size
        window.setFrame(frame, display: true)
    }

    #if FILEKEY_TEST_HOOKS
    /// Test builds only: what the window shows, read back from its views, without its text (which names files),
    /// such as `visible=yes | title=Set Up FileKey | state=choose | buttons=Use Existing Passkey,Cancel,Create
    /// Passkey | default=Create Passkey | enabled=yes | closable=yes | fits=yes | gap=20 | name=editable`. The name
    /// box shows as `name=editable` or `name=locked` (with `,typing` while it has the keyboard), and not at all
    /// when it's hidden. With `mentions`, also whether its text has that in it.
    func shown(mentions: String?) -> String {
        let titles = buttons.map(\.button.title).joined(separator: ",")
        // The window's own default button (Return), which it keeps while a sheet is up. The button's
        // keyEquivalent reads as empty whenever the window doesn't have the keyboard, as while a sheet does.
        let preferred = buttons.first(where: { window.defaultButtonCell != nil && $0.button.cell === window.defaultButtonCell })?.button.title ?? "none"
        let enabled = buttons.allSatisfy(\.button.isEnabled) ? "yes" : buttons.contains(where: \.button.isEnabled) ? "some" : "no"
        let closable = window.standardWindowButton(.closeButton)?.isEnabled == true ? "yes" : "no"
        var line = "visible=\(window.isVisible ? "yes" : "no") | title=\(window.title) | state=\(state.isEmpty ? "closed" : state) | buttons=\(titles) | default=\(preferred) | enabled=\(enabled) | closable=\(closable) | fits=\(fits ? "yes" : "no") | gap=\(bottomGap)"
        if !nameRow.isHidden {
            line += " | name=\(nameField.isEnabled ? "editable" : "locked")\(nameField.currentEditor() != nil ? ",typing" : "")"
        }
        if let mentions, !mentions.isEmpty {
            let all = [headline, detail, note].map(\.stringValue).joined(separator: "\n")
            line += " | mentions=\(all.contains(mentions) ? "yes" : "no")"
        }
        return line
    }

    /// Whether the window shows all of the body.
    private var fits: Bool {
        body.layoutSubtreeIfNeeded()
        let content = window.contentRect(forFrameRect: window.frame)
        return body.fittingSize.height + 2 * Self.margin <= content.height + 0.5
    }

    /// The space, in points, between the bottom of the buttons as drawn and the bottom of the window's content.
    private var bottomGap: Int {
        guard let button = buttons.last?.button, let box = button.superview else { return -1 }
        let drawn = box.convert(button.alignmentRect(forFrame: button.frame), to: nil)
        return Int((drawn.minY - window.contentLayoutRect.minY).rounded())
    }

    /// Press a button that shows and can be pressed, as a click would. Says whether it did.
    func testPress(_ title: String) -> Bool {
        guard isOpen, let button = buttons.first(where: { $0.button.title == title })?.button,
              button.isEnabled, !button.isHiddenOrHasHiddenAncestor else { return false }
        button.performClick(nil)
        return true
    }

    /// Type `text` into the name box over what's in it, as a person typing or pasting would: through the box's
    /// field editor, so the box's own rules apply. Says whether there was a box to type in.
    func testTypeName(_ text: String) -> Bool {
        guard isOpen, !nameRow.isHidden, nameField.isEnabled, window.makeFirstResponder(nameField),
              let editor = nameField.currentEditor() as? NSTextView else { return false }
        editor.selectAll(nil)
        editor.insertText(text, replacementRange: editor.selectedRange())
        return true
    }

    /// What the name box holds as it stands, untrimmed.
    var testNameText: String { nameField.stringValue }

    /// Close the window as its close button would, saying whether it could be closed.
    func testClose() -> Bool {
        guard isOpen, window.standardWindowButton(.closeButton)?.isEnabled == true else { return false }
        window.performClose(nil)
        return true
    }
    #endif
}
