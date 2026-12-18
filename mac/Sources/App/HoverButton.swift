// Buttons that answer the pointer. On macOS 26, FileKey's buttons show nothing until they're pressed, so a window
// can feel lifeless: there, a button turns a shade darker (lighter in dark mode) while the pointer is over it, and
// pressing it goes a shade further, so a press still shows. macOS 15 keeps its own look.
import AppKit

/// Every button in FileKey's windows. The shade is the button's own bezel in another color, so it has the bezel's
/// shape at every size; the default button keeps its white title, and the others keep theirs in the usual text color.
final class HoverButton: NSButton {
    /// Whether the pointer is over it, as far as the button knows.
    private(set) var pointerOver = false
    /// The look it has now: "plain", "accent" (the default button, shaded) or "gray" (any other, shaded).
    private(set) var look = "plain"
    private var area: NSTrackingArea?
    private weak var watched: NSWindow?
    private var watchingApp = false
    /// Set while the look changes, so the changes it makes don't start another.
    private var changing = false

    override var isEnabled: Bool { didSet { refresh() } }
    override var keyEquivalent: String { didSet { refresh(again: true) } }
    override var title: String { didSet { refresh(again: true) } }

    /// A new tracking area knows nothing of where the pointer was (the button may have moved out from under it, as
    /// when a window grows around it), so the look is checked against where the pointer is now.
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        guard #available(macOS 26, *) else { return }
        if let area { removeTrackingArea(area) }
        let next = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect], owner: self, userInfo: nil)
        addTrackingArea(next)
        area = next
        recheck()
    }

    override func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        pointer(over: true)
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        pointer(over: false)
    }

    /// After a press, which follows the pointer itself: it may have left the button (or come back) meanwhile.
    override func mouseDown(with event: NSEvent) {
        super.mouseDown(with: event)
        recheck()
    }

    /// Windows are often hidden and shown again with the same buttons, and FileKey can lose the front with the
    /// pointer still over one, neither of which says the pointer left: so the look is checked again then.
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard #available(macOS 26, *) else { return }
        let center = NotificationCenter.default
        if let watched { center.removeObserver(self, name: NSWindow.didChangeOcclusionStateNotification, object: watched) }
        watched = window
        if let window {
            center.addObserver(self, selector: #selector(recheck), name: NSWindow.didChangeOcclusionStateNotification, object: window)
        }
        if !watchingApp {
            watchingApp = true
            center.addObserver(self, selector: #selector(recheck), name: NSApplication.didResignActiveNotification, object: nil)
            center.addObserver(self, selector: #selector(recheck), name: NSApplication.didBecomeActiveNotification, object: nil)
        }
        recheck()
    }

    /// Whether the pointer is over it now, worked out from where the pointer is: only in a window on screen, while
    /// FileKey is the app in front.
    @objc private func recheck() {
        guard let window, window.isVisible, window.occlusionState.contains(.visible), NSApp.isActive, !isHiddenOrHasHiddenAncestor else {
            return pointer(over: false)
        }
        pointer(over: bounds.contains(convert(window.mouseLocationOutsideOfEventStream, from: nil)))
    }

    /// The pointer came over the button, or left it. (Tests call this too.)
    func pointer(over: Bool) {
        pointerOver = over
        refresh()
    }

    /// The look for now: shaded while the pointer is over it and it can be pressed. `again` puts the shade back on
    /// after a change to the title or the key that presses it (a new title comes in the plain text color).
    private func refresh(again: Bool = false) {
        guard !changing else { return }
        changing = true
        defer { changing = false }
        guard #available(macOS 26, *), pointerOver, isEnabled else {
            if look != "plain" {
                look = "plain"
                bezelColor = nil
                super.title = title
            }
            return
        }
        let accent = keyEquivalent == "\r"
        let wanted = accent ? "accent" : "gray"
        guard wanted != look || again else { return }
        look = wanted
        if accent {
            bezelColor = Self.accentShade
            super.title = title
        } else {
            // A bezel in a color of its own gets a title color of its own (white in light mode, black in dark), so
            // the title says which: the usual one.
            bezelColor = Self.grayShade
            let paragraph = NSMutableParagraphStyle()
            paragraph.alignment = alignment
            paragraph.lineBreakMode = .byTruncatingTail
            attributedTitle = NSAttributedString(string: title, attributes: [
                .font: font ?? NSFont.systemFont(ofSize: NSFont.systemFontSize(for: controlSize)),
                .foregroundColor: NSColor.labelColor, .paragraphStyle: paragraph])
        }
    }

    /// The default button's shade: the accent color a step darker (lighter in dark mode). Measured on macOS 26 with the
    /// blue accent: (0, 145, 255) plain; (0, 135, 239) with the pointer over it and (0, 124, 220) pressed then, in light
    /// mode; (29, 152, 255) and (60, 162, 255) in dark.
    static let accentShade = NSColor(name: nil) { appearance in
        var shade = NSColor.controlAccentColor
        appearance.performAsCurrentDrawingAppearance {
            let dark = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            if let accent = NSColor.controlAccentColor.usingColorSpace(.sRGB), let mixed = accent.blended(withFraction: dark ? 0.06 : 0.10, of: dark ? .white : .black) {
                shade = mixed
            }
        }
        return shade
    }

    /// The other buttons' shade: their gray a step darker (lighter in dark mode). Measured on macOS 26, their own gray
    /// draws at 239 of 255 in light mode and 62 in dark (pressed, 221 and 85); this one at 229 and 74, and pressed then
    /// at 211 and 95.
    static let grayShade = NSColor(name: nil) { appearance in
        NSColor(white: appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? 0.226 : 0.875, alpha: 1)
    }
}
