import AppKit

MainActor.assumeIsolated {
    let app = NSApplication.shared
    let controller = AppController()
    app.delegate = controller // weak, so the controller is kept alive explicitly for the whole run loop
    app.setActivationPolicy(.accessory) // menu bar only (LSUIElement), no Dock icon
    withExtendedLifetime(controller) { app.run() }
}
