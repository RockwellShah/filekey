// For Tests/services.sh: a stand-in for an app with no Dock icon (Spotlight, a menu bar app's window). It shows
// one small window. `open -a` makes it the active app only when it's already running, so the script opens it
// twice the first time.
import AppKit

final class Cover: NSObject, NSApplicationDelegate {
    var window: NSWindow!

    func applicationDidFinishLaunching(_ notification: Notification) {
        window = NSWindow(contentRect: NSRect(x: 160, y: 160, width: 380, height: 110), styleMask: [.titled],
                          backing: .buffered, defer: false)
        window.title = "FileKey test: an app with no Dock icon"
        window.makeKeyAndOrderFront(nil)
        NSApp.activate()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        window.makeKeyAndOrderFront(nil)
        NSApp.activate()
        return false
    }
}

let app = NSApplication.shared
let cover = Cover()
app.delegate = cover
app.setActivationPolicy(.accessory)
app.run()
