// Menu bar agent: status item, Finder Services, double-click to unlock, the progress window, the Logs window,
// Recovery (showing the code, and unlocking with one), Check for Updates, Contact Us, Open at Login, and the
// passkey match check (Option-click the menu bar icon). Nothing stays unlocked: every lock and unlock asks for the
// passkey (or, for Decrypt with Recovery Code…, the code), does its work, and lets go of the key when the work ends.
import AppKit
#if FILEKEY_TEST_HOOKS
import AuthenticationServices // the test build's stand-in plays Apple's sheet failing
#endif
import CryptoKit
import os
import UniformTypeIdentifiers

/// What a request does to its files. The raw value names it in events and logs for tests; the windows call it
/// `verb` (FileKey's files are encrypted and decrypted).
enum Mode: String {
    case lock, unlock

    var verb: String { self == .lock ? "encrypt" : "decrypt" }
}

/// Where a request came from. Finder Services and open-document events can be sent by any program
/// running as this user, not only by Finder, which is one reason every request asks for the passkey.
enum Origin: String {
    case menu, finder, openEvent = "open"

    var label: String {
        switch self {
        case .menu: return "Menu"
        case .finder: return "Finder"
        case .openEvent: return "Opened"
        }
    }

    /// How the request was made, for the line that says what the passkey prompt is for ("started …"). It names
    /// the way in, not the program: any program running as this user can use the Services or open a file.
    var route: String {
        switch self {
        case .menu: return "from the FileKey menu"
        case .finder: return "through the right-click menu"
        case .openEvent: return "by opening the file"
        }
    }
}

/// Where a request's key comes from: the passkey, as a rule, a recovery code typed in for Decrypt with Recovery
/// Code…, or for Decrypt with Backup Key…, the code in a recovery file that the backup key opens.
enum KeySource { case passkey, recoveryCode, backupKey }

/// One request's batch of files. A stop (or quitting) cancels it at the next chunk.
@MainActor
final class Job {
    /// In order; a job that reaches `working` passed every check and got its own key (from the passkey, or from
    /// a recovery code).
    enum State { case checking, waitingForKey, working }
    let mode: Mode
    let keySource: KeySource
    let cancel = CancelFlag()
    /// Held while a file is being written off the main thread. Quitting waits on it, so the stopped work
    /// has removed its temp files before the app exits.
    let writing = DispatchGroup()
    var state = State.checking
    /// How far the work has got, for the progress window.
    let progress = WorkProgress()
    /// When the work started, which orders the progress window's rows.
    var workingSince: Date?
    /// Whether the progress window has shown this request's row.
    var progressShown = false
    /// The screen locked while it was underway: from then on nothing FileKey shows of it names a file, its row
    /// included, as nothing FileKey shows does after a screen lock.
    var nameless = false
    /// Whether this request's work has had its turn to bring the progress window up (once it had gone on for a
    /// second): it gets one, so a window the person closed stays closed.
    var progressWindowAsked = false
    /// Waiting for its recovery code, in a window of its own: nothing of it shows in the progress window yet.
    var waitingForCode: Bool { keySource == .recoveryCode && state == .waitingForKey }
    /// This request was the first lock on this Mac, so its key step went through the setup window.
    var setUp = false
    /// The passkey the setup window created for this request (its credential ID), whose key locks it.
    var createdPasskey: Data?
    /// Its setup's number, to tell whether the setup window is still its own (see `setupOwner`).
    var setupSession = 0
    /// Its place in line for the passkey sheet, taken as it arrived (`takePlace`). A request with a recovery code
    /// has none: it has no sheet.
    var place: Int?
    /// Decrypt Files with This Code…: the code a recovery file held, already known, so no window asks for it, and
    /// the recovery code window's showing it was for (`recoverySession`), which must still be open for the files'
    /// check to count.
    var preset: Identity?
    var presetSession = 0
    /// Decrypt with Backup Key…: the recovery file chosen, whose code the backup key's answer opens.
    var recoveryFile: URL?
    /// Where the key it got came from, when that isn't `keySource`: Decrypt with Backup Key… with a passkey that
    /// opened the files itself.
    var keyUsed: KeySource?
    /// The first file this request locked, for the setup window's Set Up a Backup Key… after a first lock (the main
    /// passkey must open it).
    var firstLocked: URL?

    init(mode: Mode, keySource: KeySource) {
        self.mode = mode
        self.keySource = keySource
    }

    private var activity: NSObjectProtocol?

    /// Tell macOS that the person's work is under way, until `letSleep`: a Mac left alone then doesn't go to sleep in
    /// the middle of it (which would stop the work, with nothing saved), and FileKey isn't slowed down while its windows
    /// are out of sight (App Nap). The screen can still go dark and lock. Anyone on this Mac can read the reason
    /// (`pmset -g assertions`), so it names no file.
    func keepAwake() {
        guard activity == nil else { return }
        activity = ProcessInfo.processInfo.beginActivity(options: .userInitiated, reason: mode == .lock ? "Encrypting files" : "Decrypting files")
    }

    /// The work is over, or it has been stopped: stopped work can hang on for as long as a disk that went away does
    /// (a server that no longer answers), and that's no reason to keep the Mac awake.
    func letSleep() {
        if let activity { ProcessInfo.processInfo.endActivity(activity) }
        activity = nil
    }
}

/// A line the progress window reports. `keep` marks the lines that name no file (what sleep or a screen lock stopped,
/// say), which a screen lock doesn't clear.
struct ReportLine {
    let text: String
    var keep = false
    /// The same without the file's name, for when a screen lock clears the line while its request (`job`) goes on. How
    /// the rest of that request goes may need no word, so nothing else would say that this file is one that didn't.
    var nameless: String?
    weak var job: Job?
    /// It's that way whatever became of its request: a file saved although its work was stopped, where all that's left
    /// otherwise is the note that the work was stopped.
    var lasting = false

    /// What a screen lock leaves of it, if anything, which names no file. `goesOn` says whether a request goes on past
    /// the lock.
    @MainActor
    func afterLock(goesOn: (Job) -> Bool) -> ReportLine? {
        if keep { return self }
        guard let nameless, lasting || job.map(goesOn) == true else { return nil }
        return ReportLine(text: nameless, keep: true)
    }
}

/// How far one request's work has got: which of its files, and how far into it. The work updates it after
/// every chunk, from its own thread; the window reads it a few times a second.
final class WorkProgress: @unchecked Sendable {
    struct Snapshot {
        var name = ""
        var index = 0
        var count = 0
        /// nil until the file's work reports where it is.
        var stage: FileOps.Progress.Stage?
        var done: UInt64 = 0
        var total: UInt64 = 0
    }

    private let lock = NSLock()
    private var current = Snapshot()

    /// The next file, `index` of `count`, with nothing done yet.
    func start(_ name: String, index: Int, count: Int) {
        lock.lock()
        defer { lock.unlock() }
        current = Snapshot(name: name, index: index, count: count)
    }

    func update(_ p: FileOps.Progress) {
        lock.lock()
        defer { lock.unlock() }
        current.stage = p.stage
        current.done = p.done
        current.total = p.total
    }

    var snapshot: Snapshot {
        lock.lock()
        defer { lock.unlock() }
        return current
    }
}

/// What one file's lock or unlock gave: the name it's saved under (and who shared it), whether it has the
/// quarantine flag, whether it's a folder, and, for a folder that came back as its zip, the folder's name and why.
struct Outcome: Sendable {
    var out: String
    var quarantined = true
    var isFolder = false
    var zipReason: (String, FileOps.ZipReason)?
    /// A recovery file: the code it holds, shown in a window instead of saved (nothing was written).
    var recovery: RecoveryFileContents?
}

/// One request's key. Only that request's work holds it, so it goes when the work ends: the identity
/// (master_prk and the private key, both in CryptoKit types that zero their storage when freed) is freed
/// with it, and the log says so, which lets the tests check that no key outlives its work.
final class RequestKey: Sendable {
    let identity: Identity
    private let freed: @Sendable () -> Void

    init(_ identity: Identity, freed: @escaping @Sendable () -> Void) {
        self.identity = identity
        self.freed = freed
    }

    deinit { freed() }
}

/// The passkey step of one request. A stop or the time limit ends it early; whatever the sheet answers
/// after that is dropped.
@MainActor
final class KeyStep {
    var ended: FileKeyError?
    /// Counts the time limits started for this step. Each passkey sheet gets a whole one of its own (the setup
    /// window's create opens two), the setup window waiting for a press gets none, and a limit started earlier
    /// does nothing once a later one has started.
    var round = 0
    /// A new passkey was saved although the step had ended by then (`register`, which has said so).
    var savedAnyway = false
}

