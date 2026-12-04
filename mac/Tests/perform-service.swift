// Invoke a Services menu item on files the way Finder's right-click menu does, for testing the app's
// Services without clicking through Finder. Also posts the test build's control notifications.
//
//   swiftc -O Tests/perform-service.swift -o build-test/perform-service
//   perform-service "Encrypt with FileKey (Test)" ~/x.pdf --expect ~/x.pdf.filekey
//   perform-service "Decrypt with FileKey (Test)" ~/u/x.pdf.filekey --expect-none ~/u/x.pdf --wait 5
//   perform-service "Encrypt with FileKey (Test)" --text "some words" --wait 1   (no files at all, only text)
//   perform-service --post app.filekey.mac.test.stop      (Stop; .quit quits; .check runs Check Passkey Match;
//                                                          .check-updates, .menu, .window and the rest are in
//                                                          AppController; test builds only)
//   perform-service --post-now <name>                     (the same, delivered even to a suspended observer)
//   perform-service --post-with <name> <text>             (delivered now, carrying the text: a button's title,
//                                                          files one per line, or what to type)
//   perform-service --window-screen <bundle id>           (prints which screen shows most of that app's
//                                                          biggest window: its index in NSScreen.screens)
//   perform-service --pointer-screen                      (prints which screen has the pointer, the same way)
//
// Exit status: 0 when the service was performed, every --expect path appeared within --wait seconds
// (default 15) and no --expect-none path existed at any point in that window; 1 otherwise; 2 for a usage
// error. With --expect-none it always watches for the whole window, even once the expected paths appear.
// The app must be registered first (lsregister -f <app> && /System/Library/CoreServices/pbs -update).
import AppKit

func usage() -> Never {
    FileHandle.standardError.write(Data("""
    usage: perform-service <service menu title> <file>... [--expect <path>]... [--expect-none <path>]... [--wait <secs>]
           perform-service <service menu title> --text <text> [--wait <secs>]
           perform-service --post <notification name>      (or --post-now)
           perform-service --post-with <notification name> <text>
           perform-service --window-screen <bundle id>
           perform-service --pointer-screen

    """.utf8))
    exit(2)
}

let a = CommandLine.arguments
if a.count == 3, a[1] == "--post" || a[1] == "--post-now" {
    // --post leaves delivery to each observer's suspension setting, the way an ordinary poster (the
    // system's screen-lock notice, say) does; --post-now forces delivery even to suspended observers.
    DistributedNotificationCenter.default().postNotificationName(Notification.Name(a[2]), object: nil, userInfo: nil, deliverImmediately: a[1] == "--post-now")
    print("posted: \(a[2])")
    exit(0)
}
if a.count == 4, a[1] == "--post-with" {
    DistributedNotificationCenter.default().postNotificationName(Notification.Name(a[2]), object: a[3], userInfo: nil, deliverImmediately: true)
    print("posted: \(a[2])")
    exit(0)
}
if a.count == 3, a[1] == "--window-screen" {
    // Where the window really is, from the window server's list (bounds need no permission, unlike titles),
    // so a test can check that rather than where the app says it put it. The list's coordinates start at the
    // top left of the first screen and go down; NSScreen's start at its bottom left and go up.
    guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: a[2]).first else {
        print("not running")
        exit(1)
    }
    let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
    let screens = NSScreen.screens
    let top = screens.first?.frame.maxY ?? 0
    var biggest: NSRect?
    // FK_DEBUG_WINDOWS (set in the environment) lists the screens and each window looked at, on stderr.
    let debug = ProcessInfo.processInfo.environment["FK_DEBUG_WINDOWS"] != nil
    func note(_ s: String) { if debug { FileHandle.standardError.write(Data("      window-screen: \(s)\n".utf8)) } }
    for (i, s) in screens.enumerated() { note("screen \(i) \(NSStringFromRect(s.frame))") }
    for w in list where (w[kCGWindowOwnerPID as String] as? Int32) == app.processIdentifier && (w[kCGWindowLayer as String] as? Int) == 0 {
        guard let d = w[kCGWindowBounds as String] as? NSDictionary, let b = CGRect(dictionaryRepresentation: d) else { continue }
        let r = NSRect(x: b.minX, y: top - b.maxY, width: b.width, height: b.height)
        note("window \(w[kCGWindowNumber as String] ?? "?") \(NSStringFromRect(r)) alpha=\(w[kCGWindowAlpha as String] ?? "?")")
        if r.width * r.height > (biggest.map { $0.width * $0.height } ?? 0) { biggest = r }
    }
    guard let window = biggest else {
        print("no window")
        exit(1)
    }
    var best: (index: Int, area: CGFloat)?
    for (i, s) in screens.enumerated() {
        let r = s.frame.intersection(window)
        let area = r.isNull ? 0 : r.width * r.height
        if area > (best?.area ?? 0) { best = (i, area) }
    }
    print(best.map { String($0.index) } ?? "none")
    exit(best == nil ? 1 : 0)
}
if a.count == 2, a[1] == "--pointer-screen" {
    // Found the way FileKey finds the screen in use, so a test can say where the window should open.
    let pointer = NSEvent.mouseLocation
    guard let i = NSScreen.screens.firstIndex(where: { NSMouseInRect(pointer, $0.frame, false) }) else {
        print("none")
        exit(1)
    }
    print(i)
    exit(0)
}

var service: String?
var files: [String] = []
var expect: [String] = []
var expectNone: [String] = []
var wait: TimeInterval = 15
var text: String?
var i = 1
while i < a.count {
    let arg = a[i]
    if ["--expect", "--expect-none", "--wait", "--text"].contains(arg) {
        guard i + 1 < a.count else { usage() }
        i += 1
        switch arg {
        case "--expect": expect.append(a[i])
        case "--expect-none": expectNone.append(a[i])
        case "--text": text = a[i]
        default: wait = TimeInterval(a[i]) ?? wait
        }
    } else if service == nil {
        service = arg
    } else {
        files.append(arg)
    }
    i += 1
}
guard let service, files.isEmpty != (text == nil) else { usage() }

let pb = NSPasteboard(name: NSPasteboard.Name("fk-service-test-\(getpid())"))
pb.clearContents()
if let text { pb.setString(text, forType: .string) } else { pb.writeObjects(files.map { NSURL(fileURLWithPath: $0) }) }
guard NSPerformService(service, pb) else {
    print("NSPerformService failed: \(service) (registered? lsregister -f <app> && /System/Library/CoreServices/pbs -update)")
    pb.releaseGlobally()
    exit(1)
}
print("performed: \(service)")

// Keep the pasteboard alive while the provider reads it (releasing it right away makes the provider see
// an empty pasteboard), and wait for the expected results. A forbidden path counts if it shows up at any
// point, even if it's gone again by the end.
let fm = FileManager.default
let deadline = Date().addingTimeInterval(wait)
var appeared = Set<String>()
var seen = Set<String>()
repeat {
    for p in expect where fm.fileExists(atPath: p) { appeared.insert(p) }
    for p in expectNone where fm.fileExists(atPath: p) { seen.insert(p) }
    if expectNone.isEmpty && !expect.isEmpty && appeared.count == Set(expect).count { break }
    Thread.sleep(forTimeInterval: 0.05)
} while Date() < deadline
pb.releaseGlobally()
var ok = true
for p in expect where !appeared.contains(p) {
    print("missing: \(p)")
    ok = false
}
for p in expectNone where seen.contains(p) {
    print("unexpected: \(p)")
    ok = false
}
print(ok ? "ok" : "FAILED")
exit(ok ? 0 : 1)
