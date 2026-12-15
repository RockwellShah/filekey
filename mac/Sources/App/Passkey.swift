// Passkey PRF through AuthenticationServices: the native twin of web/webauthn.ts getPrfSecret() and
// enrollPasskey(). Same requests as the web app: rpId filekey.app, user verification required,
// PRF eval.first = FK.prfInputSalt passed RAW. A sign-in lists every passkey (no allow list) unless the
// caller names the one it wants; a new passkey gets a random account id, so it never replaces another.
// Apple's sheet offers this Mac's Passwords, password managers and phones, never a security key: macOS can't get a
// fingerprint key's PRF (WebKit bug 314934). FileKey asks security keys itself (Sources/SecurityKey).
import AppKit
import AuthenticationServices
import CryptoKit

/// The PRF outputs stay in SymmetricKeys, which zero their storage when released.
struct PRFAssertion {
    let first: SymmetricKey
    let second: SymmetricKey?
    let credentialID: Data
    /// "this Mac or a password manager", "phone or tablet (QR)", or "security key" (FileKey's own route).
    let via: String
}

/// A passkey this app just saved. The person's own passkey's key is never taken from the save: as on the web,
/// the key comes from a sign-in with it afterwards, so a lock uses exactly what every later unlock gets. A backup
/// key's is (`first`): Set Up a Backup Key names the recovery file it encrypts only once a sign-in with the backup
/// key has opened it, read back from disk.
struct CreatedPasskey {
    let credentialID: Data
    /// The name passkey pickers show for it.
    let name: String
    /// "this Mac or a password manager" or "phone or tablet (QR)".
    let via: String
    /// Whether where it was saved can make a PRF key. One that can't (some password managers) is no use to
    /// FileKey: it could never lock anything. The web app refuses it the same way.
    let prf: Bool
    /// Its PRF key from the save itself, when the save asked for one (a backup key's) and where it was saved
    /// gives one then. Apple's Passwords may; a phone may not, and a sign-in gets it instead.
    var first: SymmetricKey? = nil
}

@MainActor
final class PasskeyClient: NSObject {
    private var continuation: CheckedContinuation<ASAuthorization, Error>?
    private var controller: ASAuthorizationController?
    /// The window the system passkey sheet attaches to.
    var anchor: NSWindow?
    /// How the last quick look saw its sheet come down ("notification" or "attached"), or nil if none did. For
    /// the log only.
    private(set) var quickLookSheet: String?
    /// What the last answer was, for the log only (no keys, IDs or names): a save or a sign-in, from where, and whether
    /// it carried FileKey's key.
    private(set) var lastAnswer = ""

    /// One sign-in, up to two PRF salts (the second is only for the Phase 0 control). With `only`, the sheet
    /// offers just that passkey (the one setup saved a moment ago). A `quickLook` looks on this Mac only (its
    /// Passwords, and password managers that list their passkeys with macOS), with no phone: with none there, no
    /// sheet comes down at all, and it throws `noneHere`.
    func assert(rpId: String, salt1: Data, salt2: Data? = nil, only credentialID: Data? = nil,
                quickLook: Bool = false) async throws -> PRFAssertion {
        let requests = try Self.assertionRequests(rpId: rpId, salt1: salt1, salt2: salt2, only: credentialID, quickLook: quickLook)
        return try assertion(from: try await perform(requests, quickLook: quickLook))
    }

