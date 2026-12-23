// FileKey's own window for a USB security key, since Apple's passkey sheet can't use one (see Sources/SecurityKey):
// what the key needs from the person (a touch, a fingerprint), its PIN, and which of its FileKey passkeys to use.
// It's the security key session's prompter. While the session only watches the key (Apple's sheet is up too), it
// shows nothing; once the key is used, it tells AppController (`touched`), which closes Apple's sheet, and shows
// whatever the key needs next. Nothing shows at all for a step that needs nothing from the person.
import AppKit

@MainActor
final class SecurityKeyPrompt: SecurityKeyPrompter {
    let window = PasskeySetupWindow()
    /// The key was used while Apple's sheet was up: AppController closes the sheet.
    var touched: (() -> Void)?
    /// The person pressed Cancel while the key waits (a touch, a fingerprint, a key to be plugged in), or closed the
    /// window: AppController ends the ceremony. Cancel on the PIN box or the picker ends it by itself.
    var cancelled: (() -> Void)?
    /// For the log: each screen shown, and how the window closed.
    var event: ((String) -> Void)?
    /// The window's title: what the key is for ("Encrypt “Report.pdf”").
    var title = "Security Key"

    private var asking = false
    private var picking = false

    init() {
        window.shownState = { [weak self] state in self?.event?("security-key-window state=\(state)") }
        window.closed = { [weak self] how in
            self?.event?("security-key-window closed=\(how)")
            if how == "close" { self?.cancelled?() }
        }
        window.pressedUnasked = { [weak self] choice in
            if choice == .cancel { self?.cancelled?() }
        }
    }

    var isOpen: Bool { window.isOpen }

    func close(by reason: String) {
        lastStep = nil
        window.clearPIN()
        window.close(by: reason)
    }

    /// The step on screen: the key's notices repeat, and one that's showing already changes nothing.
    private var lastStep: SecurityKeyStep?

    /// A step's screen: the window comes forward only as it first opens. After that it just changes what it says, so
    /// a key waiting for a touch never pulls FileKey over the app the person went to.
    private func present(_ s: PasskeySetupWindow.Screen) { window.show(s, forward: false) }

    // MARK: SecurityKeyPrompter

    func securityKeyTouched() { touched?() }

    func securityKey(showing step: SecurityKeyStep) {
        // The PIN box and the picker stay until they're answered: the key's notices don't cover them.
        guard !asking, !picking else { return }
        guard !(window.isOpen && step == lastStep) else { return }
        if step != .working || window.isOpen { lastStep = step }
        switch step {
        case .working:
            // Nothing for the person to do: no window for it, but one that's up says to wait.
            guard window.isOpen else { return }
            present(screen("working", "One moment…", ""))
        case .plugIn:
            present(screen("plug-in", "Plug in your security key", ""))
        case .several:
            present(screen("several", "Plug in just one security key", "FileKey uses one security key at a time."))
        case .touch:
            present(screen("touch", "Touch your security key", ""))
        case .fingerprint(let misses, let left):
            if misses == 0 {
                present(screen("fingerprint", "Touch your security key's fingerprint sensor", ""))
            } else {
                let tries = left.map { $0 == 1 ? " 1 try left." : " \($0) tries left." } ?? ""
                present(screen("fingerprint-again", "Fingerprint not recognized", "Try again on your security key's sensor.\(tries)"))
            }
        }
    }

    func securityKeyPIN(_ ask: SecurityKeyPINAsk, minimum: Int) async -> String? {
        asking = true
        defer { asking = false }
        var s: PasskeySetupWindow.Screen
        switch ask {
        case .enter(let left):
            s = screen("pin", "Enter your security key's PIN", Self.triesLeft(left))
        case .wrong(let left):
            s = screen("pin-wrong", "Wrong PIN", "Try again." + (Self.triesLeft(left).isEmpty ? "" : " " + Self.triesLeft(left)))
        case .tooShort(let minimum, let left):
            s = screen("pin-short", "That PIN is too short", "Your security key's PIN has at least \(minimum) characters."
                + (Self.triesLeft(left).isEmpty ? "" : " " + Self.triesLeft(left)))
        }
        s.showsPIN = true
        s.buttons = [.init(title: "Cancel", choice: .cancel, role: .cancel), .init(title: "Continue", choice: .ok, role: .preferred)]
        let choice = await window.ask(s)
        lastStep = nil
        defer { window.clearPIN() }
        guard choice == .ok else { return nil }
        return window.pin
    }

