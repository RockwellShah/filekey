// Install, in the update window: what happens once the person chooses it. FileKey downloads the new version's .dmg
// from filekey.app (FileKey.dmg, beside latest.json) and keeps it only if its SHA-256 is the one latest.json lists.
// It copies the app out of it into a private temp folder on the same disk as this copy, and keeps that only if it's a
// FileKey release (signed with FileKey's Developer ID and notarized by Apple) of the very version and build listed,
// newer than this one, made for this Mac. Then the app swaps it into this copy's place in one step, removes the old copy
// (in the temp folder now) with that folder, quits, and a small script opens the new version once this copy is gone.
// Anything that doesn't check out stops the install with nothing changed. The temp folder is in FileOps' ledger, so a
// crash leaves nothing for long: the next launch removes it.
import Foundation
import Security

/// Why an install stopped. The code goes in the log event; the app says in words what each means.
struct InstallFailure: Error, Equatable {
    /// download (the .dmg didn't come), checksum (not the file latest.json lists), unreadable (not a .dmg with the app
    /// in it), signature (not a FileKey release, or not intact), version (not the version and build listed, or not
    /// newer), system (not for this Mac's macOS or processor), replace (FileKey couldn't put it in its own place), or
    /// folder (no temp folder for it).
    let code: String
    /// For "system": the macOS it needs, when that's why.
    var needs = ""
}

enum UpdateInstall {
    #if FILEKEY_TEST_HOOKS
    /// Test builds install only test builds, which are signed ad hoc (with no certificate), so the signing
    /// identifier is what there is to check, with every part of the app intact.
    static let requirement = #"identifier "app.filekey.mac.test""#
    static let bundleID = "app.filekey.mac.test"
    /// The app's name in the .dmg.
    static let appName = "FileKey Test.app"
    #else
    /// A FileKey release and nothing else: signed with a Developer ID certificate Apple issued to FileKey's team
    /// (PQV6T4HT58), for this app (app.filekey.mac), and notarized by Apple. Gatekeeper would let any developer's
    /// notarized app open; this takes only FileKey's.
    static let requirement = #"anchor apple generic and identifier "app.filekey.mac" and certificate leaf[subject.OU] = "PQV6T4HT58" and certificate 1[field.1.2.840.113635.100.6.2.6] exists and certificate leaf[field.1.2.840.113635.100.6.1.13] exists and notarized"#
    static let bundleID = "app.filekey.mac"
    static let appName = "FileKey.app"
    #endif

    /// The .dmg is under 2 MB; anything much bigger isn't it.
    static let maxBytes = 64 * 1024 * 1024

    /// The .dmg beside latest.json: https://filekey.app/mac/FileKey.dmg (in test builds, beside the local file).
    static func dmgURL(beside feed: URL) -> URL {
        feed.deletingLastPathComponent().appendingPathComponent("FileKey.dmg")
    }

    // MARK: Whether Install can be offered

    /// Why Install can't be offered, for the log; nil when it can. filekey.app lists no SHA-256 for the .dmg, this
    /// copy can't replace itself where it is (`placementProblem`), or this copy isn't a release itself (a
    /// development build, which then never replaces itself with one). It reads this copy's signature, so it isn't
    /// for the main thread.
    static func blocker(sha256: String?, bundle: URL) -> String? {
        guard sha256 != nil else { return "no-sha" }
        if let why = placementProblem(of: bundle) { return why }
        guard meets(bundle) else { return "not-release" }
        return nil
    }