    /// What a sign-in asks the sheet for (the unit tests read these back): a passkey of `rpId`'s, with user
    /// verification, and its PRF of the salts, passed raw. With `only`, just that passkey; without, any of the
    /// site's. Never a security key (see the top of this file).
    static func assertionRequests(rpId: String, salt1: Data, salt2: Data? = nil, only credentialID: Data? = nil,
                                  quickLook: Bool = false) throws -> [ASAuthorizationRequest] {
        let challenge = try secureRandom(32) // never verified, exactly like the web app
        let prf = ASAuthorizationPublicKeyCredentialPRFAssertionInput.inputValues(.saltInput1(salt1, saltInput2: salt2))
        let platform = ASAuthorizationPlatformPublicKeyCredentialProvider(relyingPartyIdentifier: rpId)
            .createCredentialAssertionRequest(challenge: challenge)
        platform.userVerificationPreference = .required // hmac-secret differs with and without UV
        platform.prf = prf
        if let id = credentialID {
            platform.allowedCredentials = [ASAuthorizationPlatformPublicKeyCredentialDescriptor(credentialID: id)]
        }
        return [platform]
    }

    /// Save a new passkey for `rpId`: the system sheet offers this Mac's Passwords, a password manager, or a
    /// phone. The account id is random, so it never replaces a passkey that is already there, and `name` is
    /// what pickers show. Whether it can make a PRF key is only reported here: the caller refuses one that
    /// can't.
    /// `prfSalt`: ask for its PRF key in the save too (a backup key), with that input.
    func create(rpId: String, name: String, prfSalt: Data? = nil) async throws -> CreatedPasskey {
        let authorization = try await perform([try Self.registrationRequest(rpId: rpId, name: name, prfSalt: prfSalt)])
        if let r = authorization.credential as? ASAuthorizationPlatformPublicKeyCredentialRegistration {
            lastAnswer = "save kind=platform attachment=\(r.attachment == .crossPlatform ? "cross-platform" : "platform") prf=\(r.prf?.isSupported == true ? "supported" : "none") key=\(r.prf?.first == nil ? "no" : "yes")"
            let via = r.attachment == .crossPlatform ? "phone or tablet (QR)" : "this Mac or a password manager"
            return CreatedPasskey(credentialID: r.credentialID, name: name, via: via, prf: r.prf?.isSupported == true,
                                  first: prfSalt == nil ? nil : r.prf?.first)
        }
        throw Self.unexpectedAnswer
    }

    /// What saving a new passkey asks (the unit tests read it back): one for `rpId` called `name`, under a new
    /// random account id, with user verification, and a check that it can make a PRF key. With `prfSalt`, the save
    /// asks for that key too, with the same input a sign-in uses (raw, as there).
    static func registrationRequest(rpId: String, name: String,
                                    prfSalt: Data? = nil) throws -> ASAuthorizationPlatformPublicKeyCredentialRegistrationRequest {
        let challenge = try secureRandom(32) // never verified, like the web app's
        let request = ASAuthorizationPlatformPublicKeyCredentialProvider(relyingPartyIdentifier: rpId)
            .createCredentialRegistrationRequest(challenge: challenge, name: name, userID: try secureRandom(16))
        request.displayName = name
        request.userVerificationPreference = .required
        request.prf = prfSalt.map { .inputValues(.saltInput1($0)) } ?? .checkForSupport
        return request
    }

    /// Close the open passkey sheet, if there is one (a stop, or no answer in time). The waiting request
    /// fails with `error` right away, before the sheet is told to close, so the system's own callback for it
    /// (its "canceled", which reads as someone saying no) is ignored even if it comes at once.
    /// Whether a request was waiting, and so ended with `error`.
    @discardableResult
    func cancel(_ error: Error) -> Bool {
        guard let c = controller else { return false }
        finish(.failure(error), from: c)
        c.cancel()
        return true
    }