    func securityKeyPick(_ names: [String]) async -> Int? {
        picking = true
        defer { picking = false }
        var s = screen("pick", "Choose a passkey", "Your security key has more than one FileKey passkey.")
        s.choices = names
        s.buttons = [.init(title: "Cancel", choice: .cancel, role: .cancel), .init(title: "Continue", choice: .ok, role: .preferred)]
        let choice = await window.ask(s)
        lastStep = nil
        guard choice == .ok else { return nil }
        return window.chosen
    }

    // MARK: Screens

    /// Tries left before the key locks its PIN, said only once they're few.
    private static func triesLeft(_ left: Int?) -> String {
        guard let left, left <= 3 else { return "" }
        return left == 1 ? "1 try left before the key locks." : "\(left) tries left before the key locks."
    }

    private func screen(_ state: String, _ headline: String, _ detail: String) -> PasskeySetupWindow.Screen {
        .init(state: state, title: title, headline: headline, detail: detail,
              buttons: [.init(title: "Cancel", choice: .cancel, role: .cancel)])
    }
}

/// "Or touch your security key.", just under Apple's passkey sheet while FileKey watches a security key alongside
/// it: Apple's sheet says nothing of security keys, and FileKey can't change its text. A small window of FileKey's
/// own, a child of the window the sheet hangs from (so it goes behind other apps with it), placed under the sheet (or
/// over it, when there's no room under), kept there as the sheet moves or grows, and gone with it. Clicks go through
/// it, and it never takes the keyboard.
@MainActor
final class SecurityKeyHint {
    static let text = "Or touch your security key."

    private let panel: NSPanel
    private var follower: Task<Void, Never>?
    private weak var parent: NSWindow?
    /// For the log: shown, and gone.
    var event: ((String) -> Void)?
    private(set) var isShown = false

