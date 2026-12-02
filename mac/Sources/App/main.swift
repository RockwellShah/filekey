import AppKit

MainActor.assumeIsolated {
    let app = NSApplication.shared
    let controller = AppController()
    app.delegate = controller // weak, so the controller is kept alive explicitly for the whole run loop
    app.setActivationPolicy(.accessory) // menu bar only (LSUIElement), no Dock icon
    #if FILEKEY_TEST_HOOKS
    // Test builds only: FKTestAppearance ("dark" or "light") shows FileKey's windows that way whatever the Mac is
    // set to, so a window can be looked at in both.
    if let mode = UserDefaults.standard.string(forKey: "FKTestAppearance") {
        app.appearance = NSAppearance(named: mode == "dark" ? .darkAqua : .aqua)
    }
    #endif
    withExtendedLifetime(controller) { app.run() }
}