    /// One request at a time: a second one while a sheet is open is refused, not queued.
    private func perform(_ requests: [ASAuthorizationRequest], quickLook: Bool = false) async throws -> ASAuthorization {
        guard continuation == nil else { throw FileKeyError("busy", "Another passkey prompt is open. Finish or cancel it first") }
        lastAnswer = ""
        let c = ASAuthorizationController(authorizationRequests: requests)
        c.delegate = self
        c.presentationContextProvider = self
        controller = c
        // A quick look brings a sheet down only when this Mac has a passkey to offer, and macOS answers "canceled"
        // both when there's none and when someone says no on the sheet. Whether a sheet came down tells the two
        // apart: watched as macOS says it begins, and by looking while the request is open.
        let seen = SheetSeen()
        var watch: NSObjectProtocol?
        if quickLook, let window = anchor {
            // Noted as AppKit posts it (no queue), so it's in before the answer that follows it is looked at.
            watch = NotificationCenter.default.addObserver(forName: NSWindow.willBeginSheetNotification, object: window, queue: nil) { _ in
                if Thread.isMainThread {
                    MainActor.assumeIsolated { seen.note("notification") }
                } else {
                    DispatchQueue.main.async { seen.note("notification") }
                }
            }
            Task { [weak self] in
                while let self, self.controller === c {
                    if window.attachedSheet != nil { seen.note("attached") }
                    try? await Task.sleep(nanoseconds: 50_000_000)
                }
            }
        }
        defer { if let watch { NotificationCenter.default.removeObserver(watch) } }
        do {
            let answer = try await withCheckedThrowingContinuation { cont in
                continuation = cont
                #if FILEKEY_TEST_HOOKS
                if testNoSheet { return }
                #endif
                if quickLook { c.performRequests(options: .preferImmediatelyAvailableCredentials) } else { c.performRequests() }
            }
            if quickLook { quickLookSheet = seen.how }
            return answer
        } catch {
            guard quickLook else { throw error }
            if anchor?.attachedSheet != nil { seen.note("attached") }
            quickLookSheet = seen.how
            if seen.how == nil, Self.nothingOffered(error) { throw Self.noneHere }
            throw error
        }
    }

    /// Whether a sheet came down during a quick look, and how that was seen first.
    @MainActor
    private final class SheetSeen {
        private(set) var how: String?
        func note(_ way: String) { if how == nil { how = way } }
    }

    /// What macOS answers a quick look that found nothing to offer: "canceled", or "not interactive". Only with
    /// no sheet seen does it mean that; the same "canceled" after a sheet is someone saying no.
    private static func nothingOffered(_ error: Error) -> Bool {
        let ns = error as NSError
        return ns.domain == ASAuthorizationError.errorDomain
            && [ASAuthorizationError.Code.canceled.rawValue, ASAuthorizationError.Code.notInteractive.rawValue].contains(ns.code)
    }

    #if FILEKEY_TEST_HOOKS
    /// Test builds only: requests start without a sheet, for `testLateAnswers`.
    private var testNoSheet = false

    /// Test builds only (Tests/services.sh): the request bookkeeping with no sheet. Request A is stopped and B
    /// starts; then A's late answer comes, then B's own, then a second one for B. Says what each request got
    /// and whether B was still waiting after A's late answer, such as `a=cancelled b-waiting=yes b=canceled
    /// after=idle`. Only while no request is open.
    func testLateAnswers() async -> String {
        guard continuation == nil else { return "busy" }
        testNoSheet = true
        defer { testNoSheet = false }
        func started(after old: ASAuthorizationController?) async -> ASAuthorizationController? {
            for _ in 0..<100 {
                if let c = controller, c !== old { return c }
                await Task.yield()
            }
            return nil
        }
        func got(_ r: Result<PRFAssertion, Error>) -> String {
            switch r {
            case .success: return "answered"
            case .failure(let e as FileKeyError): return e.code
            case .failure(let e as ASAuthorizationError): return e.code == .canceled ? "canceled" : "failed"
            case .failure: return "other"
            }
        }
        let salt = Data(count: 32)
        let a = Task { try await self.assert(rpId: "filekey.app", salt1: salt) }
        guard let ca = await started(after: nil) else { return "a-not-started" }
        cancel(FileKeyError("cancelled", "Stopped"))
        let ra = got(await a.result)
        let b = Task { try await self.assert(rpId: "filekey.app", salt1: salt) }
        guard let cb = await started(after: ca) else { return "a=\(ra) b-not-started" }
        authorizationController(controller: ca, didCompleteWithError: ASAuthorizationError(.failed))
        let waiting = continuation != nil && controller === cb
        authorizationController(controller: cb, didCompleteWithError: ASAuthorizationError(.canceled))
        let rb = got(await b.result)
        authorizationController(controller: cb, didCompleteWithError: ASAuthorizationError(.failed))
        return "a=\(ra) b-waiting=\(waiting ? "yes" : "no") b=\(rb) after=\(continuation == nil && controller == nil ? "idle" : "open")"
    }
    #endif