@MainActor
final class AppController: NSObject, NSApplicationDelegate, NSMenuDelegate {
    let namespace = try! Namespace(FK.defaultRpId)
    private var statusItem: NSStatusItem!
    /// Shows how far slow work has got, reports what didn't happen, and offers Continue when macOS keeps FileKey
    /// from the front. A passkey sheet comes down from it while it's up.
    let progressWindow = ProgressWindow()
    /// The window a passkey sheet comes down from otherwise: it shows nothing, so the sheet appears on its own.
    let sheetAnchor = SheetAnchor()
    /// Everything FileKey has done since it started, in memory only. Opens only when asked for.
    let logs = LogsWindow()
    /// Show Recovery Code…'s window, and Decrypt with Recovery Code…'s (RecoveryWindows.swift).
    let recoveryWindow = RecoveryCodeWindow()
    let recoveryEntry = RecoveryEntryWindow()
    /// The clipboard for the recovery code's Copy. Test builds use one of their own, so a run never touches the
    /// person's clipboard.
    private let recoveryClipboard = RecoveryClipboard(pasteboard: AppController.recoveryPasteboard)
    /// The first lock on this Mac, and Create Passkey… in the menu (PasskeySetupWindow.swift).
    let setupWindow = PasskeySetupWindow()
    /// FileKey's first launch on this Mac: where FileKey is and how to lock (the same kind of window, with a
    /// screen of its own).
    let welcomeWindow = PasskeySetupWindow()
    /// The setup window holds the passkey step: waiting for a press, or with a passkey sheet on it.
    private var setupHoldsKey = false
    /// Recovery > Set Up a Backup Key… (`setUpBackupKey`): a window of its own, made like the setup window.
    let backupWindow = PasskeySetupWindow()
    /// It holds the passkey step (as `setupHoldsKey`), it's underway (from the pick until it ends), the stop for its
    /// last write, and the chooser on it, if one is up.
    private var backupHoldsKey = false
    private var backupPending = false
    /// It has steps left: its recovery file isn't saved yet, and its window hasn't said that it can't be.
    private var backupUnfinished = false
    private var backupCancel: CancelFlag?
    private var backupPanel: NSOpenPanel?
    /// The code a recovery file held, while the recovery code window shows it, for Decrypt Files with This Code….
    /// It goes when the window closes. Each showing of the window gets a number, so a check that ends after the
    /// window closed (or showed another code) counts for nothing, and neither does a chooser opened for an earlier one.
    private var recoveredKey: RequestKey?
    private var recoverySession = 0
    /// Whose the setup window is: each setup (a first lock's, or Create Passkey…) gets a number of its own, and
    /// the window is no one's (0) once it closes. What an earlier setup left running (a stopped lock still
    /// finishing, its last screen on its way) never puts its screen over a later one's, or reopens the window.
    private var setupOwner = 0
    private var setupCount = 0
    /// A Show Recovery Code… on its way to its window: in line for the passkey sheet, or at it.
    private var showingRecovery = false
    /// The passkey (credential ID) the one on its way is for, if just one (nil: whichever the person picks), and
    /// the one whose code the recovery code's window shows.
    private var recoveryWantedFor: Data?
    private var recoveryShownFor: Data?
    /// A Decrypt with Recovery Code… request is waiting for its code. One at a time.
    private var recoveryEntryBusy = false
    private let passkey = PasskeyClient()
    private let services = ServiceProvider()
    private let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "app.filekey.mac", category: "app")
    /// Open events that arrived before launch finished, one batch per event: each is its own request, with
    /// its own passkey prompt, as it would be after launch.
    private var pendingOpens: [[URL]] = []
    private var launched = false

    /// Every stop bumps this. Work and passkey results from before a stop are dropped.
    private var generation = 0
    private var jobs: [ObjectIdentifier: Job] = [:]
    private var quitting = false

    /// One passkey sheet at a time, and each request gets its own: sharing one would let a request from another
    /// program ride along on a touch meant for yours. Requests get their turns in the order they came, so each
    /// takes its place in line as it arrives, before its files are checked: a request that came later, with
    /// files that check faster, can't take the sheet meant for the one before it. The places not yet served
    /// (requests still checking their files, or waiting), oldest first, and the requests waiting, by place.
    private var keyBusy = false
    private var places: [Int] = []
    private var lastPlace = 0
    private var keyLine: [Int: CheckedContinuation<Bool, Never>] = [:]
    /// The request whose sheet is open, if any, what that sheet is for, and the progress window's title for it.
    private var keyStep: KeyStep?
    private var keyRequest: String?
    private var keyTitle: String?
    /// The key step whose sheet waits for FileKey to come forward, with Continue in the progress window.
    private var waitingForContinue: KeyStep?
    /// The key step whose Continue was clicked (its sheet opens once FileKey is in front).
    private var continueClicked: KeyStep?
    /// The apps that were in front lately, oldest first, FileKey left out: where the keyboard goes back once
    /// FileKey's window is done (`handBackFront`).
    private var recentFronts: [NSRunningApplication] = []
    #if FILEKEY_TEST_HOOKS
    /// Test builds with FKTestKeptBehind: each key step goes on as if macOS kept another app in front, until
    /// Continue is pressed.
    private var testHeldBack = false
    /// Test builds: Continue was pressed (by Tests/services.sh, so with no click to bring FileKey forward).
    private var testContinued = false
    /// Test builds with FKTestKeyHold: Tests/services.sh let the test key answer.
    private var testKeyReleased = false
    /// Test builds with FKTestCheckHold: Tests/services.sh let a request held after its checks go on.
    private var testCheckReleased = false
    /// Test builds with FKTestHoldAt: where work waits in FileOps until hold-release.
    private let testHold = TestGate()
    /// Test builds: the menu bar icon's symbol, as last set (an NSImage doesn't say which symbol it was made from).
    private var testIconSymbol = "none"
    #endif

    /// What the progress window reports until the person has seen it (OK, or its close button): things that
    /// didn't happen.
    private var report: [ReportLine] = []
    /// Puts the progress window away a moment after nothing is left in it.
    private var progressCloser: Task<Void, Never>?
    /// How many times the screen has locked since FileKey started. Each lock clears every file name FileKey has
    /// shown, so a request that began before the latest one tells what became of its file without the name.
    private var screenLocks = 0

    /// FileKey lives in the menu bar, with no Dock icon or Command-Tab entry, so a passkey sheet that another
    /// app's windows cover is hard to find again. While a sheet waits with FileKey in the background, FileKey
    /// also shows in the Dock and in Command-Tab, where a click brings the sheet back.
    /// It keeps the Dock icon while it's the front app, and, with a badge, while a request that ended unfinished
    /// in the background hasn't been seen.
    private var inDock = false
    private var dockLeave: Task<Void, Never>?
    /// The sheet the Dock icon last bounced for: once per sheet. Set when the bounce happens, not when it's
    /// asked for, since FileKey may come forward in between.
    private weak var bouncedFor: KeyStep?
    /// The report's lines that came while FileKey was in the background: FileKey keeps its Dock icon and badge
    /// for them until it comes forward, which brings the progress window with them.
    private var unseen: [String] = []
    /// Goes up each time `unseen` is seen and emptied, so a bounce asked for an earlier batch is dropped.
    private var unseenBatch = 0
    /// Why the last stop happened, for a passkey match check it ended (that check isn't a job).
    private var lastStop: StopReason = .stop
    /// The Encrypt Files…, Decrypt Files… or Decrypt with Recovery Code… chooser while one is open, and which one it is.
    private var chooser: (panel: NSOpenPanel, purpose: ChooserPurpose)?
    /// Runs while any request is working, showing how far each has got.
    private var progressTicker: Task<Void, Never>?
    #if FILEKEY_TEST_HOOKS
    /// Test builds only: what the progress window's rows were last seen to show, so the test log only hears
    /// about changes.
    private var progressLogged = ""
    #endif

    // MARK: Launch

    /// The app in front as FileKey starts, before macOS brings FileKey forward for a launch the person asked for
    /// (a double-click, say): where the keyboard goes back once the welcome window is closed.
    func applicationWillFinishLaunching(_ notification: Notification) {
        noteFront(NSWorkspace.shared.frontmostApplication)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Every temp folder is recorded here first; work whose folder can't be recorded is refused.
        let ledger = Self.ledgerDirectory()
        FileOps.scratchLedger = ledger.url

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu
        installMainMenu()

        sheetAnchor.placed = { [weak self] screen, count in self?.event("sheet-anchor up screen=\(screen) of=\(count)") }
        sheetAnchor.away = { [weak self] in
            guard let self else { return }
            self.event("sheet-anchor away")
            // What waited for the sheet to be done (a report, the keyboard going back) goes on now.
            self.showWaitingReport()
            self.closeProgressWindowIfDone()
        }
        sheetAnchor.lingers = { [weak self] in self?.event("sheet-anchor lingers") }
        progressWindow.placed = { [weak self] screen, count, moved in
            if moved {
                self?.event("window moved screen=\(screen) of=\(count)")
            } else if self?.testHooksActive == true {
                self?.event("window screen=\(screen) of=\(count)")
            }
        }
        progressWindow.stopButton.target = self
        progressWindow.stopButton.action = #selector(stopAllWork)
        progressWindow.continued = { [weak self] in self?.continuePressed() }
        progressWindow.sightChanged = { [weak self] inSight in self?.progressSight(inSight) }
        progressWindow.dismissed = { [weak self] how in
            // Quitting closes every window; that isn't the person closing this one.
            guard let self, !self.quitting else { return }
            self.reportSeen(by: how)
        }

        recoveryWindow.closed = { [weak self] how in
            guard let self else { return }
            self.event("recovery-window closed by=\(how)")
            // A recovery file's code goes with its window, and so do a chooser opened for it and its checks still
            // running (they stop and let go of the code); a decrypt already working keeps its own key until it ends.
            let closedSession = self.recoverySession
            self.recoverySession += 1
            self.recoveredKey = nil
            if let open = self.chooser, open.purpose == .withCode {
                self.chooser = nil
                open.panel.cancel(nil)
            }
            // Sleep, a screen lock and quitting stop everything right after this, and say what they stopped: they end
            // these requests too then.
            let endsAll = !["done", "cancel", "close", "another"].contains(how)
            for job in self.jobs.values where job.preset != nil && job.presetSession == closedSession && job.state != .working {
                if !endsAll { job.cancel.cancel() }
                job.preset = nil
            }
            // Closed by the person (Done, Cancel or its close button), it gives the keyboard back to the app they
            // were in, as the end of a lock does (from the setup window's last screen, the app the lock came
            // from), now that what it had going has ended. Not when another passkey's code takes its place, whose sheet
            // wants FileKey in front, nor for sleep, a screen lock or quitting.
            if ["done", "cancel", "close"].contains(how) { self.handBackFront() }
        }
        recoveryWindow.decryptWithCode = { [weak self] in self?.chooseFilesWithRecoveredCode() }
        recoveryWindow.revealed = { [weak self] in self?.event("recovery-revealed") }
        recoveryWindow.copy = { [weak self] words in self?.copyRecoveryCode(words) }
        recoveryEntry.closed = { [weak self] how in self?.event("recovery-entry closed by=\(how)") }
        setupWindow.shownState = { [weak self] state in self?.event("setup-window shown state=\(state)") }
        setupWindow.closed = { [weak self] how in
            self?.setupOwner = 0
            self?.event("setup-window closed by=\(how)")
        }
        // Gone from the screen: the keyboard goes back to the app before, if nothing else of FileKey's is up.
        setupWindow.away = { [weak self] in self?.handBackFront() }
        backupWindow.shownState = { [weak self] state in self?.event("backup-window shown state=\(state)") }
        backupWindow.closed = { [weak self] how in self?.event("backup-window closed by=\(how)") }
        backupWindow.earlyAnswer = { [weak self] what in self?.event("backup-window early \(what)") }
        backupWindow.away = { [weak self] in self?.handBackFront() }
        welcomeWindow.shownState = { [weak self] state in self?.event("welcome-window shown state=\(state)") }
        welcomeWindow.closed = { [weak self] how in
            guard let self else { return }
            self.event("welcome-window closed by=\(how)")
            // Closed by the person (Continue, or its close button), it gives the keyboard back to the app they were
            // in, as FileKey's other windows do. Not when a request closes it (that one wants FileKey in front for
            // its sheet), nor for quitting.
            if ["ok", "close"].contains(how) { self.handBackFront() }
        }
        recoveryClipboard.ended = { [weak self] what in
            guard let self else { return }
            self.event("recovery-clipboard \(what)")
            // Taken off, or copied over: either way the words aren't on the clipboard any more.
            self.recoveryWindow.noteCopied(nil)
        }
        #if FILEKEY_TEST_HOOKS
        // The passkey code here is a fingerprint of the public test key, but release builds keep even a passkey
        // code out of the system log.
        recoveryEntry.changed = { [weak self] state in self?.event("recovery-entry state=\(state)") }
        #endif

        services.controller = self
        NSApp.servicesProvider = services
        NSUpdateDynamicServices()

        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(willSleep(_:)), name: NSWorkspace.willSleepNotification, object: nil)
        noteFront(NSWorkspace.shared.frontmostApplication)
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(appActivated(_:)), name: NSWorkspace.didActivateApplicationNotification, object: nil)
        // A menu bar app is almost never the active app, and AppKit holds distributed notifications for
        // inactive apps by default. Locking the screen must stop FileKey's work right away, not on its next click.
        DistributedNotificationCenter.default().addObserver(self, selector: #selector(screenLocked(_:)), name: NSNotification.Name("com.apple.screenIsLocked"), object: nil, suspensionBehavior: .deliverImmediately)
        #if FILEKEY_TEST_HOOKS
        // Test builds only: Tests/services.sh presses Stop, Quit, Check Passkey Match, Encrypt Files… and Decrypt
        // Files… with these instead of clicking, and closes the chooser as its Cancel button would.
        DistributedNotificationCenter.default().addObserver(self, selector: #selector(testStop), name: NSNotification.Name("app.filekey.mac.test.stop"), object: nil, suspensionBehavior: .deliverImmediately)
        DistributedNotificationCenter.default().addObserver(self, selector: #selector(testCheckPasskeyMatch), name: NSNotification.Name("app.filekey.mac.test.check"), object: nil, suspensionBehavior: .deliverImmediately)
        DistributedNotificationCenter.default().addObserver(self, selector: #selector(quit), name: NSNotification.Name("app.filekey.mac.test.quit"), object: nil, suspensionBehavior: .deliverImmediately)
        DistributedNotificationCenter.default().addObserver(self, selector: #selector(testBackground), name: NSNotification.Name("app.filekey.mac.test.background"), object: nil, suspensionBehavior: .deliverImmediately)
        DistributedNotificationCenter.default().addObserver(self, selector: #selector(testKeyRelease), name: NSNotification.Name("app.filekey.mac.test.key-release"), object: nil, suspensionBehavior: .deliverImmediately)
        DistributedNotificationCenter.default().addObserver(self, selector: #selector(testCheckRelease), name: NSNotification.Name("app.filekey.mac.test.check-release"), object: nil, suspensionBehavior: .deliverImmediately)
        // FKTestHoldAt=published: work that has just renamed a finished file or folder into place waits there,
        // where a stop comes too late to undo it, until hold-release (at most two minutes).
        let hold = testHold
        FileOps.testCheckpoint = { point, _, _ in
            guard point == UserDefaults.standard.string(forKey: "FKTestHoldAt") else { return }
            hold.close()
            Task { @MainActor in self.event("test-hold held at=\(point)") }
            hold.wait()
        }
        DistributedNotificationCenter.default().addObserver(self, selector: #selector(chooseFilesToLock), name: NSNotification.Name("app.filekey.mac.test.choose-lock"), object: nil, suspensionBehavior: .deliverImmediately)
        DistributedNotificationCenter.default().addObserver(self, selector: #selector(chooseFilesToUnlock), name: NSNotification.Name("app.filekey.mac.test.choose-unlock"), object: nil, suspensionBehavior: .deliverImmediately)
        DistributedNotificationCenter.default().addObserver(self, selector: #selector(testCloseChooser), name: NSNotification.Name("app.filekey.mac.test.choose-close"), object: nil, suspensionBehavior: .deliverImmediately)
        // ...and checks the menu, the Logs window, Check for Updates and Contact Us by reading them back.
        DistributedNotificationCenter.default().addObserver(self, selector: #selector(testMenu), name: NSNotification.Name("app.filekey.mac.test.menu"), object: nil, suspensionBehavior: .deliverImmediately)
        DistributedNotificationCenter.default().addObserver(self, selector: #selector(testWindow), name: NSNotification.Name("app.filekey.mac.test.window"), object: nil, suspensionBehavior: .deliverImmediately)
        DistributedNotificationCenter.default().addObserver(self, selector: #selector(testClearLogs), name: NSNotification.Name("app.filekey.mac.test.clear-logs"), object: nil, suspensionBehavior: .deliverImmediately)
        DistributedNotificationCenter.default().addObserver(self, selector: #selector(checkForUpdates), name: NSNotification.Name("app.filekey.mac.test.check-updates"), object: nil, suspensionBehavior: .deliverImmediately)
        DistributedNotificationCenter.default().addObserver(self, selector: #selector(testCloseUpdates), name: NSNotification.Name("app.filekey.mac.test.close-updates"), object: nil, suspensionBehavior: .deliverImmediately)
        DistributedNotificationCenter.default().addObserver(self, selector: #selector(testContact), name: NSNotification.Name("app.filekey.mac.test.contact"), object: nil, suspensionBehavior: .deliverImmediately)
        // ...reads back the progress window and presses its OK and Stop, and stands in for the system's screen
        // lock and sleep notices (a test can't send those), running the same code.
        DistributedNotificationCenter.default().addObserver(self, selector: #selector(testProgressWindow), name: NSNotification.Name("app.filekey.mac.test.progress-window"), object: nil, suspensionBehavior: .deliverImmediately)
        DistributedNotificationCenter.default().addObserver(self, selector: #selector(testProgressOK), name: NSNotification.Name("app.filekey.mac.test.progress-ok"), object: nil, suspensionBehavior: .deliverImmediately)
        DistributedNotificationCenter.default().addObserver(self, selector: #selector(testProgressStop), name: NSNotification.Name("app.filekey.mac.test.progress-stop"), object: nil, suspensionBehavior: .deliverImmediately)
        DistributedNotificationCenter.default().addObserver(self, selector: #selector(testScreenLocked), name: NSNotification.Name("app.filekey.mac.test.screen-locked"), object: nil, suspensionBehavior: .deliverImmediately)
        DistributedNotificationCenter.default().addObserver(self, selector: #selector(testSleep), name: NSNotification.Name("app.filekey.mac.test.sleep"), object: nil, suspensionBehavior: .deliverImmediately)
        // ...and Recovery: Show Recovery Code… (its window read back with a hash for the words, its buttons
        // pressed, and the test build's own clipboard), and Decrypt with Recovery Code… (its chooser, a request for
        // named files, a code typed in, its window read back and its buttons pressed), and a pick from the menu.
        // Some notices carry text: a button's or menu item's title, the files (one per line), or what to type.
        let hooks: [(String, Selector)] = [
            ("recovery-show", #selector(testShowRecoveryCode)),
            ("progress-continue", #selector(testProgressContinue)),
            ("progress-close", #selector(testProgressClose)),
            ("recovery-window", #selector(testRecoveryWindow)),
            ("recovery-press", #selector(testRecoveryPress(_:))),
            ("recovery-clipboard", #selector(testRecoveryClipboard(_:))),
            ("choose-recovery", #selector(chooseFilesForRecoveryCode)),
            ("recovery-unlock", #selector(testRecoveryUnlock(_:))),
            ("recovery-type", #selector(testRecoveryType(_:))),
            ("recovery-entry", #selector(testRecoveryEntry)),
            ("recovery-entry-press", #selector(testRecoveryEntryPress(_:))),
            ("logs-contain", #selector(testLogsContain(_:))),
            ("report-contain", #selector(testReportContain(_:))),
            ("hold-release", #selector(testHoldRelease)),
            ("trial-release", #selector(testTrialRelease)),
            ("passkey-late", #selector(testPasskeyLate)),
            ("passkey-look", #selector(testPasskeyLook)),
            ("menu-pick", #selector(testMenuPick(_:))),
            ("setup-window", #selector(testSetupWindow(_:))),
            ("backup-window", #selector(testBackupWindow(_:))),
            ("security-key-hint", #selector(testSecurityKeyHint)),
            ("backup-press", #selector(testBackupPress(_:))),
            ("backup-close", #selector(testBackupClose)),
            ("setup-press", #selector(testSetupPress(_:))),
            ("setup-close", #selector(testSetupClose)),
            ("welcome-window", #selector(testWelcomeWindow(_:))),
            ("welcome-press", #selector(testWelcomePress(_:))),
            ("welcome-close", #selector(testWelcomeClose)),
            ("setup-name", #selector(testSetupName(_:))),
            ("setup-name-clear", #selector(testSetupNameClear)),
            ("backup-name", #selector(testBackupName(_:))),
            ("front-elsewhere", #selector(testFrontElsewhere)),
            ("status-icon", #selector(testStatusIcon)),
            ("chooser-read", #selector(testChooserRead)),
            ("choose-answer", #selector(testChooseAnswer(_:))),
            ("website", #selector(testWebsite)),
            ("update-press", #selector(testUpdatePress(_:))),
            ("hover-button", #selector(testHoverButton(_:))),
            ("window-key", #selector(testWindowKey(_:))),
            ("note-update", #selector(testNoteUpdate)),
        ]
        for (name, selector) in hooks {
            DistributedNotificationCenter.default().addObserver(self, selector: selector, name: NSNotification.Name("app.filekey.mac.test." + name), object: nil, suspensionBehavior: .deliverImmediately)
        }
        #endif

        refreshBusy()
        let (version, build) = appVersion
        // The Logs window names this copy above the log, so the line only says when it started.
        say("FileKey started\(testHooksActive ? ", TEST HOOKS ON" : "")")
        if !ledger.ready {
            say("FileKey can't write to its folder in Application Support, so it can't encrypt or decrypt files.")
        }
        // Before "launched", so a test that waits for the launch finds this launch's Open at Login line logged.
        applyOpenAtLoginDefault()
        event("launched")
        launched = true
        noteUpdate(version: version, build: build)
        for urls in pendingOpens { process(urls, mode: .unlock, origin: .openEvent) }
        pendingOpens = []

        // The first launch on this Mac shows the welcome window, unless the launch came with something to do: a
        // locked file to open (macOS says so), or a request from Finder, which arrives just after launch, so the
        // window waits a moment for one.
        if !welcomed {
            if notification.userInfo?[NSApplication.launchIsDefaultUserInfoKey] as? Bool == false {
                skipWelcome(for: "launch")
            } else {
                Task { [weak self] in
                    try? await Task.sleep(nanoseconds: 1_000_000_000)
                    await self?.welcome()
                }
            }
        }

        // Remove temp folders that a crash or force quit left behind, and put away an update's disk image left open
        // (UpdateInstall.sweepMounts). Off the main thread: a disk that stops answering must not freeze the app. Work
        // can start meanwhile; the sweeps leave this run's folders and images alone.
        DispatchQueue.global(qos: .utility).async {
            let images = UpdateInstall.sweepMounts()
            let sweep = FileOps.sweepAbandonedScratch()
            Task { @MainActor in
                if images > 0 { self.event("sweep-images removed=\(images)") }
                self.sweepFinished(sweep)
            }
        }
    }

    private func sweepFinished(_ sweep: FileOps.SweepReport) {
        if sweep.removed > 0 {
            say("Removed \(sweep.removed) leftover temporary folder\(sweep.removed == 1 ? "" : "s").")
        }
        if sweep.kept > 0 {
            say("Couldn't remove \(sweep.kept) leftover temporary folder\(sweep.kept == 1 ? "" : "s"). A disk may be disconnected. FileKey will try again next time it opens.")
        }
        event("sweep \(sweep.summary)")
    }

    /// ~/Library/Application Support/<bundle id>/Scratch: where FileOps records its temp folders. The path
    /// is returned even when it couldn't be made, so recording fails and work is refused, rather than
    /// running with no record.
    private static func ledgerDirectory() -> (url: URL, ready: Bool) {
        let fm = FileManager.default
        let support = (try? fm.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true))
            ?? fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
        let dir = support.appendingPathComponent(Bundle.main.bundleIdentifier ?? "app.filekey.mac").appendingPathComponent("Scratch")
        do {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            return (dir, true)
        } catch {
            return (dir, false)
        }
    }

    /// Opening the app again (the Dock icon, Spotlight, Finder) brings back the open passkey sheet, or else the
    /// progress window while it has something (work, a report), or the welcome window while it's open, and
    /// otherwise shows the Logs window. This is also the way back when macOS hides the menu bar icon.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        // The Dock icon while Continue waits asks for the passkey prompt as plainly as Continue does.
        if waitingForContinue != nil { continuePressed(by: "dock") }
        if keyPrompt.isOpen {
            keyPrompt.window.bringForward()
        } else if sheetAnchor.holding {
            sheetAnchor.present()
        } else if setupWindow.isOpen {
            setupWindow.bringForward()
        } else if backupWindow.isOpen {
            backupWindow.bringForward()
        } else if !progressIdle {
            presentProgressWindow()
        } else if recoveryEntryBusy {
            showRecoveryEntry()
        } else if welcomeWindow.isOpen {
            welcomeWindow.bringForward()
        } else {
            showLogs()
        }
        return false
    }

    /// FileKey went to the background. A sheet open now goes behind whatever came forward.
    func applicationDidResignActive(_ notification: Notification) {
        if let step = keyStep { leftBehind(step) }
        leaveDockSoon()
    }

    /// FileKey is the front app again: show what didn't happen while it wasn't. A passkey sheet open or on its way
    /// goes first; the report comes up once it's done.
    func applicationDidBecomeActive(_ notification: Notification) {
        guard !unseen.isEmpty else { return }
        let n = unseen.count
        unseen = []
        unseenBatch += 1
        NSApp.dockTile.badgeLabel = nil
        event("unseen-shown count=\(n)")
        if !sheetUnderway || progressWindow.isOpen { presentProgressWindow() }
    }

    /// A locked file opened (a double-click, or any program running open). The person asked for it just now, so
    /// FileKey asks to come to the front for its passkey prompt as the request arrives, as Encrypt or Decrypt with
    /// FileKey from Finder does: on 2026-11-26 (macOS 26.7) a double-click on a locked file left another app in
    /// front, and the prompt waited behind Continue.
    func application(_ sender: NSApplication, open urls: [URL]) {
        comeForward(via: "open")
        if launched { process(urls, mode: .unlock, origin: .openEvent) } else { pendingOpens.append(urls) }
    }

    /// Quitting stops everything first. Work in progress stops at its next chunk and removes its temp
    /// files; the app waits up to 5 seconds for that (anything still left is removed at the next launch).
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        quitting = true
        // An update being opened and checked finishes too, so its disk image isn't left open (and if it's still going
        // at the deadline, the next launch puts it away: UpdateInstall.sweepMounts).
        let unpacking = installStage?.done
        cancelInstall(installID, quitting: true)
        let writing = jobs.values.filter { $0.state == .working }.map(\.writing) + (unpacking.map { [$0] } ?? [])
        recoveryWindow.close(by: "quit")
        setupWindow.close(by: "quit")
        backupWindow.close(by: "quit")
        welcomeWindow.close(by: "quit")
        recoveryClipboard.clear(because: "quit")
        stopAll(.quit)
        guard !writing.isEmpty else { return .terminateNow }
        // Wait right here for the stopped work to remove its temp files, rather than answering "later":
        // AppKit can call this from inside the main queue, and then nothing queued there (the work's
        // completion included) would run until this returns. The work stops at its next 64 KiB chunk; a
        // disk that hangs gets 5 seconds, and anything it leaves behind is removed at the next launch.
        let deadline = DispatchTime.now() + 5
        let cleaned = writing.allSatisfy { $0.wait(timeout: deadline) == .success }
        event("quit cleaned=\(cleaned ? "yes" : "timeout")")
        return .terminateNow
    }

    // MARK: Menu

    /// Option-click on the menu bar icon adds the passkey match check, which is for checking a passkey
    /// against filekey.app (a security key or a password manager's, say) and which most people never need.
    func menuNeedsUpdate(_ menu: NSMenu) {
        fillMenu(menu, option: NSEvent.modifierFlags.contains(.option))
    }

    private func fillMenu(_ menu: NSMenu, option: Bool) {
        menu.removeAllItems()
        if keyRequest != nil {
            let title = setupHoldsKey ? "Show Passkey Setup" : backupHoldsKey ? "Show Backup Key Setup" : "Show Passkey Prompt"
            menu.addItem(item(title, #selector(showPasskeyPrompt), forward: true))
        }
        if recoveryEntryBusy { menu.addItem(item("Enter Recovery Code", #selector(showRecoveryEntry), forward: true)) }
        if keyRequest != nil || recoveryEntryBusy { menu.addItem(.separator()) }
        // Set Up a Backup Key… counts as work in progress too: its windows can wait on a slow disk with nothing to
        // press, and Stop is the way out.
        if !jobs.isEmpty || backupPending {
            let header = NSMenuItem(title: "Working…", action: nil, keyEquivalent: "")
            header.isEnabled = false
            menu.addItem(header)
            // A request waiting for its recovery code has its own window, and nothing in the progress window yet.
            if keyRequest == nil, progressBusy { menu.addItem(item("Show Progress", #selector(showProgress), forward: true)) }
            menu.addItem(item("Stop", #selector(stopAllWork)))
            menu.addItem(.separator())
        }
        menu.addItem(item("Encrypt Files…", #selector(chooseFilesToLock), forward: true))
        menu.addItem(item("Decrypt Files…", #selector(chooseFilesToUnlock), forward: true))
        menu.addItem(.separator())
        // The first lock on a Mac offers to create a passkey by itself; this is for anyone who wants one sooner,
        // or another one.
        menu.addItem(item("Create Passkey…", #selector(createPasskeyFromMenu), forward: true))
        menu.addItem(item("Logs", #selector(showLogs), forward: true))
        if option {
            menu.addItem(item("Check Passkey Match…", #selector(checkPasskeyMatch), forward: true))
        }
        // Seldom needed, so out of the way, in a submenu.
        let recovery = NSMenuItem(title: "Recovery", action: nil, keyEquivalent: "")
        let codes = NSMenu(title: "Recovery")
        codes.addItem(item("Set Up a Backup Key…", #selector(setUpBackupKey), forward: true))
        codes.addItem(item("Show Recovery Code…", #selector(showRecoveryCode), forward: true))
        codes.addItem(item("Decrypt with Recovery Code…", #selector(chooseFilesForRecoveryCode), forward: true))
        codes.addItem(item("Decrypt with Backup Key…", #selector(chooseFilesForBackupKey), forward: true))
        recovery.submenu = codes
        menu.addItem(recovery)
        menu.addItem(.separator())
        menu.addItem(item("Open filekey.app", #selector(openWebsite)))
        menu.addItem(item("Check for Updates…", #selector(checkForUpdates), forward: true))
        menu.addItem(item("Contact Us", #selector(contactUs)))
        menu.addItem(.separator())
        let login = item("Open at Login", #selector(toggleOpenAtLogin))
        login.state = LoginItem.state == .on ? .on : .off
        menu.addItem(login)
        menu.addItem(item("Quit FileKey", #selector(quit)))
    }

    /// A menu item. `forward` marks the items that open a FileKey window or bring one forward: picking one brings
    /// FileKey to the front first (comeForward), then does what the item does.
    private func item(_ title: String, _ action: Selector, forward: Bool = false) -> NSMenuItem {
        let i = NSMenuItem(title: title, action: forward ? #selector(pickedToComeForward(_:)) : action, keyEquivalent: "")
        i.target = self
        if forward { i.representedObject = NSStringFromSelector(action) }
        return i
    }

    /// A pick of an item that opens a window: come to the front while the pick is still being handled, then run
    /// the item's own action. Show Passkey Prompt, Show Progress and Enter Recovery Code stay in a menu left open
    /// while their work ends, and then show nothing, so they come forward only while there's a window to show.
    @objc private func pickedToComeForward(_ sender: NSMenuItem) {
        guard let name = sender.representedObject as? String else { return }
        let action = NSSelectorFromString(name)
        let nothingToShow = switch action {
        case #selector(showProgress), #selector(showPasskeyPrompt): progressIdle
        case #selector(showRecoveryEntry): !recoveryEntry.isOpen
        default: false
        }
        if !nothingToShow { comeForward(via: "menu") }
        NSApp.sendAction(action, to: self, from: sender)
    }

    /// Brings FileKey to the front for something the person just asked for (`via`: a pick from its menu, Encrypt or
    /// Decrypt with FileKey from Finder, or Continue), before its window or passkey sheet opens. NSApp.activate()
    /// is only a request, and macOS turns a menu bar app's request down while another app is in front: on macOS
    /// 26.7, Show Recovery Code… picked from FileKey's own menu, and Encrypt with FileKey picked from a right-click
    /// menu with Teams in front, both opened their sheet behind another app, without the keyboard. So this uses
    /// the older call, which brings the app forward regardless and which menu bar apps widely rely on (Apple
    /// marks it as to be deprecated). If a later macOS stops honoring it, the sheet waits with Continue instead.
    /// The event says whether FileKey was in front a moment later.
    fileprivate func comeForward(via: String) {
        noteFrontBeforeFileKey()
        NSApp.activate(ignoringOtherApps: true)
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 500_000_000)
            self?.event("come-forward active=\(NSApp.isActive ? "yes" : "no") via=\(via)")
        }
    }

    /// The Stop button shows while any request is in progress (waiting for its passkey or working) or a passkey
    /// sheet is open, and OK once nothing is, while the progress window reports something. A request waiting for
    /// its recovery code doesn't count: its own window has Cancel. While a request has its turn at the passkey,
    /// the menu bar icon is a fingerprint.
    private func refreshBusy() {
        let busy = !jobs.isEmpty
        let waiting = keyRequest != nil
        let icon = Wording.statusIcon(waiting: waiting, busy: busy)
        let image = NSImage(systemSymbolName: icon.symbol, accessibilityDescription: icon.label)
        image?.isTemplate = true
        statusItem?.button?.image = image
        #if FILEKEY_TEST_HOOKS
        testIconSymbol = icon.symbol
        #endif
        progressWindow.setButtons(stop: progressBusy || waiting, ok: !progressBusy && !waiting && !report.isEmpty,
                                  proceed: waitingForContinue != nil)
    }

    /// Some request the progress window speaks for is in progress: any but one waiting for its recovery code,
    /// which has a window of its own.
    private var progressBusy: Bool { jobs.values.contains { !$0.waitingForCode } }

    // MARK: Stopping

    /// Why FileKey stopped everything. The raw value goes in the public log event.
    enum StopReason: String { case stop, sleep, screen, quit, test }

    @objc func stopAllWork() { stopAll(.stop) }

    @objc private func appActivated(_ note: Notification) {
        noteFront(note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)
    }

    /// The app that was in front when FileKey last brought itself forward: the one the keyboard goes back to.
    private var frontBeforeFileKey: NSRunningApplication?

    /// Note the app in front, just before FileKey brings itself forward (unless FileKey is in front already).
    private func noteFrontBeforeFileKey() {
        guard !NSApp.isActive, let front = NSWorkspace.shared.frontmostApplication, front != NSRunningApplication.current else { return }
        frontBeforeFileKey = front
    }

    /// Remember an app that came to the front (FileKey itself aside), most recent last.
    private func noteFront(_ app: NSRunningApplication?) {
        guard let app, app != NSRunningApplication.current else { return }
        recentFronts.removeAll { $0 == app || $0.isTerminated }
        recentFronts.append(app)
        if recentFronts.count > 8 { recentFronts.removeFirst() }
    }

    @objc private func willSleep(_ note: Notification) { systemStop(.sleep, test: false) }
    @objc private func screenLocked(_ note: Notification) { systemStop(.screen, test: false) }

    /// Sleep stops everything, as Stop does. A screen lock stops whatever still needs the person (a passkey sheet, a
    /// code, files still being checked), while work that has its key goes on: a big job is mostly left alone, and a Mac
    /// left alone locks its screen. A screen lock first clears what FileKey has shown since it started, the Logs window
    /// and the progress window's report, since both name files. It keeps the notes about what sleep or an earlier lock
    /// stopped, which name none (a lid closed in the middle of a job sleeps first, then locks), and, without the names,
    /// what already didn't happen in work that goes on (`ReportLine.afterLock`), and then says what this lock stopped,
    /// if anything. `test` marks the stand-ins test builds use for the system's notices, in the log event only.
    private func systemStop(_ reason: StopReason, test: Bool) {
        // A recovery code on screen or on the clipboard goes first, as an unattended Mac's would.
        let by = "\(test ? "test-" : "")\(reason.rawValue)"
        recoveryWindow.close(by: by)
        recoveryClipboard.clear(because: by)
        if reason == .screen {
            screenLocks += 1
            for job in jobs.values { job.nameless = true }
            logs.clear()
            var left: [ReportLine] = [], stillUnseen: [String] = []
            for line in report {
                guard let stays = line.afterLock(goesOn: { jobs[ObjectIdentifier($0)] === $0 && $0.state == .working && !$0.cancel.isCancelled })
                else { continue }
                left.append(stays)
                if unseen.contains(line.text) { stillUnseen.append(stays.text) }
            }
            report = left
            unseen = stillUnseen
            for line in report { say(line.text) }
            if unseen.isEmpty {
                unseenBatch += 1
                NSApp.dockTile.badgeLabel = nil
            }
            progressWindow.showReport(report.map(\.text))
            refreshBusy()
            event("cleared by=\(test ? "test-" : "")screen kept=\(report.count)")
        }
        stopAll(reason, test: test)
        // The rows lose their names now, not at the next tick.
        if reason == .screen { _ = refreshProgress() }
        closeProgressWindowIfDone()
        leaveDockSoon()
    }

    /// Stop everything: close the open passkey sheet, drop the requests waiting for theirs, and stop work at
    /// its next chunk (its partial output is removed), except that a screen lock leaves work already under way to go
    /// on. There is no key to forget: each request's key goes when its work ends. Nothing else requested before this
    /// runs.
    private func stopAll(_ reason: StopReason, test: Bool = false) {
        generation += 1
        lastStop = reason
        var working = 0
        var goingOn = 0
        var checking = 0
        var waiting = 0
        var waitingForCode = 0
        for job in jobs.values where !job.cancel.isCancelled {
            if job.state == .working {
                if reason == .screen {
                    goingOn += 1
                    continue
                }
                working += 1
            }
            if job.state == .checking { checking += 1 }
            if job.state == .waitingForKey {
                if job.keySource == .recoveryCode { waitingForCode += 1 } else { waiting += 1 }
            }
            job.cancel.cancel()
            job.letSleep()
        }
        let stopped = FileKeyError("cancelled", "Stopped")
        if let step = keyStep, step.ended == nil { step.ended = stopped }
        passkey.cancel(stopped) // also closes a Check Passkey Match sheet
        endKeySession("stop")
        dropKeyLine()
        // Its file's name goes from the progress window now: letting go of a security key can take a few seconds more.
        if keyRequest != nil { showKeyRequest() }
        let by = "\(test ? "test-" : "")\(reason.rawValue)"
        recoveryEntry.cancel(stopped, by: by)
        var lines: [String] = []
        if working + checking + waiting + waitingForCode > 0 {
            // One still checking its files is in progress too, as far as the person can tell.
            lines.append(Wording.stopLine(reason, inProgress: working + checking, waiting: waiting, waitingForCode: waitingForCode))
        }
        // Set Up a Backup Key… isn't a job, so that doesn't count it. (A recovery file named all the same says so after.)
        if backupUnfinished {
            backupUnfinished = false
            lines.append(Wording.stoppedLine(reason, "setting up a backup key"))
        }
        // The setup window's last screen is where someone learns what losing the passkey they just made means. When sleep
        // or a screen lock closes that window (below) once the passkey is made, the progress window says it instead.
        let unattended = reason == .sleep || reason == .screen
        if unattended, ["using", "locking", "ready"].contains(setupWindow.state) { lines.append(Self.newPasskeyNote) }
        for line in lines { say(line) }
        // Stops the system makes (sleep, screen lock) can happen with FileKey out of sight, and nobody pressed
        // anything, so the progress window says so. Stop and Quit don't: whoever pressed them knows. That comes before the
        // windows below close: the last one to go gives the keyboard back to the app before, unless there's a report.
        if unattended { reportLines(lines, keep: true) }
        // The setup window too, whatever it shows: a stop stops the setup, and its last screen names files.
        setupWindow.close(by: by)
        // And Set Up a Backup Key…: its chooser, its window, and its last write unless it's already named.
        backupCancel?.cancel()
        backupPanel?.cancel(nil)
        backupWindow.close(by: by)
        event("stop by=\(by) jobs=\(working) waiting=\(waiting)\(waitingForCode > 0 ? " recovery=\(waitingForCode)" : "")"
            + (checking > 0 ? " checking=\(checking)" : "") + (goingOn > 0 ? " going-on=\(goingOn)" : ""))
    }

    // MARK: The key, one request at a time

    /// A place in line for the passkey sheet, taken as a request arrives.
    private func takePlace() -> Int {
        lastPlace += 1
        places.append(lastPlace)
        return lastPlace
    }

    /// A request that ends without its turn (its files refused, or stopped while they were checked) gives up its
    /// place, so the ones behind it aren't held up. Nothing happens for a place already served or dropped.
    private func leavePlace(_ place: Int) {
        guard keyLine[place] == nil, let i = places.firstIndex(of: place) else { return }
        places.remove(at: i)
        serveNext()
    }

    /// Wait for this request's turn at the passkey sheet: once no sheet is underway and every request ahead of it
    /// has had its turn or ended without one. False if a stop came first, so it gets none.
    private func takeKeyTurn(_ place: Int, generation gen: Int) async -> Bool {
        guard gen == generation, places.contains(place) else {
            leavePlace(place)
            return false
        }
        if !keyBusy, places.first == place {
            places.removeFirst()
            keyBusy = true
            return true
        }
        return await withCheckedContinuation { turn in
            keyLine[place] = turn
            showKeyRequest()
        }
    }

    private func endKeyTurn() {
        keyBusy = false
        serveNext()
        showKeyRequest()
    }

    /// The turn goes to the first place in line, if that request is waiting for it. One still checking its files
    /// holds the line until it's ready or ends.
    private func serveNext() {
        guard !keyBusy, let first = places.first, let turn = keyLine.removeValue(forKey: first) else { return }
        places.removeFirst()
        keyBusy = true
        turn.resume(returning: true)
    }

    /// A stop drops every place in line: the requests waiting get no turn, and those still checking their files
    /// end once their checks do. A sheet already open ends with its own turn.
    private func dropKeyLine() {
        let waiting = keyLine
        keyLine = [:]
        places = []
        for place in waiting.keys.sorted() { waiting[place]?.resume(returning: false) }
    }

    /// One turn at the passkey sheet, for a file request, Show Recovery Code… or the passkey match check: wait in
    /// line, then, unless a stop came first, run `ask` with the time limit running. The sheet appears on its own
    /// (`ceremony`); only if the progress window is up already (work in progress, a report) does it come down from
    /// that, brought forward, its title `title` and its bottom line saying what the sheet is for. Everything that
    /// opens the sheet goes through here, so nothing holds it past the time limit or opens it after a stop, and
    /// whatever waits behind it gets its turn. A file request brings the `place` it took as it arrived; anything
    /// else takes its place now.
    private func withKeyTurn<T>(for what: String, title: String, place: Int? = nil, generation gen: Int,
                                _ ask: (KeyStep) async throws -> T) async throws -> T {
        let place = place ?? takePlace()
        let ahead = (keyBusy ? 1 : 0) + places.prefix { $0 < place }.count
        if ahead > 0 { event("key-wait ahead=\(ahead)") }
        guard await takeKeyTurn(place, generation: gen) else { throw FileKeyError("cancelled", "Stopped") }
        defer { endKeyTurn() }
        guard gen == generation else { throw FileKeyError("cancelled", "Stopped") }
        let step = KeyStep()
        keyStep = step
        keyRequest = what
        keyTitle = title
        defer {
            if keyStep === step { keyStep = nil }
            keyRequest = nil
            keyTitle = nil
        }
        showKeyRequest()
        if progressWindow.isOpen { presentProgressWindow() }
        startTimeLimit(for: step)
        try await waitUntilInFront(step, generation: gen)
        watchForHiddenSheet(step)
        return try await ask(step)
    }

    /// FileKey is the front app, so a sheet opened now comes up in front of the person's other windows, with
    /// the keyboard.
    private var inFront: Bool {
        #if FILEKEY_TEST_HOOKS
        if testHeldBack { return false }
        // A real click on Continue brings FileKey forward; the test's press has no click to do that with, so it
        // counts as in front, unless FKTestRealFront asks for macOS's own answer (the suite brings FileKey forward
        // itself then).
        if testContinued, !UserDefaults.standard.bool(forKey: "FKTestRealFront") { return true }
        #endif
        return NSApp.isActive
    }

    /// The sheet opens only once FileKey is in front. Opening it while another app is active orders the window
    /// it hangs from "front conditionally", and macOS puts both beneath that app's windows (on macOS 26.7, with
    /// Teams active and Encrypt with FileKey picked from a right-click menu on the desktop, which works without
    /// bringing Finder forward): out of sight, without the keyboard. So this waits a moment for FileKey to come
    /// forward (Finder's request, an opened file and a pick from the menu ask for that as they arrive). If macOS
    /// keeps another app in front, the progress window goes on top with Continue, whose click brings FileKey
    /// forward, and the sheet opens then, from that window. Only a go-ahead opens it: Continue, or the Dock icon
    /// or Show Passkey Prompt in the menu, which ask for the prompt as plainly. A click elsewhere in the window
    /// brings FileKey forward too, but the sheet still waits. A stop or the time limit ends the wait as either
    /// ends a sheet.
    private func waitUntilInFront(_ step: KeyStep, generation gen: Int) async throws {
        #if FILEKEY_TEST_HOOKS
        testHeldBack = UserDefaults.standard.bool(forKey: "FKTestKeptBehind")
        testContinued = false
        #endif
        let waiting = { step.ended == nil && gen == self.generation && !self.inFront }
        var after = "now"
        if waiting() {
            after = "wait"
            noteFrontBeforeFileKey()
            NSApp.activate()
            let until = Date().addingTimeInterval(1)
            while waiting(), Date() < until {
                try? await Task.sleep(nanoseconds: 50_000_000)
            }
        }
        #if FILEKEY_TEST_HOOKS
        // Test builds go on as if FileKey were in front when macOS keeps another app there (unless
        // FKTestKeptBehind asks for Continue), so the checks that aren't about coming forward don't hang on what
        // macOS decides. Tests/services.sh checks coming forward, and Continue, on their own.
        if !testHeldBack, waiting() { after = "assumed" }
        #endif
        if after != "assumed", waiting() {
            after = "continue"
            waitingForContinue = step
            showKeyRequest()
            progressCloser?.cancel()
            progressCloser = nil
            let was = progressWindow.isOpen
            progressWindow.putOnTop()
            if !was { event("progress-window shown") }
            event("continue-shown")
            // Already out of sight (a window that floats above others over all of it) puts FileKey in the Dock
            // too, though nothing changes to say so.
            lookAgainSoon(step)
            while step.ended == nil, gen == generation, continueClicked !== step || !inFront {
                try? await Task.sleep(nanoseconds: 50_000_000)
            }
            waitingForContinue = nil
            showKeyRequest()
        }
        if let e = step.ended { throw e }
        guard gen == generation else { throw FileKeyError("cancelled", "Stopped") }
        // In front now: the window takes the keyboard (and the full height for the sheet) before it opens.
        if after == "continue" { progressWindow.present() }
        event("key-front after=\(after)")
    }

    /// The sheet itself, or in test builds the fixed test key standing in for it. Its answer counts only if
    /// nothing ended the step in the meantime (a stop, the time limit). `tag` names the source for the log.
    ///
    /// A sheet has to come down from a window. With the progress window up (Continue, work in progress, a report),
    /// it's that one; otherwise it's the sheet's own window, which shows nothing, so the sheet appears on its own
    /// and no window comes up before it. That window goes once the sheet has. (Test builds put it up too, with a
    /// plain sheet on it standing in for Apple's while the test key answers, so the suite sees them come and go.)
    /// The setup window passes itself as `anchor`, and with `only` the sheet offers just that passkey (the one it
    /// created a moment ago). A `quickLook` looks for a passkey on this Mac only, and throws `PasskeyClient.noneHere`
    /// with no sheet at all when there's none.
    private func ceremony(_ step: KeyStep, generation gen: Int, salt1: Data, salt2: Data? = nil, only: Data? = nil,
                          on anchor: NSWindow? = nil, test role: TestKeyRole = .usual,
                          quickLook: Bool = false, noteVia: Bool = true, securityKey: Bool = false) async throws -> (assertion: PRFAssertion, tag: String) {
        let alone = anchor == nil && !progressWindow.isOpen
        if alone { sheetAnchor.present() }
        passkey.anchor = anchor ?? (alone ? sheetAnchor.window : progressWindow.window)
        defer { if alone { sheetAnchor.release() } }
        #if FILEKEY_TEST_HOOKS
        if let hex = UserDefaults.standard.string(forKey: "FKTestPRFHex"), var prf = Data(hex: hex) {
            // FKTestQuickLook "none": a quick look finds no passkey on this Mac, and no sheet comes down. With
            // FKTestKeyHold, that answer comes only once Tests/services.sh says so (key-release), even after a stop
            // meanwhile, as macOS's answer can cross a stop (15 s at most).
            if quickLook, UserDefaults.standard.string(forKey: "FKTestQuickLook") == "none" {
                wipe(&prf)
                if UserDefaults.standard.bool(forKey: "FKTestKeyHold") {
                    testKeyReleased = false
                    event("test-look held")
                    let until = Date().addingTimeInterval(15)
                    while !testKeyReleased, Date() < until { try? await Task.sleep(nanoseconds: 20_000_000) }
                }
                throw PasskeyClient.noneHere
            }
            var credential = only ?? Data()
            // FKTestKeyIDHex: the usual test key answers as that passkey (its credential ID, in hex).
            if role == .usual, let id = UserDefaults.standard.string(forKey: "FKTestKeyIDHex").flatMap({ Data(hex: $0) }) { credential = id }
            // FKTestKeyVia: where the usual test key says it answered from ("security key", say).
            var via = UserDefaults.standard.string(forKey: "FKTestKeyVia") ?? "the fixed test key"
            if role != .usual {
                // Set Up a Backup Key…'s backup key: a test key of its own (FKTestBackupPRFHex), and on the check after,
                // FKTestBackupCheckPRFHex when that's set (an answer that differs). Its credential ID is SHA-256 of its
                // key, cut to 16 bytes, unless FKTestBackupCheckID is "other" on the check, or FKTestBackupUseID on the
                // sign-in that gets its key when its save gave none (a different passkey).
                // FKTestBackupVia says where it answered from ("security key", say).
                let d = UserDefaults.standard
                let backupHex = d.string(forKey: "FKTestBackupPRFHex") ?? hex
                let keyHex = role == .backupCheck ? (d.string(forKey: "FKTestBackupCheckPRFHex") ?? backupHex) : backupHex
                if let k = Data(hex: keyHex) {
                    wipe(&prf)
                    prf = k
                }
                // FKTestBackupUseID "other": the sign-in that gets a backup key's key when its save gave none answers as
                // another passkey.
                let other = d.string(forKey: role == .backupCheck ? "FKTestBackupCheckID" : "FKTestBackupUseID") == "other"
                credential = Data(SHA256.hash(data: other ? Data("other".utf8) : Data(hex: backupHex) ?? Data()).prefix(16))
                via = d.string(forKey: "FKTestBackupVia") ?? via
            }
            // A sheet for one passkey answers with that passkey's own key: the fixed test key mixed with its ID
            // (SHA-256 of the two), so the suite can tell a new passkey's key from the usual one. Not a backup key's
            // sheet: its key is its own already, the same as its save gave.
            if role == .usual, let only, !only.isEmpty { prf = Data(SHA256.hash(data: prf + only)) }
            defer { wipe(&prf) }
            // Stands in for the sheet: an optional pause (someone taking their time), then yes or no. A stop
            // or the time limit ends it early, as either closes a real sheet.
            // FKTestKeyHold: no answer until Tests/services.sh says so (key-release), for a check that needs the
            // sheet open until it has set the scene, however long that takes.
            testKeyReleased = false
            // A plain sheet on the same window stands in for Apple's until the answer, so the suite sees the same
            // comings and goings (the window waits for its sheet to go).
            let parent = passkey.anchor
            let stand = await testSheet(on: parent, for: step)
            defer { if let stand { parent?.endSheet(stand) } }
            // FKTestKeyPlugged: a security key stands plugged in, so the line under the sheet shows (as it would while
            // FileKey watches one), for any of the site's passkeys.
            if UserDefaults.standard.bool(forKey: "FKTestKeyPlugged"), only == nil {
                keyHint.event = { [weak self] line in self?.event(line) }
                keyHint.follow(parent)
            }
            defer { keyHint.hide() }
            let pause = TimeInterval(max(0, UserDefaults.standard.integer(forKey: "FKTestKeyDelayMs"))) / 1000
            let until = Date().addingTimeInterval(pause)
            let hold = UserDefaults.standard.bool(forKey: "FKTestKeyHold")
            while step.ended == nil, hold ? !testKeyReleased : Date() < until {
                try? await Task.sleep(nanoseconds: 20_000_000)
            }
            if let e = step.ended { throw e }
            guard gen == generation else { throw FileKeyError("cancelled", "Stopped") }
            if UserDefaults.standard.bool(forKey: "FKTestKeyDecline") { throw FileKeyError("cancelled", "Cancelled (test hook)") }
            // FKTestKeyError: the sheet fails instead, as Apple's can: "noprf" (a passkey that can't give FileKey its
            // key), "unexpected" (an answer that isn't a passkey's), or an AuthenticationServices error number.
            switch UserDefaults.standard.string(forKey: "FKTestKeyError") {
            case "noprf"?: throw PasskeyClient.noPRF
            case "unexpected"?: throw PasskeyClient.unexpectedAnswer
            case let n?: if let code = Int(n) { throw NSError(domain: ASAuthorizationError.errorDomain, code: code) }
            case nil: break
            }
            // A sheet that offers just one passkey can only be answered by that one. A second input (the passkey
            // match check's control) gets a key of its own: SHA-256 of the test key and that input.
            let second = salt2.map { SymmetricKey(data: Data(SHA256.hash(data: prf + $0))) }
            if role == .usual, noteVia { notePasskeyVia(via) }
            return (PRFAssertion(first: SymmetricKey(data: prf), second: second, credentialID: credential, via: via), "test-hook")
        }
        #endif
        let a: PRFAssertion
        // A passkey FileKey knows is on a security key goes to the key alone. Any of the site's passkeys goes to
        // Apple's sheet (or a lock's quick look at this Mac's), with the security key plugged in (if any) watched
        // alongside it. One passkey on this Mac (the one setup just saved) is Apple's sheet's alone.
        let onKey = only != nil && (securityKey || savedOnSecurityKey.contains(only!))
        let what = keyTitle ?? "Security Key"
        do {
            if onKey, let only {
                a = try await keyOnly(step, for: what) { session in
                    try await self.keyAssertion(session, salt1: salt1, salt2: salt2, allow: [only], usual: role == .usual)
                }
            } else if only != nil {
                a = try await passkey.assert(rpId: namespace.rpId, salt1: salt1, salt2: salt2, only: only)
            } else {
                a = try await appleOrKey(step, generation: gen, for: what,
                                         apple: {
                                             try await self.passkey.assert(rpId: self.namespace.rpId, salt1: salt1, salt2: salt2, quickLook: quickLook)
                                         },
                                         key: { session in
                                             try await self.keyAssertion(session, salt1: salt1, salt2: salt2, allow: [], usual: role == .usual)
                                         })
            }
            if a.via != "security key", !passkey.lastAnswer.isEmpty { event("passkey-answer \(passkey.lastAnswer)") }
            if quickLook { event("quick-look answered sheet=\(passkey.quickLookSheet ?? "unseen")") }
        } catch {
            if !passkey.lastAnswer.isEmpty { event("passkey-answer \(passkey.lastAnswer)") }
            if quickLook { event("quick-look ended sheet=\(passkey.quickLookSheet ?? "none") \(errorTag(error))") }
            throw error
        }
        // Where the person's own passkey answered from, whatever it was asked for (a file request, a recovery code,
        // the match check, a backup key's setup). Not the backup key's own answers: that one is meant to be elsewhere.
        if role == .usual, noteVia { notePasskeyVia(a.via) }
        // Stopped, or out of time, while the sheet was open: drop the result.
        if let e = step.ended { throw e }
        guard gen == generation else { throw FileKeyError("cancelled", "Stopped") }
        return (a, a.via == "security key" ? "security-key" : "passkey")
    }

    /// Which test key answers a sheet in test builds: the usual one, or Set Up a Backup Key…'s backup key (its first
    /// touch, and the check after it). Real builds always ask the passkey sheet.
    enum TestKeyRole { case usual, backup, backupCheck }

    #if FILEKEY_TEST_HOOKS
    /// Test builds: a plain sheet on the window a passkey sheet would come down from, standing in for Apple's while
    /// the fixed test key answers. One still sliding away from the request before goes first, as AppKit would have
    /// it for Apple's. None if the step ends meanwhile (a stop, the time limit). Each says so in the log, so a
    /// check can tell its key step had the stand-in.
    private func testSheet(on parent: NSWindow?, for step: KeyStep) async -> NSWindow? {
        guard let parent else { return nil }
        var waits = 0
        while parent.attachedSheet != nil, waits < 100, step.ended == nil {
            waits += 1
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        guard step.ended == nil else { return nil }
        guard parent.attachedSheet == nil else {
            event("test-sheet skipped")
            return nil
        }
        let sheet = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 360, height: 140), styleMask: .titled, backing: .buffered, defer: true)
        sheet.isReleasedWhenClosed = false
        parent.beginSheet(sheet, completionHandler: nil)
        // Whether macOS has FileKey in front as it comes up, by the system's own account.
        event("test-sheet up front=\(NSWorkspace.shared.frontmostApplication?.processIdentifier == getpid() ? "yes" : "no")")
        return sheet
    }
    #endif

    /// A file request's own key: its turn at the sheet, then the identity. Throws if the request was stopped,
    /// cancelled, timed out or failed; nothing is written then.
    ///
    /// The first lock on this Mac goes through the setup window when its turn comes (an earlier request may have
    /// set FileKey up meanwhile): Create Passkey, then the new passkey's own sheet for this lock, or Use Existing
    /// Passkey and the usual sheet. After that, a lock first looks for a passkey on this Mac, which brings no sheet
    /// down when there's none (they were all deleted, say): then it goes through the setup window too, rather than
    /// to a sheet with nothing to pick. Once FileKey has seen its passkey answer from somewhere that look can't
    /// reach (a phone, a security key), a lock goes straight to the usual sheet. An unlock never goes to the setup
    /// window, nor looks first: only the passkey that locked a file opens it, wherever that passkey is.
    private func obtainKey(for urls: [URL], job: Job, mode: Mode, origin: Origin, generation gen: Int,
                           role: TestKeyRole = .usual) async throws -> RequestKey {
        do {
            let title = "\(mode == .lock ? "Encrypt" : "Decrypt") \(names(urls))"
            // The passkey a lock used, from a security key, goes first in the key's picker next time: only a lock's (an
            // unlock may be of a recovery file, opened with the backup key).
            func took(_ a: PRFAssertion) throws -> Identity {
                if mode == .lock, role == .usual { noteKeyPasskey(a) }
                return try Identity.fromPrf(a.first, namespace: namespace)
            }
            let (identity, via) = try await withKeyTurn(for: "\(mode == .lock ? "encrypting" : "decrypting") \(names(urls)), started \(origin.route)",
                                                        title: title, place: job.place, generation: gen) { step in
                // An unlock, or a lock once FileKey knows its passkey answers from elsewhere, or the lock after a no
                // on the look's sheet (the passkey wanted may not have been on it): the usual sheet, which offers any of
                // the site's passkeys, on this Mac, a phone or a security key.
                let afterNo = mode == .lock && passkeyReady && usualSheetNext
                if afterNo { usualSheetNext = false }
                if mode == .unlock || (passkeyReady && passkeyElsewhere) || afterNo {
                    let (a, tag) = try await ceremony(step, generation: gen, salt1: FK.prfInputSalt, test: role)
                    event("key via=\(tag) for=\(mode.rawValue)") // logged where the sheet answered, so each one stands for a touch
                    return (try took(a), a.via)
                }
                var noneHere = false
                if passkeyReady {
                    event("key-look")
                    do {
                        let (a, tag) = try await ceremony(step, generation: gen, salt1: FK.prfInputSalt, quickLook: true)
                        event("key via=\(tag) for=\(mode.rawValue)")
                        return (try took(a), a.via)
                    } catch let e as FileKeyError where e.code == PasskeyClient.noneHere.code {
                        // macOS's "none" can cross a stop, the time limit or a screen lock: those win.
                        if let ended = step.ended { throw ended }
                        guard gen == generation else { throw FileKeyError("cancelled", "Stopped") }
                        event("quick-look none")
                        noneHere = true
                    } catch where step.ended == nil && gen == generation && answeredNo(error) {
                        // A no on the look's sheet ends this lock as any no does; the next one gets the usual sheet.
                        usualSheetNext = true
                        event("key-look said-no")
                        throw error
                    }
                }
                job.setUp = true
                job.setupSession = takeSetupWindow()
                setupHoldsKey = true
                defer { setupHoldsKey = false }
                switch try await runSetup(firstLock: urls, step: step, generation: gen) {
                case .existing(let a, let tag):
                    event("key via=\(tag) for=\(mode.rawValue)")
                    // No passkey on this Mac a moment ago, yet one answered: it's where only the usual sheet reaches,
                    // so later locks go straight there.
                    if noneHere { markPasskeyElsewhere() }
                    return (try took(a), a.via)
                case .created(let made):
                    job.createdPasskey = made.credentialID
                    setupWindow.show(usingScreen(urls))
                    startTimeLimit(for: step)
                    let (a, tag) = try await ceremony(step, generation: gen, salt1: FK.prfInputSalt, only: made.credentialID, on: setupWindow.window)
                    event("key via=\(tag) only=new for=\(mode.rawValue)")
                    return (try took(a), a.via)
                }
            }
            markPasskeyReady()
            say("Passkey code \(identity.fingerprint.display), via \(via).")
            if job.setUp, setupOwner == job.setupSession {
                // A passkey created for this lock: the window stays for how it went. One the person had already:
                // it's done, and the lock goes on as any other does.
                if job.createdPasskey != nil { setupWindow.show(lockingScreen(urls)) } else { setupWindow.close(by: "key") }
            }
            let logger = self.logger
            return RequestKey(identity) { logger.debug("event key-dropped") }
        } catch {
            event("key-failed \(errorTag(error))")
            if gen == generation {
                let line = keyFailure(error, "Didn't \(mode.verb) \(names(urls))")
                say(line)
                // Cancel on the sheet isn't reported: whoever pressed it knows. Nor is anything after a passkey was
                // created for this lock: the setup window says it.
                if job.createdPasskey != nil {
                    setupFinished(job, wanted: urls, locked: [], failure: error)
                } else {
                    if job.setUp, setupOwner == job.setupSession { setupWindow.close(by: answeredNo(error) ? "cancel" : "failed") }
                    if !answeredNo(error) { reportLines([line]) }
                }
            }
            throw error
        }
    }

    // MARK: Security keys

    /// FileKey's own window for a USB security key, which Apple's sheet can't use (Sources/SecurityKey).
    private let keyPrompt = SecurityKeyPrompt()
    /// "Or touch your security key.", under Apple's sheet while a security key is watched alongside it.
    private let keyHint = SecurityKeyHint()

    /// Whether one security key is plugged in now, the one FileKey would watch alongside Apple's sheet: the setup and
    /// backup windows then say it can be touched instead. Test builds never look at real keys, so the suite reads the
    /// same words whatever is plugged in: FKTestKeyPlugged stands in for one.
    private var oneKeyPluggedIn: Bool {
        #if FILEKEY_TEST_HOOKS
        return UserDefaults.standard.bool(forKey: "FKTestKeyPlugged")
        #else
        return SecurityKeyFinder().devices.count == 1
        #endif
    }
    /// The security key ceremony in progress (watching the key alongside Apple's sheet, or the key alone), so a stop,
    /// the time limit or quitting can end it.
    private var keySession: SecurityKeySession?

    /// Whether the person has used the security key watched alongside Apple's sheet.
    @MainActor
    private final class WatchState {
        var touched = false
    }

    /// Thrown into Apple's sheet when the person uses the security key instead. Not a no.
    private static let switchedToKey = FileKeyError("security_key_chosen", "Used the security key instead")

    /// The passkey on a security key that answered as the person's own last time: first in the picker when the key
    /// has several of FileKey's. Kept in FileKey's preferences.
    private var lastKeyPasskey: Data? {
        get { UserDefaults.standard.string(forKey: "FKLastKeyPasskey").flatMap { Data(hex: $0) } }
        set { UserDefaults.standard.set(newValue?.hex, forKey: "FKLastKeyPasskey") }
    }

    /// The person's own passkey answered from a security key and was taken for a lock, or as the passkey to back up:
    /// it goes first in the key's picker next time. Only once taken (a backup key refused as the passkey to back up
    /// never is), never for an unlock (which may be of a recovery file, with the backup key), and never for a backup
    /// key.
    private func noteKeyPasskey(_ a: PRFAssertion) {
        if a.via == "security key", !a.credentialID.isEmpty { lastKeyPasskey = a.credentialID }
    }

    /// Ends the security key ceremony in progress, if there is one: a stop, the time limit, quitting.
    private func endKeySession(_ reason: String) {
        keySession?.cancel()
        keyHint.hide()
        if keyPrompt.isOpen { keyPrompt.close(by: reason) }
    }

    /// Apple's passkey sheet (`apple`), and alongside it the one security key plugged in, if there's one, watched
    /// with nothing shown until the person uses it (`key`). Then the sheet goes, the key's own steps show in FileKey's
    /// window with a whole time limit of their own, and the key answers. Whichever the person uses answers; with no
    /// key plugged in, it's just the sheet. A stop or the time limit ends both.
    private func appleOrKey<T>(_ step: KeyStep, generation gen: Int, for what: String,
                               apple: @escaping @MainActor () async throws -> T,
                               key: @escaping @MainActor (SecurityKeySession) async throws -> T) async throws -> T {
        // Looking for a key is quick, but it's IOKit's: off the main thread. A stop or the time limit meanwhile found
        // nothing to end yet, so it's looked for here, before either one starts.
        let keys = await Task.detached { SecurityKeyFinder().devices.count }.value
        if let ended = step.ended { throw ended }
        guard gen == generation else { throw FileKeyError("cancelled", "Stopped") }
        guard keySession == nil, keys == 1 else { return try await apple() }
        let session = SecurityKeySession(prompter: keyPrompt)
        session.watching = true
        keySession = session
        let state = WatchState()
        keyPrompt.title = what
        keyPrompt.event = { [weak self] line in self?.event(line) }
        keyPrompt.touched = { [weak self] in
            guard let self, !state.touched, step.ended == nil, gen == self.generation else { return }
            // The key wins only by ending Apple's request while it still waits. Apple's answered (or the person's Cancel
            // there) already: the key is let go, whatever came after.
            guard self.passkey.cancel(Self.switchedToKey) else {
                self.event("security-key touched-late")
                session.cancel()
                return
            }
            state.touched = true
            self.keyHint.hide()
            self.event("security-key touched")
            self.startTimeLimit(for: step)
        }
        keyPrompt.cancelled = { session.cancel() }
        event("security-key watch")
        // Apple's sheet says nothing of the key: FileKey's line under it does.
        keyHint.event = { [weak self] line in self?.event(line) }
        keyHint.follow(passkey.anchor)
        let watch = Task { @MainActor [weak self] in
            do {
                return try await key(session)
            } catch {
                // Over before anyone touched the key (one FileKey can't use, or nobody touched it in its time): touching
                // it does nothing now, so the line goes.
                if !state.touched, self?.keySession === session {
                    self?.keyHint.hide()
                    self?.event("security-key watch-ended \(self?.errorTag(error) ?? "")")
                }
                throw error
            }
        }
        defer {
            if keySession === session { keySession = nil }
            keyHint.hide()
            keyPrompt.touched = nil
            keyPrompt.cancelled = nil
        }
        let touched = { state.touched }
        do {
            let answer = try await apple()
            keyHint.hide()
            session.cancel()
            _ = await watch.result
            if keyPrompt.isOpen { keyPrompt.close(by: "sheet") }
            event("security-key let-go answered=sheet")
            return answer
        } catch {
            keyHint.hide()
            guard touched(), (error as? FileKeyError)?.code == Self.switchedToKey.code else {
                session.cancel()
                _ = await watch.result
                if keyPrompt.isOpen { keyPrompt.close(by: "sheet") }
                event("security-key let-go answered=\(errorTag(error)) \(session.log.joined(separator: "; "))")
                throw error
            }
            do {
                let answer = try await watch.value
                event("security-key answered \(session.log.joined(separator: "; "))")
                keyPrompt.close(by: "done")
                return answer
            } catch {
                event("security-key failed \(errorTag(error)) \(session.log.joined(separator: "; "))")
                keyPrompt.close(by: "failed")
                if let ended = step.ended { throw ended } // a stop or the time limit, not a no
                throw error
            }
        }
    }

    /// The security key alone, for a passkey FileKey knows is on one: FileKey's window shows what it needs from the
    /// start (plug it in, a touch, a fingerprint, the PIN).
    private func keyOnly<T>(_ step: KeyStep, for what: String, _ body: (SecurityKeySession) async throws -> T) async throws -> T {
        let session = SecurityKeySession(prompter: keyPrompt)
        keySession = session
        keyPrompt.title = what
        keyPrompt.event = { [weak self] line in self?.event(line) }
        keyPrompt.cancelled = { session.cancel() }
        event("security-key alone")
        defer {
            if keySession === session { keySession = nil }
            keyPrompt.cancelled = nil
        }
        do {
            let answer = try await body(session)
            event("security-key answered \(session.log.joined(separator: "; "))")
            keyPrompt.close(by: "done")
            return answer
        } catch {
            event("security-key failed \(errorTag(error)) \(session.log.joined(separator: "; "))")
            keyPrompt.close(by: "failed")
            if let ended = step.ended { throw ended }
            throw error
        }
    }

    /// A sign-in on the security key, settled on one passkey: the only one, or the one picked in FileKey's window,
    /// each shown with its passkey code (as filekey.app shows it) since names repeat. `usual`: the person's own
    /// passkey, so the one used last goes first (noted by noteKeyPasskey, once the answer is taken).
    private func keyAssertion(_ session: SecurityKeySession, salt1: Data, salt2: Data?, allow: [Data], usual: Bool) async throws -> PRFAssertion {
        let ns = namespace
        let answer = try await session.signInOne(rpId: ns.rpId, salt1: salt1, salt2: salt2, allow: allow,
                                                 preferred: usual ? lastKeyPasskey : nil, describe: { a in
            let code = (try? Identity.fromPrf(a.first, namespace: ns).fingerprint.display) ?? ""
            return "\(a.name ?? "Passkey") · \(code)"
        })
        savedOnSecurityKey.insert(answer.credentialID)
        return PRFAssertion(first: answer.first, second: answer.second, credentialID: answer.credentialID, via: "security key")
    }

    /// A new passkey: Apple's save sheet, with the security key plugged in (if any) watched alongside it, so a touch
    /// saves it on the key instead. `prfSalt`: ask Apple's sheet for its key at the save too (a backup key); a
    /// security key gives its key only at a sign-in afterwards.
    private func createPasskey(_ step: KeyStep, generation gen: Int, name: String, for what: String,
                               prfSalt: Data? = nil) async throws -> CreatedPasskey {
        let made = try await appleOrKey(step, generation: gen, for: what, apple: {
            try await self.passkey.create(rpId: self.namespace.rpId, name: name, prfSalt: prfSalt)
        }, key: { session in
            let c = try await session.create(rpId: self.namespace.rpId, name: name)
            return CreatedPasskey(credentialID: c.credentialID, name: name, via: "security key", prf: c.prf)
        })
        if made.via == "security key" {
            event("passkey-answer save kind=security-key prf=\(made.prf ? "supported" : "none") key=no")
        } else {
            event("passkey-answer \(passkey.lastAnswer)")
        }
        event("passkey-saved via=passkey prf=\(made.prf ? "yes" : "no")")
        return made
    }

    // MARK: Welcome

    /// FileKey has had its first launch on this Mac: the welcome window was shown, or wasn't needed. Kept in
    /// FileKey's preferences.
    private var welcomed: Bool { UserDefaults.standard.bool(forKey: "FKWelcomed") }

    private func skipWelcome(for why: String) {
        UserDefaults.standard.set(true, forKey: "FKWelcomed")
        event("welcome skipped for=\(why)")
    }

    /// A moment after the first launch: the welcome window, which says where FileKey is (otherwise a launch shows
    /// only a menu bar icon) and how to lock and unlock. Once only: shown, it counts as seen. Not if anything of
    /// FileKey's began meanwhile (a pick from its menu, say), which it would get in the way of.
    ///
    /// It doesn't push FileKey to the front: a double-click on FileKey makes it the active app as it launches, so
    /// the window comes up in front with the keyboard; if the person has moved on to another app since, macOS
    /// keeps that one active, and the window shows on top without taking the keyboard from it (a click on it
    /// brings FileKey forward).
    ///
    /// The checks and the window going up happen in one go, with nothing in between (`ask` shows the window before
    /// it waits), so a request can't slip in after the checks and find no window to close.
    private func welcome() async {
        guard !welcomed, !quitting else { return }
        let busy = !jobs.isEmpty || keyBusy || sheetAnchor.isUp || chooser != nil || showingRecovery || recoveryEntryBusy
            || NSApp.windows.contains { $0.isVisible && $0.styleMask.contains(.titled) && !$0.isSheet }
        guard !busy else { return skipWelcome(for: "busy") }
        UserDefaults.standard.set(true, forKey: "FKWelcomed")
        event("welcome active=\(NSApp.isActive ? "yes" : "no")")
        if await welcomeWindow.ask(welcomeScreen()) == .ok {
            welcomeWindow.close(by: "ok")
        } // otherwise closed already: its close button, a request, or quitting
    }

    /// The welcome window's one screen, laid out as macOS's own welcome windows are, with no gray line under the
    /// headline: a row each for encrypting, decrypting and where FileKey is (otherwise a launch shows only a menu
    /// bar icon). It's the first thing someone new to FileKey reads. The user's own words.
    private func welcomeScreen() -> PasskeySetupWindow.Screen {
        .init(state: "welcome", title: "Welcome to FileKey",
              headline: "Welcome to FileKey",
              detail: "",
              buttons: [.init(title: "Let's Go", choice: .ok, role: .preferred)],
              centered: true,
              rows: [.init(symbol: "lock.doc", title: "Right-click any file or folder to encrypt",
                           text: "In Finder, choose “Encrypt with FileKey”."),
                     .init(symbol: "cursorarrow.click.2", title: "Double-click to decrypt",
                           text: "Only you can open it."),
                     .init(symbol: "menubar.arrow.up.rectangle", title: "Find us up top",
                           text: "Look for the little lock in your menu bar.")])
    }

    // MARK: Passkey setup

    /// FileKey on this Mac has a passkey to lock with: one answered a sheet here, or the setup window created one.
    /// Until then a lock opens the setup window first. Kept in FileKey's preferences.
    private var passkeyReady: Bool { UserDefaults.standard.bool(forKey: "FKPasskeyReady") }

    private func markPasskeyReady() {
        guard !passkeyReady else { return }
        UserDefaults.standard.set(true, forKey: "FKPasskeyReady")
        event("passkey-ready")
    }

    /// FileKey's passkey answers from somewhere a look for one on this Mac can't reach: a phone, a security key,
    /// or a password manager that only the usual sheet lists. Then a lock goes straight to the usual sheet,
    /// rather than looking first and sending the person to the setup window when nothing turns up here (that look
    /// offers this Mac's passkeys alone). Kept in FileKey's preferences, and never cleared: without it, a lock
    /// only looks first.
    private var passkeyElsewhere: Bool { UserDefaults.standard.bool(forKey: "FKPasskeyElsewhere") }

    private func markPasskeyElsewhere() {
        guard !passkeyElsewhere else { return }
        UserDefaults.standard.set(true, forKey: "FKPasskeyElsewhere")
        event("passkey-elsewhere")
    }

    /// The person's own passkey answered from a phone or a security key: one this Mac doesn't hold.
    private func notePasskeyVia(_ via: String) {
        if via == "phone or tablet (QR)" || via == "security key" { markPasskeyElsewhere() }
    }

    /// A no on a lock's look at this Mac's passkeys: the next lock gets the usual sheet instead, since the passkey
    /// wanted may be on a phone or a security key, which the look doesn't offer. Once only, and not kept past
    /// quitting: a passkey that answers from elsewhere then keeps the note above.
    private var usualSheetNext = false

    /// A setup starts: the setup window is its own from now until it closes or another setup takes it.
    private func takeSetupWindow() -> Int {
        setupCount += 1
        setupOwner = setupCount
        return setupCount
    }

    /// The setup window's answer: a passkey it created (its key comes from a sheet of its own after), or the key
    /// from a passkey the person had already.
    private enum SetupResult {
        case created(CreatedPasskey)
        case existing(PRFAssertion, String)
    }

    private static let setupCancelled = Wording.setupCancelled

    /// The setup window, inside a passkey step: the first screen, then whatever each press leads to, until a
    /// passkey is created, or (for a first lock) an existing one answers. No time limit while the window waits for
    /// a press; each passkey sheet gets one of its own. Cancel on a sheet comes back to the first screen, and a
    /// passkey that couldn't be created shows why, with Try Again. A stop, or a sheet's time running out, ends it.
    /// `firstLock` names the files a first lock is for; without them, it's Create Passkey… from the menu.
    private func runSetup(firstLock urls: [URL]?, step: KeyStep, generation gen: Int) async throws -> SetupResult {
        let first = urls.map(chooseScreen) ?? offerScreen()
        // The name box starts with the usual name, and an emptied box means that name.
        var (usual, number) = newPasskeyName
        setupWindow.startName(usual)
        var screen = first
        while true {
            // A stop, the time limit or a screen lock that came meanwhile ends it before anything more shows.
            if let e = step.ended { throw e }
            guard gen == generation else { throw FileKeyError("cancelled", "Stopped") }
            // A save that went through took its number (one saved where it can't make FileKey's key, say), so the
            // usual name moves on to the next: in the box too, unless the person typed a name of their own.
            let next = newPasskeyName
            if next.name != usual {
                setupWindow.moveName(from: usual, to: next.name)
                (usual, number) = next
            }
            pauseTimeLimit(for: step)
            let choice = await setupWindow.ask(screen)
            event("setup choice=\(choice.rawValue)")
            if let e = step.ended { throw e }
            guard gen == generation else { throw FileKeyError("cancelled", "Stopped") }
            // The person said no on a sheet: not a stop, nor its time running out.
            let saidNo = { (error: Error) in step.ended == nil && gen == self.generation && self.answeredNo(error) }
            switch choice {
            case .existing where urls != nil:
                setupWindow.show(existingScreen())
                startTimeLimit(for: step)
                do {
                    let (a, tag) = try await ceremony(step, generation: gen, salt1: FK.prfInputSalt, on: setupWindow.window)
                    return .existing(a, tag)
                } catch where saidNo(error) {
                    screen = first
                }
            case .create, .again:
                let typed = setupWindow.passkeyName
                setupWindow.show(savingScreen(firstLock: urls != nil))
                startTimeLimit(for: step)
                do {
                    return .created(try await register(step, generation: gen, name: typed.isEmpty ? usual : typed, number: number))
                } catch where saidNo(error) {
                    screen = first
                } catch where step.ended == nil && gen == generation {
                    event("passkey-create-failed \(errorTag(error))")
                    // One saved where it can't make FileKey's key was still made: the line says that instead.
                    say((error as? FileKeyError)?.code == "no_prf" ? errorSentence(error) : "Couldn't create a passkey. \(errorSentence(error))")
                    screen = failedScreen(error, firstLock: urls != nil)
                }
            default:
                throw FileKeyError("cancelled", Self.setupCancelled)
            }
        }
    }

    /// The passkey sheet that saves a new passkey, from the setup window, or in test builds a stand-in for it: a
    /// plain sheet, an optional pause (FKTestCreateDelayMs, or FKTestKeyHold until key-release), then the answer
    /// FKTestCreateResult names (ok, cancel, no-prf, fail, or late: saved, though a stop came first). Its answer counts
    /// only if nothing ended the step meanwhile, but a passkey it saved is FileKey's to lock with either way. `name` is
    /// what passkey pickers will call it; `number` is the number in the usual name, noted as soon as the save succeeds
    /// (even if a stop comes after, or the passkey can't make FileKey's key), so the next passkey's name never repeats
    /// it.
    private func register(_ step: KeyStep, generation gen: Int, name: String, number: Int) async throws -> CreatedPasskey {
        passkey.anchor = setupWindow.window
        var made: CreatedPasskey
        #if FILEKEY_TEST_HOOKS
        if UserDefaults.standard.string(forKey: "FKTestPRFHex") != nil {
            testKeyReleased = false
            let parent = setupWindow.window
            let stand = await testSheet(on: parent, for: step)
            defer { if let stand { parent.endSheet(stand) } }
            let pause = TimeInterval(max(0, UserDefaults.standard.integer(forKey: "FKTestCreateDelayMs"))) / 1000
            let until = Date().addingTimeInterval(pause)
            let hold = UserDefaults.standard.bool(forKey: "FKTestKeyHold")
            let answer = UserDefaults.standard.string(forKey: "FKTestCreateResult") ?? "ok", late = answer == "late"
            while late || step.ended == nil, hold ? !testKeyReleased : Date() < until {
                try? await Task.sleep(nanoseconds: 20_000_000)
            }
            if !late {
                if let e = step.ended { throw e }
                guard gen == generation else { throw FileKeyError("cancelled", "Stopped") }
            }
            switch answer {
            case "cancel": throw FileKeyError("cancelled", "Cancelled (test hook)")
            case "fail": throw FileKeyError("failed", "The test stand-in failed")
            case let result:
                made = CreatedPasskey(credentialID: try secureRandom(16), name: name, via: "the test stand-in", prf: result != "no-prf")
            }
            event("passkey-saved via=test-hook prf=\(made.prf ? "yes" : "no") id=\(made.credentialID.hex)")
        } else {
            made = try await createPasskey(step, generation: gen, name: name, for: setupWindow.window.title)
        }
        #else
        made = try await createPasskey(step, generation: gen, name: name, for: setupWindow.window.title)
        #endif
        notePasskeyNumber(number)
        guard made.prf else {
            throw FileKeyError("no_prf", made.via == "phone or tablet (QR)"
                               ? "Your passkey was saved on that phone or tablet, but it doesn't work with FileKey"
                               : "Your passkey was saved, but it doesn't work with FileKey")
        }
        markPasskeyReady()
        // Saved on a phone or a security key: not on this Mac for a lock's look to find.
        if made.via == "security key" { savedOnSecurityKey.insert(made.credentialID) }
        if made.via == "phone or tablet (QR)" || made.via == "security key" { markPasskeyElsewhere() }
        say("Created a passkey, via \(made.via).")
        guard step.ended != nil || gen != generation else { return made }
        // Its step ended while it was being saved, but there it is. After sleep, a screen lock or the time limit, no
        // window says any more what losing it means.
        step.savedAnyway = true
        if gen == generation || lastStop == .sleep || lastStop == .screen {
            say(Self.newPasskeyNote)
            reportLines([Self.newPasskeyNote], keep: true)
        }
        throw step.ended ?? FileKeyError("cancelled", "Stopped")
    }

    /// The name a new passkey gets unless the person types another in the setup window's name box, and its number.
    /// FileKey counts the passkeys it saves here: the first is plain "FileKey" (filekey.app names its first one so
    /// too), then "FileKey 2", "FileKey 3" and so on, so one made later never looks the same as another. With none
    /// saved here yet but a passkey that already works (from filekey.app or another Mac), the first is "FileKey 2".
    /// No date: the name shows in passkey lists and on security keys, where a date would tell anyone who sees it
    /// when the passkey was made.
    private var newPasskeyName: (name: String, number: Int) {
        // A number no one could have reached (an edited setting) counts as none rather than overflow.
        let last = UserDefaults.standard.integer(forKey: "FKPasskeyNumber")
        if (1..<99_999).contains(last) { return ("FileKey \(last + 1)", last + 1) }
        return passkeyReady ? ("FileKey 2", 2) : ("FileKey", 1)
    }

    /// The number in the usual name of the passkey just saved here ("FileKey 2" is 2; plain "FileKey", the first, is
    /// 1), whatever it was called in the end, so the next one's name goes on from it. Kept in FileKey's preferences.
    private func notePasskeyNumber(_ number: Int) {
        UserDefaults.standard.set(number, forKey: "FKPasskeyNumber")
    }

    /// The first lock is over: the setup window says how it went and offers the new passkey's recovery code. It
    /// stays until Done or Show Recovery Code…; the request itself is finished. `locked` names the locked copies;
    /// `failure` is why the key step failed, if it did.
    private func setupFinished(_ job: Job, wanted urls: [URL], locked: [String], failure: Error?) {
        guard let id = job.createdPasskey, setupWindow.isOpen, setupOwner == job.setupSession else { return }
        let screen = readyScreen(wanted: urls, locked: locked, failure: failure)
        let session = job.setupSession
        let firstLocked = job.firstLocked
        Task { await offerRecoveryCode(screen, for: id, session: session, checkFile: firstLocked) }
    }

    /// The last screen of a setup that created a passkey: Done, or Show Recovery Code… for that passkey. Only while
    /// the window is still that setup's: a stop, a screen lock or quitting may have closed it meanwhile, or another
    /// setup taken it.
    private func offerRecoveryCode(_ screen: PasskeySetupWindow.Screen, for id: Data, session: Int, checkFile: URL? = nil) async {
        guard setupOwner == session, setupWindow.isOpen else { return }
        let choice = await setupWindow.ask(screen)
        event("setup choice=\(choice.rawValue)")
        // Closed meanwhile (it's no one's then), or taken by another setup, which keeps it.
        guard setupOwner == session else { return }
        // The recovery code's request first: it keeps the front for its sheet, which the window closing would
        // otherwise hand back to the app before.
        if choice == .recovery { revealRecoveryCode(only: id) }
        // Set Up a Backup Key… with the new passkey (its sheet offers just it) and a file it just encrypted.
        if choice == .backup { startBackupKey(checkFile: checkFile, mainID: id) }
        setupWindow.close(by: choice.rawValue)
    }

    /// A Create Passkey… from the menu that hasn't finished. It may still be waiting its turn at the passkey, behind
    /// another request's sheet, with its window not up yet.
    private var menuSetupPending = false

    /// Create Passkey… in the menu: the setup window offers a passkey (asking first, if FileKey already has one,
    /// whether another is wanted), and the save sheet comes down from it. Then it offers the recovery code. While
    /// the window is open, this brings it forward instead, and while one is still waiting its turn, it does nothing
    /// more (a second would take the window from the first, recovery code and all).
    @objc private func createPasskeyFromMenu() {
        if setupWindow.isOpen { return setupWindow.bringForward() }
        if menuSetupPending { return event("setup already-waiting") }
        menuSetupPending = true
        let gen = generation
        Task {
            defer { menuSetupPending = false }
            var session = -1
            var turn: KeyStep?
            do {
                let made = try await withKeyTurn(for: "creating a passkey", title: "Create Passkey", generation: gen) { step in
                    turn = step
                    session = takeSetupWindow()
                    setupHoldsKey = true
                    defer { setupHoldsKey = false }
                    guard case .created(let made) = try await runSetup(firstLock: nil, step: step, generation: gen) else {
                        throw FileKeyError("cancelled", Self.setupCancelled)
                    }
                    return made
                }
                await offerRecoveryCode(madeScreen(made), for: made.credentialID, session: session)
            } catch {
                event("setup-failed \(errorTag(error))")
                if gen == generation, setupOwner == session { setupWindow.close(by: answeredNo(error) ? "cancel" : "failed") }
                // Saved just as it was ended: there is a new passkey, so nothing says there isn't.
                if turn?.savedAnyway == true { return }
                if gen == generation {
                    let line = keyFailure(error, "Didn't create a passkey")
                    say(line)
                    if !answeredNo(error) { reportLines([line]) }
                } else {
                    let line = Wording.stoppedLine(lastStop, "creating a passkey")
                    say(line)
                    if lastStop == .sleep || lastStop == .screen { reportLines([line], keep: true) }
                }
            }
        }
    }

    // The setup window's screens. Plain words: this is the first thing someone new to FileKey reads.

    private static let setupTitle = "Set Up FileKey"
    private static let createTitle = "Create Passkey"

    /// The verb for what didn't happen, to go with `names(urls)`.
    private func wasWere(_ urls: [URL]) -> String { urls.count == 1 ? "wasn't" : "weren't" }

    private func chooseScreen(_ urls: [URL]) -> PasskeySetupWindow.Screen {
        .init(state: "choose", title: Self.setupTitle,
              headline: "Create a passkey to encrypt files",
              detail: "",
              note: "If you've used FileKey before, use that passkey instead. A new one won't open your old files.",
              buttons: [.init(title: "Use Existing Passkey", choice: .existing, role: .leading),
                        .init(title: "Cancel", choice: .cancel, role: .cancel),
                        .init(title: "Create Passkey", choice: .create, role: .preferred)],
              showsName: true)
    }

    private func offerScreen() -> PasskeySetupWindow.Screen {
        guard passkeyReady else {
            return .init(state: "offer", title: Self.createTitle,
                         headline: "Create a passkey",
                         detail: "",
                         note: "If you've used FileKey before, you don't need a new one. Pick that passkey when you encrypt.",
                         buttons: [.init(title: "Cancel", choice: .cancel, role: .cancel),
                                   .init(title: "Create Passkey", choice: .create, role: .preferred)],
                         showsName: true)
        }
        return .init(state: "another", title: Self.createTitle,
                     headline: "Create another passkey?",
                     detail: "Most people need just one. A new passkey won't open files you've already encrypted.",
                     buttons: [.init(title: "Cancel", choice: .cancel, role: .cancel),
                               .init(title: "Create Passkey", choice: .create, role: .preferred)],
                     showsName: true)
    }

    private func existingScreen() -> PasskeySetupWindow.Screen {
        .init(state: "existing", title: Self.setupTitle,
              headline: "Use your passkey",
              detail: oneKeyPluggedIn ? "Choose it in the passkey window, or touch your security key."
                                      : "Choose it in the passkey window. One on your phone works too.",
              buttons: chooseButtons, waiting: true)
    }

    private var chooseButtons: [PasskeySetupWindow.Button] {
        [.init(title: "Use Existing Passkey", choice: .existing, role: .leading),
         .init(title: "Cancel", choice: .cancel, role: .cancel),
         .init(title: "Create Passkey", choice: .create, role: .preferred)]
    }

    private func savingScreen(firstLock: Bool) -> PasskeySetupWindow.Screen {
        .init(state: "saving", title: firstLock ? Self.setupTitle : Self.createTitle,
              headline: "Save your new passkey",
              detail: oneKeyPluggedIn ? "Save it in the passkey window, or touch your security key to save it there."
                                      : "Save it in the passkey window.",
              buttons: firstLock ? chooseButtons : [.init(title: "Cancel", choice: .cancel, role: .cancel),
                                                    .init(title: "Create Passkey", choice: .create, role: .preferred)],
              waiting: true, showsName: true)
    }

    private func failedScreen(_ error: Error, firstLock: Bool) -> PasskeySetupWindow.Screen {
        // Saved, but it can't make FileKey's key.
        let saved = (error as? FileKeyError)?.code == "no_prf"
        let detail: String
        if saved {
            detail = "\(errorSentence(error)) Try again and save it in Apple's Passwords app. You can delete the one you just saved."
        } else {
            detail = "The passkey wasn't saved. \(errorSentence(error))"
        }
        var buttons: [PasskeySetupWindow.Button] = [.init(title: "Cancel", choice: .cancel, role: .cancel),
                                                    .init(title: "Try Again", choice: .again, role: .preferred)]
        if firstLock { buttons.insert(.init(title: "Use Existing Passkey", choice: .existing, role: .leading), at: 0) }
        return .init(state: "failed", title: firstLock ? Self.setupTitle : Self.createTitle,
                     headline: saved ? "This passkey can't be used" : "Couldn't create a passkey", detail: detail, buttons: buttons, showsName: true)
    }

    private func usingScreen(_ urls: [URL]) -> PasskeySetupWindow.Screen {
        .init(state: "using", title: Self.setupTitle,
              headline: "Passkey created",
              detail: "Now use it to encrypt \(names(urls)).",
              buttons: doneButtons, waiting: true)
    }

    private func lockingScreen(_ urls: [URL]) -> PasskeySetupWindow.Screen {
        .init(state: "locking", title: Self.setupTitle,
              headline: "Passkey created",
              detail: "Encrypting \(names(urls))…",
              buttons: doneButtons, waiting: true)
    }

    private var doneButtons: [PasskeySetupWindow.Button] {
        [.init(title: "Show Recovery Code…", choice: .recovery),
         .init(title: "Done", choice: .done, role: .preferred)]
    }

    private static let recoveryNote = "If you lose this passkey, you'll need its recovery code to open your files."

    /// How the first lock went, after its passkey was created.
    private func readyScreen(wanted urls: [URL], locked: [String], failure: Error?) -> PasskeySetupWindow.Screen {
        let n = urls.count
        let headline: String
        var detail: String
        if let failure {
            headline = "Your passkey is ready"
            detail = keyFailure(failure, "Your new passkey is saved, but \(names(urls)) \(wasWere(urls)) encrypted")
        } else if locked.isEmpty {
            headline = "Your passkey is ready"
            detail = "Your new passkey is saved, but \(names(urls)) \(wasWere(urls)) encrypted. The other FileKey window says why."
        } else if locked.count < n {
            // Not a word about deleting originals: one that didn't lock may be the only copy of what's in it.
            headline = "Your passkey is ready"
            detail = "Encrypted \(locked.count) of \(n) items. The other FileKey window says why the rest weren't."
        } else {
            headline = "Encrypted with your new passkey"
            if n == 1, let copy = locked.first {
                detail = "“\(copy)” is next to the original."
            } else {
                detail = "Each encrypted copy ends in .filekey and is next to its original."
            }
        }
        return .init(state: "ready", title: Self.setupTitle, headline: headline, detail: detail, note: Self.backupNote,
                     buttons: [.init(title: "Set Up a Backup Key…", choice: .backup, role: .leading)] + doneButtons)
    }

    // Sentences never name a button or menu item with its "…": that's for the button itself (as Apple writes them).
    private static let backupNote = "If you lose this passkey, you'll need a backup key or its recovery code to open your files."
    /// The same for the progress window, when sleep or a screen lock closed the setup window (`stopAll`).
    private static let newPasskeyNote = "If you lose your new passkey, you'll need a backup key or its recovery code to open your files. Both are under Recovery in the FileKey menu."

    /// Create Passkey… is done.
    private func madeScreen(_ made: CreatedPasskey) -> PasskeySetupWindow.Screen {
        .init(state: "ready", title: Self.createTitle,
              headline: "Your passkey is ready",
              detail: "It's called “\(made.name)”.",
              note: Self.recoveryNote, buttons: doneButtons)
    }

    /// A Decrypt with Recovery Code… request's key: the code the person types or pastes in its window, which
    /// checks it against these files first. Throws if they cancel, a stop closes the window, or another request
    /// is already waiting for a code; nothing is written then. There's no time limit: typing 24 words takes a
    /// while, and the window holds no key until the code is whole.
    private func obtainRecoveryKey(for urls: [URL], job: Job, generation gen: Int) async throws -> RequestKey {
        if let preset = job.preset {
            // It has its code already: FileKey is checking the files again, against that.
            job.state = .checking
            refreshBusy()
            return try await presetRecoveryKey(preset, for: urls, session: job.presetSession, cancel: job.cancel, generation: gen)
        }
        do {
            guard !recoveryEntryBusy else {
                throw FileKeyError("busy", "the recovery code window is open for other files. Finish or cancel it first")
            }
            recoveryEntryBusy = true
            defer { recoveryEntryBusy = false }
            // This request now waits in its own window, so the progress window has nothing more of it to show.
            refreshBusy()
            closeProgressWindowIfDone()
            event("recovery-entry shown")
            let identity = try await recoveryEntry.ask(files: urls, names: names(urls), namespace: namespace)
            guard gen == generation else { throw FileKeyError("cancelled", "Stopped") }
            event("key via=recovery-code")
            say("Recovery code for passkey code \(identity.fingerprint.display).")
            let logger = self.logger
            return RequestKey(identity) { logger.debug("event key-dropped") }
        } catch {
            event("key-failed \(errorTag(error))")
            if gen == generation {
                let cancelled = (error as? FileKeyError)?.code == "cancelled"
                let why = cancelled ? "the recovery code window was closed" : describePasskeyError(error).trimmingCharacters(in: CharacterSet(charactersIn: "."))
                let line = "Didn't decrypt \(names(urls)) because \(why)."
                say(line)
                // Cancel isn't reported: whoever pressed it knows. What else gets here (another request already
                // waiting for a code) refuses a request just made, in full, so the progress window comes forward.
                if !cancelled { reportLines([line], present: true) }
            }
            throw error
        }
    }

    /// How long a passkey sheet may stay open with no answer before FileKey closes it.
    private var keyTimeLimit: TimeInterval {
        #if FILEKEY_TEST_HOOKS
        let ms = UserDefaults.standard.integer(forKey: "FKTestKeyTimeoutMs")
        if ms > 0 { return TimeInterval(ms) / 1000 }
        #endif
        return 60
    }

    /// Start the time limit for what `step` waits for now (Continue, a sheet), a whole one, in place of any
    /// running for it.
    private func startTimeLimit(for step: KeyStep) {
        step.round += 1
        let round = step.round
        let limit = keyTimeLimit
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(limit * 1_000_000_000))
            guard let self, self.keyStep === step, step.ended == nil, step.round == round else { return }
            let waited = self.waitingForContinue === step
            let late = FileKeyError("timeout", !waited ? "No answer in time"
                                    : self.continueClicked === step ? Self.neverInFront : Self.continueNotClicked)
            step.ended = late
            self.passkey.cancel(late)
            self.endKeySession("timeout")
            self.event("key-timeout")
        }
    }

    /// No time limit while the setup window waits for a press: reading it takes as long as it takes. The next
    /// sheet starts one of its own.
    private func pauseTimeLimit(for step: KeyStep) { step.round += 1 }

    /// Why a key step ended without a key, in words (Wording.keyFailure); `what` says what didn't happen.
    private func keyFailure(_ error: Error, _ what: String) -> String { Wording.keyFailure(error, what, limit: keyTimeLimit) }

    private func errorSentence(_ error: Error) -> String { Wording.errorSentence(error) }

    /// The answer on the sheet was no (or, in test builds, the stand-in's was), so whoever answered knows.
    private func answeredNo(_ error: Error) -> Bool {
        passkeyWasCancelled(error) || (error as? FileKeyError)?.code == "cancelled"
    }

    /// The progress window's title and its line at the bottom while a passkey sheet is open: what that sheet is
    /// for, how the request was made, and how many requests wait behind it. Apple's sheet can't show any of it.
    /// They show only while the window is up (Continue, or a sheet that came down from it); a sheet that appears on
    /// its own goes without them, and the Logs window keeps what each request was.
    private func showKeyRequest() {
        refreshBusy()
        guard let what = keyRequest else {
            leaveDockSoon()
            progressWindow.setTitle(nil)
            progressWindow.showRequest(nil)
            showWaitingReport()
            closeProgressWindowIfDone()
            return
        }
        let over = keyStep?.ended != nil
        progressWindow.setTitle(over ? nil : keyTitle)
        progressWindow.showRequest(over ? nil : Wording.requestLine(what, waiting: keyLine.count, needsContinue: waitingForContinue != nil))
    }

    // MARK: The progress window

    /// Whether the progress window has nothing left to show: no sheet open, no request in progress (but for any
    /// waiting for a recovery code, in their own window) and nothing to report.
    private var progressIdle: Bool { keyRequest == nil && !progressBusy && report.isEmpty }

    /// A passkey sheet is open or on its way (or waiting in line), or the window a sheet came down from hasn't gone
    /// yet. The progress window doesn't come up for a report or for progress meanwhile, unless it's up already:
    /// that waits until the sheet is done, so the sheet appears on its own and keeps the keyboard.
    private var sheetUnderway: Bool { keyBusy || sheetAnchor.isUp }

    /// Bring the progress window forward, and FileKey with it, on the screen in use.
    private func presentProgressWindow() {
        progressCloser?.cancel()
        progressCloser = nil
        let was = progressWindow.isOpen
        progressWindow.present()
        if !was { event("progress-window shown") }
        // Nothing in it (whatever it was brought forward for ended meanwhile): it goes again, as an idle one does.
        closeProgressWindowIfDone()
    }

    /// Lines for the progress window's report: what didn't happen. With `present`, the window comes forward for
    /// them (a request just made, refused in full). With `afterSheet`, the rest of their request's files go on to a
    /// passkey sheet, which comes first, on its own; the lines show once it's done. Otherwise the window comes
    /// forward only while FileKey is the front app. While a sheet is underway, the window waits for it to be done
    /// (`showWaitingReport`), unless it's up already. Either way, if FileKey is still in the background when the
    /// lines would show (a moment later, for `present` and `afterSheet`), its Dock icon gets a badge until it
    /// comes forward.
    private func reportLines(_ lines: [String], keep: Bool = false, present: Bool = false, afterSheet: Bool = false) {
        reportLines(lines.map { ReportLine(text: $0, keep: keep) }, present: present, afterSheet: afterSheet)
    }

    private func reportLines(_ lines: [ReportLine], present: Bool = false, afterSheet: Bool = false) {
        guard !lines.isEmpty else { return }
        report += lines
        progressWindow.showReport(report.map(\.text))
        refreshBusy()
        if !sheetUnderway {
            if present {
                presentProgressWindow()
            } else if !afterSheet, NSApp.isActive, !progressWindow.isOpen {
                presentProgressWindow()
            }
        }
        if present || afterSheet {
            noteIfUnseenSoon(lines.map(\.text))
        } else {
            for line in lines { noteIfUnseen(line.text) }
        }
    }

    /// No passkey sheet is underway any more: lines the report holds that nobody has seen (they came during the
    /// sheet, or just before it) show now, in the window brought forward while FileKey is the front app, or behind
    /// a badge on its Dock icon while it isn't.
    private func showWaitingReport() {
        guard !sheetUnderway, !report.isEmpty, !progressWindow.isOpen else { return }
        if NSApp.isActive {
            presentProgressWindow()
        } else {
            for line in report.map(\.text) where !unseen.contains(line) { noteIfUnseen(line) }
        }
    }

    /// The person pressed OK or closed the progress window: what it reported has been seen. OK puts the window
    /// away unless something has started since.
    private func reportSeen(by how: String) {
        report = []
        unseen = []
        unseenBatch += 1
        NSApp.dockTile.badgeLabel = nil
        progressWindow.showReport([])
        refreshBusy()
        if how == "close" {
            progressCloser?.cancel()
            progressCloser = nil
            // Closed while work goes on: it stays closed for the requests there are now, however long they take
            // (Show Progress in the menu brings it back).
            for job in jobs.values { job.progressWindowAsked = true }
            event("progress-window hidden by=close")
        } else if progressIdle, progressWindow.isOpen {
            progressCloser?.cancel()
            progressCloser = nil
            progressWindow.putAway()
            event("progress-window hidden by=\(how)")
        }
        handBackFront()
        leaveDockSoon()
    }

    /// The progress window closes by itself once nothing is left in it. A moment later, so that a sheet on its
    /// way out goes first and a request right behind this one finds the window still up. A window with a sheet
    /// still on it stays open.
    private func closeProgressWindowIfDone() {
        guard progressIdle else { return }
        // Closed by the person while work went on: now that it's done, the keyboard goes back.
        guard progressWindow.isOpen else { return handBackFront() }
        guard progressCloser == nil else { return }
        progressCloser = Task { [weak self] in
            for _ in 0..<20 {
                try? await Task.sleep(nanoseconds: 300_000_000)
                guard let self, !Task.isCancelled else { return }
                guard self.progressWindow.isOpen, self.progressIdle else {
                    self.progressCloser = nil
                    return
                }
                if self.progressWindow.window.attachedSheet == nil {
                    self.progressCloser = nil
                    self.progressWindow.putAway()
                    self.event("progress-window hidden by=auto")
                    self.handBackFront()
                    return
                }
            }
            self?.progressCloser = nil
        }
    }

    /// Once FileKey is done (a sheet that appeared on its own gone and its work finished; the progress window put
    /// away with nothing left to do, or closed by the person, since work can go on without it; the setup window
    /// gone; a recovery code's window or the welcome window closed by the person), the app the person was in
    /// before FileKey came forward gets the keyboard back, as it does when any app's panel closes. Otherwise
    /// FileKey would stay the active app with no window, and typing meant for that app would go nowhere until it
    /// was clicked. Only while FileKey is still the active app (if the person went to another app meanwhile, that
    /// one keeps the keyboard), with no sheet open, waiting or on its way out, nothing to report, no other FileKey
    /// window up or on its way (Logs, a recovery code's window, the welcome window, the updates window, the file
    /// chooser), and no request still checking its files or waiting for its key: that one wants FileKey in front
    /// for its sheet next, and its own end gives the keyboard back (work going on by itself doesn't count). A
    /// sheet doesn't count by itself, one still sliding away included: the window it hangs from does. The app
    /// before may be a menu bar app with a window of its own; not the login window, though, which comes and goes
    /// with a lock.
    /// An app the keyboard can go back to: still running, one that can be in front, and not the login window.
    private func canTakeFront(_ app: NSRunningApplication) -> Bool {
        !app.isTerminated && app.activationPolicy != .prohibited && app.bundleIdentifier != "com.apple.loginwindow"
    }

    private func handBackFront() {
        // The person went to another app meanwhile: that one keeps the keyboard, and the app noted before is stale.
        guard NSApp.isActive else {
            frontBeforeFileKey = nil
            return
        }
        guard !progressWindow.isOpen, !sheetAnchor.isUp, keyRequest == nil, report.isEmpty, keyStep == nil, !keyBusy, keyLine.isEmpty,
              !showingRecovery, !recoveryEntryBusy,
              !NSApp.windows.contains(where: { $0 !== progressWindow.window && $0.isVisible && $0.styleMask.contains(.titled) && !$0.isSheet }),
              let app = [frontBeforeFileKey].compactMap({ $0 }).first(where: canTakeFront) ?? recentFronts.last(where: canTakeFront)
        else { return }
        if jobs.values.contains(where: { $0.state != .working && !$0.cancel.isCancelled }) {
            event("front kept for=request")
            return
        }
        NSApp.yieldActivation(to: app)
        let ok = app.activate(from: NSRunningApplication.current, options: [])
        // Used: the next flow notes its own (or falls back to the last app in front).
        frontBeforeFileKey = nil
        event("front handed-back ok=\(ok ? "yes" : "no")")
    }

    // MARK: Getting back to a sheet

    /// A sheet is open and FileKey is in the background, so other apps' windows may cover it: show in the
    /// Dock and in Command-Tab, where a click brings it back, and bounce once to say it's waiting.
    private func leftBehind(_ step: KeyStep) {
        guard keyStep === step, !NSApp.isActive else { return }
        showInDock(for: "sheet")
        guard bouncedFor !== step else { return }
        bounce { [weak self, weak step] in
            // Only while this sheet is still open, and only once for it.
            guard let self, let step, self.keyStep === step, self.bouncedFor !== step else { return false }
            self.bouncedFor = step
            return true
        }
    }

    /// Why the time limit ran out while Continue waited (Wording says what each means).
    private static let continueNotClicked = Wording.continueNotClicked
    private static let neverInFront = Wording.neverInFront

    /// Continue in the progress window, or (`by`) the Dock icon or Show Passkey Prompt in the menu while Continue
    /// waits: the go-ahead, and FileKey comes forward, so the waiting sheet opens. A click elsewhere in the window
    /// brings FileKey forward but isn't a go-ahead.
    private func continuePressed(by: String = "button") {
        #if FILEKEY_TEST_HOOKS
        testHeldBack = false
        testContinued = true
        #endif
        if let step = waitingForContinue { continueClicked = step }
        event("continue-pressed by=\(by)")
        comeForward(via: "continue")
    }

    /// While Continue waits, the progress window is the way to the sheet. Once it's out of sight (another app's
    /// window over all of it), FileKey shows in the Dock and bounces, as for a sheet left behind.
    private func progressSight(_ inSight: Bool) {
        guard !inSight, let step = waitingForContinue else { return }
        lookAgainSoon(step)
    }

    /// Whether the progress window is out of sight while `step` waits for Continue, looked at a moment from now,
    /// so a window still being ordered isn't taken for a covered one.
    private func lookAgainSoon(_ step: KeyStep) {
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 500_000_000)
            guard let self, self.waitingForContinue === step, !self.progressWindow.inSight else { return }
            self.leftBehind(step)
        }
    }

    /// FileKey can lose the front again right as its sheet opens (a click in another app just then). Checked a
    /// moment after each sheet opens.
    private func watchForHiddenSheet(_ step: KeyStep) {
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            self?.leftBehind(step)
        }
    }

    /// The progress window reported something while FileKey was in the background, where it may go unread:
    /// stay in the Dock with a badge until FileKey comes forward, which brings the window back. One bounce for
    /// the first such line, not one for every file of a request that failed.
    private func noteIfUnseen(_ line: String) {
        guard !NSApp.isActive else { return }
        unseen.append(line)
        showInDock(for: "unfinished")
        NSApp.dockTile.badgeLabel = "!"
        if unseen.count == 1 {
            let batch = unseenBatch
            bounce { [weak self] in self?.unseenBatch == batch }
        }
        event("unseen count=\(unseen.count)")
    }

    /// Lines reported right after a request arrives, while FileKey may still be coming forward for them: noted
    /// only if it's still in the background a moment later and they're still in the report.
    private func noteIfUnseenSoon(_ lines: [String]) {
        guard !lines.isEmpty else { return }
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            guard let self else { return }
            for line in lines where self.report.contains(where: { $0.text == line }) { self.noteIfUnseen(line) }
        }
    }

    private func showInDock(for reason: String) {
        dockLeave?.cancel()
        dockLeave = nil
        guard !inDock else { return }
        inDock = true
        NSApp.setActivationPolicy(.regular)
        event("dock shown for=\(reason)")
    }

    /// Back to the menu bar only, once nothing needs the Dock icon (no sheet open, nothing unseen, FileKey in
    /// the background), after a short wait so requests back to back don't make it come and go.
    ///
    /// Not while FileKey still owns the menu bar. It keeps it when the app in front has no Dock icon (Spotlight,
    /// a menu bar app's window), and leaving the Dock then makes macOS bring the next app with a Dock icon
    /// forward, taking the focus from the app in front. So it looks again every 2 s until another app owns
    /// the menu bar.
    private func leaveDockSoon() {
        guard inDock, dockLeave == nil else { return }
        dockLeave = Task { [weak self] in
            var waited = false
            while true {
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                guard let self, !Task.isCancelled else { return }
                guard self.inDock, self.keyStep == nil, self.unseen.isEmpty, !NSApp.isActive else {
                    self.dockLeave = nil
                    return
                }
                if NSWorkspace.shared.menuBarOwningApplication?.processIdentifier == NSRunningApplication.current.processIdentifier {
                    if !waited { self.event("dock kept for=menu-bar") }
                    waited = true
                    continue
                }
                self.dockLeave = nil
                self.inDock = false
                NSApp.setActivationPolicy(.accessory)
                self.event("dock hidden")
                return
            }
        }
    }

    /// One bounce of the Dock icon, the Mac's way of saying an app needs you. The icon has to be in the Dock
    /// first, which takes a moment after the switch. Then it bounces only if FileKey is still in the background
    /// and `still` says the reason holds (the sheet is still open, the lines still unseen); `still` is asked
    /// last, so it can mark what it bounced for.
    private func bounce(if still: @escaping @MainActor () -> Bool) {
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 300_000_000)
            guard let self, self.inDock, !NSApp.isActive, still() else { return }
            NSApp.requestUserAttention(.informationalRequest)
            self.event("bounce")
        }
    }

    /// The menu bar's menus for when FileKey is a regular app (in the Dock): Quit, and Copy for the Logs window
    /// and the progress window's report. A menu bar app never shows them otherwise, but their keys (Command-V
    /// and the rest) work whenever FileKey is the front app, which is how Paste reaches the box that takes a
    /// recovery code.
    private func installMainMenu() {
        let quitItem = NSMenuItem(title: "Quit FileKey", action: #selector(quit), keyEquivalent: "q")
        quitItem.target = self
        let appMenu = NSMenu()
        appMenu.addItem(quitItem)
        let edit = NSMenu(title: "Edit")
        edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        let main = NSMenu()
        for menu in [appMenu, edit] {
            let top = NSMenuItem()
            top.submenu = menu
            main.addItem(top)
        }
        NSApp.mainMenu = main
    }

    // MARK: Files

    /// What a chooser is for: Encrypt Files…, Decrypt Files…, Decrypt with Recovery Code…, Decrypt Files with This
    /// Code…, or Decrypt with Backup Key…'s two (the files, then the recovery file).
    private enum ChooserPurpose: String { case lock, unlock, recovery, withCode = "with-code", backup, recoveryFile = "recovery-file" }

    /// Decrypt with Backup Key…: the files, then the recovery file, then the usual passkey sheet for the backup key.
    @objc private func chooseFilesForBackupKey() { choose(.backup) }

    /// FileKey's encrypted files (.filekey), for the choosers that want only those: Set Up a Backup Key's file and
    /// Decrypt with Backup Key…'s recovery file, where anything else is greyed out.
    private static let encryptedType = UTType("app.filekey.file")

    /// The files chosen for Decrypt with Backup Key…, with the recovery file chooser opened for them: only that
    /// chooser's answer uses them, so a late answer from an earlier one changes nothing.
    private var backupKeyFiles: (panel: NSOpenPanel, files: [URL])?

    @objc private func chooseFilesToLock() { choose(.lock) }
    @objc private func chooseFilesToUnlock() { choose(.unlock) }

    /// Decrypt with Recovery Code…: the files first, then the window that takes the code. While that window waits
    /// for a code, this brings it forward instead.
    @objc private func chooseFilesForRecoveryCode() {
        if recoveryEntryBusy {
            showRecoveryEntry()
            return
        }
        choose(.recovery)
    }

    /// The Encrypt Files…, Decrypt Files… or Decrypt with Recovery Code… chooser. It isn't modal: a modal one holds
    /// back Finder's requests until it closes, so Encrypt or Decrypt with FileKey from Finder would get no answer and
    /// fail after 30 seconds. One is open at a time: asking for it again brings it forward, and asking for
    /// another one closes it first.
    /// `session`: for Decrypt Files with This Code…, the recovery code window's showing it was opened for, carried
    /// to its answer, which counts only while that showing is still the current one.
    private func choose(_ purpose: ChooserPurpose, session: Int? = nil) {
        noteFrontBeforeFileKey()
        NSApp.activate()
        if let open = chooser {
            if open.purpose == purpose {
                open.panel.makeKeyAndOrderFront(nil)
                return
            }
            open.panel.cancel(nil)
        }
        let p = NSOpenPanel()
        p.allowsMultipleSelection = true
        p.canChooseFiles = true
        p.canChooseDirectories = purpose == .lock
        switch purpose {
        case .lock:
            p.prompt = "Encrypt"
            p.message = "Choose files or folders to encrypt. Encrypted copies are saved next to them."
        case .unlock:
            p.prompt = "Decrypt"
            p.message = "Choose .filekey files to decrypt. Decrypted copies are saved next to them."
        case .recovery:
            p.prompt = "Continue"
            p.message = "Choose .filekey files to decrypt with your recovery code. Decrypted copies are saved next to them."
        case .withCode:
            p.prompt = "Decrypt"
            p.message = "Choose .filekey files to decrypt with the recovery code from your recovery file. Decrypted copies are saved next to them."
        case .backup:
            p.prompt = "Continue"
            p.message = "Choose .filekey files to decrypt with your backup key. Decrypted copies are saved next to them."
        case .recoveryFile:
            p.allowsMultipleSelection = false
            if let encrypted = Self.encryptedType { p.allowedContentTypes = [encrypted] }
            p.prompt = "Choose"
            p.message = "Now choose your recovery file, “\(FileOps.lockedName(FileOps.recoveryFileName, 0))”."
            // Where the last one was saved on this Mac, if FileKey saved one.
            if let folder = UserDefaults.standard.string(forKey: "FKRecoveryFolder") { p.directoryURL = URL(fileURLWithPath: folder) }
        }
        chooser = (p, purpose)
        event("chooser mode=\(purpose.rawValue)")
        p.begin { [weak self] response in self?.chooserAnswered(p, purpose, response, session: session) }
    }

    #if FILEKEY_TEST_HOOKS
    /// Test builds only: the files Tests/services.sh answers a chooser with, as if they were chosen and its button
    /// pressed.
    private var testChooserAnswer: (panel: NSOpenPanel, urls: [URL])?
    #endif

    /// A chooser's answer. It's closed now (and no longer the open one, unless another opened meanwhile). What was
    /// chosen is locked or unlocked as the menu's own request, with a recovery code for Decrypt with Recovery Code….
    private func chooserAnswered(_ p: NSOpenPanel, _ purpose: ChooserPurpose, _ response: NSApplication.ModalResponse, session: Int? = nil) {
        var response = response, urls = p.urls
        #if FILEKEY_TEST_HOOKS
        if let answer = testChooserAnswer, answer.panel === p {
            testChooserAnswer = nil
            (response, urls) = (.OK, answer.urls)
        }
        #endif
        // A chooser closed to open another one may answer after that one is open.
        if chooser?.panel === p { chooser = nil }
        event("chooser-closed mode=\(purpose.rawValue)")
        // Decrypt with Backup Key…'s recovery file: only for the files its own chooser was opened for.
        if purpose == .recoveryFile {
            guard let pending = backupKeyFiles, pending.panel === p else { return event("backup-files dropped") }
            backupKeyFiles = nil
            guard response == .OK, let file = urls.first, !pending.files.isEmpty else { return }
            return process(pending.files, mode: .unlock, origin: .menu, key: .backupKey, recoveryFile: file)
        }
        guard response == .OK else { return }
        // Decrypt with Backup Key…: the files, then their recovery file, before anything asks for a passkey. One
        // still open from before gives way to this one.
        if purpose == .backup {
            if let open = chooser, open.purpose == .recoveryFile {
                open.panel.cancel(nil)
                if chooser?.panel === open.panel { chooser = nil }
            }
            choose(.recoveryFile)
            if let open = chooser, open.purpose == .recoveryFile { backupKeyFiles = (open.panel, urls) }
            return
        }
        if purpose == .withCode {
            // The recovery file's code, as long as its window still shows the one this chooser was opened for.
            guard let key = recoveredKey, let session, session == recoverySession else { return event("with-code dropped") }
            return process(urls, mode: .unlock, origin: .menu, key: .recoveryCode, preset: key.identity, session: session)
        }
        process(urls, mode: purpose == .lock ? .lock : .unlock, origin: .menu, key: purpose == .recovery ? .recoveryCode : .passkey)
    }

    /// Entry point for Finder Services, open events and the menu. Every request's key comes from the passkey,
    /// except Decrypt with Recovery Code…'s.
    func process(_ urls: [URL], mode: Mode, origin: Origin, key source: KeySource = .passkey, preset: Identity? = nil, session: Int = 0,
                 recoveryFile: URL? = nil) {
        guard !urls.isEmpty, !quitting else { return }
        // Someone who locks or unlocks has found their way: the welcome window goes, or never comes.
        if welcomeWindow.isOpen { welcomeWindow.close(by: "request") } else if !welcomed { skipWelcome(for: "request") }
        let via = source == .recoveryCode ? " with a recovery code" : source == .backupKey ? " with a backup key" : ""
        say("\(origin.label): \(mode.verb) \(names(urls))\(via)")
        event("request mode=\(mode.rawValue) origin=\(origin.rawValue) count=\(urls.count)\(source == .recoveryCode ? " key=recovery" : source == .backupKey ? " key=backup" : "")")
        let job = Job(mode: mode, keySource: source)
        job.preset = preset
        job.recoveryFile = recoveryFile
        job.presetSession = session
        // Its place in line for the passkey sheet, now, so a request that comes after it, with files that check
        // faster, can't go first.
        if source == .passkey || source == .backupKey { job.place = takePlace() }
        let key = ObjectIdentifier(job)
        jobs[key] = job
        refreshBusy()
        let gen = generation
        Task {
            defer { finished(key) }
            await run(job, urls, mode: mode, origin: origin, generation: gen)
        }
    }

    private func run(_ job: Job, _ urls: [URL], mode: Mode, origin: Origin, generation gen: Int) async {
        let namespaces = [namespace]
        let current = { gen == self.generation && !job.cancel.isCancelled }
        let locks = screenLocks

        // 1. Check every item before any passkey prompt, so a wrong file never asks for the passkey.
        //    Off the main thread: a slow network volume must not freeze the app. A stop (Stop, sleep, a screen
        //    lock) ends the checks too, between items and inside a folder being looked through.
        let flag = job.cancel
        #if FILEKEY_TEST_HOOKS
        // Test builds only: a pause after each item is checked, so Tests/services.sh can stop a request in the
        // middle of its checks.
        let checkSlowMs = UInt32(max(0, UserDefaults.standard.integer(forKey: "FKTestCheckSlowMs")))
        #endif
        let checks = await Task.detached(priority: .userInitiated) { () -> [(URL, Error?)] in
            var checked: [(URL, Error?)] = []
            for url in urls {
                guard !flag.isCancelled else { break }
                do {
                    switch mode {
                    case .lock: try FileOps.preflightLock(url, cancel: flag)
                    case .unlock: try FileOps.preflightUnlock(url, namespaces: namespaces)
                    }
                    checked.append((url, nil))
                } catch {
                    checked.append((url, error))
                }
                #if FILEKEY_TEST_HOOKS
                if checkSlowMs > 0 { usleep(checkSlowMs * 1000) }
                #endif
            }
            return checked
        }.value
        #if FILEKEY_TEST_HOOKS
        // Test builds with FKTestCheckHold: the request stays here, its checks done but still checking as far as
        // the rest of the app can tell, until Tests/services.sh says go on (check-release). With
        // FKTestCheckHoldMode (lock or unlock), only requests of that kind are held.
        if UserDefaults.standard.bool(forKey: "FKTestCheckHold"),
           UserDefaults.standard.string(forKey: "FKTestCheckHoldMode").map({ $0 == mode.rawValue }) ?? true {
            testCheckReleased = false
            event("test-check-held")
            while current(), !testCheckReleased { try? await Task.sleep(nanoseconds: 20_000_000) }
        }
        #endif
        // Stopped meanwhile (Stop, sleep, a screen lock): nothing more is said about this request.
        guard current() else { return }
        var work: [URL] = []
        var skipped: [ReportLine] = []
        for (url, error) in checks {
            if let error {
                let line = "Not \(mode == .lock ? "encrypted" : "decrypted"): \(sentence(refusal(error, url)))"
                say(line)
                skipped.append(ReportLine(text: line, nameless: namelessFailure(error, mode), job: job))
                event("skipped mode=\(mode.rawValue) \(errorTag(error))")
            } else {
                work.append(url)
            }
        }
        // The progress window says what was refused. With nothing left for a passkey sheet, it comes forward
        // for that alone, since the person just asked; otherwise the sheet comes first, on its own, and the window
        // says it once the sheet is done. A recovery code has no sheet, so then the window comes forward for it
        // right away, and the window that takes the code opens over it.
        reportLines(skipped, present: work.isEmpty || job.keySource == .recoveryCode, afterSheet: true)
        guard !work.isEmpty else { return }

        // 2. The key: this request's own passkey sheet. The touch is the consent, so every request asks,
        //    whichever program sent it, and the Logs window keeps what each was. Or, for Decrypt with Recovery
        //    Code…, the code, typed in and checked against these files.
        job.state = .waitingForKey
        let key: RequestKey
        do {
            switch job.keySource {
            case .passkey: key = try await obtainKey(for: work, job: job, mode: mode, origin: origin, generation: gen)
            case .recoveryCode: key = try await obtainRecoveryKey(for: work, job: job, generation: gen)
            case .backupKey: key = try await obtainBackupKey(for: work, job: job, mode: mode, origin: origin, generation: gen)
            }
        } catch {
            return
        }
        guard current() else { return }

        // 3. The work, off the main thread. A stop stops it at the next chunk. Only this work holds the key,
        //    so the key goes when the work ends.
        job.state = .working
        job.workingSince = Date()
        job.keepAwake()
        defer { job.letSleep() }
        refreshBusy()
        // The progress window comes up only if the work is still going a second from now (refreshProgress).
        showProgressWhileWorking()
        let writing = job.writing
        let meter = job.progress
        #if FILEKEY_TEST_HOOKS
        // Test builds only: a pause after every chunk, so Tests/services.sh can stop or quit mid-file and
        // watch the progress.
        let slowMs = UInt32(max(0, UserDefaults.standard.integer(forKey: "FKTestSlowMs")))
        // FKTestFailQuarantine (items or all): the quarantine flag can't be set, as on a disk that can't store it.
        FileOps.testFailQuarantine = UserDefaults.standard.string(forKey: "FKTestFailQuarantine")
        // FKTestNoClone (true): write in a named temp file even on a disk that clones files, as other disks do.
        FileOps.testNoClone = UserDefaults.standard.bool(forKey: "FKTestNoClone")
        // Said once each file's first chunk is through, so Tests/services.sh knows the work is writing (on a disk that
        // clones files, there's no named file to look for).
        let firstChunk = TestOnce()
        let modeName = mode.rawValue
        #endif
        let progress: (FileOps.Progress) throws -> Void = { p in
            meter.update(p)
            #if FILEKEY_TEST_HOOKS
            if p.stage == .working, p.done > 0, firstChunk.take() { Task { @MainActor in self.event("writing mode=\(modeName)") } }
            if slowMs > 0 { usleep(slowMs * 1000) }
            #endif
        }
        // The locked copies' names, for the setup window after a first lock. It counts everything asked for,
        // refusals too, so it never says all were locked when some were turned down before the key step.
        var locked: [String] = []
        defer { if job.createdPasskey != nil { setupFinished(job, wanted: urls, locked: locked, failure: nil) } }
        for (i, url) in work.enumerated() {
            guard !flag.isCancelled else { break }
            let name = display(url)
            meter.start(name, index: i + 1, count: work.count)
            #if FILEKEY_TEST_HOOKS
            firstChunk.reset()
            #endif
            let started = Date()
            writing.enter()
            let result = await Task.detached(priority: .userInitiated) { () -> Result<Outcome, Error> in
                defer { writing.leave() }
                return Result {
                    switch mode {
                    case .lock:
                        return Outcome(out: try FileOps.lock(url, identity: key.identity, cancel: flag, progress: progress).lastPathComponent)
                    case .unlock:
                        let decrypted = try FileOps.decrypt(url, namespaces: namespaces, resolveIdentity: { _ in key.identity }, cancel: flag, progress: progress)
                        guard case .file(let r) = decrypted else {
                            if case .recoveryFile(let contents) = decrypted { return Outcome(out: "", recovery: contents) }
                            throw FileKeyError("unexpected", "unexpected result")
                        }
                        let from = r.file.suite == FK.suiteHPKE && !r.file.selfEncrypted
                            ? ", shared by \(identityFingerprint(r.file.senderPk).display)" : ""
                        // A folder that came back as its zip is named in the report as the folder it held.
                        let held = FileOps.displayName(String(r.file.metadata.filename.dropLast(4)))
                        return Outcome(out: r.output.lastPathComponent + from, quarantined: r.quarantined, isFolder: r.isFolder,
                                       zipReason: r.zipReason.map { (held, $0) })
                    }
                }
            }.value
            let secs = String(format: "%.1fs", Date().timeIntervalSince(started))
            // A screen lock since the request began cleared every name FileKey had shown, so what became of the file is
            // told without its name, in lines a later lock keeps too.
            let named = locks == screenLocks
            switch result {
            case .success(let outcome) where outcome.recovery != nil:
                // A recovery file: nothing was written, and its code shows in a window, unless the request was
                // stopped meanwhile, or the screen locked, which then never puts the code up.
                let contents = outcome.recovery!
                if flag.isCancelled {
                    say("A recovery file was opened just as FileKey stopped, so its code isn't shown.")
                } else if named {
                    say("\(name) is a recovery file. It holds the recovery code for passkey code \(contents.identity.fingerprint.display).")
                    showRecoveryFile(contents)
                } else {
                    let line = "A recovery file's code wasn't shown, since the screen locked. Decrypt the file again to see it."
                    say(line)
                    reportLines([line], keep: true)
                }
                event("done mode=unlock recovery-file=\(named && !flag.isCancelled ? "shown" : "dropped")")
            case .success(let outcome):
                let out = outcome.out, quarantined = outcome.quarantined
                // FileKey checks for a stop right up to the moment the finished file is renamed into place; one
                // that lands during the rename itself comes too late to stop it. The progress window says so,
                // since whoever stopped it expects nothing.
                let done = mode == .lock ? "Encrypted" : "Decrypted"
                let anyway = "\(done) a file anyway, since it was almost done."
                if mode == .lock, named { locked.append(FileOps.displayName(out)) }
                if mode == .lock, job.firstLocked == nil { job.firstLocked = url.deletingLastPathComponent().appendingPathComponent(out) }
                if named {
                    say("\(done) \(name) → \(FileOps.displayName(out)) (\(secs))\(flag.isCancelled ? " (finished anyway, since it was almost done)" : "")")
                    if flag.isCancelled {
                        reportLines([ReportLine(text: "\(done) \(name) anyway, since it was almost done.", nameless: anyway, lasting: true)])
                    }
                } else if flag.isCancelled {
                    say(anyway)
                    reportLines([anyway], keep: true)
                } else {
                    say("\(done) a file (\(secs))")
                }
                if let (held, reason) = outcome.zipReason {
                    let nameless = "A folder came back as a zip because \(reason.message)."
                    let line = named ? "“\(held)” came back as a zip because \(reason.message)." : nameless
                    say("  \(line)")
                    reportLines([ReportLine(text: line, keep: !named, nameless: nameless, job: job)])
                }
                if !quarantined {
                    let nameless = "That file's disk can't mark it as downloaded, so macOS won't warn before it's opened."
                    if named {
                        say(outcome.isFolder
                            ? "  This disk can't mark the files in it as downloaded, so macOS won't warn before they're opened."
                            : "  This disk can't mark the file as downloaded, so macOS won't warn before it's opened.")
                        reportLines([ReportLine(text: outcome.isFolder
                            ? "Decrypted \(name), but its disk can't mark the files in it as downloaded, so macOS won't warn before they're opened."
                            : "Decrypted \(name), but its disk can't mark it as downloaded, so macOS won't warn before it's opened.",
                            nameless: nameless, job: job)])
                    } else {
                        say(nameless)
                        reportLines([nameless], keep: true)
                    }
                }
                event("done mode=\(mode.rawValue)\(quarantined ? "" : " quarantine=no")\(outcome.isFolder ? " folder=yes" : "")"
                    + (outcome.zipReason.map { " zip=\($0.1.code)" } ?? ""))
            case .failure(let error):
                if (error as? FileKeyError)?.code == "cancelled" {
                    event("stopped mode=\(mode.rawValue)")
                } else {
                    let nameless = namelessFailure(error, mode)
                    let line = named ? "Couldn't \(mode.verb) \(name): \(sentence(message(error, via: job.keyUsed ?? job.keySource)))" : nameless
                    say(line)
                    reportLines([ReportLine(text: line, keep: !named, nameless: nameless, job: job)])
                    event("failed mode=\(mode.rawValue) \(errorTag(error))")
                }
            }
        }
    }

    /// What's said of a file that didn't make it once the screen has locked: no name, and why only as the log has it.
    private func namelessFailure(_ error: Error, _ mode: Mode) -> String { "Couldn't \(mode.verb) a file (\(errorTag(error)))." }

    private func finished(_ key: ObjectIdentifier) {
        if let job = jobs[key], job.progressShown { event("progress-hidden mode=\(job.mode.rawValue)") }
        // One that ended without its turn at the sheet lets the next in line have it.
        if let place = jobs[key]?.place { leavePlace(place) }
        jobs[key] = nil
        refreshBusy()
        _ = refreshProgress()
        closeProgressWindowIfDone()
    }

    // MARK: Progress

    /// Keep the progress window's rows current, a few times a second, while any request is working.
    private func showProgressWhileWorking() {
        guard progressTicker == nil else { return }
        progressTicker = Task { [weak self] in
            while !Task.isCancelled {
                guard let self, self.refreshProgress() else { break }
                try? await Task.sleep(nanoseconds: 250_000_000)
            }
            self?.progressTicker = nil
        }
    }

    /// Work quicker than this shows no window at all: the sheet goes, the file appears, and that's all.
    private static let progressWindowDelay: TimeInterval = 1

    /// Show how far each working request has got, oldest first, from the moment its work starts, in the progress
    /// window whether it's up or not. Work still going a second after it started brings the window up (once per
    /// request, so a window the person closed stays closed), while FileKey is the front app and no passkey sheet is
    /// underway (then once it's done); the window closes once the work is done. Says whether any request is still
    /// working.
    private func refreshProgress() -> Bool {
        let working = jobs.values.filter { $0.state == .working && $0.workingSince != nil }
            .sorted { $0.workingSince! < $1.workingSince! }
        var rows: [ProgressWindow.Row] = []
        for job in working {
            // Stopped and nameless, a row still up while its stop finishes (a slow disk can keep a read or write going)
            // has nothing more to say.
            rows.append(job.nameless && job.cancel.isCancelled ? .init(text: "Stopping…", fraction: nil)
                : Wording.progressRow(job.progress.snapshot, mode: job.mode, named: !job.nameless))
            if !job.progressShown {
                job.progressShown = true
                event("progress-shown mode=\(job.mode.rawValue)")
            }
        }
        progressWindow.showProgress(rows)
        let now = Date()
        for job in working where !job.progressWindowAsked && now.timeIntervalSince(job.workingSince!) >= Self.progressWindowDelay {
            if progressWindow.isOpen {
                job.progressWindowAsked = true
                continue
            }
            guard !sheetUnderway else { break }
            job.progressWindowAsked = true
            let ms = Int(now.timeIntervalSince(job.workingSince!) * 1000)
            if NSApp.isActive {
                event("progress-window due after-ms=\(ms)")
                presentProgressWindow()
            } else {
                // The person went to another app: Show Progress in the menu has it.
                event("progress-window held by=background after-ms=\(ms)")
            }
        }
        #if FILEKEY_TEST_HOOKS
        // Test builds only: what the window shows, read back from it, each time it changes, for Tests/services.sh.
        let shown = progressWindow.shownProgress
        if shown != progressLogged {
            progressLogged = shown
            event("progress \(shown)")
        }
        #endif
        return !working.isEmpty
    }

    // What the windows say is worked out in Wording (Wording.swift), where the unit tests check it.
    private func display(_ url: URL) -> String { Wording.display(url) }
    private func names(_ urls: [URL]) -> String { Wording.names(urls) }
    private func refusal(_ error: Error, _ url: URL) -> String { Wording.refusal(error, url) }
    private func sentence(_ text: String) -> String { Wording.sentence(text) }
    private func message(_ error: Error, via source: KeySource = .passkey) -> String { Wording.message(error, via: source) }

    // MARK: Phase 0: does this app get the same key as filekey.app?

    /// One passkey ceremony with two PRF inputs: the raw salt (what browsers send) and a pre-hashed
    /// control. Exactly one of them should produce the code filekey.app shows under "Your FileKey". It takes
    /// its turn at the sheet like any request, with the same time limit, and a stop drops it. The codes go to
    /// the Logs window, which comes forward with them.
    @objc private func checkPasskeyMatch() {
        let gen = generation
        Task {
            let raw = FK.prfInputSalt
            let prehashed = sha256(ascii("WebAuthn PRF") + Data([0x00]) + raw)
            do {
                try await withKeyTurn(for: "the passkey match check (no files are encrypted or decrypted)", title: "Check Passkey Match", generation: gen) { step in
                    say("Passkey match check: choose the passkey you use on filekey.app.")
                    let (a, tag) = try await ceremony(step, generation: gen, salt1: raw, salt2: prehashed)
                    event("check via=\(tag)")
                    let rawFp = try Identity.fromPrf(a.first, namespace: namespace).fingerprint
                    let ctlFp = try a.second.map { try Identity.fromPrf($0, namespace: namespace).fingerprint }
                    say("  via:                 \(a.via)")
                    say("  raw salt (browsers): \(rawFp.display)   \(rawFp.words)")
                    say("  pre-hashed control:  \(ctlFp?.display ?? "none returned")")
                    say("  Compare with filekey.app > Your FileKey. The raw line should match; the control must not.")
                }
                markPasskeyReady()
                showLogs()
            } catch {
                event("check-failed \(errorTag(error))")
                if gen == generation {
                    let line = keyFailure(error, "The passkey match check didn't finish")
                    say(line)
                    if !answeredNo(error) { reportLines([line]) }
                } else {
                    // Stopped. The check isn't a job, so the stop's own line doesn't count it.
                    let line = Wording.stoppedLine(lastStop, "the passkey match check")
                    say(line)
                    if lastStop == .sleep || lastStop == .screen { reportLines([line], keep: true) }
                }
            }
        }
    }

    // MARK: Recovery

    /// Show Recovery Code…: a passkey touch, like any request (its turn at the sheet, the time limit, a stop ends
    /// it), then the code in its own window, behind a warning. While that window is open, this brings it forward
    /// instead; while the request waits for its sheet, it brings the sheet (or the progress window) forward.
    @objc private func showRecoveryCode() { revealRecoveryCode(only: nil) }

    /// Show Recovery Code…, or with `only` the one for that passkey (the setup window's, for the passkey it just
    /// created), whose sheet offers just that passkey.
    private func revealRecoveryCode(only: Data?) {
        // Asked for one passkey's code (the setup window's, for the passkey it just made), FileKey never brings
        // back or waits on a request that may be another's: someone could keep that code for the wrong passkey.
        if recoveryWindow.isOpen {
            guard let only, recoveryShownFor != only else { return recoveryWindow.bringForward() }
            recoveryWindow.close(by: "another")
        }
        if showingRecovery {
            guard let only, recoveryWantedFor != only else { return showProgress() }
            event("recovery-show-refused busy")
            // The menu brings back an open recovery code's window, whichever passkey it's for, so that one has to be
            // closed before asking again.
            let line = "Didn't show the new passkey's recovery code, since another was waiting. Once that one's closed, choose Recovery > Show Recovery Code in the FileKey menu."
            say(line)
            reportLines([line])
            return
        }
        showingRecovery = true
        recoveryWantedFor = only
        let gen = generation
        Task {
            defer { showingRecovery = false }
            do {
                let (words, code, credential) = try await withKeyTurn(for: "showing your recovery code", title: "Show Recovery Code", generation: gen) { step in
                    let (a, tag) = try await ceremony(step, generation: gen, salt1: FK.prfInputSalt, only: only)
                    event("recovery-show via=\(tag)\(only == nil ? "" : " only=new")")
                    let identity = try Identity.fromPrf(a.first, namespace: namespace)
                    return (try identity.recoveryWords, identity.fingerprint.display, a.credentialID)
                }
                markPasskeyReady()
                // A stop, a screen lock or quitting since the touch: the code isn't shown.
                guard gen == generation, !quitting else { return }
                recoveryShownFor = credential
                // A recovery file's code that came up meanwhile gives way properly: its window session ends first.
                if recoveryWindow.isOpen { recoveryWindow.close(by: "another") }
                recoveryWindow.show(words: words, passkeyCode: code)
                say("Opened the recovery code window for passkey code \(code).")
                event("recovery-window shown")
            } catch {
                event("recovery-show-failed \(errorTag(error))")
                if gen == generation {
                    let line = keyFailure(error, "Didn't show the recovery code")
                    say(line)
                    if !answeredNo(error) { reportLines([line]) }
                } else {
                    // Stopped. Showing the code isn't a job, so the stop's own line doesn't count it.
                    let line: String = switch lastStop {
                    case .sleep: "The Mac went to sleep, so the recovery code wasn't shown."
                    case .screen: "The screen locked, so the recovery code wasn't shown."
                    case .stop, .quit, .test: "Stopped, so the recovery code wasn't shown."
                    }
                    say(line)
                    if lastStop == .sleep || lastStop == .screen { reportLines([line], keep: true) }
                }
            }
        }
    }

    // MARK: A recovery file's code

    /// A recovery file was decrypted (with the backup key, or that key's recovery code): its code shows in the
    /// recovery code window, behind the same warning as Show Recovery Code…, with Decrypt Files with This Code….
    /// FileKey holds the code only while that window is open. A window showing another code gives way to this one.
    private func showRecoveryFile(_ contents: RecoveryFileContents) {
        if recoveryWindow.isOpen { recoveryWindow.close(by: "another") }
        let logger = self.logger
        recoveredKey = RequestKey(contents.identity) { logger.debug("event recovered-key-dropped") }
        recoveryShownFor = nil
        recoveryWindow.show(words: contents.words, passkeyCode: contents.identity.fingerprint.display, fromFile: true)
        event("recovery-window shown from=file")
    }

    /// Run `work` off the main thread and wait for it, but stop waiting as soon as `stopped` gives an error (a stop,
    /// a step's time running out, a window closing), which is thrown then: a disk that hangs never holds up FileKey,
    /// its passkey line, or the stop. A result that comes later is dropped.
    private func offMain<T>(_ work: @escaping @Sendable () throws -> T, stopped: @escaping () -> Error?) async throws -> T {
        let box = OffMainResult<T>()
        Task.detached(priority: .userInitiated) {
            let result = Result { try work() }
            await MainActor.run { box.result = result }
        }
        while true {
            if let result = box.result { return try result.get() }
            if let e = stopped() { throw e }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
    }

    /// Decrypt Files with This Code…: a chooser for the files, then a request that decrypts them with the code once
    /// it's checked against them. Closing the window cancels the chooser.
    private func chooseFilesWithRecoveredCode() {
        guard recoveredKey != nil else { return }
        choose(.withCode, session: recoverySession)
    }

    /// The key of a Decrypt Files with This Code… request: the code a recovery file held. As with a typed code, it's
    /// checked against the files first (reading only their start) and must open at least one of them. A check that
    /// ends after its window closed, or after the window showed another code, counts for nothing. Once the work
    /// starts, it keeps its own hold on the code until it ends, as every request does with its key.
    private func presetRecoveryKey(_ preset: Identity, for urls: [URL], session: Int, cancel flag: CancelFlag,
                                   generation gen: Int) async throws -> RequestKey {
        do {
            let namespaces = [namespace]
            let closed = { gen != self.generation || flag.isCancelled || session != self.recoverySession || self.recoveredKey == nil }
            guard !closed() else { throw FileKeyError("cancelled", "Closed") }
            // A file at a time, stopping as soon as the window closes or a stop comes; a disk that hangs never holds
            // up the rest of FileKey (offMain stops waiting for it).
            let opens = try await offMain({ try FileOps.opensAny(urls, namespaces: namespaces, identity: preset, cancel: flag) },
                                          stopped: { closed() ? FileKeyError("cancelled", "Closed") : nil })
            guard !closed() else { throw FileKeyError("cancelled", "Closed") }
            guard let opens else { throw Self.unchecked(urls) }
            guard opens else { throw FileKeyError("recovery_no_match", "the recovery code from your recovery file doesn't open them") }
            event("key via=recovery-file")
            say("Recovery code for passkey code \(preset.fingerprint.display), from a recovery file.")
            let logger = self.logger
            return RequestKey(preset) { logger.debug("event key-dropped") }
        } catch {
            event("key-failed \(errorTag(error))")
            if gen == generation {
                let cancelled = (error as? FileKeyError)?.code == "cancelled"
                let why = cancelled ? "the recovery code's window was closed" : (error as? FileKeyError)?.message ?? "\(error)"
                let line = "Didn't decrypt \(names(urls)) because \(why)."
                say(line)
                if !cancelled { reportLines([line], present: true) }
            }
            throw error
        }
    }

    /// None of these files could be read to see whether a key opens them, though they passed the checks a moment ago: that's
    /// not the key's doing. The words Decrypt with Recovery Code… has for it (RecoveryWindows.swift).
    private static func unchecked(_ urls: [URL]) -> FileKeyError {
        FileKeyError("unchecked", urls.count == 1 ? "it couldn't be checked. It may have been moved, or be damaged"
                                                  : "they couldn't be checked. They may have been moved, or be damaged")
    }

    /// A Decrypt with Backup Key… request's key: the usual passkey sheet, for the backup key (nothing about where it
    /// answered from is noted as the person's own passkey), whose answer must open the recovery file chosen, read in
    /// memory with nothing written. The code in it, the main passkey's, must then open at least one of these files. A
    /// passkey that opens them itself (the main one, picked after all) is used as it is.
    private func obtainBackupKey(for urls: [URL], job: Job, mode: Mode, origin: Origin, generation gen: Int) async throws -> RequestKey {
        guard let file = job.recoveryFile else { throw FileKeyError("cancelled", "No recovery file") }
        let picked = try await obtainKey(for: urls, job: job, mode: mode, origin: origin, generation: gen, role: .backup)
        // The passkey has answered: from here it's FileKey checking files again.
        job.state = .checking
        let namespaces = [namespace]
        let flag = job.cancel
        let stopped = { () -> Error? in gen == self.generation && !flag.isCancelled ? nil : FileKeyError("cancelled", "Stopped") }
        do {
            let identity = picked.identity
            // A file at a time, stopping at the next one once the request is stopped (offMain only stops waiting).
            let opensItself = try await offMain({ try FileOps.opensAny(urls, namespaces: namespaces, identity: identity, cancel: flag) }, stopped: stopped)
            if let e = stopped() { throw e }
            guard let opensItself else { throw Self.unchecked(urls) }
            if opensItself {
                event("backup-key opens=itself")
                job.keyUsed = .passkey
                return picked
            }
            let contents: RecoveryFileContents
            do {
                contents = try await offMain({ try FileOps.openRecoveryFile(file, namespaces: namespaces, identity: identity, cancel: flag) }, stopped: stopped)
            } catch let e as FileKeyError where e.code == "auth_failed" || e.code == "hpke_setup_failed" {
                throw FileKeyError("backup_wrong_key", "that passkey doesn't open \(display(file)). Use your backup key")
            }
            let main = contents.identity
            let opens = try await offMain({ try FileOps.opensAny(urls, namespaces: namespaces, identity: main, cancel: flag) }, stopped: stopped)
            if let e = stopped() { throw e }
            guard let opens else { throw Self.unchecked(urls) }
            guard opens else { throw FileKeyError("recovery_no_match", "the recovery code in \(display(file)) doesn't open them") }
            if let e = stopped() { throw e }
            event("key via=backup-key")
            say("Backup key: \(display(file)) holds the recovery code for passkey code \(main.fingerprint.display).")
            let logger = self.logger
            return RequestKey(main) { logger.debug("event key-dropped") }
        } catch {
            event("key-failed \(errorTag(error))")
            if gen == generation, (error as? FileKeyError)?.code != "cancelled" {
                let line = "Didn't decrypt \(names(urls)) because \((error as? FileKeyError)?.message ?? "\(error)")."
                say(line)
                reportLines([line], present: true)
            }
            throw error
        }
    }

    // MARK: Set Up a Backup Key…

    /// Recovery > Set Up a Backup Key…: this passkey's recovery code, saved in a file only a second passkey (the
    /// backup key) opens (RecoveryFile.swift). Lose the passkey, and the backup key opens the file, whose code opens
    /// everything the passkey did. One at a time: picked again while it's underway, it brings its window forward.
    @objc private func setUpBackupKey() { startBackupKey(checkFile: nil, mainID: nil) }

    /// `checkFile`: a file the main passkey has just encrypted, when the setup window offers this after a first lock
    /// (`mainID` is that new passkey, so its sheet offers just it). From the menu there's none.
    private func startBackupKey(checkFile: URL?, mainID: Data?) {
        if backupWindow.isOpen { return backupWindow.bringForward() }
        if backupPending { return event("backup already-underway") }
        backupPending = true
        backupUnfinished = true
        // Up at once, so a window closing as this starts (the setup window's, after a first lock) finds it there and
        // doesn't hand the keyboard back to another app. A press before the steps below ask for it still counts.
        backupWindow.show(backupIntroScreen(), keepingAnswer: true)
        let gen = generation
        Task {
            defer {
                backupPending = false
                backupUnfinished = false
            }
            await runBackupKey(checkFile: checkFile, mainID: mainID, generation: gen)
        }
    }

    private static let backupTitle = "Set Up a Backup Key"

    /// The steps, in the backup window: what it does, where the recovery file goes, then the passkey touches (Set Up a
    /// Backup Key's own turn at the passkey sheet), and how it went. Cancel, or
    /// closing the window, ends it, and so does a stop; nothing is saved until the very last step.
    private func runBackupKey(checkFile given: URL?, mainID: Data?, generation gen: Int) async {
        let stillOn = { gen == self.generation && !self.quitting }
        let stopped = { stillOn() ? nil : FileKeyError("cancelled", "Stopped") }
        backupKeyLeft = nil
        defer { noteBackupKeyLeft() }
        #if FILEKEY_TEST_HOOKS
        // FKTestBackupAskDelayMs: the steps start that much later, so the suite can press on the first screen before
        // anything asks for it.
        let delay = UserDefaults.standard.integer(forKey: "FKTestBackupAskDelayMs")
        if delay > 0 { try? await Task.sleep(nanoseconds: UInt64(delay) * 1_000_000) }
        #endif
        // A stop that came before this got going leaves the window closed: nothing puts it up again.
        guard stillOn(), await backupWindow.ask(backupIntroScreen()) == .ok, stillOn() else { return backupWindow.close(by: "cancel") }
        // After a first lock, the file it just encrypted: the passkey touched first has to open it. From the menu there's
        // no file to choose: the passkey touched first is the one backed up (never a backup key FileKey made). Test
        // builds: FKTestBackupFile gives a file, as a first lock does.
        var file = given
        #if FILEKEY_TEST_HOOKS
        if file == nil, let path = UserDefaults.standard.string(forKey: "FKTestBackupFile") { file = URL(fileURLWithPath: path) }
        #endif
        // Where the recovery file goes, checked before any passkey: a disk where FileKey writes it with no name and
        // then names it in one step that never replaces a file.
        #if FILEKEY_TEST_HOOKS
        // FKTestNoClone (true): this disk can't, as a disk without those would.
        FileOps.testNoClone = UserDefaults.standard.bool(forKey: "FKTestNoClone")
        #endif
        var folder: FileOps.RecoveryFolder?
        while folder == nil {
            guard stillOn() else { return backupWindow.close(by: "cancel") }
            backupWindow.show(backupFolderScreen())
            guard let picked = await backupChooseFolder(), stillOn() else { return backupWindow.close(by: "cancel") }
            do {
                folder = try await offMain({ try FileOps.recoveryFolder(picked) }, stopped: stopped)
            } catch {
                guard stillOn() else { return backupWindow.close(by: "cancel") }
                event("backup folder-refused \(errorTag(error))")
                guard await backupWindow.ask(backupFolderRefusedScreen(error)) == .again, stillOn() else { return backupWindow.close(by: "cancel") }
            }
        }
        guard let folder else { return }
        // Said before its sheet: the passkey being backed up. Then, while it may wait its turn behind another request's
        // sheet, a screen with nothing to press (Stop in the menu still stops it).
        guard stillOn(), await backupStep(backupMainAskScreen(file)), stillOn() else { return backupWindow.close(by: "cancel") }
        backupWindow.show(backupMainScreen(file))
        let flag = CancelFlag()
        backupCancel = flag
        defer { if backupCancel === flag { backupCancel = nil } }
        do {
            let checked = try await withKeyTurn(for: "setting up a backup key", title: Self.backupTitle, generation: gen) { step in
                backupHoldsKey = true
                defer { backupHoldsKey = false }
                return try await backupTouches(step, file: file, folder: folder, mainID: mainID, generation: gen)
            }
            // Named once the passkey turn is over, so a slow disk never holds up other requests' sheets. Naming is the
            // commit point: a stop before it leaves nothing; once it's named, the file stays. Try Again names it
            // again, with no more touches: it's already checked.
            var saved: SavedRecoveryFile?
            while saved == nil {
                guard stillOn() else { return backupWindow.close(by: "cancel") }
                // Nothing to press while it's named (Stop in the menu still stops it, until the rename).
                backupWindow.show(backupSavingScreen())
                do {
                    let url = try await Task.detached(priority: .userInitiated) { try checked.staged.publish(cancel: flag) }.value
                    event("backup saved")
                    backupKeyLeft = nil
                    backupUnfinished = false
                    if let id = checked.adopted { rememberBackupKey(id) }
                    // Where Decrypt with Backup Key…'s chooser for the recovery file starts.
                    UserDefaults.standard.set(url.deletingLastPathComponent().path, forKey: "FKRecoveryFolder")
                    saved = SavedRecoveryFile(url: url, code: checked.code)
                } catch let e as FileKeyError where e.code == "cancelled" {
                    throw e
                } catch {
                    guard stillOn() else { return backupWindow.close(by: "cancel") }
                    event("backup publish-failed \(errorTag(error))")
                    guard await backupWindow.ask(backupSaveFailedScreen(error)) == .again else { return backupWindow.close(by: "cancel") }
                }
            }
            guard let saved else { return }
            guard stillOn() else {
                // Stopped just as it was named: naming is the last step, so the file stays, and that's said.
                let line = "Saved a recovery file anyway, since it was almost done when FileKey stopped."
                say(line)
                reportLines([line], keep: true)
                return
            }
            say("Saved \(saved.name). Your backup key opens the recovery code for passkey code \(saved.code).")
            let choice = await backupWindow.ask(backupDoneScreen(saved))
            if choice == .show, stillOn() { NSWorkspace.shared.activateFileViewerSelecting([saved.url]) }
            backupWindow.close(by: choice.rawValue)
        } catch {
            event("backup-failed \(errorTag(error))")
            // A stop closed the window already, and says what it stopped. Cancel, or a no on a sheet, needs no word.
            guard stillOn() else { return }
            if (error as? FileKeyError)?.code == "cancelled" || answeredNo(error) { return backupWindow.close(by: "cancel") }
            let line = keyFailure(error, "Didn't set up a backup key")
            say(line)
            backupUnfinished = false
            _ = await backupWindow.ask(backupFailedScreen(line))
            backupWindow.close(by: "failed")
        }
    }

    /// A recovery file just saved: where, and whose code it holds.
    private struct SavedRecoveryFile {
        let url: URL
        let code: String
        var name: String { FileOps.displayName(url.lastPathComponent) }
    }

    /// A recovery file written with no name and checked with the backup key's fresh answer, ready to be named, and
    /// whose code it holds. Its file goes when the last hold on it does (a check still running off the main thread
    /// keeps it), so nothing can read a descriptor that's been closed and reused.
    private struct CheckedRecoveryFile {
        let staged: FileOps.StagedRecoveryFile
        let code: String
        /// A passkey that was already there, taken as the backup key: remembered as one only once the file is named.
        var adopted: Data? = nil
    }

    /// The touches, inside Set Up a Backup Key's turn at the passkey sheet: the passkey to back up (never a backup key
    /// FileKey made, and when there's a `file`, it must open it), the
    /// backup key's save (a new passkey, whose key the recovery file is encrypted with), and the backup key again (its
    /// fresh answer must open the file as written, read back from disk), and only then the file is named. What goes
    /// wrong says which, and Try Again goes back to that touch. Each sheet gets a time limit of its own; a screen
    /// waiting for a press has none.
    private func backupTouches(_ step: KeyStep, file: URL?, folder: FileOps.RecoveryFolder, mainID: Data?,
                               generation gen: Int) async throws -> CheckedRecoveryFile {
        let namespaces = [namespace]
        let anchor = backupWindow.window
        func stillOn() throws {
            if let e = step.ended { throw e }
            guard gen == generation else { throw FileKeyError("cancelled", "Stopped") }
        }
        // For offMain: a stop or the step ending stops the wait.
        let stopped = { () -> Error? in step.ended ?? (gen == self.generation ? nil : FileKeyError("cancelled", "Stopped")) }
        // A passkey sheet, with the window saying what it's for. A no on the sheet asks whether to try again. The time
        // limit is the sheet's: it stops once the sheet has answered.
        func touch(_ screen: PasskeySetupWindow.Screen, only: Data? = nil, role: TestKeyRole, noteVia: Bool = true,
                   securityKey: Bool = false) async throws -> PRFAssertion {
            while true {
                try stillOn()
                backupWindow.show(screen)
                startTimeLimit(for: step)
                do {
                    let (a, tag) = try await ceremony(step, generation: gen, salt1: FK.prfInputSalt, only: only, on: anchor, test: role,
                                                      noteVia: noteVia, securityKey: securityKey)
                    pauseTimeLimit(for: step)
                    // Not "key via=": no request key comes of it (the tests count those against keys freed).
                    event("backup-touch via=\(tag) for=\(screen.state) offered=\(only == nil ? "any" : securityKey ? "key" : "one")")
                    return a
                } catch where step.ended == nil && gen == generation && answeredNo(error) {
                    pauseTimeLimit(for: step)
                    guard await backupWindow.ask(backupSaidNoScreen()) == .again else { throw FileKeyError("cancelled", "Cancelled") }
                    try stillOn()
                }
            }
        }
        // Why that didn't work: Try Again goes on, anything else ends the setup.
        func refused(_ screen: PasskeySetupWindow.Screen) async throws {
            try stillOn()
            event("backup refused=\(screen.state)")
            pauseTimeLimit(for: step)
            guard await backupWindow.ask(screen) == .again else { throw FileKeyError("cancelled", "Cancelled") }
            try stillOn()
        }

        // The backup key's save sheet, with the window saying what it's for. A no on it asks whether to try again.
        // Each save has a name of its own, so one left behind is told from the one that's set up.
        // The backup key's window: create a new one, under the name in its box (the usual one, to keep or change), or use
        // one that's already there.
        enum Pick { case create(String), existing }
        func pick() async throws -> Pick {
            let usual = backupPasskeyName
            backupWindow.startName(usual)
            let choice = await backupChoice(backupNameScreen())
            try stillOn()
            switch choice {
            case .ok:
                let typed = backupWindow.passkeyName
                return .create(typed.isEmpty ? usual : typed)
            case .existing:
                return .existing
            default:
                throw FileKeyError("cancelled", "Cancelled")
            }
        }
        func save(_ name: String, main: Data) async throws -> CreatedPasskey {
            while true {
                try stillOn()
                // One saved before and set aside (it turned out to be the main passkey, or gives no key) is left.
                noteBackupKeyLeft()
                backupKeyLeft = name
                backupWindow.show(backupSaveScreen(name))
                startTimeLimit(for: step)
                do {
                    let made = try await createBackupPasskey(step, name: name, main: main, generation: gen, on: anchor)
                    pauseTimeLimit(for: step)
                    return made
                } catch where step.ended == nil && gen == generation && answeredNo(error) {
                    pauseTimeLimit(for: step)
                    // A no saves nothing.
                    backupKeyLeft = nil
                    guard await backupWindow.ask(backupSaidNoScreen(saving: true)) == .again else { throw FileKeyError("cancelled", "Cancelled") }
                    try stillOn()
                }
            }
        }

        // 1. The passkey to back up: never a backup key FileKey made, and after a first lock, it must open the file just
        //    encrypted.
        var main: Identity?
        var mainCredential = Data()
        var opened = ""
        while main == nil {
            // Where it answered from is noted only once it's taken: a backup key refused here isn't the person's own.
            let a = try await touch(backupMainScreen(file), only: mainID, role: .usual, noteVia: false)
            if !a.credentialID.isEmpty, backupKeyIDs.contains(a.credentialID.hex) {
                try await refused(backupMainIsBackupScreen())
                continue
            }
            let candidate = try Identity.fromPrf(a.first, namespace: namespace)
            if let file {
                let opens = try await offMain({ try FileOps.opensAny([file], namespaces: namespaces, identity: candidate) }, stopped: stopped)
                try stillOn()
                guard opens != false else {
                    try await refused(backupMainWrongScreen(file))
                    continue
                }
                // One that's been moved since, say, can't be checked: then it goes as from the menu.
                if opens == nil { event("backup main-unchecked") } else { opened = ", which opens \(display(file))" }
            }
            main = candidate
            mainCredential = a.credentialID
            notePasskeyVia(a.via)
            noteKeyPasskey(a)
            markPasskeyReady()
        }
        guard let main else { throw FileKeyError("cancelled", "Cancelled") }
        say("Set Up a Backup Key: backing up passkey code \(main.fingerprint.display)\(opened).")

        // 2. The backup key: a new passkey, saved wherever the person picks in the passkey window, so it's never the
        //    one just used. Made once: Try Again after it's saved uses it again (a sheet that offers just it) rather
        //    than saving another, and its key from the save serves only the first try.
        var made: CreatedPasskey?
        // A passkey that was already there, taken as the backup key (Use Existing Passkey), until another is chosen.
        var adopted: Data?
        while true {
            let b: PRFAssertion
            if let made {
                guard await backupStep(backupSpareAskScreen()) else { throw FileKeyError("cancelled", "Cancelled") }
                try stillOn()
                b = try await touch(backupSpareScreen(), only: made.credentialID, role: .backup, securityKey: made.via == "security key")
            } else if case .create(let name) = try await pick() {
                adopted = nil
                let fresh = try await save(name, main: mainCredential)
                guard fresh.prf else {
                    // Saved where FileKey can't get a key from it: no use as a backup. Try Again saves another.
                    say("Set Up a Backup Key: “\(fresh.name)” was saved but doesn't work with FileKey. You can delete it.")
                    try await refused(backupNoKeyScreen(fresh.name))
                    continue
                }
                made = fresh
                if let first = fresh.first {
                    b = PRFAssertion(first: first, second: nil, credentialID: fresh.credentialID, via: fresh.via)
                } else {
                    guard await backupStep(backupSpareAskScreen()) else { throw FileKeyError("cancelled", "Cancelled") }
                    try stillOn()
                    b = try await touch(backupSpareScreen(), only: fresh.credentialID, role: .backup, securityKey: fresh.via == "security key")
                }
            } else {
                // One that's already there: any passkey on the usual sheet (this Mac, a phone, another password manager),
                // or on the security key touched instead, never the main one (checked below). Its sign-in gives its key. A
                // backup key saved by an earlier try and set aside is left behind, and the Logs say so.
                noteBackupKeyLeft()
                let a = try await touch(backupExistingScreen(), role: .backup)
                made = CreatedPasskey(credentialID: a.credentialID, name: "", via: a.via, prf: true)
                adopted = !a.credentialID.isEmpty && a.credentialID != mainCredential ? a.credentialID : nil
                if a.via == "security key" { savedOnSecurityKey.insert(a.credentialID) }
                b = a
            }
            // The answer must be the saved passkey's own, whatever its sheet was asked to offer.
            guard let saved = made, !saved.credentialID.isEmpty, b.credentialID == saved.credentialID else {
                try await refused(backupOtherPasskeyScreen())
                continue
            }
            let backup = try Identity.fromPrf(b.first, namespace: namespace)
            // Never the main passkey (a new one can't be, unless a password manager answers with another). Try Again
            // saves a new one.
            let sameKey = sameKeys(main, backup)
            if sameKey || (!b.credentialID.isEmpty && b.credentialID == mainCredential) {
                made = nil
                adopted = nil
                try await refused(sameKey ? backupSameScreen() : backupInconsistentScreen())
                continue
            }
            // Written into a file with no name in the folder, encrypted with the backup key's answer.
            let staged: FileOps.StagedRecoveryFile
            do {
                staged = try await offMain({ try FileOps.stageRecoveryFile(in: folder, main: main, backup: backup) }, stopped: stopped)
            } catch {
                try stillOn()
                event("backup stage-failed \(errorTag(error))")
                try await refused(backupSaveFailedScreen(error))
                continue
            }
            try stillOn()
            // 3. The backup key again: the same passkey (its sheet offers just it), whose fresh answer opens the file as
            //    written.
            guard await backupStep(backupCheckAskScreen()) else { throw FileKeyError("cancelled", "Cancelled") }
            try stillOn()
            let c = try await touch(backupCheckScreen(), only: saved.credentialID, role: .backupCheck, securityKey: saved.via == "security key")
            if c.credentialID != saved.credentialID {
                try await refused(backupOtherPasskeyScreen())
                continue
            }
            let fresh = try Identity.fromPrf(c.first, namespace: namespace)
            let failed = try await offMain({ () -> Error? in
                do {
                    try staged.check(with: fresh, holds: main, namespaces: namespaces)
                    return nil
                } catch {
                    return error
                }
            }, stopped: stopped)
            try stillOn()
            if let failed {
                event("backup check-failed \(errorTag(failed))")
                // Only a wrong answer is the backup key's doing, not a disk that can't read the file back.
                let wrongAnswer = (failed as? FileKeyError)?.code == "recovery_check"
                try await refused(wrongAnswer ? backupAnsweredDifferentlyScreen() : backupSaveFailedScreen(failed))
                continue
            }
            // 4. Checked: it's named once the passkey turn is over (runBackupKey).
            return CheckedRecoveryFile(staged: staged, code: main.fingerprint.display, adopted: adopted)
        }
    }

    /// Set Up a Backup Key's new passkey, saved from the backup window, with its key asked for in the save too. It
    /// isn't the person's own passkey: nothing is noted about it (FKPasskeyReady, FKPasskeyElsewhere). Test builds:
    /// a stand-in sheet, held like a passkey sheet (FKTestKeyHold, FKTestKeyDelayMs), whose passkey has the backup
    /// test key (FKTestBackupPRFHex) and that key's ID (SHA-256 of it, cut to 16 bytes, as its sign-ins give), from
    /// FKTestBackupVia. FKTestBackupCreateResult: "cancel" (a no), "fail", "no-prf" (saved where FileKey gets no key),
    /// "no-key-at-save" (no key from the save, so a sign-in gets it), or saved with its key ("late": also once the step
    /// has ended, as a security key can). `main`: the ID of the passkey being backed up.
    private func createBackupPasskey(_ step: KeyStep, name: String, main: Data, generation gen: Int, on anchor: NSWindow) async throws -> CreatedPasskey {
        passkey.anchor = anchor
        let made: CreatedPasskey
        let tag: String
        #if FILEKEY_TEST_HOOKS
        let d = UserDefaults.standard
        if let hex = d.string(forKey: "FKTestPRFHex") {
            testKeyReleased = false
            let stand = await testSheet(on: anchor, for: step)
            defer { if let stand { anchor.endSheet(stand) } }
            let until = Date().addingTimeInterval(TimeInterval(max(0, d.integer(forKey: "FKTestKeyDelayMs"))) / 1000)
            let hold = d.bool(forKey: "FKTestKeyHold")
            let answer = d.string(forKey: "FKTestBackupCreateResult") ?? "ok", late = answer == "late"
            while late || step.ended == nil, hold ? !testKeyReleased : Date() < until {
                try? await Task.sleep(nanoseconds: 20_000_000)
            }
            if !late {
                if let e = step.ended { throw e }
                guard gen == generation else { throw FileKeyError("cancelled", "Stopped") }
            }
            let key = Data(hex: d.string(forKey: "FKTestBackupPRFHex") ?? hex) ?? Data()
            let id = Data(SHA256.hash(data: key).prefix(16))
            let via = d.string(forKey: "FKTestBackupVia") ?? "the test stand-in"
            switch answer {
            case "cancel": throw FileKeyError("cancelled", "Cancelled (test hook)")
            case "fail": throw FileKeyError("failed", "The test stand-in failed")
            case "no-prf": made = CreatedPasskey(credentialID: id, name: name, via: via, prf: false)
            case "no-key-at-save": made = CreatedPasskey(credentialID: id, name: name, via: via, prf: true)
            default: made = CreatedPasskey(credentialID: id, name: name, via: via, prf: true, first: SymmetricKey(data: key))
            }
            tag = "test-hook"
        } else {
            made = try await createPasskey(step, generation: gen, name: name, for: "Set Up a Backup", prfSalt: FK.prfInputSalt)
            tag = "passkey"
        }
        #else
        made = try await createPasskey(step, generation: gen, name: name, for: "Set Up a Backup", prfSalt: FK.prfInputSalt)
        tag = "passkey"
        #endif
        if made.via == "security key" { savedOnSecurityKey.insert(made.credentialID) }
        // Every backup key FileKey saves is remembered, also one saved just as its setup was stopped, so it's never
        // backed up as the main passkey; never the main passkey's own credential, should a password manager answer with
        // it.
        if made.credentialID != main { rememberBackupKey(made.credentialID) }
        event("backup-saved-key via=\(tag) prf=\(made.prf ? "yes" : "no") key-at-save=\(made.first == nil ? "no" : "yes")")
        say("Set Up a Backup Key: saved “\(name)”, via \(made.via).")
        // Stopped, or out of time, while the sheet was open: drop it.
        if let e = step.ended { throw e }
        guard gen == generation else { throw FileKeyError("cancelled", "Stopped") }
        return made
    }

    /// Whether two identities are the same passkey's: their keys compared in full, never by passkey code (32 bits).
    private func sameKeys(_ a: Identity, _ b: Identity) -> Bool {
        var x = a.masterPrkBytes, y = b.masterPrkBytes
        defer {
            wipe(&x)
            wipe(&y)
        }
        return constantTimeEquals(x, y)
    }

    /// The chooser on the backup window for the recovery file's folder. A stop cancels it. Test builds:
    /// FKTestBackupFolder answers instead (a path, or "-" for Cancel).
    private func backupChooseFolder() async -> URL? {
        #if FILEKEY_TEST_HOOKS
        if let path = UserDefaults.standard.string(forKey: "FKTestBackupFolder") {
            event("backup-chooser mode=folder answered=test")
            return path == "-" ? nil : URL(fileURLWithPath: path)
        }
        #endif
        let p = NSOpenPanel()
        p.allowsMultipleSelection = false
        p.canChooseFiles = false
        p.canChooseDirectories = true
        p.canCreateDirectories = true
        p.prompt = "Save Here"
        p.message = "Choose where to save the recovery file. You can copy it somewhere else after."
        p.directoryURL = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
        backupPanel = p
        defer { if backupPanel === p { backupPanel = nil } }
        event("backup-chooser mode=folder")
        let response = await withCheckedContinuation { c in p.beginSheetModal(for: backupWindow.window) { c.resume(returning: $0) } }
        return response == .OK ? p.url : nil
    }

    // The backup window's screens. Plain words, short: say what to do.

    private func backupScreen(_ state: String, _ headline: String, _ detail: String, note: String = "",
                              buttons: [PasskeySetupWindow.Button] = [], waiting: Bool = false) -> PasskeySetupWindow.Screen {
        .init(state: state, title: Self.backupTitle, headline: headline, detail: detail, note: note, buttons: buttons, waiting: waiting)
    }

    private static let cancelButton = PasskeySetupWindow.Button(title: "Cancel", choice: .cancel, role: .cancel)
    private static let tryAgainButton = PasskeySetupWindow.Button(title: "Try Again", choice: .again, role: .preferred)

    /// The first screen, laid out as the welcome window is: the two things it makes, a row each. The user's own words.
    private func backupIntroScreen() -> PasskeySetupWindow.Screen {
        .init(state: "intro", title: Self.backupTitle,
              headline: "Set up a backup",
              detail: "If you lose your passkey, these two get you back in.",
              buttons: [Self.cancelButton, .init(title: "Continue", choice: .ok, role: .preferred)],
              centered: true,
              rows: [.init(symbol: "key", title: "Backup key",
                           text: "A second passkey. Save it somewhere other than your main one, like another password manager or security key."),
                     .init(symbol: "lock.doc", title: "Encrypted recovery file",
                           text: "Save a copy of this file somewhere you can always access. It contains your recovery code, encrypted with your backup key.")])
    }

    /// The name a backup key gets, so pickers tell it from the main passkey, and one from another: FileKey Backup,
    /// the day and the minute it was saved.
    private var backupPasskeyName: String {
        // As the name box would keep it (one line, at most its length), so what shows is what's saved.
        PasskeySetupWindow.cleanName("FileKey Backup · \(Date().formatted(.dateTime.month(.abbreviated).day().year().hour().minute()))")
            .trimmingCharacters(in: .whitespaces)
    }

    /// Passkeys FileKey saved on a security key since it started (their credential IDs): a sheet for one of them asks
    /// that security key alone.
    private var savedOnSecurityKey: Set<Data> = []

    /// The backup keys FileKey made on this Mac (their credential IDs, in hex, newest first; FKBackupKeyIDs): never
    /// taken as the passkey to back up.
    private var backupKeyIDs: [String] { UserDefaults.standard.stringArray(forKey: "FKBackupKeyIDs") ?? [] }

    private func rememberBackupKey(_ credentialID: Data) {
        guard !credentialID.isEmpty else { return }
        var ids = backupKeyIDs.filter { $0 != credentialID.hex }
        ids.insert(credentialID.hex, at: 0)
        UserDefaults.standard.set(Array(ids.prefix(50)), forKey: "FKBackupKeyIDs")
    }

    /// The name of a backup key this setup saved, or asked to save, that isn't set up yet: if the setup ends before
    /// its recovery file is named, or saves another instead, the Logs say it may be left in the password manager.
    private var backupKeyLeft: String?

    private func noteBackupKeyLeft() {
        guard let name = backupKeyLeft else { return }
        backupKeyLeft = nil
        event("backup-left")
        say("Set Up a Backup Key didn't use “\(name)”. If it was saved, it isn't a backup key, and you can delete it where it was saved.")
    }

    private func backupSaveScreen(_ name: String) -> PasskeySetupWindow.Screen {
        backupScreen("save", "Save your backup key",
                     oneKeyPluggedIn ? "Save “\(name)” in the passkey window, or touch your security key to save it there."
                                     : "Save “\(name)” in the passkey window.", waiting: true)
    }

    private func backupNoKeyScreen(_ name: String) -> PasskeySetupWindow.Screen {
        backupScreen("no-key", "That passkey can't be a backup key",
                     "“\(name)” was saved, but it doesn't work with FileKey. Try again and save it somewhere else. You can delete that one.",
                     buttons: [Self.cancelButton, Self.tryAgainButton])
    }

    private func backupFolderScreen() -> PasskeySetupWindow.Screen {
        backupScreen("choose-folder", "Choose where to save the recovery file", "You can copy it somewhere else after.", waiting: true)
    }

    private func backupFolderRefusedScreen(_ error: Error) -> PasskeySetupWindow.Screen {
        (error as? FileKeyError)?.code == "recovery_folder"
            ? backupScreen("folder-refused", "Choose a folder on this Mac",
                           "FileKey can't save the recovery file on that disk. Save it on this Mac, then copy it to the drive.",
                           buttons: [Self.cancelButton, .init(title: "Choose Another Folder…", choice: .again, role: .preferred)])
            : backupScreen("folder-refused", "Choose another folder", errorSentence(error),
                           buttons: [Self.cancelButton, .init(title: "Choose Another Folder…", choice: .again, role: .preferred)])
    }

    /// A step's own window, before its passkey sheet: what the sheet is for, and the button that brings it down. Test
    /// builds: FKTestBackupStepsAuto answers it at once, as that button would.
    private func backupStep(_ screen: PasskeySetupWindow.Screen) async -> Bool {
        #if FILEKEY_TEST_HOOKS
        if UserDefaults.standard.bool(forKey: "FKTestBackupStepsAuto") {
            backupWindow.show(screen)
            event("backup-step auto=\(screen.state)")
            return true
        }
        #endif
        return await backupWindow.ask(screen) == .ok
    }

    /// The backup key's window: Create Backup Key or Use Existing Passkey (or Cancel). Test builds: FKTestBackupStepsAuto
    /// answers it at once, with Use Existing Passkey when FKTestBackupUseExisting is set.
    private func backupChoice(_ screen: PasskeySetupWindow.Screen) async -> PasskeySetupWindow.Choice {
        #if FILEKEY_TEST_HOOKS
        if UserDefaults.standard.bool(forKey: "FKTestBackupStepsAuto") {
            backupWindow.show(screen)
            let existing = UserDefaults.standard.bool(forKey: "FKTestBackupUseExisting")
            event("backup-step auto=\(screen.state)\(existing ? " existing" : "")")
            return existing ? .existing : .ok
        }
        #endif
        return await backupWindow.ask(screen)
    }

    private func backupExistingScreen() -> PasskeySetupWindow.Screen {
        backupScreen("existing", "Use your backup key",
                     oneKeyPluggedIn ? "Choose it in the passkey window, or touch your security key. It can't be your main passkey."
                                     : "Choose it in the passkey window. It can't be your main passkey.", waiting: true)
    }

    private static let continueButton = PasskeySetupWindow.Button(title: "Continue", choice: .ok, role: .preferred)

    private func backupMainAskScreen(_ file: URL?) -> PasskeySetupWindow.Screen {
        backupScreen("main-ask", "First, your passkey",
                     file == nil ? "Use the passkey you encrypt your files with. It's the one you're backing up."
                                 : "Use the passkey you just encrypted with. It's the one you're backing up.",
                     buttons: [Self.cancelButton, Self.continueButton])
    }

    private func backupNameScreen() -> PasskeySetupWindow.Screen {
        .init(state: "name", title: Self.backupTitle, headline: "Next, create your backup key",
              detail: "It's a new passkey. Name it, then save it somewhere other than your main passkey, like another password manager or a security key.",
              buttons: [.init(title: "Use Existing Passkey", choice: .existing, role: .leading), Self.cancelButton,
                        .init(title: "Create Backup Key", choice: .ok, role: .preferred)], showsName: true)
    }

    private func backupSpareAskScreen() -> PasskeySetupWindow.Screen {
        backupScreen("spare-ask", "Now use your backup key", "Use it in the passkey window.", buttons: [Self.cancelButton, Self.continueButton])
    }

    private func backupCheckAskScreen() -> PasskeySetupWindow.Screen {
        backupScreen("check-ask", "Last, check your backup key", "Use your backup key once more, so FileKey knows it works.",
                     buttons: [Self.cancelButton, Self.continueButton])
    }

    private func backupMainIsBackupScreen() -> PasskeySetupWindow.Screen {
        backupScreen("main-is-backup", "That's a backup key", "Use the passkey you encrypt your files with.",
                     buttons: [Self.cancelButton, Self.tryAgainButton])
    }

    private func backupMainScreen(_ file: URL?) -> PasskeySetupWindow.Screen {
        backupScreen("main", "Use your passkey",
                     file.map { "Use the passkey you encrypted \(display($0)) with." } ?? "Use the passkey you encrypt your files with.", waiting: true)
    }

    private func backupMainWrongScreen(_ file: URL) -> PasskeySetupWindow.Screen {
        backupScreen("main-wrong", "That passkey doesn't open \(display(file))", "Try again with the passkey you encrypted it with.",
                     buttons: [Self.cancelButton, Self.tryAgainButton])
    }

    private func backupSpareScreen() -> PasskeySetupWindow.Screen {
        backupScreen("spare", "Now use your backup key", "Use it in the passkey window.", waiting: true)
    }

    private func backupSameScreen() -> PasskeySetupWindow.Screen {
        backupScreen("same", "That's the same passkey",
                     "Your backup key has to be a different passkey. Try again with another one.",
                     buttons: [Self.cancelButton, Self.tryAgainButton])
    }

    private func backupInconsistentScreen() -> PasskeySetupWindow.Screen {
        backupScreen("inconsistent", "That's the same passkey",
                     "It also answered differently than a moment ago. Try again with another one.",
                     buttons: [Self.cancelButton, Self.tryAgainButton])
    }

    private func backupCheckScreen() -> PasskeySetupWindow.Screen {
        backupScreen("check", "Use your backup key once more", "FileKey checks it opens the recovery file before saving it.", waiting: true)
    }

    private func backupOtherPasskeyScreen() -> PasskeySetupWindow.Screen {
        backupScreen("other-passkey", "That was a different passkey", "Use the same backup key as a moment ago.",
                     buttons: [Self.cancelButton, Self.tryAgainButton])
    }

    private func backupAnsweredDifferentlyScreen() -> PasskeySetupWindow.Screen {
        backupScreen("answered-differently", "Your backup key answered differently",
                     "It gave a different answer the second time, so FileKey didn't save the recovery file. Try again.",
                     buttons: [Self.cancelButton, Self.tryAgainButton])
    }

    private func backupSavingScreen() -> PasskeySetupWindow.Screen {
        backupScreen("saving", "Saving the recovery file", "FileKey is saving it in the folder you chose.", waiting: true)
    }

    private func backupSaveFailedScreen(_ error: Error) -> PasskeySetupWindow.Screen {
        backupScreen("save-failed", "Couldn't save the recovery file", errorSentence(error), buttons: [Self.cancelButton, Self.tryAgainButton])
    }

    private func backupSaidNoScreen(saving: Bool = false) -> PasskeySetupWindow.Screen {
        backupScreen("said-no", saving ? "Your backup key wasn't saved" : "No passkey was used", "Try again when you're ready.",
                     buttons: [Self.cancelButton, Self.tryAgainButton])
    }

    private func backupDoneScreen(_ saved: SavedRecoveryFile) -> PasskeySetupWindow.Screen {
        // The older-file note only when this folder had one already (the new file took a numbered name).
        backupScreen("done", "Your backup key is set up",
                     "Keep a copy of “\(saved.name)” somewhere off this Mac, like your email.",
                     note: saved.url.lastPathComponent == FileOps.lockedName(FileOps.recoveryFileName, 0) ? ""
                         : "Keep your older recovery file too, as long as you have files from its passkey.",
                     buttons: [.init(title: "Show in Finder", choice: .show, role: .leading), .init(title: "Done", choice: .done, role: .preferred)])
    }

    private func backupFailedScreen(_ line: String) -> PasskeySetupWindow.Screen {
        backupScreen("failed", "Couldn't set up a backup key", line, buttons: [.init(title: "OK", choice: .done, role: .preferred)])
    }

    /// Enter Recovery Code in the menu: the window waiting for a code, brought forward.
    @objc private func showRecoveryEntry() { recoveryEntry.bringForward() }

    /// How long a copied recovery code stays on the clipboard.
    private var recoveryClipboardSeconds: Int {
        #if FILEKEY_TEST_HOOKS
        let s = UserDefaults.standard.integer(forKey: "FKTestClipboardSecs")
        if s > 0 { return s }
        #endif
        return 30
    }

    /// Copy in the recovery code's window.
    private func copyRecoveryCode(_ words: String) {
        let seconds = recoveryClipboardSeconds
        guard recoveryClipboard.copy(words, for: seconds) else {
            recoveryWindow.noteCopyFailed()
            event("recovery-copy-failed")
            return
        }
        recoveryWindow.noteCopied(seconds)
        event("recovery-copied")
    }

    /// Where the recovery code's Copy goes: the clipboard, or in test builds a pasteboard of their own.
    private static var recoveryPasteboard: NSPasteboard {
        #if FILEKEY_TEST_HOOKS
        return NSPasteboard(name: NSPasteboard.Name("app.filekey.mac.test.clipboard"))
        #else
        return .general
        #endif
    }

    // MARK: Check for Updates

    /// The window that says what a check found, made the first time it's needed.
    private lazy var updateWindow: UpdateWindow = {
        let w = UpdateWindow()
        #if FILEKEY_TEST_HOOKS
        w.changed = { [weak self, weak w] in
            guard let self, let w else { return }
            self.event("update-window \(w.shown)")
        }
        #endif
        return w
    }()
    /// The check in progress, if any.
    private var updateTask: Task<Void, Never>?
    /// Goes up with each check and each cancel, so the answer to a cancelled check is dropped.
    private var updateCheckID = 0
    /// The install in progress, if any: from Install until FileKey quits for the new version to open, or it stops.
    private var installTask: Task<Void, Never>?
    /// Goes up with each install and each cancel, so what a cancelled install was doing is dropped.
    private var installID = 0
    /// The temp folder with the new version in it, while it waits to be swapped in.
    private var installStaging: URL?
    /// The step that writes out the download, opens it and checks what's in it, while it runs: Cancel stops it, and
    /// quitting waits for it to finish, since it has the disk image open.
    private var installStage: (task: Task<UpdateInstall.Staged, Error>, done: DispatchGroup)?

    /// Only when the person chooses it: FileKey never checks on its own. While a check or an install runs, choosing it
    /// again brings its window forward.
    @objc private func checkForUpdates() {
        if updateTask != nil || installTask != nil {
            updateWindow.bringForward()
            return
        }
        updateCheckID += 1
        let id = updateCheckID
        let (version, build) = appVersion
        updateWindow.showChecking { [weak self] in self?.cancelUpdateCheck(id) }
        event("update-check started")
        let url = updateURL
        let bundle = Bundle.main.bundleURL
        updateTask = Task { [weak self] in
            #if FILEKEY_TEST_HOOKS
            // FKTestUpdateDelayMs: an answer that takes its time, so the suite sees the window while it checks.
            let delay = UserDefaults.standard.integer(forKey: "FKTestUpdateDelayMs")
            if delay > 0 { try? await Task.sleep(nanoseconds: UInt64(delay) * 1_000_000) }
            #endif
            var result = UpdateResult.failed("test-no-url")
            if let url { result = await UpdateCheck.fetch(from: url, currentBuild: build) }
            // Whether this copy can install it itself, worked out away from the main thread (it reads this copy's
            // signature).
            var blocker: String?
            if case .newer(let latest) = result {
                blocker = await Task.detached { UpdateInstall.blocker(sha256: latest.sha256, bundle: bundle) }.value
            }
            guard let self, id == self.updateCheckID else { return }
            self.updateTask = nil
            self.showUpdateResult(result, blocker: blocker, version: version, build: build)
        }
    }

    /// Cancel (or the window's close button) while checking: stop asking, and drop any answer.
    private func cancelUpdateCheck(_ id: Int) {
        guard id == updateCheckID, let task = updateTask else { return }
        updateCheckID += 1
        updateTask = nil
        task.cancel()
        event("update-check result=cancelled")
    }

    /// What the check found. `blocker` says why this copy can't install a newer version itself (nil: it can).
    private func showUpdateResult(_ result: UpdateResult, blocker: String?, version: String, build: String) {
        switch result {
        case .current:
            updateWindow.showResult(headline: "FileKey is up to date",
                                    detail: "You have version \(version) (build \(build)).",
                                    primary: ("OK", {}))
            say("FileKey \(version) (build \(build)) is up to date.")
            event("update-check result=current")
        case .newer(let latest):
            // Install when this copy can put the new version in its own place, otherwise Download (the page).
            let digest = blocker == nil ? latest.sha256 : nil
            let verb = digest == nil ? "download" : "install"
            // Builds are what's compared, so two of one version tell each other apart by build.
            let detail = latest.version == version
                ? "Build \(latest.build) is ready to \(verb). You have build \(build)."
                : "Version \(latest.version) is ready to \(verb). You have \(version)."
            // What's new in every version since this one, newest first (none for a new build of this version).
            let changes = UpdateCheck.changes(latest.whatsNew, after: version, through: latest.version)
            if let digest {
                updateWindow.showResult(headline: "A new version is available", detail: detail, changes: changes,
                                        primary: ("Install", { [weak self] in self?.install(latest, digest: digest, current: build) }),
                                        secondary: ("Not Now", {}))
            } else {
                updateWindow.showResult(headline: "A new version is available", detail: detail, changes: changes,
                                        primary: ("Download", { [weak self] in self?.openDownloadPage(latest.page) }),
                                        secondary: ("Not Now", {}))
            }
            say("FileKey \(latest.version) (build \(latest.build)) is available. You have \(version) (build \(build)).")
            if let blocker { say(Self.cantInstallReason(blocker)) }
            event("update-check result=newer page=\(latest.pageGiven ? "given" : "default") install=\(blocker ?? "yes")")
        case .failed(let reason):
            let why: String = switch reason {
            case "no-info": "filekey.app doesn't list a version of FileKey for Mac yet."
            case "unreadable": "The version information on filekey.app couldn't be read."
            case "unreachable": "Couldn't reach filekey.app. Check your internet connection and try again."
            case "test-no-url": "This test build checks only a local file, named with FKTestUpdateURL."
            default: "filekey.app answered with an error (\(reason)). Try again later."
            }
            updateWindow.showResult(headline: "Couldn't check for updates", detail: why, primary: ("OK", {}))
            say("Couldn't check for updates: \(why)")
            event("update-check result=failed reason=\(reason)")
        }
    }

    /// Where the newest version is listed. Test builds never ask filekey.app: they read only a local file that
    /// the tests name, and have nothing to check without one.
    private var updateURL: URL? {
        #if FILEKEY_TEST_HOOKS
        guard let text = UserDefaults.standard.string(forKey: "FKTestUpdateURL"), let url = URL(string: text), url.isFileURL else { return nil }
        return url
        #else
        return UpdateCheck.defaultURL
        #endif
    }

    /// For the Logs window: why Install isn't offered (UpdateInstall.blocker), and what to do instead.
    private static func cantInstallReason(_ blocker: String) -> String {
        switch blocker {
        case "translocated", "read-only", "protected": "To install updates from FileKey, move FileKey to your Applications folder and open it from there."
        case "not-writable": "This Mac account can't change FileKey where it is, so download the new version from filekey.app."
        case "no-swap": "FileKey can't install updates on the disk it's on, so download the new version from filekey.app."
        case "not-release": "This copy of FileKey isn't a release, so it can't install updates itself."
        default: "This version is a download only. Get it from filekey.app."
        }
    }

    /// Download, in the update window: the download page, in the browser. Test builds open nothing: a Return typed
    /// while a test run brings this window forward mustn't open a browser tab.
    private func openDownloadPage(_ page: URL) {
        #if FILEKEY_TEST_HOOKS
        event("update-download opened=no")
        #else
        NSWorkspace.shared.open(page)
        event("update-download")
        #endif
    }

    /// Install, in the update window: download the new version and check it (UpdateInstall), wait until quitting
    /// wouldn't get in the way of anything, then put it in this copy's place and quit, for it to open.
    private func install(_ latest: LatestVersion, digest: String, current: String) {
        guard installTask == nil else { return updateWindow.bringForward() }
        installID += 1
        let id = installID
        let bundle = Bundle.main.bundleURL
        let source = UpdateInstall.dmgURL(beside: updateURL ?? UpdateCheck.defaultURL)
        updateWindow.showWorking(headline: "Installing FileKey \(latest.version)…", detail: "FileKey will reopen when it's done.") { [weak self] in
            self?.cancelInstall(id)
        }
        say("Installing FileKey \(latest.version) (build \(latest.build)).")
        event("update-install started")
        installTask = Task { [weak self] in
            do {
                #if FILEKEY_TEST_HOOKS
                // FKTestInstallDelayMs: an install that takes its time, so the suite can cancel it on the way.
                let delay = UserDefaults.standard.integer(forKey: "FKTestInstallDelayMs")
                if delay > 0 { try await Task.sleep(nanoseconds: UInt64(delay) * 1_000_000) }
                #endif
                let data = try await UpdateInstall.download(source, digest: digest)
                guard let self, id == self.installID else { return }
                // Writing it out, opening it and checking what's in it take a moment, so not on the main thread.
                let done = DispatchGroup()
                done.enter()
                let stage = Task.detached { () throws -> UpdateInstall.Staged in
                    defer { done.leave() }
                    let staged = try UpdateInstall.stage(data, near: bundle, version: latest.version, build: latest.build, newerThan: current)
                    // Stopped meanwhile: nothing will take it, and quitting doesn't wait past this, so it goes now.
                    guard !Task.isCancelled else {
                        FileOps.removeScratch(staged.folder)
                        throw CancellationError()
                    }
                    return staged
                }
                self.installStage = (stage, done)
                let staged = try await stage.value
                guard id == self.installID else { return FileOps.removeScratch(staged.folder) }
                self.installStage = nil
                self.installStaging = staged.folder
                await self.swapWhenFree(staged, latest: latest, id: id)
            } catch {
                guard let self, id == self.installID else { return }
                self.installFailed(error as? InstallFailure ?? InstallFailure(code: "other"), latest: latest)
            }
        }
    }

    /// Whether quitting now would get in the way of something: work in progress or waiting its turn, a passkey sheet
    /// or the setup window, a chooser, the recovery code shown, on the clipboard or waiting to be typed in, or a
    /// report not yet seen.
    private var updateWouldInterrupt: Bool {
        !jobs.isEmpty || keyBusy || !places.isEmpty || sheetAnchor.isUp || setupWindow.isOpen || chooser != nil
            || backupPending || backupWindow.isOpen
            || showingRecovery || recoveryWindow.isOpen || recoveryEntryBusy || recoveryEntry.isOpen
            || recoveryClipboard.holdsCopy || !progressIdle
    }

    /// The new version is checked and waiting: once quitting wouldn't get in the way of anything, swap it into this
    /// copy's place, remove the old copy with the temp folder the swap left it in, quit, and have the new one open.
    /// That folder goes now, not at the next launch: macOS lets only the app that made it into it, and the new version
    /// may not count as that app.
    private func swapWhenFree(_ staged: UpdateInstall.Staged, latest: LatestVersion, id: Int) async {
        if updateWouldInterrupt {
            updateWindow.showWorking(headline: "Installing FileKey \(latest.version)…",
                                     detail: "FileKey will reopen once it's done with what it's doing.") { [weak self] in
                self?.cancelInstall(id)
            }
            say("FileKey \(latest.version) is ready. FileKey will reopen once it's done with what it's doing.")
            event("update-install waiting")
            while updateWouldInterrupt {
                try? await Task.sleep(nanoseconds: 200_000_000)
                guard id == installID, !quitting else { return }
            }
        }
        guard id == installID, !quitting else { return }
        let bundle = Bundle.main.bundleURL
        let old: URL
        do {
            old = try UpdateInstall.swap(bundle, with: staged.app)
        } catch {
            return installFailed(error as? InstallFailure ?? InstallFailure(code: "replace"), latest: latest)
        }
        installTask = nil
        installStaging = nil
        // This copy runs on from what it already has open, and its own place holds the new version now, so the old
        // files can go while it does.
        FileOps.removeScratch(staged.folder)
        UserDefaults.standard.set(latest.build, forKey: "FKUpdatedTo")
        // So the new version lists what's new since this one.
        UserDefaults.standard.set(appVersion.0, forKey: "FKUpdatedFrom")
        do {
            try UpdateInstall.reopen(bundle, after: getpid(), old: old, background: testHooksActive)
        } catch {
            // Nothing to open the new version once this copy quits, so this copy stays open: the new version opens
            // the next time FileKey does.
            updateWindow.showResult(headline: "FileKey \(latest.version) is installed",
                                    detail: "Quit FileKey and open it again to start using it.", primary: ("OK", {}))
            say("Installed FileKey \(latest.version) (build \(latest.build)). Quit FileKey and open it again to start using it.")
            return event("update-install result=installed reopen=failed")
        }
        say("Installed FileKey \(latest.version) (build \(latest.build)). FileKey is reopening.")
        event("update-install result=installed")
        NSApp.terminate(nil)
    }

    /// Cancel (or the window's close button) while installing, or quitting meanwhile: stop, and remove what was
    /// downloaded. Nothing has changed yet: the swap is the last step, and it happens all at once.
    private func cancelInstall(_ id: Int, quitting: Bool = false) {
        guard id == installID, let task = installTask else { return }
        installID += 1
        installTask = nil
        task.cancel()
        installStage?.task.cancel()
        installStage = nil
        if let folder = installStaging {
            FileOps.removeScratch(folder)
            installStaging = nil
        }
        say("Stopped installing the update. Nothing was changed.")
        event("update-install result=cancelled\(quitting ? " by=quit" : "")")
    }

    private func installFailed(_ failure: InstallFailure, latest: LatestVersion) {
        installID += 1
        installTask = nil
        installStage = nil
        if let folder = installStaging {
            FileOps.removeScratch(folder)
            installStaging = nil
        }
        let why: String = switch failure.code {
        case "download": "Couldn't download it from filekey.app. Check your internet connection and try again."
        case "checksum", "version": "The download didn't match the version filekey.app lists. Try again in a few minutes."
        case "unreadable": "The download couldn't be opened. Try again in a few minutes."
        case "signature": "The download isn't signed by FileKey, so it wasn't installed."
        case "system" where !failure.needs.isEmpty: "FileKey \(latest.version) needs macOS \(failure.needs) or later."
        case "system": "FileKey \(latest.version) doesn't run on this Mac."
        case "replace": "FileKey couldn't replace itself. Download the new version from filekey.app instead."
        default: "Something went wrong. Download the new version from filekey.app instead."
        }
        if failure.code == "system" {
            updateWindow.showResult(headline: "Couldn't install the update", detail: why, primary: ("OK", {}))
        } else {
            updateWindow.showResult(headline: "Couldn't install the update", detail: why,
                                    primary: ("Download", { [weak self] in self?.openDownloadPage(latest.page) }),
                                    secondary: ("Not Now", {}))
        }
        say("Couldn't install FileKey \(latest.version) (build \(latest.build)): \(why)")
        event("update-install result=failed reason=\(failure.code)")
    }

    /// The first launch after Install: say what this copy is now, and what's new in it. FKUpdatedTo is the build the
    /// install put in place, so a copy that isn't that build says nothing. FKUpdatedFrom is the version it replaced;
    /// 1.2 and earlier don't leave one, and then the list has only this version's own lines.
    private func noteUpdate(version: String, build: String) {
        guard let to = UserDefaults.standard.string(forKey: "FKUpdatedTo") else { return }
        let from = UserDefaults.standard.string(forKey: "FKUpdatedFrom")
        UserDefaults.standard.removeObject(forKey: "FKUpdatedTo")
        UserDefaults.standard.removeObject(forKey: "FKUpdatedFrom")
        guard to == build else { return event("update-flag stale") }
        say("FileKey was updated to \(version) (build \(build)).")
        event("update-installed build=\(build)")
        // The lines come from latest.json, asked for once more right after the Install the person chose, for 5
        // seconds at most; with no answer, the window shows without them.
        guard let url = updateURL else { return showUpdated(version: version, build: build, changes: []) }
        // A check chosen meanwhile has the window, and its answer says which version this is: the lines never
        // replace it, or what it went on to (an offer, an install).
        let check = updateCheckID
        Task { [weak self] in
            #if FILEKEY_TEST_HOOKS
            // FKTestUpdateDelayMs: lines that take their time, so the suite can choose a check while they come.
            let delay = UserDefaults.standard.integer(forKey: "FKTestUpdateDelayMs")
            if delay > 0 { try? await Task.sleep(nanoseconds: UInt64(delay) * 1_000_000) }
            #endif
            let list = await UpdateCheck.whatsNew(from: url, wait: 5)
            guard let self else { return }
            guard check == self.updateCheckID, self.updateTask == nil, self.installTask == nil else {
                return self.event("update-notes skipped=busy")
            }
            self.showUpdated(version: version, build: build, changes: UpdateCheck.changes(list, after: from, through: version))
        }
    }

    private func showUpdated(version: String, build: String, changes: [String]) {
        event("update-notes count=\(changes.count)")
        updateWindow.showResult(headline: "FileKey is up to date", detail: "You now have version \(version) (build \(build)).",
                                changes: changes, primary: ("OK", {}))
    }

    // MARK: Contact Us

    private static let contactAddress = "contact@filekey.app"

    /// A new email to FileKey in the person's email app, with this copy's version at the bottom so the answer
    /// can fit it. Nothing is sent until they send it.
    @objc private func contactUs() {
        event("contact")
        guard let url = contactURL, NSWorkspace.shared.open(url) else {
            say("No email app opened. You can write to \(Self.contactAddress).")
            showLogs()
            return
        }
    }

    private var contactURL: URL? {
        let (version, build) = appVersion
        let os = ProcessInfo.processInfo.operatingSystemVersion
        var c = URLComponents()
        c.scheme = "mailto"
        c.path = Self.contactAddress
        c.queryItems = [
            URLQueryItem(name: "subject", value: "FileKey for Mac"),
            URLQueryItem(name: "body", value: "\n\n\nFileKey for Mac \(version) (build \(build)), macOS \(os.majorVersion).\(os.minorVersion).\(os.patchVersion)"),
        ]
        return c.url
    }

    // MARK: Open at Login

    /// Open at Login is on by default, so FileKey's menu bar icon is back after a restart: the first launch from a
    /// lasting place turns it on. Once only: FKOpenAtLoginSet notes that it's been turned on (or left waiting for
    /// the person's approval), or that the person chose in the menu, and from then on their choice stands, one
    /// made in System Settings too. A launch that couldn't turn it on leaves no note, so the next one tries again.
    private func applyOpenAtLoginDefault() {
        let defaults = UserDefaults.standard
        let path = Bundle.main.bundlePath
        let readOnly = (try? URL(fileURLWithPath: path).resourceValues(forKeys: [.volumeIsReadOnlyKey]))?.volumeIsReadOnly ?? false
        switch LoginItem.launchDefault(alreadySet: defaults.bool(forKey: "FKOpenAtLoginSet"), bundlePath: path, readOnlyVolume: readOnly) {
        case .leave(let why):
            event("login-item default skipped for=\(why) state=\(LoginItem.state.rawValue)")
        case .turnOn:
            // Already on (the person added FileKey in System Settings, say), or waiting for their approval there:
            // nothing to turn on.
            let before = LoginItem.state
            let failure = before == .on || before == .needsApproval ? nil : LoginItem.turnOn()
            let after = LoginItem.state
            if LoginItem.settled(failure: failure, after: after) { defaults.set(true, forKey: "FKOpenAtLoginSet") }
            event("login-item default state=\(after.rawValue)\(failure.map { " failed=\($0)" } ?? "")")
        }
    }

    /// Open at Login in the menu, checked while it's on: picking it turns it off, or on. It opens no window of
    /// FileKey's, so it doesn't bring FileKey forward. If macOS wants the person to allow it, Login Items opens in
    /// System Settings; if macOS turns the change down, the Logs window says so.
    @objc private func toggleOpenAtLogin() {
        UserDefaults.standard.set(true, forKey: "FKOpenAtLoginSet")
        let before = LoginItem.state
        let pick = LoginItem.pick(from: before)
        let failure: String? = switch pick {
        case .turnOff: LoginItem.turnOff()
        case .turnOn: LoginItem.turnOn()
        case .openSettings: nil
        }
        let after = LoginItem.state
        var outcome = failure.map { " failed=\($0)" } ?? ""
        switch LoginItem.outcome(of: pick, failure: failure, after: after) {
        case .done:
            break
        case .openSettings:
            LoginItem.openSettings()
            outcome += " opened=settings"
        case .couldNotTurnOn:
            say("Couldn't turn on Open at Login. You can add FileKey in System Settings under Login Items.")
            showLogs()
        case .couldNotTurnOff:
            say("Couldn't turn off Open at Login. You can remove FileKey in System Settings under Login Items.")
            showLogs()
        }
        event("login-item picked from=\(before.rawValue) state=\(after.rawValue)\(outcome)")
    }

    // MARK: Misc

    /// This copy's version (what people see) and build (yyyymmdd.hhmm).
    private var appVersion: (version: String, build: String) { LogsWindow.thisCopy }

    /// The Logs window: only when asked for (Logs in the menu, the passkey match check's codes, Contact Us
    /// with no email app, opening the app with nothing in progress), never for a lock or unlock.
    @objc private func showLogs() {
        logs.show()
        event("logs-window shown")
    }

    /// Show Passkey Prompt (Show Passkey Setup while the setup window has the turn) in the menu. While Continue
    /// waits, it's the go-ahead, as Continue is; then it shows what Show Progress shows.
    @objc private func showPasskeyPrompt() {
        if waitingForContinue != nil { continuePressed(by: "menu") }
        showProgress()
    }

    /// Show Progress in the menu, and what Show Passkey Prompt and a second Show Recovery Code… bring forward: the
    /// open sheet, the setup window, or the progress window. Never a go-ahead while Continue waits, since the
    /// request waiting may not be the one asked about. A menu left open while the work ended offers them still,
    /// with nothing left to show.
    @objc private func showProgress() {
        // The security key's own window, once the key took over from Apple's sheet.
        if keyPrompt.isOpen { return keyPrompt.window.bringForward() }
        if sheetAnchor.holding { return sheetAnchor.present() }
        if setupHoldsKey { return setupWindow.bringForward() }
        if backupHoldsKey { return backupWindow.bringForward() }
        guard !progressIdle else { return }
        presentProgressWindow()
    }
    /// FileKey's website, which Open filekey.app opens in the default browser.
    private static let websiteURL = URL(string: "https://filekey.app")!

    @objc private func openWebsite() {
        event("website")
        NSWorkspace.shared.open(Self.websiteURL)
    }
    @objc private func quit() { NSApp.terminate(nil) }

    #if FILEKEY_TEST_HOOKS
    @objc private func testStop() { stopAll(.test) }

    /// Tests/services.sh: the menu as it would open, without and with Option held, as its items' titles ("-" for
    /// a separator, and a submenu's items in brackets after its title), each after the titles of the items that
    /// bring FileKey to the front when picked and of those with a checkmark.
    @objc private func testMenu() {
        func titles(_ items: [NSMenuItem]) -> String {
            items.map { i in
                if i.isSeparatorItem { return "-" }
                guard let sub = i.submenu else { return i.title }
                return "\(i.title)[\(sub.items.map(\.title).joined(separator: ","))]"
            }.joined(separator: "|")
        }
        for option in [false, true] {
            let menu = NSMenu()
            fillMenu(menu, option: option)
            let all = menu.items.flatMap { [$0] + ($0.submenu?.items ?? []) }
            let forward = all.filter { $0.action == #selector(pickedToComeForward(_:)) }.map(\.title)
            event("menu-forward option=\(option ? 1 : 0) items=\(forward.joined(separator: ","))")
            event("menu-on option=\(option ? 1 : 0) items=\(all.filter { $0.state == .on }.map(\.title).joined(separator: ","))")
            event("menu option=\(option ? 1 : 0) items=\(titles(menu.items))")
        }
    }

    /// Tests/services.sh: pick the item with the notice's title (a submenu's too) from the menu as it would open
    /// with Option held, as a click on it does. "left over: Show Progress" picks a Show Progress from a menu that
    /// stayed open while the work ended.
    @objc private func testMenuPick(_ note: Notification) {
        let title = note.object as? String ?? ""
        if title == "left over: Show Progress" {
            event("test-menu-pick found=left-over")
            pickedToComeForward(item("Show Progress", #selector(showProgress), forward: true))
            return
        }
        let menu = NSMenu()
        fillMenu(menu, option: true)
        let all = menu.items.flatMap { [$0] + ($0.submenu?.items ?? []) }
        guard let picked = all.first(where: { $0.title == title }), let parent = picked.menu,
              let index = parent.items.firstIndex(of: picked) else {
            event("test-menu-pick found=no")
            return
        }
        event("test-menu-pick found=yes")
        parent.performActionForItem(at: index)
    }

    /// How many sets of pictures testWindow has saved, for their file names.
    private var testSnapshots = 0

    /// Tests/services.sh: how the Logs window is laid out, read back from it. With FKTestSnapshotDir set, also
    /// pictures of it, and of the progress and updates windows if they're open, in that folder.
    @objc private func testWindow() {
        event("window-shows \(logs.shownWindow)")
        guard let dir = UserDefaults.standard.string(forKey: "FKTestSnapshotDir") else { return }
        testSnapshots += 1
        let base = URL(fileURLWithPath: dir).appendingPathComponent(String(format: "%02d", testSnapshots))
        var saved: [String] = []
        if logs.window.saveSnapshot(to: base.appendingPathExtension("logs.png")) { saved.append("logs") }
        if progressWindow.isOpen, progressWindow.window.saveSnapshot(to: base.appendingPathExtension("progress.png")) { saved.append("progress") }
        if updateWindow.window.isVisible, updateWindow.window.saveSnapshot(to: base.appendingPathExtension("updates.png")) { saved.append("updates") }
        event("snapshot saved=\(saved.joined(separator: ","))")
    }

    /// Tests/services.sh: press the Logs window's Clear.
    @objc private func testClearLogs() {
        logs.testPressClear()
        event("logs-cleared")
    }

    /// Tests/services.sh: the progress window, read back from it. With FKTestSnapshotDir set, also a picture of
    /// it in that folder.
    @objc private func testProgressWindow() {
        if let dir = UserDefaults.standard.string(forKey: "FKTestSnapshotDir") {
            testSnapshots += 1
            let file = URL(fileURLWithPath: dir).appendingPathComponent(String(format: "%02d.progress.png", testSnapshots))
            _ = progressWindow.window.saveSnapshot(to: file)
        }
        event("progress-window open=\(progressWindow.shown.dropFirst("open=".count))")
    }

    /// Tests/services.sh: press the progress window's OK or Stop, saying whether it showed.
    @objc private func testProgressOK() { event("test-progress-ok pressed=\(progressWindow.testPress("OK") ? "yes" : "no")") }
    @objc private func testProgressContinue() { event("test-progress-continue pressed=\(progressWindow.testPress("Continue") ? "yes" : "no")") }
    @objc private func testProgressClose() { event("test-progress-close pressed=\(progressWindow.testClose() ? "yes" : "no")") }
    /// Check Passkey Match… and Show Recovery Code… as picking them from the menu starts them: FileKey comes
    /// forward first.
    @objc private func testCheckPasskeyMatch() {
        comeForward(via: "menu")
        checkPasskeyMatch()
    }
    @objc private func testShowRecoveryCode() {
        comeForward(via: "menu")
        showRecoveryCode()
    }
    @objc private func testProgressStop() { event("test-progress-stop pressed=\(progressWindow.testPress("Stop") ? "yes" : "no")") }

    /// Tests/services.sh: the screen lock and sleep, as the system's notices would bring them.
    @objc private func testScreenLocked() { systemStop(.screen, test: true) }
    @objc private func testSleep() { systemStop(.sleep, test: true) }

    /// Tests/services.sh: close the updates window as its close button would, saying whether it was open.
    @objc private func testCloseUpdates() {
        event("test-close-updates open=\(updateWindow.window.isVisible ? "yes" : "no")")
        updateWindow.close()
    }

    /// Tests/services.sh: press the update window's button with the title the notice carries, as a click would.
    @objc private func testUpdatePress(_ note: Notification) {
        let title = note.object as? String ?? ""
        event("test-update-press pressed=\(updateWindow.testPress(title) ? "yes" : "no")")
    }

    /// Pictures of the buttons' shade: the pointer comes over the shown button with the title the notice carries, and
    /// so off every other, as far as the buttons know (the real pointer doesn't move).
    @objc private func testHoverButton(_ note: Notification) {
        let title = note.object as? String ?? ""
        var found: HoverButton?
        for view in NSApp.windows.filter(\.isVisible).compactMap(\.contentView) {
            for button in Self.hoverButtons(in: view) {
                let over = found == nil && button.title == title && !button.isHiddenOrHasHiddenAncestor
                if over { found = button }
                button.pointer(over: over)
            }
        }
        event("test-hover-button found=\(found == nil ? "no" : "yes") look=\(found?.look ?? "none")")
    }

    private static func hoverButtons(in view: NSView) -> [HoverButton] {
        (view as? HoverButton).map { [$0] } ?? view.subviews.flatMap { hoverButtons(in: $0) }
    }

    /// Tests/services.sh: the first launch's after-an-update step again (FKUpdatedTo and FKUpdatedFrom as the suite
    /// sets them), so a check can be chosen while it waits for its What's new lines.
    @objc private func testNoteUpdate() {
        event("test-note-update")
        let (version, build) = appVersion
        noteUpdate(version: version, build: build)
    }

    /// Pictures of a window as it looks in front: the shown window with the title the notice carries takes the keyboard
    /// (a window that came up while FileKey wasn't the app in front doesn't, even once FileKey is).
    @objc private func testWindowKey(_ note: Notification) {
        let title = note.object as? String ?? ""
        let window = NSApp.windows.first { $0.isVisible && $0.title == title }
        window?.makeKeyAndOrderFront(nil)
        event("test-window-key found=\(window == nil ? "no" : "yes") key=\(window?.isKeyWindow == true ? "yes" : "no")")
    }

    /// Tests/services.sh: the email Contact Us would start, without starting it.
    /// Tests/services.sh: the page Open filekey.app would open, read back without opening a browser.
    @objc private func testWebsite() {
        event("website url=\(Self.websiteURL.absoluteString)")
    }

    @objc private func testContact() {
        event("contact url=\(contactURL?.absoluteString ?? "none")")
    }
    /// Close the open chooser as its Cancel button would, saying which one was open then (none, lock, unlock or
    /// recovery), so the test can tell its own close from a chooser that had already closed.
    @objc private func testCloseChooser() {
        event("test-close-chooser open=\(chooser?.purpose.rawValue ?? "none")")
        chooser?.panel.cancel(nil)
    }
    /// The open chooser, read back: which one, its button, what it says, and whether it takes several items and
    /// folders.
    @objc private func testChooserRead() {
        guard let open = chooser else { return event("chooser-shows open=none") }
        let p = open.panel
        event("chooser-shows open=\(open.purpose.rawValue) | prompt=\(p.prompt ?? "") | message=\(p.message ?? "")"
              + " | several=\(p.allowsMultipleSelection ? "yes" : "no") | folders=\(p.canChooseDirectories ? "yes" : "no")")
    }
    /// Answer the open chooser with the notice's files (one per line), as its button would, saying which one was
    /// open then. (A chooser can't be made to pick files itself.)
    @objc private func testChooseAnswer(_ note: Notification) {
        guard let open = chooser else { return event("test-choose-answer open=none") }
        let urls = (note.object as? String ?? "").split(separator: "\n").map { URL(fileURLWithPath: String($0)) }
        event("test-choose-answer open=\(open.purpose.rawValue)")
        // The chooser's own answer then comes with these files, as its button would give it.
        testChooserAnswer = (open.panel, urls)
        open.panel.cancel(nil)
    }

    /// Tests/services.sh: Show Recovery Code…'s window, read back with a hash for the words. With
    /// FKTestSnapshotDir set, also a picture of it with the words replaced by dots.
    @objc private func testRecoveryWindow() {
        if let dir = UserDefaults.standard.string(forKey: "FKTestSnapshotDir"), recoveryWindow.isOpen {
            testSnapshots += 1
            _ = recoveryWindow.saveMaskedSnapshot(to: URL(fileURLWithPath: dir).appendingPathComponent(String(format: "%02d.recovery.png", testSnapshots)))
        }
        event("recovery-window-shows \(recoveryWindow.shown)")
    }

    /// Tests/services.sh: the setup window, read back from it without its text; the notice's text, if any, is
    /// looked for in it (`mentions`). With FKTestSnapshotDir set, also a picture of it.
    @objc private func testSetupWindow(_ note: Notification) {
        if let dir = UserDefaults.standard.string(forKey: "FKTestSnapshotDir"), setupWindow.isOpen {
            testSnapshots += 1
            _ = setupWindow.window.saveSnapshot(to: URL(fileURLWithPath: dir).appendingPathComponent(String(format: "%02d.setup-%@.png", testSnapshots, setupWindow.state)))
        }
        event("setup-window-shows \(setupWindow.shown(mentions: note.object as? String))")
    }

    /// Tests/services.sh: Set Up a Backup Key…'s window, read back as the setup window is (with a picture of it when
    /// FKTestSnapshotDir is set); a press of one of its buttons, by title; and its close button.
    @objc private func testBackupWindow(_ note: Notification) {
        if let dir = UserDefaults.standard.string(forKey: "FKTestSnapshotDir"), backupWindow.isOpen {
            testSnapshots += 1
            _ = backupWindow.window.saveSnapshot(to: URL(fileURLWithPath: dir).appendingPathComponent(String(format: "%02d.backup-%@.png", testSnapshots, backupWindow.state)))
        }
        event("backup-window-shows \(backupWindow.shown(mentions: note.object as? String))")
    }
    /// Tests/services.sh: where "Or touch your security key." is next to the sheet it follows, with a picture of it
    /// when FKTestSnapshotDir is set.
    @objc private func testSecurityKeyHint() {
        if let dir = UserDefaults.standard.string(forKey: "FKTestSnapshotDir") {
            testSnapshots += 1
            _ = keyHint.testSnapshot(to: URL(fileURLWithPath: dir).appendingPathComponent(String(format: "%02d.security-key-hint.png", testSnapshots)))
        }
        event("security-key-hint where=\(keyHint.testWhere())")
    }

    @objc private func testBackupPress(_ note: Notification) {
        event("test-backup-press pressed=\(backupWindow.testPress(note.object as? String ?? "") ? "yes" : "no")")
    }
    @objc private func testBackupClose() { event("test-backup-close closed=\(backupWindow.testClose() ? "yes" : "no")") }

    /// Tests/services.sh: press one of the setup window's buttons (the notice's text is its title), or close it as
    /// its close button would.
    @objc private func testSetupPress(_ note: Notification) {
        let title = note.object as? String ?? ""
        event("test-setup-press pressed=\(setupWindow.testPress(title) ? "yes" : "no")")
    }
    @objc private func testSetupClose() { event("test-setup-close closed=\(setupWindow.testClose() ? "yes" : "no")") }

    /// Tests/services.sh: type the notice's text into the setup window's name box, over what's in it (with no
    /// text, just read it); either way, say what the box holds, in brackets.
    @objc private func testSetupName(_ note: Notification) {
        let typed = (note.object as? String).map { setupWindow.testTypeName($0) ? "yes" : "no" } ?? "no"
        event("test-setup-name typed=\(typed) value=[\(setupWindow.testNameText)]")
    }
    /// ...and the same for the backup window's name box.
    @objc private func testBackupName(_ note: Notification) {
        let typed = (note.object as? String).map { backupWindow.testTypeName($0) ? "yes" : "no" } ?? "no"
        event("test-backup-name typed=\(typed) value=[\(backupWindow.testNameText)]")
    }
    /// ...and empty the box, as selecting all and deleting would.
    @objc private func testSetupNameClear() {
        event("test-setup-name typed=\(setupWindow.testTypeName("") ? "yes" : "no") value=[\(setupWindow.testNameText)]")
    }

    /// Tests/services.sh: FileKey comes to the front some other way than Continue while Continue waits (a click
    /// elsewhere in the progress window, say): in front now, with no go-ahead.
    @objc private func testFrontElsewhere() {
        testHeldBack = false
        testContinued = true
        event("test-front-elsewhere")
    }

    /// Tests/services.sh: the menu bar icon as it is now, read back from the status item: the symbol last set and
    /// the image's Accessibility label.
    @objc private func testStatusIcon() {
        event("status-icon symbol=\(testIconSymbol) label=\(statusItem?.button?.image?.accessibilityDescription ?? "none")")
    }

    /// Tests/services.sh: the welcome window, read back from it; the notice's text, if any, is looked for in it
    /// (`mentions`). With FKTestSnapshotDir set, also a picture of it.
    @objc private func testWelcomeWindow(_ note: Notification) {
        if let dir = UserDefaults.standard.string(forKey: "FKTestSnapshotDir"), welcomeWindow.isOpen {
            testSnapshots += 1
            _ = welcomeWindow.window.saveSnapshot(to: URL(fileURLWithPath: dir).appendingPathComponent(String(format: "%02d.welcome.png", testSnapshots)))
        }
        event("welcome-window-shows \(welcomeWindow.shown(mentions: note.object as? String))")
    }

    /// Tests/services.sh: press one of the welcome window's buttons (the notice's text is its title), or close it
    /// as its close button would.
    @objc private func testWelcomePress(_ note: Notification) {
        event("test-welcome-press pressed=\(welcomeWindow.testPress(note.object as? String ?? "") ? "yes" : "no")")
    }
    @objc private func testWelcomeClose() { event("test-welcome-close closed=\(welcomeWindow.testClose() ? "yes" : "no")") }

    /// Tests/services.sh: press one of that window's buttons (the notice's text is its title).
    @objc private func testRecoveryPress(_ note: Notification) {
        let title = note.object as? String ?? ""
        event("test-recovery-press pressed=\(recoveryWindow.testPress(title) ? "yes" : "no")")
    }

    /// Tests/services.sh: the test build's own clipboard. "read" says what's on it (a hash of the text, and
    /// whether it's marked as a secret); "other" copies something else onto it, as the person might.
    @objc private func testRecoveryClipboard(_ note: Notification) {
        let pb = recoveryClipboard.pasteboard
        if note.object as? String == "other" {
            pb.clearContents()
            pb.setString("something else", forType: .string)
            event("recovery-clipboard-test wrote=other")
            return
        }
        let held = pb.string(forType: .string).map { String(sha256(Data($0.utf8)).hex.prefix(16)) } ?? "none"
        let concealed = pb.types?.contains(RecoveryClipboard.concealed) == true
        event("recovery-clipboard-test holds=\(held) concealed=\(concealed ? "yes" : "no")")
    }

    /// Tests/services.sh: a Decrypt with Recovery Code… request for the files the notice names, one per line, as
    /// the chooser would make it.
    @objc private func testRecoveryUnlock(_ note: Notification) {
        let urls = (note.object as? String ?? "").split(separator: "\n").map { URL(fileURLWithPath: String($0)) }
        process(urls, mode: .unlock, origin: .menu, key: .recoveryCode)
    }

    /// Tests/services.sh: type the notice's text into the window that takes a recovery code.
    @objc private func testRecoveryType(_ note: Notification) {
        event("test-recovery-type open=\(recoveryEntry.testType(note.object as? String ?? "") ? "yes" : "no")")
    }

    /// Tests/services.sh: that window, read back from its views. With FKTestSnapshotDir set, also a picture of
    /// it with what's typed replaced by dots.
    @objc private func testRecoveryEntry() {
        if let dir = UserDefaults.standard.string(forKey: "FKTestSnapshotDir"), recoveryEntry.isOpen {
            testSnapshots += 1
            _ = recoveryEntry.saveMaskedSnapshot(to: URL(fileURLWithPath: dir).appendingPathComponent(String(format: "%02d.entry.png", testSnapshots)))
        }
        event("recovery-entry-shows \(recoveryEntry.shown)")
    }

    /// Tests/services.sh: press its Unlock or Cancel (the notice's text is the title).
    @objc private func testRecoveryEntryPress(_ note: Notification) {
        let title = note.object as? String ?? ""
        event("test-recovery-entry-press pressed=\(recoveryEntry.testPress(title) ? "yes" : "no")")
    }

    /// Tests/services.sh: whether the Logs window has the notice's text anywhere in it.
    @objc private func testLogsContain(_ note: Notification) {
        let text = note.object as? String ?? ""
        event("logs-contain=\(!text.isEmpty && logs.testContains(text) ? "yes" : "no")")
    }

    /// Tests/services.sh: whether the progress window's report has the notice's text anywhere in it.
    @objc private func testReportContain(_ note: Notification) {
        let text = note.object as? String ?? ""
        event("report-contain=\(!text.isEmpty && progressWindow.testReportContains(text) ? "yes" : "no")")
    }

    /// Tests/services.sh: work held by FKTestHoldAt goes on.
    @objc private func testHoldRelease() {
        testHold.release()
        event("test-hold-released")
    }

    /// Tests/services.sh: the passkey client's own check of late answers (no sheet comes up), while no key step
    /// is underway.
    @objc private func testPasskeyLate() {
        guard keyStep == nil else {
            event("passkey-late busy")
            return
        }
        Task { event("passkey-late \(await passkey.testLateAnswers())") }
    }

    /// Tests/services.sh: the passkey client's own sorting of how a lock's look ended (no real request), while no
    /// key step is underway.
    @objc private func testPasskeyLook() {
        guard keyStep == nil else {
            event("passkey-look busy")
            return
        }
        Task { event("passkey-look \(await passkey.testQuickLook())") }
    }

    /// Tests/services.sh: a recovery code's trial held by FKTestTrialHold hands in its result.
    @objc private func testTrialRelease() {
        recoveryEntry.testTrialGate.release()
        event("test-trial-released")
    }

    /// Tests/services.sh: the test key held by FKTestKeyHold answers.
    @objc private func testKeyRelease() {
        testKeyReleased = true
        event("test-key-released")
    }

    /// Tests/services.sh: a request held after its checks by FKTestCheckHold goes on.
    @objc private func testCheckRelease() {
        testCheckReleased = true
        event("test-check-released")
    }

    /// Tests/services.sh: put FileKey in the background (inactive, like a menu bar app nearly always is),
    /// so the Stop notice it sends next checks that FileKey hears it there too.
    @objc private func testBackground() {
        NSApp.hide(nil)
        Task {
            for _ in 0..<50 {
                if !NSApp.isActive {
                    event("inactive")
                    return
                }
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
            event("still-active")
        }
    }
    #endif

    /// A line in the Logs window, which is kept in memory only. File names are personal, so these lines never go
    /// to the system log, not even as private data: an administrator can set macOS to keep debug lines on disk
    /// and to show private data.
    func say(_ line: String) {
        logs.log(line)
    }

    /// A short code for the system log with no names, paths, keys or other personal details, so tests and bug
    /// reports can follow what happened. At debug level, which macOS shows to someone watching live
    /// (`log stream --level debug --predicate 'subsystem == "app.filekey.mac"'`) and doesn't keep on disk unless
    /// an administrator sets it to.
    func event(_ code: String) {
        logger.debug("event \(code, privacy: .public)")
    }

    private func errorTag(_ error: Error) -> String {
        if let e = error as? FileKeyError { return e.code }
        let ns = error as NSError
        return "\(ns.domain)#\(ns.code)"
    }

    private var testHooksActive: Bool {
        #if FILEKEY_TEST_HOOKS
        return true
        #else
        return false
        #endif
    }
}

/// Finder's Services menu ("Encrypt with FileKey", "Decrypt with FileKey"). Selectors are named in Info.plist.
@MainActor
final class ServiceProvider: NSObject {
    weak var controller: AppController?

    @objc func lockItems(_ pboard: NSPasteboard, userData: String?, error: AutoreleasingUnsafeMutablePointer<NSString>) {
        handle(pboard, .lock, error)
    }

    @objc func unlockItems(_ pboard: NSPasteboard, userData: String?, error: AutoreleasingUnsafeMutablePointer<NSString>) {
        handle(pboard, .unlock, error)
    }

    private func handle(_ pboard: NSPasteboard, _ mode: Mode, _ error: AutoreleasingUnsafeMutablePointer<NSString>) {
        let urls = (pboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]) ?? []
        guard let controller else { return }
        guard !urls.isEmpty else {
            let types = pboard.types?.map(\.rawValue).joined(separator: ", ") ?? "none"
            controller.say("The right-click menu sent no files (\(types)).")
            controller.event("service-empty")
            error.pointee = "FileKey got no files from Finder" as NSString
            return
        }
        // Come forward now, while Finder's request is being handled, before the progress window and the passkey
        // sheet open. The right-click menu works without bringing Finder forward, so the app in front can be any
        // app, and macOS turns down FileKey's usual request to come forward.
        controller.comeForward(via: "finder")
        controller.process(urls, mode: mode, origin: .finder)
    }
}

#if FILEKEY_TEST_HOOKS
/// Test builds only: a gate work waits at, off the main thread, until Tests/services.sh opens it (at most two
/// minutes). Whoever waits closes it first, before saying it's waiting, so a release always counts for that wait.
final class TestGate: @unchecked Sendable {
    private let lock = NSLock()
    private var open = false

    func close() {
        lock.lock()
        open = false
        lock.unlock()
    }

    func release() {
        lock.lock()
        open = true
        lock.unlock()
    }

    func wait() {
        for _ in 0..<6000 {
            lock.lock()
            let isOpen = open
            lock.unlock()
            if isOpen { return }
            usleep(20_000)
        }
    }
}

/// Test builds only: true the first time it's taken after each reset, from any thread.
final class TestOnce: @unchecked Sendable {
    private let lock = NSLock()
    private var taken = false

    func take() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if taken { return false }
        taken = true
        return true
    }

    func reset() {
        lock.lock()
        taken = false
        lock.unlock()
    }
}
#endif

/// Where `offMain` puts the result of its work, read on the main thread.
private final class OffMainResult<T> {
    var result: Result<T, Error>?
}