    /// Why a copy at `bundlePath` can't replace itself, for the log; nil when it can. Not from the temporary spot
    /// macOS runs a downloaded app from until it's moved (App Translocation), not from a disk image or any other
    /// read-only disk, and not from where macOS asks the person before an app changes anything (a folder in `guarded`,
    /// `guardedFolders`, or any disk but the Mac's own, `ownDisk`): the swap would wait for that answer, and FileKey
    /// with it, stuck. Not from a disk that can't swap two items in one step either (`swap`; the Mac's own disk can),
    /// and not where this account can't change the app or the folder it's in (an app installed by another account, say).
    static func placementProblem(bundlePath: String, readOnlyVolume: Bool, ownDisk: Bool, guarded: [String], swaps: Bool,
                                 writable: (String) -> Bool) -> String? {
        if bundlePath.contains("/AppTranslocation/") { return "translocated" }
        if readOnlyVolume { return "read-only" }
        if !ownDisk || guarded.contains(where: { isInside(bundlePath, $0) }) { return "protected" }
        if !swaps { return "no-swap" }
        if !writable((bundlePath as NSString).deletingLastPathComponent) || !writable(bundlePath) { return "not-writable" }
        return nil
    }

    static func placementProblem(of bundle: URL) -> String? {
        let path = realPath(bundle.path)
        let volume = try? bundle.resourceValues(forKeys: [.volumeIsReadOnlyKey, .volumeSupportsSwapRenamingKey])
        return placementProblem(bundlePath: path, readOnlyVolume: volume?.volumeIsReadOnly ?? false,
                                ownDisk: onSameDisk(path, asAnyOf: ["/Applications", NSHomeDirectory()]),
                                guarded: guardedFolders(), swaps: volume?.volumeSupportsSwapRenaming ?? false) { access($0, W_OK) == 0 }
    }

    /// Where macOS asks the person before an app changes anything (Files and Folders, in Privacy & Security): the
    /// Desktop, Documents and Downloads folders, iCloud Drive and other cloud storage. Each as named and with links
    /// resolved.
    static func guardedFolders() -> [String] {
        let fm = FileManager.default
        let library = (NSHomeDirectory() as NSString).appendingPathComponent("Library")
        let folders = [FileManager.SearchPathDirectory.desktopDirectory, .documentDirectory, .downloadsDirectory]
            .compactMap { fm.urls(for: $0, in: .userDomainMask).first?.path }
            + ["Mobile Documents", "CloudStorage"].map { (library as NSString).appendingPathComponent($0) }
        return Array(Set(folders.flatMap { [$0, realPath($0)] })).sorted()
    }

    /// Whether `path` is `folder` or inside it, letter case aside (the Mac's own disk doesn't tell names apart by it).
    static func isInside(_ path: String, _ folder: String) -> Bool {
        let p = path.lowercased(), f = folder.lowercased()
        return p == f || p.hasPrefix(f.hasSuffix("/") ? f : f + "/")
    }

    /// Whether `path` is on the same disk as any of `others`.
    static func onSameDisk(_ path: String, asAnyOf others: [String]) -> Bool {
        var mine = stat()
        guard stat(path, &mine) == 0 else { return false }
        return others.contains { other in
            var st = stat()
            return stat(other, &st) == 0 && st.st_dev == mine.st_dev
        }
    }