    #if FILEKEY_TEST_HOOKS
    /// Test builds only (Tests/services.sh): a quick look's own sorting of how it ended, with no real request.
    /// Each case starts a look whose sheet would hang from a window of its own, then: macOS answers "canceled" with
    /// no sheet (none), "not interactive" with no sheet (ni), "canceled" while a sheet is still on the window
    /// (sheet), "canceled" after a sheet came and went at once (flash), and a stop while it's open (stop). Says
    /// what each got, such as `none=none ni=none sheet=canceled flash=canceled stop=cancelled after=idle`. Only
    /// while no request is open.
    func testQuickLook() async -> String {
        guard continuation == nil else { return "busy" }
        testNoSheet = true
        let saved = anchor
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 240, height: 160), styleMask: .borderless, backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.alphaValue = 0
        window.ignoresMouseEvents = true
        window.orderFrontRegardless()
        anchor = window
        defer {
            testNoSheet = false
            anchor = saved
            window.orderOut(nil)
        }
        func sheet() -> NSWindow {
            let s = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 160, height: 80), styleMask: .titled, backing: .buffered, defer: true)
            s.isReleasedWhenClosed = false
            return s
        }
        func run(_ act: (ASAuthorizationController) async -> Void) async -> String {
            let old = controller
            let look = Task { () -> Result<ASAuthorization, Error> in
                do {
                    let requests = try Self.assertionRequests(rpId: "filekey.app", salt1: Data(count: 32), quickLook: true)
                    return .success(try await self.perform(requests, quickLook: true))
                } catch {
                    return .failure(error)
                }
            }
            var started: ASAuthorizationController?
            for _ in 0..<100 {
                if let c = controller, c !== old {
                    started = c
                    break
                }
                await Task.yield()
            }
            guard let c = started else { return "not-started" }
            await act(c)
            switch await look.value {
            case .success: return "answered"
            case .failure(let e as FileKeyError): return e.code == Self.noneHere.code ? "none" : e.code
            case .failure(let e as NSError) where e.domain == ASAuthorizationError.errorDomain:
                return e.code == ASAuthorizationError.Code.canceled.rawValue ? "canceled" : "\(e.code)"
            case .failure: return "other"
            }
        }
        let none = await run { c in self.authorizationController(controller: c, didCompleteWithError: ASAuthorizationError(.canceled)) }
        let ni = await run { c in self.authorizationController(controller: c, didCompleteWithError: ASAuthorizationError(.notInteractive)) }
        let up = await run { c in
            let s = sheet()
            window.beginSheet(s, completionHandler: nil)
            try? await Task.sleep(nanoseconds: 120_000_000)
            self.authorizationController(controller: c, didCompleteWithError: ASAuthorizationError(.canceled))
            window.endSheet(s)
        }
        // Gone before the answer, so only the notice of its coming can have seen it.
        var left = true
        var flash = await run { c in
            let s = sheet()
            window.beginSheet(s, completionHandler: nil)
            window.endSheet(s)
            left = window.attachedSheet != nil
            self.authorizationController(controller: c, didCompleteWithError: ASAuthorizationError(.canceled))
        }
        if left || quickLookSheet != "notification" { flash += "(seen=\(quickLookSheet ?? "none") left=\(left ? "yes" : "no"))" }
        let stop = await run { _ in self.cancel(FileKeyError("cancelled", "Stopped")) }
        let idle = continuation == nil && controller == nil
        return "none=\(none) ni=\(ni) sheet=\(up) flash=\(flash) stop=\(stop) after=\(idle ? "idle" : "open")"
    }
    #endif

    /// Only the request that is still open may finish: a late callback from a cancelled one is dropped.
    private func finish(_ result: Result<ASAuthorization, Error>, from c: ASAuthorizationController) {
        guard c === controller else { return }
        let cont = continuation
        continuation = nil
        controller = nil
        cont?.resume(with: result)
    }

    private func assertion(from authorization: ASAuthorization) throws -> PRFAssertion {
        let credential = authorization.credential
        if let a = credential as? ASAuthorizationPlatformPublicKeyCredentialAssertion {
            lastAnswer = "sign-in kind=platform attachment=\(a.attachment == .crossPlatform ? "cross-platform" : "platform") prf=\(a.prf == nil ? "none" : "yes")"
            let via = a.attachment == .crossPlatform ? "phone or tablet (QR)" : "this Mac or a password manager"
            guard let out = a.prf else { throw Self.noPRF }
            return PRFAssertion(first: out.first, second: out.second, credentialID: a.credentialID, via: via)
        }
        throw Self.unexpectedAnswer
    }

    fileprivate func complete(_ authorization: ASAuthorization, from c: ASAuthorizationController) {
        finish(.success(authorization), from: c)
    }

    fileprivate func fail(_ error: Error, from c: ASAuthorizationController) { finish(.failure(error), from: c) }

    /// The passkey answered without FileKey's key (no PRF output), wherever it was saved.
    static let noPRF = FileKeyError("no_prf", "This passkey doesn't work with FileKey. Try one saved in Apple's Passwords app")

    /// The sheet answered with something that isn't a passkey's answer.
    static let unexpectedAnswer = FileKeyError("unexpected_credential", "The passkey prompt gave an answer FileKey can't use. Try again")

    /// A quick look found no passkey on this Mac, and showed nothing.
    static let noneHere = FileKeyError("no_passkey_here", "No passkey for FileKey on this Mac")
}

