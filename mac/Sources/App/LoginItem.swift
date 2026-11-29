// Open at Login: FileKey as one of the Mac's login items (System Settings, General, Login Items), so its menu bar
// icon is back after a restart. Through ServiceManagement's SMAppService, which needs no helper app and no
// entitlement. A test build has a stand-in instead, kept in its own preferences (FKTestLoginItem), so a test run
// never adds anything to the Mac's real Login Items: the real calls aren't even compiled into it.
import Foundation
#if !FILEKEY_TEST_HOOKS
import ServiceManagement
#endif

/// Whether FileKey opens at login, as macOS reports it. The raw values go in the public log events.
enum LoginItemState: String {
    case on, off
    /// Turned on, but waiting for the person to allow it in System Settings.
    case needsApproval = "needs-approval"
    /// macOS reports no entry for FileKey and can't say more. Turning it on may still work.
    case unavailable
}

enum LoginItem {
    /// What a launch does about Open at Login: turn it on, or leave it alone, for a reason the log gives.
    enum Default: Equatable { case turnOn, leave(String) }

    /// On by default, once. Not again after it's been turned on or the person has chosen (`alreadySet`), and not
    /// from a place FileKey won't be at the next login: a disk image (a read-only volume), or the temporary spot macOS
    /// runs a downloaded app from until it's moved (App Translocation). Those wait for a launch from a lasting place.
    static func launchDefault(alreadySet: Bool, bundlePath: String, readOnlyVolume: Bool) -> Default {
        if alreadySet { return .leave("set") }
        if bundlePath.contains("/AppTranslocation/") { return .leave("translocated") }
        if readOnlyVolume { return .leave("read-only") }
        return .turnOn
    }

    /// What picking Open at Login in the menu does, from the state it's in. One waiting for approval is turned on
    /// already: only the person can allow it, in System Settings.
    enum Pick: Equatable { case turnOff, turnOn, openSettings }

    static func pick(from state: LoginItemState) -> Pick {
        switch state {
        case .on: return .turnOff
        case .off, .unavailable: return .turnOn
        case .needsApproval: return .openSettings
        }
    }

    /// What follows a pick: nothing more, Login Items in System Settings, or saying the change didn't happen.
    enum Outcome: Equatable { case done, openSettings, couldNotTurnOn, couldNotTurnOff }

    /// Judged by the state after the pick more than by macOS's answer: macOS can answer with an error and still
    /// leave Open at Login on, or waiting for the person's approval (as it does once they've turned FileKey off in
    /// Login Items), which only they can give, in System Settings. An answer with no error is taken at its word.
    static func outcome(of pick: Pick, failure: String?, after: LoginItemState) -> Outcome {
        switch pick {
        case .openSettings: return .openSettings
        case .turnOn:
            if after == .needsApproval { return .openSettings }
            return failure != nil && after != .on ? .couldNotTurnOn : .done
        case .turnOff:
            return failure != nil && after == .on ? .couldNotTurnOff : .done
        }
    }

    /// Whether a launch's turning it on is settled, so later launches leave it alone: it worked, or whatever macOS
    /// answered, it's on or waiting for the person's approval. Anything else is tried again at the next launch.
    static func settled(failure: String?, after: LoginItemState) -> Bool {
        failure == nil || after == .on || after == .needsApproval
    }

    #if FILEKEY_TEST_HOOKS
    // The test build's stand-in: the state is FKTestLoginItem (on, off or needs-approval; off when unset), and
    // FKTestLoginItemAnswer plays macOS's other answers: "fail" turns every change down, "needs-approval" makes
    // turning it on wait for approval, and "denied" turns that down with an error but leaves it waiting for
    // approval, as macOS does once the person has turned FileKey off in Login Items.
    static var state: LoginItemState {
        LoginItemState(rawValue: UserDefaults.standard.string(forKey: "FKTestLoginItem") ?? "") ?? .off
    }

    /// Turns it on: nil if that worked (it may still wait for approval), else a tag for the log.
    static func turnOn() -> String? {
        switch answer {
        case "fail":
            return "test#1"
        case "denied":
            set(.needsApproval)
            return "test#2"
        case "needs-approval":
            set(.needsApproval)
        default:
            set(.on)
        }
        return nil
    }

    /// Turns it off: nil if that worked, else a tag for the log.
    static func turnOff() -> String? {
        if answer == "fail" { return "test#1" }
        set(.off)
        return nil
    }

    /// Login Items in System Settings, where the person can allow FileKey. The test build opens nothing.
    static func openSettings() {}

    private static var answer: String? { UserDefaults.standard.string(forKey: "FKTestLoginItemAnswer") }

    private static func set(_ state: LoginItemState) { UserDefaults.standard.set(state.rawValue, forKey: "FKTestLoginItem") }
    #else
    static var state: LoginItemState {
        switch SMAppService.mainApp.status {
        case .enabled: return .on
        case .notRegistered: return .off
        case .requiresApproval: return .needsApproval
        case .notFound: return .unavailable
        @unknown default: return .unavailable
        }
    }

    /// Turns it on: nil if that worked (it may still wait for approval), else a tag for the log.
    static func turnOn() -> String? {
        do { try SMAppService.mainApp.register() } catch { return tag(error) }
        return nil
    }

    /// Turns it off: nil if that worked, else a tag for the log.
    static func turnOff() -> String? {
        do { try SMAppService.mainApp.unregister() } catch { return tag(error) }
        return nil
    }

    /// Login Items in System Settings, where the person can allow FileKey.
    static func openSettings() { SMAppService.openSystemSettingsLoginItems() }

    private static func tag(_ error: Error) -> String {
        let ns = error as NSError
        return "\(ns.domain)#\(ns.code)"
    }
    #endif
}