    /// Whether the app at `app` is what `requirement` says, signed with every part intact: all its architectures, its
    /// resources and anything nested in it, by the strictest checks, with no link leading out of it.
    static func meets(_ app: URL, requirement text: String = requirement) -> Bool {
        var code: SecStaticCode?
        var requirement: SecRequirement?
        guard SecStaticCodeCreateWithPath(app as CFURL, [], &code) == errSecSuccess, let code,
              SecRequirementCreateWithString(text as CFString, [], &requirement) == errSecSuccess, let requirement else { return false }
        let flags = SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSStrictValidate | kSecCSCheckNestedCode | kSecCSRestrictSymlinks)
        return SecStaticCodeCheckValidityWithErrors(code, flags, requirement, nil) == errSecSuccess
    }

    // MARK: Download

    /// Download `url` the way Check for Updates asks for latest.json (no cookies, no cache, a plain user agent,
    /// redirects only within filekey.app), up to `limit` bytes, and keep it only if its SHA-256 is `digest` (lowercase
    /// hex, as UpdateCheck reads it from latest.json).
    static func download(_ url: URL, digest: String, limit: Int = maxBytes) async throws -> Data {
        let session = UpdateCheck.plainSession(total: 600)
        defer { session.invalidateAndCancel() }
        var data = Data()
        do {
            let (bytes, response) = try await session.bytes(for: UpdateCheck.plainRequest(url, wait: 30), delegate: StayOnFileKey())
            if let http = response as? HTTPURLResponse, http.statusCode != 200 { throw InstallFailure(code: "download") }
            if response.expectedContentLength > Int64(limit) { throw InstallFailure(code: "download") }
            data.reserveCapacity(Int(max(0, min(response.expectedContentLength, Int64(limit)))))
            for try await byte in bytes {
                data.append(byte)
                if data.count > limit { throw InstallFailure(code: "download") }
            }
        } catch let failure as InstallFailure {
            throw failure
        } catch {
            if Task.isCancelled || (error as? URLError)?.code == .cancelled { throw CancellationError() }
            throw InstallFailure(code: "download")
        }
        guard sha256(data).hex == digest else { throw InstallFailure(code: "checksum") }
        return data
    }

    // MARK: Unpack and check

    /// The new app, waiting in its temp folder to be swapped in.
    struct Staged {
        /// The private temp folder, on the same disk as the copy it replaces, recorded in FileOps' ledger.
        let folder: URL
        let app: URL
    }

    /// From the downloaded .dmg `data` to an app ready to swap in for the copy at `bundle`: a private temp folder on
    /// that copy's disk (recorded in FileOps' ledger, so a crash leaves nothing for long), the .dmg written in it, the
    /// app copied out of the .dmg, and that copy checked (`check`). Anything that doesn't check out removes the folder.
    static func stage(_ data: Data, near bundle: URL, version: String, build: String, newerThan current: String) throws -> Staged {
        let folder: URL
        do {
            folder = try FileOps.scratchDirectory(near: bundle.deletingLastPathComponent())
        } catch {
            throw InstallFailure(code: "folder")
        }
        do {
            let dmg = folder.appendingPathComponent("FileKey.dmg")
            guard FileManager.default.createFile(atPath: dmg.path, contents: data, attributes: [.posixPermissions: 0o600]) else {
                throw InstallFailure(code: "folder")
            }
            let app = try unpack(dmg, into: folder)
            try check(app, version: version, build: build, newerThan: current)
            return Staged(folder: folder, app: app)
        } catch {
            FileOps.removeScratch(folder)
            throw error
        }
    }

    /// Copy the app out of the .dmg at `dmg` into `folder`: the .dmg attached read-only and out of sight (not in
    /// Finder, nothing on it opened), the app copied without the quarantine flag (FileKey checks it itself, so
    /// Gatekeeper has no question to ask when it first opens), then the .dmg detached. Returns the copy.
    static func unpack(_ dmg: URL, into folder: URL) throws -> URL {
        // Named for this process, so a later launch can tell one it left behind (`sweepMounts`).
        let mount = FileManager.default.temporaryDirectory.appendingPathComponent(mountName(), isDirectory: true)
        guard mkdir(mount.path, 0o700) == 0 else { throw InstallFailure(code: "folder") }
        defer { rmdir(mount.path) }
        guard run("/usr/bin/hdiutil", ["attach", "-quiet", "-readonly", "-nobrowse", "-noautoopen", "-mountpoint", mount.path, dmg.path]) == 0 else {
            throw InstallFailure(code: "unreadable")
        }
        defer {
            if run("/usr/bin/hdiutil", ["detach", "-quiet", mount.path]) != 0 {
                _ = run("/usr/bin/hdiutil", ["detach", "-quiet", "-force", mount.path])
            }
        }
        // The app itself, a folder, not a link to somewhere else; and so is the copy.
        var st = stat()
        let inside = mount.appendingPathComponent(appName, isDirectory: true)
        guard lstat(inside.path, &st) == 0, st.st_mode & S_IFMT == S_IFDIR else { throw InstallFailure(code: "unreadable") }
        let copy = folder.appendingPathComponent(appName, isDirectory: true)
        guard run("/usr/bin/ditto", ["--noqtn", inside.path, copy.path]) == 0,
              lstat(copy.path, &st) == 0, st.st_mode & S_IFMT == S_IFDIR else { throw InstallFailure(code: "unreadable") }
        return copy
    }

    /// Keep the app at `app` only if it's a FileKey release (`requirement`, this app's own ID) of the very version and
    /// build listed (`version`, `build`), newer than `current`, for this Mac's macOS and processor.
    static func check(_ app: URL, version: String, build: String, newerThan current: String, requirement text: String = requirement) throws {
        guard meets(app, requirement: text) else { throw InstallFailure(code: "signature") }
        // What the signature covers, so it's what was signed.
        guard let info = NSDictionary(contentsOf: app.appendingPathComponent("Contents/Info.plist")) as? [String: Any],
              info["CFBundleIdentifier"] as? String == bundleID else { throw InstallFailure(code: "signature") }
        guard info["CFBundleShortVersionString"] as? String == version, info["CFBundleVersion"] as? String == build,
              let new = UpdateCheck.buildNumber(build), let old = UpdateCheck.buildNumber(current), new > old else {
            throw InstallFailure(code: "version")
        }
        if let needs = info["LSMinimumSystemVersion"] as? String, !runsOn(needs) { throw InstallFailure(code: "system", needs: needs) }
        guard let kinds = Bundle(url: app)?.executableArchitectures?.map(\.intValue), kinds.contains(thisProcessor) else {
            throw InstallFailure(code: "system")
        }
    }

    /// Whether this Mac's macOS is `version` ("15.0", say) or later. A version that can't be read counts as not.
    static func runsOn(_ version: String) -> Bool {
        let parts = version.split(separator: ".", omittingEmptySubsequences: false).map { Int($0) }
        guard (1...3).contains(parts.count), let major = parts[0], parts.allSatisfy({ $0 != nil }) else { return false }
        let minor = parts.count > 1 ? parts[1]! : 0
        let patch = parts.count > 2 ? parts[2]! : 0
        return ProcessInfo.processInfo.isOperatingSystemAtLeast(OperatingSystemVersion(majorVersion: major, minorVersion: minor, patchVersion: patch))
    }

    private static var thisProcessor: Int {
        #if arch(arm64)
        return NSBundleExecutableArchitectureARM64
        #else
        return NSBundleExecutableArchitectureX86_64
        #endif
    }

    // MARK: Swap and reopen

    /// Put the app at `new` where `installed` is: the two swap places in one step (the old one ends up in the temp
    /// folder, where the new one was), so there's never a moment with no FileKey there, and a swap that doesn't happen
    /// changes nothing. Returns where the old one is now. A disk that can't swap isn't offered Install at all
    /// (`placementProblem`): renaming twice instead could leave the old copy in the temp folder with nothing in its
    /// place.
    static func swap(_ installed: URL, with new: URL) throws -> URL {
        guard renamex_np(new.path, installed.path, UInt32(RENAME_SWAP)) == 0 else { throw InstallFailure(code: "replace") }
        return new
    }

    /// Open `app` once this process (`pid`) has quit, from a small script that outlives it. Before that, the old copy
    /// (`old`, where the swap put it) comes off macOS's list of apps if it's still there, so nothing finds FileKey
    /// there. macOS keeps listing a quit app for a moment, and an open in that moment goes nowhere (error -600), so
    /// the script waits for that too. Test builds open it in the background, as the tests open them.
    static func reopen(_ app: URL, after pid: pid_t, old: URL, background: Bool) throws {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", reopenScript, "sh", String(pid), app.path, bundleID, old.path, background ? "-g" : ""]
        p.standardInput = FileHandle.nullDevice
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try p.run()
    }

    /// $1 the pid to wait for, $2 the app to open, $3 its bundle ID, $4 the old copy, $5 "-g" to open it in the
    /// background. Waits at most a minute for the quit and five seconds for macOS's list.
    static let reopenScript = """
        i=0
        while /bin/kill -0 "$1" 2> /dev/null; do
          [ $i -ge 600 ] && exit 1
          i=$((i + 1)); /bin/sleep 0.1
        done
        /System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -u "$4" > /dev/null 2>&1
        i=0
        while [ -n "$(/usr/bin/lsappinfo find bundleid="$3" 2> /dev/null)" ] && [ $i -lt 50 ]; do
          i=$((i + 1)); /bin/sleep 0.1
        done
        if [ -n "$5" ]; then exec /usr/bin/open -g "$2"; else exec /usr/bin/open "$2"; fi
        """

    // MARK: What a stopped install leaves

    /// The start of a mount point's name: FileKey-update-<pid>-<start>-<UUID>, in the temp folder, where <start> is when
    /// that process started (FileOps.processStart), so a later process given the same pid isn't taken for it.
    static let mountPrefix = "FileKey-update-"

    /// A new mount point's name, for this process.
    static func mountName() -> String {
        "\(mountPrefix)\(getpid())-\(FileOps.processStart(getpid()) ?? 0)-\(UUID().uuidString)"
    }

    /// The process an install's mount point was made by, from its name: its pid and when it started; nil for any
    /// other name.
    static func mountOwner(_ name: String) -> (pid: pid_t, start: UInt64)? {
        guard name.hasPrefix(mountPrefix) else { return nil }
        let parts = name.dropFirst(mountPrefix.count).split(separator: "-", maxSplits: 2)
        guard parts.count == 3, let pid = pid_t(parts[0]), pid > 0, let start = UInt64(parts[1]),
              UUID(uuidString: String(parts[2])) != nil else { return nil }
        return (pid, start)
    }

    /// What an install stopped by a crash (or a quit that couldn't wait) can leave: its .dmg still open, at a mount point
    /// in the temp folder. Put away those whose process is gone, open or not, and remove their mount points. Returns how
    /// many it removed. For the launch, away from the main thread.
    static func sweepMounts(in folder: URL = FileManager.default.temporaryDirectory) -> Int {
        let temp = realPath(folder.path)
        let mounted = Set(mountPoints())
        var removed = 0
        for name in (try? FileManager.default.contentsOfDirectory(atPath: temp)) ?? [] {
            guard let owner = mountOwner(name), !FileOps.isRunning(owner.pid, startedAt: owner.start) else { continue }
            let path = (temp as NSString).appendingPathComponent(name)
            if mounted.contains(path), run("/usr/bin/hdiutil", ["detach", "-quiet", "-force", path], seconds: 30) != 0 { continue }
            if rmdir(path) == 0 { removed += 1 }
        }
        return removed
    }

    /// Where every disk on this Mac is mounted now.
    static func mountPoints() -> [String] {
        var list: UnsafeMutablePointer<statfs>?
        let n = getmntinfo(&list, MNT_NOWAIT)
        guard n > 0, let list else { return [] }
        return (0..<Int(n)).map { i in withUnsafeBytes(of: list[i].f_mntonname) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) } }
    }

    /// `path` with every link resolved (/var to /private/var, say), as the mount table has it.
    private static func realPath(_ path: String) -> String {
        guard let resolved = realpath(path, nil) else { return path }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    // MARK: Tools

    /// Run a system tool with nothing in or out and wait for it, at most `seconds`. Its exit status, or -1 when it
    /// couldn't start or took too long (then it's stopped).
    static func run(_ tool: String, _ arguments: [String], seconds: Double = 120) -> Int32 {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: tool)
        p.arguments = arguments
        p.standardInput = FileHandle.nullDevice
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        let done = DispatchSemaphore(value: 0)
        p.terminationHandler = { _ in done.signal() }
        do { try p.run() } catch { return -1 }
        guard done.wait(timeout: .now() + seconds) == .success else {
            p.terminate()
            _ = done.wait(timeout: .now() + 5)
            return -1
        }
        return p.terminationStatus
    }
}