extension PasskeyClient: ASAuthorizationControllerDelegate, ASAuthorizationControllerPresentationContextProviding {
    nonisolated func authorizationController(controller: ASAuthorizationController, didCompleteWithAuthorization authorization: ASAuthorization) {
        MainActor.assumeIsolated { complete(authorization, from: controller) }
    }

    nonisolated func authorizationController(controller: ASAuthorizationController, didCompleteWithError error: Error) {
        MainActor.assumeIsolated { fail(error, from: controller) }
    }

    nonisolated func presentationAnchor(for controller: ASAuthorizationController) -> ASPresentationAnchor {
        MainActor.assumeIsolated { anchor ?? NSApplication.shared.windows.first ?? NSWindow() }
    }
}

/// The person closed the passkey sheet themselves (its Cancel button or Escape).
func passkeyWasCancelled(_ error: Error) -> Bool {
    let ns = error as NSError
    return ns.domain == ASAuthorizationError.errorDomain && ns.code == ASAuthorizationError.Code.canceled.rawValue
}

/// Plain-language reading of AuthenticationServices errors, with the raw code kept for the log.
func describePasskeyError(_ error: Error) -> String {
    if let e = error as? FileKeyError { return e.message.isEmpty ? e.code : e.message + "." }
    let ns = error as NSError
    if ns.domain == ASAuthorizationError.errorDomain {
        switch ASAuthorizationError.Code(rawValue: ns.code) {
        case .canceled: return "Cancelled."
        case .failed where ns.localizedDescription.localizedCaseInsensitiveContains("not associated"):
            return "This copy of FileKey isn't linked to filekey.app yet (error \(ns.code))."
        default: break
        }
    }
    // Apple's own description is written for developers; its number is enough to report it by.
    return "The passkey prompt couldn't finish (error \(ns.code)). Try again."
}
