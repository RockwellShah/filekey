// The passkey setup window. Someone who has just installed FileKey and locks a file has no passkey for it yet, and
// Apple's passkey sheet on its own would only ask them to sign in with one. So the first lock on a Mac opens this
// window first: Create Passkey, or Use Existing Passkey for someone who already uses FileKey (on filekey.app or
// another device). The passkey sheets come down from it, and once the lock is done it says how it went and offers
// the new passkey's recovery code. A box above the buttons holds the new passkey's name. Create Passkey… in
// FileKey's menu opens it too.
//
// The window shows what it's handed, one screen at a time, and says which button was pressed. AppController
// decides what each screen says and what comes next. The welcome window on FileKey's first launch is another one
// of these, with a screen of its own, laid out as macOS's own welcome windows are.
import AppKit

@MainActor
final class PasskeySetupWindow: NSObject, NSWindowDelegate, NSTextFieldDelegate {
    /// What a button means: what `ask` returns when it's pressed. Closing the window answers `.cancel`. The
    /// welcome window's one button (Continue) is `ok`. Set Up a Backup Key…'s window is one of these too: `backup`
    /// starts it from the setup window's last screen, and `show` is its Show in Finder.
    enum Choice: String { case create, existing, cancel, done, recovery, again, ok, backup, show }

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
        /// The welcome window's look rather than an alert's (see `centeredViews`): the icon on top, the headline
        /// and the detail centered under it, then `rows`, and the buttons wide, in the middle. No note, and no
        /// name box.
        var centered = false
        /// What a centered screen shows under its detail, one thing to know a row.
        var rows: [Row] = []
        /// A security key's PIN box shows, under the text, empty and with the keyboard (the security key window).
        var showsPIN = false
        /// A pop-up to pick one of these shows, under the text (which passkey on a security key).
        var choices: [String] = []
    }

    /// A row of a centered screen: an SF Symbol in the accent color at the left of a bold line and a gray one.
    struct Row {
        let symbol: String
        let title: String
        let text: String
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
    /// Told when a screen shown with show(_:keepingAnswer:) keeps an answer ("kept=ok"), and when an ask takes it
    /// ("used=ok").
    var earlyAnswer: ((String) -> Void)?
    /// Told of a press on a screen nothing asks for or keeps (the security key window's Cancel while the key waits).
    var pressedUnasked: ((Choice) -> Void)?
    /// Whether the window is up: shown, and not closed since.
    private(set) var isOpen = false
    /// The state of the screen it shows ("" while closed).
    private(set) var state = ""
    private var answer: CheckedContinuation<Choice, Never>?
    /// A screen put up with show(_:keepingAnswer:) keeps the first press it gets until something asks for that
    /// screen, which gets it at once. The window closing meanwhile is kept as Cancel, over any press: closed stays
    /// closed.
    private var keepsAnswer = false
    private var early: (state: String, choice: Choice)?
    private var closer: Task<Void, Never>?
    private var buttons: [(button: NSButton, choice: Choice)] = []

    private let icon = NSImageView()
    private let headline = NSTextField(wrappingLabelWithString: "")
    private let detail = NSTextField(wrappingLabelWithString: "")
    private let note = NSTextField(wrappingLabelWithString: "")
    private let nameLabel = NSTextField(labelWithString: "Passkey name:")
    private let nameField = NSTextField(string: "")
    private let nameRow = NSStackView()
    private let pinLabel = NSTextField(labelWithString: "PIN:")
    private let pinField = NSSecureTextField(string: "")
    private let pinRow = NSStackView()
    private let choiceLabel = NSTextField(labelWithString: "Passkey:")
    private let choiceButton = NSPopUpButton(frame: .zero, pullsDown: false)
    private let choiceRow = NSStackView()
    private let buttonRow = NSStackView()
    private let body = NSStackView()
    /// Where the body sits in the window, which it leaves while a centered screen shows.
    private var bodyPins: [NSLayoutConstraint] = []
    /// A centered screen's views, made for it, in the body's place.
    private var centeredContent: NSView?
    /// The text the screen shows, and a centered one's rows and how many of them have their symbol (for the
    /// tests' read-back).
    private var shownText: [String] = []
    private var rowsShown = 0
    private var symbolsShown = 0

    private static let width: CGFloat = 520
    private static let margin: CGFloat = 20
    private static let iconSize: CGFloat = 64
    private static let gap: CGFloat = 16
    private static var inner: CGFloat { width - 2 * margin }
    private static var textWidth: CGFloat { inner - iconSize - gap }

    /// A centered screen: its width, its margins (the one at the top is under the title bar, which shows no title
    /// there), the width its text in gray under the headline wraps at, and the column its rows' symbols are
    /// centered in.
    private static let centeredWidth: CGFloat = 480
    private static let centeredMargins = NSEdgeInsets(top: 2, left: 46, bottom: 30, right: 46)
    private static let centeredDetailWidth: CGFloat = 340
    private static let symbolColumn: CGFloat = 50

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
        // A security key's PIN box, and the pop-up for which passkey on the key: one row each, like the name box.
        for (row, label, field) in [(pinRow, pinLabel, pinField as NSView), (choiceRow, choiceLabel, choiceButton as NSView)] {
            label.font = .systemFont(ofSize: 12)
            label.setContentHuggingPriority(.required, for: .horizontal)
            label.setContentCompressionResistancePriority(.required, for: .horizontal)
            row.orientation = .horizontal
            row.alignment = .firstBaseline
            row.spacing = 8
            row.distribution = .fill
            row.addArrangedSubview(label)
            row.addArrangedSubview(field)
            row.isHidden = true
            text.addArrangedSubview(row)
        }
        pinField.font = .systemFont(ofSize: 13)
        pinField.usesSingleLineMode = true
        pinField.setAccessibilityLabel("Security key PIN")
        choiceButton.setAccessibilityLabel("Passkey on the security key")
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
        for v in [body, top, text, icon, headline, detail, note, nameRow, nameLabel, nameField, pinRow, pinLabel, pinField,
                  choiceRow, choiceLabel, choiceButton, buttonRow] as [NSView] { v.translatesAutoresizingMaskIntoConstraints = false }
        bodyPins = [
            body.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: Self.margin),
            body.topAnchor.constraint(equalTo: root.topAnchor, constant: Self.margin),
            body.bottomAnchor.constraint(lessThanOrEqualTo: root.bottomAnchor, constant: -Self.margin),
        ]
        NSLayoutConstraint.activate(bodyPins + [
            body.widthAnchor.constraint(equalToConstant: Self.inner),
            icon.widthAnchor.constraint(equalToConstant: Self.iconSize),
            icon.heightAnchor.constraint(equalToConstant: Self.iconSize),
            headline.widthAnchor.constraint(equalToConstant: Self.textWidth),
            detail.widthAnchor.constraint(equalToConstant: Self.textWidth),
            note.widthAnchor.constraint(equalToConstant: Self.textWidth),
            nameRow.widthAnchor.constraint(equalToConstant: Self.textWidth),
            pinRow.widthAnchor.constraint(equalToConstant: Self.textWidth),
            choiceRow.widthAnchor.constraint(equalToConstant: Self.textWidth),
            buttonRow.widthAnchor.constraint(equalToConstant: Self.inner),
        ])
        window.center()
    }

    /// Show `screen`, opening the window on the screen in use if it isn't open, and bring it forward. Nothing
    /// waits for a press. With `keepingAnswer`, a screen that something will ask for in a moment: a press before
    /// then isn't lost (nor the window closing), and that ask gets it.
    /// `forward`: bring it forward too (and FileKey with it). A window already open that only changes what it says
    /// (the security key window's next step) stays where it is: the person may be working in another app.
    func show(_ screen: Screen, keepingAnswer: Bool = false, forward: Bool = true) {
        closer?.cancel()
        closer = nil
        keepsAnswer = keepingAnswer
        early = nil
        let fresh = !isOpen || state != screen.state
        let wasOpen = isOpen
        render(screen)
        if !isOpen {
            _ = ScreenInUse.place(window)
            isOpen = true
        }
        if state != screen.state {
            state = screen.state
            shownState?(screen.state)
        }
        if forward || !wasOpen { bringForward() }
        // A new screen starts with nothing typed into: the keyboard goes to the buttons (Return for the preferred
        // one, Escape for Cancel), not to the name box, which AppKit would otherwise pick as the window opens. A PIN
        // screen is the exception: the keyboard goes to its box, every time it shows.
        if screen.showsPIN {
            window.makeFirstResponder(pinField)
        } else if fresh {
            window.makeFirstResponder(nil)
        }
    }

    /// What the PIN box holds.
    var pin: String { pinField.stringValue }

    /// Empties the PIN box (once it's been read, and whenever a PIN screen shows).
    func clearPIN() { pinField.stringValue = "" }

    /// Which of a screen's `choices` is picked.
    var chosen: Int { choiceButton.indexOfSelectedItem }

    /// A new setup's name box: `name` in it, and shown as a hint once it's emptied, since an empty box means that
    /// name.
    func startName(_ name: String) {
        nameField.stringValue = name
        nameField.placeholderString = name
    }

    /// The usual name moved on from `old` to `new` (a save took its number): the hint for an emptied box says the new
    /// one, and so does the box unless the person typed a name of their own.
    func moveName(from old: String, to new: String) {
        if [old, ""].contains(passkeyName) { nameField.stringValue = new }
        nameField.placeholderString = new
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
        // Answered already, while it was up and nothing asked for it yet.
        if let e = early, e.state == screen.state {
            early = nil
            keepsAnswer = false
            earlyAnswer?("used=\(e.choice.rawValue)")
            return e.choice
        }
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
        if answer == nil, keepsAnswer {
            if early == nil {
                early = (state, choice)
                earlyAnswer?("kept=\(choice.rawValue)")
            }
            return
        }
        if answer == nil {
            pressedUnasked?(choice)
            return
        }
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
        if answer == nil, keepsAnswer {
            early = (state, .cancel)
            earlyAnswer?("kept=cancel")
        }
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
        // A centered screen's title bar shows no title (the headline under the icon says it), only the window's
        // own background.
        window.titleVisibility = screen.centered ? .hidden : .visible
        window.titlebarAppearsTransparent = screen.centered
        headline.stringValue = screen.headline
        detail.stringValue = screen.detail
        detail.isHidden = screen.detail.isEmpty
        note.stringValue = screen.note
        note.isHidden = screen.note.isEmpty
        // Typing in the box ends (and counts) before it greys out or goes.
        if screen.waiting || !screen.showsName, nameField.currentEditor() != nil { window.makeFirstResponder(nil) }
        nameRow.isHidden = !screen.showsName
        nameField.isEnabled = !screen.waiting
        // A PIN screen starts with an empty box: a PIN that was wrong isn't left in it.
        if screen.showsPIN { clearPIN() }
        pinRow.isHidden = !screen.showsPIN
        pinField.isEnabled = !screen.waiting
        choiceRow.isHidden = screen.choices.isEmpty
        if !screen.choices.isEmpty {
            if choiceButton.itemTitles != screen.choices {
                // Items made by hand: NSPopUpButton's own addItem(withTitle:) drops one whose title is there already,
                // and two passkeys can have the same name.
                choiceButton.removeAllItems()
                for title in screen.choices { choiceButton.menu?.addItem(NSMenuItem(title: title, action: nil, keyEquivalent: "")) }
            }
            // Every time, on the first (the one used last): never what was picked for another request.
            choiceButton.selectItem(at: 0)
        }
        window.standardWindowButton(.closeButton)?.isEnabled = !screen.waiting

        for v in buttonRow.arrangedSubviews {
            buttonRow.removeArrangedSubview(v)
            v.removeFromSuperview()
        }
        buttons = []
        centeredContent?.removeFromSuperview()
        centeredContent = nil
        shownText = [screen.headline, screen.detail, screen.note]
        rowsShown = 0
        symbolsShown = 0
        guard let root = window.contentView else { return }
        let content: NSSize
        if screen.centered {
            body.removeFromSuperview()
            let views = centeredViews(screen)
            root.addSubview(views)
            NSLayoutConstraint.activate([
                views.leadingAnchor.constraint(equalTo: root.leadingAnchor),
                views.topAnchor.constraint(equalTo: root.topAnchor),
                views.widthAnchor.constraint(equalToConstant: Self.centeredWidth),
            ])
            centeredContent = views
            views.layoutSubtreeIfNeeded()
            content = NSSize(width: Self.centeredWidth, height: views.fittingSize.height)
        } else {
            if body.superview == nil {
                root.addSubview(body)
                NSLayoutConstraint.activate(bodyPins)
            }
            // The buttons: the leading ones at the left, the rest at the right in the order given (the preferred
            // one last, as macOS has it).
            for b in screen.buttons where b.role == .leading { buttonRow.addArrangedSubview(makeButton(b, waiting: screen.waiting)) }
            let spacer = NSView()
            spacer.setContentHuggingPriority(.init(1), for: .horizontal)
            buttonRow.addArrangedSubview(spacer)
            for b in screen.buttons where b.role != .leading { buttonRow.addArrangedSubview(makeButton(b, waiting: screen.waiting)) }
            // As tall as the body plus the margin above and below.
            body.layoutSubtreeIfNeeded()
            content = NSSize(width: Self.width, height: body.fittingSize.height + 2 * Self.margin)
        }

        // Its top edge and its middle where they were.
        var frame = window.frame
        let size = window.frameRect(forContentRect: NSRect(origin: .zero, size: content)).size
        frame.origin.y += frame.height - size.height
        frame.origin.x += (frame.width - size.width) / 2
        frame.size = size
        window.setFrame(frame, display: true)
    }

    /// A button that answers `b.choice`, one of `buttons`. While `waiting`, it shows but can't be pressed.
    private func makeButton(_ b: Button, waiting: Bool) -> NSButton {
        let button = HoverButton(title: b.title, target: self, action: #selector(pressed(_:)))
        switch b.role {
        case .preferred: button.keyEquivalent = "\r"
        case .cancel: button.keyEquivalent = "\u{1b}"
        case .plain, .leading: break
        }
        button.isEnabled = !waiting
        buttons.append((button, b.choice))
        return button
    }

    /// A centered screen's views, made for it, as macOS's own welcome windows have them: the app's icon on top, the
    /// headline large and the detail (if any) in gray under it, both centered, then the rows (each a symbol in the
    /// accent color, centered in a column of its own, at the left of a bold line and a gray one), and the buttons,
    /// wide, in the middle under it all.
    private func centeredViews(_ screen: Screen) -> NSView {
        let m = Self.centeredMargins
        let inner = Self.centeredWidth - m.left - m.right
        let icon = NSImageView(image: NSApp.applicationIconImage)
        icon.imageScaling = .scaleProportionallyUpOrDown
        let headline = NSTextField(labelWithString: screen.headline)
        headline.font = .boldSystemFont(ofSize: 26)
        let detail = Self.wrapping(screen.detail, font: .systemFont(ofSize: 13), width: Self.centeredDetailWidth)
        detail.textColor = .secondaryLabelColor
        detail.alignment = .center
        detail.isHidden = screen.detail.isEmpty

        let rows = NSStackView()
        rows.orientation = .vertical
        rows.alignment = .leading
        rows.spacing = 20
        rows.isHidden = screen.rows.isEmpty
        for row in screen.rows {
            let symbol = NSImageView()
            symbol.image = NSImage(systemSymbolName: row.symbol, accessibilityDescription: nil)
            symbol.symbolConfiguration = .init(pointSize: 30, weight: .regular)
            symbol.contentTintColor = .controlAccentColor
            // Only a picture of what the lines beside it say.
            symbol.setAccessibilityElement(false)
            let title = NSTextField(labelWithString: row.title)
            title.font = .systemFont(ofSize: 13, weight: .semibold)
            let text = Self.wrapping(row.text, font: .systemFont(ofSize: 13), width: inner - Self.symbolColumn - 14)
            text.textColor = .secondaryLabelColor
            let lines = NSStackView(views: [title, text])
            lines.orientation = .vertical
            lines.alignment = .leading
            lines.spacing = 2
            let line = NSStackView(views: [symbol, lines])
            line.orientation = .horizontal
            line.alignment = .centerY
            line.spacing = 14
            symbol.translatesAutoresizingMaskIntoConstraints = false
            symbol.widthAnchor.constraint(equalToConstant: Self.symbolColumn).isActive = true
            rows.addArrangedSubview(line)
            shownText += [row.title, row.text]
            rowsShown += 1
            if symbol.image != nil { symbolsShown += 1 }
        }

        // One wide button, or a few side by side, as wide as they fit.
        let wideButtons = NSStackView()
        wideButtons.orientation = .horizontal
        wideButtons.spacing = 12
        let count = CGFloat(max(screen.buttons.count, 1))
        let wide = min(250, (inner - wideButtons.spacing * (count - 1)) / count)
        for b in screen.buttons {
            let button = makeButton(b, waiting: screen.waiting)
            button.controlSize = .large
            button.translatesAutoresizingMaskIntoConstraints = false
            button.widthAnchor.constraint(greaterThanOrEqualToConstant: wide).isActive = true
            wideButtons.addArrangedSubview(button)
        }

        let views = NSStackView(views: [icon, headline, detail, rows, wideButtons])
        views.orientation = .vertical
        views.alignment = .centerX
        views.spacing = 0
        views.edgeInsets = m
        views.setCustomSpacing(10, after: icon)
        // A hidden detail drops out of the stack, spacing and all: the rows then sit as far under the headline as
        // they would under the detail.
        views.setCustomSpacing(screen.detail.isEmpty ? 34 : 8, after: headline)
        views.setCustomSpacing(34, after: detail)
        views.setCustomSpacing(32, after: rows)
        for v in [views, icon, rows] as [NSView] { v.translatesAutoresizingMaskIntoConstraints = false }
        NSLayoutConstraint.activate([
            icon.widthAnchor.constraint(equalToConstant: 72),
            icon.heightAnchor.constraint(equalToConstant: 72),
            rows.widthAnchor.constraint(equalToConstant: inner),
        ])
        return views
    }

    /// A label of `text` that wraps at `width`.
    private static func wrapping(_ text: String, font: NSFont, width: CGFloat) -> NSTextField {
        let label = NSTextField(wrappingLabelWithString: text)
        label.font = font
        label.preferredMaxLayoutWidth = width
        return label
    }

    #if FILEKEY_TEST_HOOKS
    /// Test builds only: what the window shows, read back from its views, without its text (which names files),
    /// such as `visible=yes | title=Set Up FileKey | state=choose | buttons=Use Existing Passkey,Cancel,Create
    /// Passkey | default=Create Passkey | enabled=yes | closable=yes | fits=yes | gap=20 | name=editable`. The name
    /// box shows as `name=editable` or `name=locked` (with `,typing` while it has the keyboard), and not at all
    /// when it's hidden. A centered screen adds its rows and how many have their symbol (`rows=3 | symbols=3`).
    /// With `mentions`, also whether its text (its rows' too) has that in it.
    func shown(mentions: String?) -> String {
        let titles = buttons.map(\.button.title).joined(separator: ",")
        // The window's own default button (Return), which it keeps while a sheet is up. The button's
        // keyEquivalent reads as empty whenever the window doesn't have the keyboard, as while a sheet does.
        let preferred = buttons.first(where: { window.defaultButtonCell != nil && $0.button.cell === window.defaultButtonCell })?.button.title ?? "none"
        let enabled = buttons.allSatisfy(\.button.isEnabled) ? "yes" : buttons.contains(where: \.button.isEnabled) ? "some" : "no"
        let closable = window.standardWindowButton(.closeButton)?.isEnabled == true ? "yes" : "no"
        var line = "visible=\(window.isVisible ? "yes" : "no") | title=\(window.title) | state=\(state.isEmpty ? "closed" : state) | buttons=\(titles) | default=\(preferred) | enabled=\(enabled) | closable=\(closable) | fits=\(fits ? "yes" : "no") | gap=\(bottomGap)"
        if centeredContent != nil { line += " | rows=\(rowsShown) | symbols=\(symbolsShown)" }
        if centeredContent == nil, !nameRow.isHidden {
            line += " | name=\(nameField.isEnabled ? "editable" : "locked")\(nameField.currentEditor() != nil ? ",typing" : "")"
        }
        if let mentions, !mentions.isEmpty {
            line += " | mentions=\(shownText.joined(separator: "\n").contains(mentions) ? "yes" : "no")"
        }
        return line
    }

    /// Whether the window shows all of what it has: the body, or a centered screen's views.
    private var fits: Bool {
        let content = window.contentRect(forFrameRect: window.frame)
        if let centeredContent {
            centeredContent.layoutSubtreeIfNeeded()
            return centeredContent.fittingSize.height <= content.height + 0.5
        }
        body.layoutSubtreeIfNeeded()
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
