// The window a passkey sheet comes down from while no other FileKey window is up. Apple's passkey sheet has to
// come down from one of the app's windows, and FileKey lives in the menu bar, with none on screen as a rule. This
// one shows nothing (it's clear and fully transparent, with no frame or shadow, and clicks go through it), so all
// that appears is the sheet, on the screen in use. It goes once its sheet has.
import AppKit

@MainActor
final class SheetAnchor {
    /// A window with no title bar can't take the keyboard unless it says so, and the sheet's window has to.
    private final class ClearWindow: NSWindow {
        override var canBecomeKey: Bool { true }
        override var canBecomeMain: Bool { true }
    }

    let window: NSWindow
    /// Told which screen the window went to (its index in NSScreen.screens, and how many there are), each time
    /// it's brought forward.
    var placed: ((_ screen: Int, _ of: Int) -> Void)?
    /// Told once the window has gone, its sheet with it.
    var away: (() -> Void)?
    /// Told if the sheet is still on the window three seconds after its request ended. The window stays all the
    /// same: put away, it would take the sheet out of sight with it.
    var lingers: (() -> Void)?
    /// A sheet hangs from the window, or is about to.
    private(set) var holding = false
    private var closer: Task<Void, Never>?

    /// About as wide as a passkey sheet, which is centered across it whatever its width.
    private static let size = NSSize(width: 480, height: 340)

    init() {
        let w = ClearWindow(contentRect: NSRect(origin: .zero, size: Self.size), styleMask: .borderless, backing: .buffered, defer: true)
        w.isReleasedWhenClosed = false
        w.isOpaque = false
        w.backgroundColor = .clear
        w.hasShadow = false
        // macOS 26 lays a gray panel over the whole of a window while a sheet hangs from it (the sheet's own window
        // isn't touched). On a clear window that panel was all there was to see: a gray box behind the sheet. Fully
        // transparent, the window shows nothing of it, and the sheet still comes down where it did. (Shrinking the
        // window instead left a gray dot, and AppKit moved it to make room for the sheet.)
        w.alphaValue = 0
        // No animation coming or going: there's nothing to see, and a closing one still running when the next
        // request brings the window back (requests back to back) keeps it where it was, faded out, and the next
        // sheet comes down there, maybe on the screen it left.
        w.animationBehavior = .none
        w.ignoresMouseEvents = true
        w.title = "FileKey"
        // Shown while the person is on another Space, it comes to theirs instead of taking them to it; and it's
        // left out of Command-`, which would otherwise step to a window that shows nothing.
        w.collectionBehavior.formUnion([.moveToActiveSpace, .ignoresCycle])
        window = w
    }

    /// Holding a sheet, or still on screen while its sheet goes.
    var isUp: Bool { holding || window.isVisible }

    /// Bring the window forward, with FileKey, for a sheet to come down from (or for the open one, brought back):
    /// on the screen in use, centered across it, its top a quarter of the way down.
    func present() {
        holding = true
        closer?.cancel()
        closer = nil
        let screens = NSScreen.screens
        if let i = ScreenInUse.index(screens) {
            let area = screens[i].visibleFrame
            let origin = NSPoint(x: (area.midX - Self.size.width / 2).rounded(),
                                 y: (area.maxY - area.height / 4 - Self.size.height).rounded())
            window.setFrame(NSRect(origin: origin, size: Self.size), display: false)
            placed?(i, screens.count)
        }
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
        window.orderFrontRegardless()
    }

    /// Its sheet is done (answered, cancelled, stopped or out of time): the window goes once the sheet has, which
    /// can take a moment while the sheet slides away, and never while a sheet is still on it. Not if another sheet
    /// has come for it meanwhile.
    func release() {
        holding = false
        closer?.cancel()
        closer = Task { [weak self] in
            var looks = 0
            while let anchor = self, !Task.isCancelled, !anchor.holding {
                if anchor.window.attachedSheet == nil {
                    anchor.closer = nil
                    anchor.window.orderOut(nil)
                    anchor.away?()
                    return
                }
                looks += 1
                if looks == 30 { anchor.lingers?() }
                // Every tenth of a second while the sheet slides away; every half second after that.
                try? await Task.sleep(nanoseconds: looks < 30 ? 100_000_000 : 500_000_000)
            }
        }
    }
}