    init() {
        panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 240, height: 32), styleMask: [.borderless, .nonactivatingPanel],
                        backing: .buffered, defer: true)
        panel.isReleasedWhenClosed = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.ignoresMouseEvents = true
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        let effect = NSVisualEffectView()
        effect.material = .popover
        effect.state = .active
        effect.blendingMode = .behindWindow
        let icon = NSImageView()
        icon.image = NSImage(systemSymbolName: "key.fill", accessibilityDescription: nil)
        icon.symbolConfiguration = .init(pointSize: 13, weight: .regular)
        icon.contentTintColor = .secondaryLabelColor
        icon.setAccessibilityElement(false)
        let label = NSTextField(labelWithString: Self.text)
        label.font = .systemFont(ofSize: 13)
        let row = NSStackView(views: [icon, label])
        row.orientation = .horizontal
        row.spacing = 6
        row.edgeInsets = NSEdgeInsets(top: 8, left: 14, bottom: 8, right: 14)
        row.translatesAutoresizingMaskIntoConstraints = false
        effect.addSubview(row)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: effect.leadingAnchor),
            row.trailingAnchor.constraint(equalTo: effect.trailingAnchor),
            row.topAnchor.constraint(equalTo: effect.topAnchor),
            row.bottomAnchor.constraint(equalTo: effect.bottomAnchor),
        ])
        panel.contentView = effect
        let size = row.fittingSize
        panel.setContentSize(size)
        // Rounded like a popover, on its own background.
        effect.maskImage = NSImage(size: size, flipped: false) { rect in
            NSBezierPath(roundedRect: rect, xRadius: 10, yRadius: 10).fill()
            return true
        }
        effect.maskImage?.capInsets = NSEdgeInsets(top: 10, left: 10, bottom: 10, right: 10)
    }

    /// Shows under the sheet that hangs from `window` once it comes down, and follows it, until `hide`.
    func follow(_ window: NSWindow?) {
        hide()
        guard let window else { return }
        parent = window
        follower = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                self.place(under: window)
                try? await Task.sleep(nanoseconds: 80_000_000)
            }
        }
    }

    func hide() {
        follower?.cancel()
        follower = nil
        if isShown {
            parent?.removeChildWindow(panel)
            panel.orderOut(nil)
            isShown = false
            event?("security-key-hint gone")
        }
        parent = nil
    }

    /// Where the sheet hanging from `window` is on screen, and how it was found. AppKit's attached sheet is only a
    /// placeholder for Apple's passkey sheet (1 by 0 points, seen on macOS 26.7): the sheet itself is drawn in another
    /// window of FileKey's own process that AppKit doesn't list as the sheet. The window server lists it: one of
    /// FileKey's, on screen, centered on the window it hangs from, its top just under that window's title bar. A
    /// plain sheet of FileKey's own (the test builds' stand-in) is the attached sheet itself.
    private func sheetFrame(of window: NSWindow) -> (frame: NSRect, found: String)? {
        guard let placeholder = window.attachedSheet, placeholder.isVisible else { return nil }
        if placeholder.frame.width > 40, placeholder.frame.height > 40 { return (placeholder.frame, "attached") }
        let parent = window.frame
        let skip: Set<Int> = [window.windowNumber, panel.windowNumber, placeholder.windowNumber]
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]],
              let primary = NSScreen.screens.first?.frame
        else { return nil }
        let me = Int(getpid())
        for w in list {
            guard (w[kCGWindowOwnerPID as String] as? Int) == me,
                  let number = w[kCGWindowNumber as String] as? Int, !skip.contains(number),
                  let b = w[kCGWindowBounds as String] as? [String: CGFloat],
                  let x = b["X"], let y = b["Y"], let width = b["Width"], let height = b["Height"],
                  width >= 200, height >= 100
            else { continue }
            // The window server measures from the top of the main screen; AppKit from its bottom.
            let frame = NSRect(x: x, y: primary.maxY - y - height, width: width, height: height)
            let centered = abs(frame.midX - parent.midX) <= 4
            let hangs = frame.maxY <= parent.maxY + 1 && frame.maxY >= parent.maxY - 80
            if centered, hangs { return (frame, "window-server") }
        }
        return nil
    }

    /// Where the sheet is now: the hint just under it, centered, or just over it when the screen has no room under.
    private func place(under window: NSWindow) {
        guard let (s, found) = sheetFrame(of: window) else {
            if isShown {
                window.removeChildWindow(panel)
                panel.orderOut(nil)
                isShown = false
                event?("security-key-hint gone")
            }
            return
        }
        let size = panel.frame.size
        let gap: CGFloat = 10
        var origin = NSPoint(x: (s.midX - size.width / 2).rounded(), y: (s.minY - gap - size.height).rounded())
        let screen = NSScreen.screens.first { $0.frame.intersects(s) } ?? window.screen
        if let visible = screen?.visibleFrame, origin.y < visible.minY {
            origin.y = (s.maxY + gap).rounded()
        }
        if panel.frame.origin != origin { panel.setFrameOrigin(origin) }
        if !isShown {
            window.addChildWindow(panel, ordered: .above)
            panel.orderFront(nil)
            isShown = true
            event?("security-key-hint shown found=\(found) size=\(Int(s.width))x\(Int(s.height)) \(origin.y > s.maxY ? "above" : "below")")
        }
    }

    #if FILEKEY_TEST_HOOKS
    /// Tests/services.sh: where the hint is, next to the sheet it follows ("below", "above", or "none").
    func testWhere() -> String {
        guard isShown, let parent, let s = sheetFrame(of: parent)?.frame else { return "none" }
        let h = panel.frame
        if h.maxY <= s.minY, abs(h.midX - s.midX) < 2 { return "below" }
        if h.minY >= s.maxY, abs(h.midX - s.midX) < 2 { return "above" }
        return "elsewhere"
    }

    func testSnapshot(to url: URL) -> Bool { isShown && panel.saveSnapshot(to: url) }
    #endif
}
