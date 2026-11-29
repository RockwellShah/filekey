// Passkey PRF through AuthenticationServices: the native twin of web/webauthn.ts getPrfSecret() and
// enrollPasskey(). Same requests as the web app: rpId filekey.app, user verification required,
// PRF eval.first = FK.prfInputSalt passed RAW. A sign-in lists every passkey (no allow list) unless the
// caller names the one it wants; a new passkey gets a random account id, so it never replaces another.
import AppKit
import AuthenticationServices
import CryptoKit

/// The PRF outputs stay in SymmetricKeys, which zero their storage when released.
struct PRFAssertion {
    let first: SymmetricKey
    let second: SymmetricKey?
    let credentialID: Data
    /// "this Mac or a password manager", "phone or tablet (QR)", or "security key".
    let via: String
}

/// A passkey this app just saved. Its key is never taken from the save: as on the web, the key comes from
/// a sign-in with it afterwards, so a lock uses exactly what every later unlock gets.
struct CreatedPasskey {
    let credentialID: Data
    /// The name passkey pickers show for it.
    let name: String
    /// "this Mac or a password manager" or "phone or tablet (QR)".
    let via: String
    /// Whether where it was saved can make a PRF key. One that can't (some password managers) is no use to
    /// FileKey: it could never lock anything. The web app refuses it the same way.
    let prf: Bool
}

@MainActor
final class PasskeyClient: NSObject {
    private var continuation: CheckedContinuation<ASAuthorization, Error>?
    private var controller: ASAuthorizationController?
    /// The window the system passkey sheet attaches to.
    var anchor: NSWindow?

    /// One sign-in, up to two PRF salts (the second is only for the Phase 0 control). With `only`, the sheet
    /// offers just that passkey (the one setup saved a moment ago) and no security keys.
    func assert(rpId: String, salt1: Data, salt2: Data? = nil, only credentialID: Data? = nil) async throws -> PRFAssertion {
        try assertion(from: try await perform(try Self.assertionRequests(rpId: rpId, salt1: salt1, salt2: salt2, only: credentialID)))
    }

    /// What a sign-in asks the sheet for (the unit tests read these back): a passkey of `rpId`'s, with user
    /// verification, and its PRF of the salts, passed raw. With `only`, just that passkey; without, any of the
    /// site's, and a security key too where macOS can ask one for its PRF.
    static func assertionRequests(rpId: String, salt1: Data, salt2: Data? = nil, only credentialID: Data? = nil) throws -> [ASAuthorizationRequest] {
        let challenge = try secureRandom(32) // never verified, exactly like the web app
        let prf = ASAuthorizationPublicKeyCredentialPRFAssertionInput.inputValues(.saltInput1(salt1, saltInput2: salt2))

        let platform = ASAuthorizationPlatformPublicKeyCredentialProvider(relyingPartyIdentifier: rpId)
            .createCredentialAssertionRequest(challenge: challenge)
        platform.userVerificationPreference = .required // hmac-secret differs with and without UV
        platform.prf = prf
        if let id = credentialID {
            platform.allowedCredentials = [ASAuthorizationPlatformPublicKeyCredentialDescriptor(credentialID: id)]
        }
        var requests: [ASAuthorizationRequest] = [platform]

        if credentialID == nil, #available(macOS 26.4, *) { // the security-key PRF API is new in 26.4
            let key = ASAuthorizationSecurityKeyPublicKeyCredentialProvider(relyingPartyIdentifier: rpId)
                .createCredentialAssertionRequest(challenge: challenge)
            key.userVerificationPreference = .required
            key.prf = prf
            requests.append(key)
        }
        return requests
    }

    /// Save a new passkey for `rpId`: the system sheet offers this Mac's Passwords, a password manager, or a
    /// phone. The account id is random, so it never replaces a passkey that is already there, and `name` is
    /// what pickers show. Whether it can make a PRF key is only reported here: the caller refuses one that
    /// can't.
    func create(rpId: String, name: String) async throws -> CreatedPasskey {
        let authorization = try await perform([try Self.registrationRequest(rpId: rpId, name: name)])
        guard let r = authorization.credential as? ASAuthorizationPlatformPublicKeyCredentialRegistration else {
            throw Self.unexpectedAnswer
        }
        let via = r.attachment == .crossPlatform ? "phone or tablet (QR)" : "this Mac or a password manager"
        return CreatedPasskey(credentialID: r.credentialID, name: name, via: via, prf: r.prf?.isSupported == true)
    }

    /// What saving a new passkey asks (the unit tests read it back): one for `rpId` called `name`, under a new
    /// random account id, with user verification, and a check that it can make a PRF key.
    static func registrationRequest(rpId: String, name: String) throws -> ASAuthorizationPlatformPublicKeyCredentialRegistrationRequest {
        let challenge = try secureRandom(32) // never verified, like the web app's
        let request = ASAuthorizationPlatformPublicKeyCredentialProvider(relyingPartyIdentifier: rpId)
            .createCredentialRegistrationRequest(challenge: challenge, name: name, userID: try secureRandom(16))
        request.displayName = name
        request.userVerificationPreference = .required
        request.prf = .checkForSupport
        return request
    }

    /// Close the open passkey sheet, if there is one (a stop, or no answer in time). The waiting request
    /// fails with `error` right away, before the sheet is told to close, so the system's own callback for it
    /// (its "canceled", which reads as someone saying no) is ignored even if it comes at once.
    func cancel(_ error: Error) {
        guard let c = controller else { return }
        finish(.failure(error), from: c)
        c.cancel()
    }

    /// One request at a time: a second one while a sheet is open is refused, not queued.
    private func perform(_ requests: [ASAuthorizationRequest]) async throws -> ASAuthorization {
        guard continuation == nil else { throw FileKeyError("busy", "Another passkey prompt is open. Finish or cancel it first") }
        let c = ASAuthorizationController(authorizationRequests: requests)
        c.delegate = self
        c.presentationContextProvider = self
        controller = c
        return try await withCheckedThrowingContinuation { cont in
            continuation = cont
            #if FILEKEY_TEST_HOOKS
            if testNoSheet { return }
            #endif
            c.performRequests()
        }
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
            let via = a.attachment == .crossPlatform ? "phone or tablet (QR)" : "this Mac or a password manager"
            guard let out = a.prf else { throw Self.noPRF }
            return PRFAssertion(first: out.first, second: out.second, credentialID: a.credentialID, via: via)
        }
        if #available(macOS 26.4, *), let a = credential as? ASAuthorizationSecurityKeyPublicKeyCredentialAssertion {
            guard let out = a.prf else { throw Self.noPRF }
            return PRFAssertion(first: out.first, second: out.second, credentialID: a.credentialID, via: "security key")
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
