// FileKey's passkeys on a USB security key, asked directly over CTAP2 the way Chrome asks them, because macOS's own
// passkey sheet can't get a fingerprint security key's PRF (WebKit bug 314934). A passkey saved here and one saved
// on the same key by Chrome on filekey.app are the same kind of thing, and each gives the same key in both:
//
// - the site is filekey.app, the passkey is kept on the key (discoverable) and verification is required;
// - FileKey's PRF input becomes the hmac-secret salt exactly as WebAuthn's PRF extension says (§10.1.4):
//   SHA-256("WebAuthn PRF" || 0x00 || input), and the decrypted output is PRF's result, as is;
// - every sign-in verifies the person (fingerprint or PIN), since a key's hmac-secret differs without that.
//
// The session finds the one key plugged in, verifies the person (a fingerprint, or the PIN typed in FileKey's own
// window), then saves a passkey or signs in. Its prompter is FileKey's window: it shows what the key needs and asks
// for the PIN. Each blocking exchange with the key runs on the session's own queue.
import CryptoKit
import Foundation

/// What FileKey's window says while the session works.
enum SecurityKeyStep: Equatable {
    /// No security key is plugged in.
    case plugIn
    /// More than one is: FileKey asks just one.
    case several
    /// The key wants a touch.
    case touch
    /// The key wants a fingerprint, after `misses` that it didn't recognize (with `left` tries before it needs the PIN).
    case fingerprint(misses: Int, left: Int?)
    /// Talking to it: nothing to do.
    case working

    var isFingerprint: Bool { if case .fingerprint = self { return true }; return false }
}

/// Why FileKey's window asks for the PIN.
enum SecurityKeyPINAsk: Equatable {
    /// The first time, with how many tries the key allows before it locks, if it said.
    case enter(left: Int?)
    /// The last one was wrong.
    case wrong(left: Int?)
    /// The last one was too short, so it never went to the key: as many tries are left as before.
    case tooShort(minimum: Int, left: Int?)
}

@MainActor
protocol SecurityKeyPrompter: AnyObject {
    func securityKey(showing step: SecurityKeyStep)
    /// The PIN the person typed, or nil if they cancelled.
    func securityKeyPIN(_ ask: SecurityKeyPINAsk, minimum: Int) async -> String?
    /// Which of the site's passkeys on the key to use, by the names they were saved with, or nil if they cancelled.
    func securityKeyPick(_ names: [String]) async -> Int?
    /// While watching: the person just used the key (a fingerprint, or a touch), so it's the key they chose. Apple's
    /// passkey window goes, and FileKey's own shows what the key needs from here.
    func securityKeyTouched()
}

/// A passkey saved on a security key.
struct SecurityKeyCreated {
    let credentialID: Data
    /// Whether it can make a PRF key (hmac-secret). One that can't is no use to FileKey.
    let prf: Bool
    let product: String
}

/// One passkey's answer to a sign-in, with its PRF results. The keys zero their storage when released.
struct SecurityKeyAnswer {
    let credentialID: Data
    let name: String?
    let first: SymmetricKey
    let second: SymmetricKey?
}

@MainActor
final class SecurityKeySession {
    weak var prompter: SecurityKeyPrompter?
    private let cancelSignal = CancelSignal()
    private let queue = DispatchQueue(label: "app.filekey.security-key")
    /// What the last ceremony did, for the log (no keys, IDs, names or PINs).
    private(set) var log: [String] = []

    /// Finds keys and opens them, on the session's queue; the unit tests swap in a software security key.
    var connect: @Sendable () throws -> [HIDReportLink?] = { try SecurityKeySession.pluggedIn() }
    /// When the whole ceremony gives up, if it has a limit of its own (fkcli's; the app cancels at its time limit).
    var deadline: Date?
    /// Watching: Apple's passkey window is up too, and the key waits alongside it. Nothing shows and nothing is asked
    /// until the person uses the key: a fingerprint on one with a reader, or a touch (then the PIN) on one with a PIN.
    /// Then `securityKeyTouched` goes to the prompter and the ceremony goes on as usual. With no single key plugged
    /// in, or one FileKey can't use, it ends at once, with nothing shown; the app ignores what fails before a touch.
    var watching = false
    /// The person has used the key (always so when not watching).
    private(set) var touched = false

    init(prompter: SecurityKeyPrompter?) { self.prompter = prompter }

    /// Ends the ceremony: a request waiting for a touch is cancelled on the key, and the session throws "cancelled" (unless
    /// the key has just saved a passkey, see `create`).
    nonisolated func cancel() { cancelSignal.cancel() }
    nonisolated var isCancelled: Bool { cancelSignal.isCancelled }

    /// Throws if the ceremony was cancelled, or ran out of time, so nothing more goes to the key and nothing it
    /// answered is used.
    private func stillOn() throws {
        if let deadline, Date() >= deadline { cancelSignal.cancel() }
        if isCancelled { throw CTAPHID.cancelled }
    }

    static let noHmacSecret = FileKeyError("security_key_no_prf", "This security key can't make FileKey's key. It needs one that supports hmac-secret, such as a YubiKey 5 or Bio")
    static let noPasskeys = FileKeyError("security_key_no_passkey", "There's no FileKey passkey on this security key")
    static let noPRF = FileKeyError("no_prf", "This passkey on the security key can't make FileKey's key")
    static let pinNotSet = FileKeyError("security_key_no_pin", "Set a PIN on this security key first, then try again. Chrome's settings can set one")
    static let cantVerify = FileKeyError("security_key_no_uv", "This security key can't check that it's you, so FileKey can't use it")
    static let pinLocked = FileKeyError("security_key_pin_blocked", "This security key's PIN is locked after too many wrong tries")
    static let unplugAndRetry = FileKeyError("security_key_pin_auth_blocked", "Too many wrong PINs. Unplug the security key, plug it back in and try again")
    static let full = FileKeyError("security_key_full", "This security key has no room for another passkey")
    static let denied = FileKeyError("security_key_denied", "The security key said no")
    static let notVerified = FileKeyError("security_key_not_verified", "The security key didn't check that it's you")
    static let tooOld = FileKeyError("security_key_too_old", "This security key is too old for FileKey's passkeys")
    static let changePIN = FileKeyError("security_key_change_pin", "This security key's PIN has to be changed before it can be used. Chrome's settings can change it")
    static let pinRules = FileKeyError("security_key_pin_policy", "This security key won't take that PIN")
    /// Watching ended before anything happened on the key: none, several, one FileKey can't use, or no touch.
    static let notTouched = FileKeyError("security_key_not_touched", "The security key wasn't used")
    static let needsFingerprint = FileKeyError("security_key_needs_fingerprint", "This security key only takes a fingerprint for FileKey, and it isn't taking fingerprints now. Unlock its fingerprints with its PIN in Chrome's settings")

    /// What the key plugged in can do, with no touch (for fkcli and the log).
    func info() async throws -> AuthenticatorInfo {
        log = []
        return try await withKey { _, info in info }
    }

    // MARK: Saving a passkey

    /// Saves a new passkey for `rpId` on the key, called `name`, with a random user ID (so it never replaces another
    /// on the key) and hmac-secret. Its PRF key comes from a sign-in afterwards: few keys give it at the save. One the
    /// key saved just as the ceremony was cancelled is given back all the same: it's on the key now.
    func create(rpId: String, name: String) async throws -> SecurityKeyCreated {
        log = []
        return try await withKey(saves: true) { client, info in
            guard info.residentKeys else { throw Self.tooOld }
            let permission = CTAP2Client.permissionMakeCredential
            let verified = try await self.verify(client, info, permissions: permission, rpId: rpId)
            let userID = try secureRandom(16)
            var extensions: [CBOR: CBOR] = ["hmac-secret": true]
            // As Chrome asks for a passkey kept on the key: it shows up only after verification or by its ID.
            if info.credProtect { extensions["credProtect"] = 2 }
            let requested = extensions
            let authData = try await self.legacyFallback(client, info, verified, permissions: permission, rpId: rpId) { token, uvOption, version in
                let clientDataHash = try secureRandom(32) // never verified, like the web app's
                let param = token?.authenticate(clientDataHash)
                try self.stillOn()
                self.log.append("make-credential uv=\(token != nil ? "token" : uvOption ? "option" : "none")")
                return try await self.blocking {
                    try client.makeCredential(clientDataHash: clientDataHash, rpId: rpId, rpName: "FileKey", userID: userID,
                                              userName: name, extensions: requested, residentKey: true, uvOption: uvOption,
                                              pinUvAuthParam: param, pinUvProtocol: token == nil ? nil : version)
                }
            }
            guard authData.rpIdHash == sha256(ascii(rpId)), let id = authData.credentialID else { throw CBOR.malformed }
            guard authData.userPresent, authData.userVerified else { throw Self.notVerified }
            let prf = authData.extensions?["hmac-secret"]?.boolValue == true
            self.log.append("saved prf=\(prf ? "yes" : "no")")
            return SecurityKeyCreated(credentialID: id, prf: prf, product: client.channel.link.product)
        }
    }

    // MARK: Signing in

    /// The hmac-secret salt for a WebAuthn PRF input (WebAuthn §10.1.4), as Chrome and Safari make it.
    nonisolated static func hmacSalt(_ prfInput: Data) -> Data { sha256(ascii("WebAuthn PRF") + Data([0x00]) + prfInput) }

    /// Signs in with a passkey of `rpId`'s on the key, with the PRF of `salt1` (and `salt2`), given raw as WebAuthn
    /// takes them. With `allow`, only those passkeys; without, any kept on the key, and every one answers: the
    /// caller picks (FileKey's window asks the person when there's more than one).
    func signIn(rpId: String, salt1: Data, salt2: Data? = nil, allow: [Data] = []) async throws -> [SecurityKeyAnswer] {
        log = []
        return try await withKey { client, info in
            let permission = CTAP2Client.permissionGetAssertion
            let verified = try await self.verify(client, info, permissions: permission, rpId: rpId)
            let (answers, shared) = try await self.legacyFallback(client, info, verified, permissions: permission, rpId: rpId) { token, uvOption, version in
                guard let version else { throw Self.cantVerify }
                // hmac-secret rides on a key agreement of its own, made fresh (and again on a retry with the PIN).
                let (platformKey, shared) = try await self.blocking { try client.keyAgreement(version) }
                var salts = Self.hmacSalt(salt1)
                if let salt2 { salts += Self.hmacSalt(salt2) }
                defer { wipe(&salts) }
                let saltEnc = try shared.encrypt(salts)
                var hmacSecret: [CBOR: CBOR] = [1: platformKey, 2: .bytes(saltEnc), 3: .bytes(shared.authenticate(saltEnc))]
                if version == 2 { hmacSecret[4] = 2 }
                let ext: [CBOR: CBOR] = ["hmac-secret": .map(hmacSecret)]
                let clientDataHash = try secureRandom(32) // never verified, exactly like the web app
                let param = token?.authenticate(clientDataHash)
                try self.stillOn()
                self.log.append("get-assertion uv=\(token != nil ? "token" : uvOption ? "option" : "none") listed=\(allow.count)")
                let answers = try await self.blocking {
                    try client.getAssertion(clientDataHash: clientDataHash, rpId: rpId, allow: allow,
                                            extensions: ext, uvOption: uvOption,
                                            pinUvAuthParam: param, pinUvProtocol: token == nil ? nil : version)
                }
                return (answers, shared)
            }
            var out: [SecurityKeyAnswer] = []
            for a in answers {
                guard a.authData.rpIdHash == sha256(ascii(rpId)) else { throw CBOR.malformed }
                // Without verification the key's hmac-secret is a different one: never use that.
                guard a.authData.userPresent, a.authData.userVerified else { throw Self.notVerified }
                guard let encrypted = a.authData.extensions?["hmac-secret"]?.bytesValue else { continue }
                var output = try shared.decrypt(encrypted)
                defer { wipe(&output) }
                guard output.count == (salt2 == nil ? 32 : 64) else { throw CBOR.malformed }
                out.append(SecurityKeyAnswer(credentialID: a.credentialID, name: a.userName ?? a.userDisplayName,
                                             first: SymmetricKey(data: output.prefix(32)),
                                             second: salt2 == nil ? nil : SymmetricKey(data: output.suffix(32))))
            }
            self.log.append("answered passkeys=\(answers.count) with-prf=\(out.count)")
            guard !out.isEmpty else { throw Self.noPRF }
            try self.stillOn()
            return out
        }
    }

    /// Signs in and settles on one passkey: the only one, or the one the person picks, each shown as `describe` says
    /// (its name, by default), with `preferred` (the one used last) first.
    func signInOne(rpId: String, salt1: Data, salt2: Data? = nil, allow: [Data] = [], preferred: Data? = nil,
                   describe: ((SecurityKeyAnswer) -> String)? = nil) async throws -> SecurityKeyAnswer {
        var answers = try await signIn(rpId: rpId, salt1: salt1, salt2: salt2, allow: allow)
        if answers.count == 1 { return answers[0] }
        if let preferred, let i = answers.firstIndex(where: { $0.credentialID == preferred }) { answers.insert(answers.remove(at: i), at: 0) }
        guard let prompter else { throw CTAPHID.cancelled }
        let names = answers.enumerated().map { describe?($0.element) ?? $0.element.name ?? "Passkey \($0.offset + 1)" }
        let timer = deadlineTimer()
        defer { timer?.cancel() }
        guard let i = await untilCancelled({ await prompter.securityKeyPick(names) }), answers.indices.contains(i) else { throw CTAPHID.cancelled }
        try stillOn()
        return answers[i]
    }

    // MARK: Verifying the person

    /// Proves the person is there and verified, for `permissions` on `rpId`: a token from the key's fingerprint
    /// reader, or from the PIN they type, or (a CTAP 2.0 key with a fingerprint and no tokens) the key's own check
    /// asked for in the request itself. Returns the token, whether to ask in the request, and the PIN/UV protocol.
    private func verify(_ client: CTAP2Client, _ info: AuthenticatorInfo, permissions: Int,
                        rpId: String) async throws -> (token: PinUvToken?, uvOption: Bool, version: Int?) {
        guard info.speaksCTAP2 else { throw Self.tooOld }
        guard info.hmacSecret else { throw Self.noHmacSecret }
        let version = info.pinUvProtocol
        if info.builtInUV == true, let version {
            guard info.tokens else {
                // A CTAP 2.0 key with a fingerprint reader and no tokens checks it in the request itself (after a
                // touch that says it's chosen, while watching).
                if info.clientPin != nil { try await waitForTouch(client, info, rpId: rpId) }
                log.append("verified by=option")
                return (nil, true, version)
            }
            // As many asks for a fingerprint as the key suggests (preferredPlatformUvAttempts; 3 if it doesn't say),
            // each one counted, then the PIN. A key that suggests 1 retries a finger itself, within the one ask. A
            // last ask that times out ends the ceremony ("wasn't touched in time") rather than asking for the PIN.
            let attempts = info.preferredUVAttempts ?? 3
            var asked = 0
            var misses = 0
            fingerprints: while asked < attempts {
                try stillOn()
                asked += 1
                show(.fingerprint(misses: misses, left: nil))
                do {
                    let token = try await blocking { try client.tokenByBuiltInUV(version, permissions: permissions, rpId: rpId) }
                    useKey()
                    log.append("verified by=fingerprint asked=\(asked)")
                    return (token, false, version)
                } catch let f as CTAP2Failure where f.status == CTAP2Failure.uvInvalid {
                    useKey() // a finger on the reader: the person chose the key
                    misses += 1
                    let left = try? await blocking { try client.uvRetries(version) }
                    show(.fingerprint(misses: misses, left: left))
                    if left == 0 { break fingerprints }
                } catch let f as CTAP2Failure where f.status == CTAP2Failure.userActionTimeout || f.status == CTAP2Failure.actionTimeout {
                    if asked >= attempts { throw watching && !touched ? Self.notTouched : f }
                } catch let f as CTAP2Failure where f.status == CTAP2Failure.uvBlocked {
                    // Not a touch: a reader blocked earlier says so at once. While watching, the PIN's own touch
                    // (waitForTouch) is what picks the key then.
                    break fingerprints
                }
            }
            log.append("fingerprint gave up asked=\(asked) misses=\(misses)")
            // Some keys take no PIN for passkeys at all: then there's nothing more to try here.
            if info.noPINForPasskeys { throw Self.needsFingerprint }
        }
        guard let version, info.clientPin != nil else { throw Self.cantVerify }
        return (try await pinToken(client, info, version: version, permissions: permissions, rpId: rpId), false, version)
    }

    /// A CTAP 2.0 key that checks a fingerprint in the request itself answers PUAT_REQUIRED once its fingerprints
    /// fail: then its PIN (getPinToken), and the request made again with that, without the uv option. Anything else
    /// goes as it is.
    private func legacyFallback<T>(_ client: CTAP2Client, _ info: AuthenticatorInfo,
                                   _ verified: (token: PinUvToken?, uvOption: Bool, version: Int?), permissions: Int, rpId: String,
                                   _ attempt: (PinUvToken?, Bool, Int?) async throws -> T) async throws -> T {
        do {
            let result = try await attempt(verified.token, verified.uvOption, verified.version)
            useKey()
            return result
        } catch let f as CTAP2Failure where f.status == CTAP2Failure.puatRequired && verified.uvOption {
            useKey()
            guard let version = verified.version, info.clientPin == true else { throw f }
            log.append("fingerprint in the request failed: pin")
            let token = try await pinToken(client, info, version: version, permissions: permissions, rpId: rpId)
            return try await attempt(token, false, version)
        }
    }

    /// A token by the PIN the person types in FileKey's window: asked again after a wrong one (with the tries left)
    /// or one too short, never sent once the ceremony is cancelled.
    private func pinToken(_ client: CTAP2Client, _ info: AuthenticatorInfo, version: Int, permissions: Int,
                          rpId: String) async throws -> PinUvToken {
        guard info.clientPin == true else { throw Self.pinNotSet }
        guard !info.noPINForPasskeys else { throw Self.cantVerify }
        guard !info.forcePINChange else { throw Self.changePIN }
        try await waitForTouch(client, info, rpId: rpId)
        var left = try await pinTriesLeft(client, version)
        var ask = SecurityKeyPINAsk.enter(left: left)
        while true {
            guard let prompter else { throw CTAPHID.cancelled }
            let minimum = info.minPINLength
            let question = ask
            guard let pin = await untilCancelled({ await prompter.securityKeyPIN(question, minimum: minimum) }) else { throw CTAPHID.cancelled }
            try stillOn()
            // The key counts the PIN's length in Unicode code points (normalized to NFC), and takes 63 bytes at most.
            let normalized = pin.precomposedStringWithCanonicalMapping
            if normalized.unicodeScalars.count < info.minPINLength {
                ask = .tooShort(minimum: info.minPINLength, left: left)
                continue
            }
            guard normalized.utf8.count <= 63 else {
                ask = .wrong(left: left)
                continue
            }
            show(.working)
            do {
                let token = try await blocking {
                    try client.tokenByPIN(version, pin: normalized, permissions: permissions, rpId: rpId, withPermissions: info.tokens)
                }
                log.append("verified by=pin")
                return token
            } catch let f as CTAP2Failure where f.status == CTAP2Failure.pinInvalid {
                log.append("pin wrong")
                left = try await pinTriesLeft(client, version)
                ask = .wrong(left: left)
            } catch let f as CTAP2Failure where f.status == CTAP2Failure.pinAuthBlocked {
                throw Self.unplugAndRetry
            } catch let f as CTAP2Failure where f.status == CTAP2Failure.pinBlocked {
                throw Self.pinLocked
            } catch let f as CTAP2Failure where f.status == CTAP2Failure.pinPolicyViolation {
                throw Self.pinRules
            }
        }
    }

    /// How many PIN tries the key has left, or nil if it doesn't say. Throws when no PIN would do any more, or none would
    /// until it's unplugged. Another app's request may hold the key a moment, and then it's asked again: this is what
    /// tells the person that they're on the last try.
    private func pinTriesLeft(_ client: CTAP2Client, _ version: Int) async throws -> Int? {
        do {
            let (left, unplugFirst) = try await whenFree { try client.pinRetries(version) }
            guard left != 0 else { throw Self.pinLocked }
            guard !unplugFirst else { throw Self.unplugAndRetry }
            return left
        } catch is CTAP2Failure {
            return nil
        } catch let e as FileKeyError where e == CBOR.malformed {
            return nil
        }
    }

    // MARK: The key itself

    /// Finds the one key plugged in (asking for one, or for just one, until it is), opens a channel to it, and runs
    /// `body` with it. The key's own refusals become words a person can act on. What `body` gives back is dropped if the
    /// ceremony was cancelled meanwhile, unless it `saves`: then it's on the key now.
    private func withKey<T>(saves: Bool = false, _ body: (CTAP2Client, AuthenticatorInfo) async throws -> T) async throws -> T {
        var shown: SecurityKeyStep?
        var link: HIDReportLink?
        let connect = self.connect
        while link == nil {
            try stillOn()
            let found = try await blocking { try connect() }
            if found.count == 1, let one = found[0] {
                link = one
                break
            }
            queue.async { found.forEach { $0?.close() } }
            if watching { throw Self.notTouched } // only a key that's plugged in now, alone, is watched
            let step: SecurityKeyStep = found.count > 1 ? .several : .plugIn
            if shown != step {
                shown = step
                show(step)
                log.append(step == .several ? "several-keys" : "plug-in")
            }
            try? await Task.sleep(nanoseconds: 400_000_000)
        }
        guard let link else { throw CTAPHID.cancelled }
        defer { queue.async { link.close() } }
        // The deadline cancels whatever is going on when it comes, a touch the key waits for included.
        let timer = deadlineTimer()
        defer { timer?.cancel() }
        let channel = CTAPHIDChannel(link: link)
        let client = CTAP2Client(channel: channel, cancel: cancelSignal)
        let running = self.running
        client.keepalive = { @Sendable [weak self] status in
            guard status == CTAPHID.upNeeded else { return }
            let request = running.value
            Task { @MainActor in
                // Only while the request that asked is still going (a late notice mustn't cover the PIN box), and
                // not over a fingerprint step: there, the key's "touch needed" is that.
                guard let self, self.inFlight == request, self.shown?.isFingerprint != true else { return }
                self.show(.touch)
            }
        }
        show(.working)
        do {
            let info = try await whenFree {
                try channel.open()
                return try client.getInfo()
            }
            log.append("key protocols=\(info.pinUvAuthProtocols) uv=\(info.builtInUV.map { "\($0)" } ?? "none") pin=\(info.clientPin.map { "\($0)" } ?? "none") tokens=\(info.tokens) hmac-secret=\(info.hmacSecret)")
            let result = try await body(client, info)
            if !saves { try stillOn() }
            return result
        } catch let f as CTAP2Failure {
            log.append(f.description)
            if cancelSignal.isCancelled { throw CTAPHID.cancelled }
            switch f.status {
            case CTAP2Failure.keepaliveCancel, CTAP2Failure.operationDenied: throw Self.denied
            case CTAP2Failure.noCredentials: throw Self.noPasskeys
            case CTAP2Failure.keyStoreFull: throw Self.full
            case CTAP2Failure.pinNotSet, CTAP2Failure.puatRequired: throw Self.pinNotSet
            case CTAP2Failure.pinPolicyViolation: throw Self.pinRules
            case CTAP2Failure.pinBlocked: throw Self.pinLocked
            case CTAP2Failure.pinAuthBlocked: throw Self.unplugAndRetry
            case CTAP2Failure.userActionTimeout, CTAP2Failure.actionTimeout:
                throw FileKeyError("security_key_timeout", "The security key wasn't touched in time")
            case CTAP2Failure.unsupportedAlgorithm, CTAP2Failure.unsupportedOption: throw Self.tooOld
            default: throw FileKeyError("security_key_failed", "The security key couldn't do that (error \(f.status))")
            }
        } catch {
            if cancelSignal.isCancelled { throw CTAPHID.cancelled }
            throw error
        }
    }

    /// Cancels the ceremony when `deadline` comes, if it has one.
    private func deadlineTimer() -> Task<Void, Never>? {
        guard let deadline else { return nil }
        return Task { [weak self] in
            let wait = deadline.timeIntervalSinceNow
            if wait > 0 { try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000)) }
            if !Task.isCancelled { self?.cancel() }
        }
    }

    /// What the prompter answers, or nil as soon as the ceremony is cancelled (or runs out of time) while it asks.
    /// A question cancelled this way is left to the prompter to close: its late answer goes nowhere. Cancelled before it
    /// was asked, it never is: its window would come up with nobody left to close it.
    private func untilCancelled<T>(_ question: @escaping @MainActor () async -> T?) async -> T? {
        let race = Race<T>()
        return await withCheckedContinuation { (continuation: CheckedContinuation<T?, Never>) in
            race.continuation = continuation
            Task { @MainActor [cancelSignal] in race.finish(cancelSignal.isCancelled ? nil : await question()) }
            Task { @MainActor [weak self] in
                while !race.done {
                    if self == nil || self?.isCancelled == true || (self?.deadline.map { Date() >= $0 } ?? false) {
                        race.finish(nil)
                        return
                    }
                    try? await Task.sleep(nanoseconds: 50_000_000)
                }
            }
        }
    }

    /// The step FileKey's window shows now.
    private var shown: SecurityKeyStep?

    /// Nothing once the ceremony is cancelled: what the key said just before may only get here after its window has closed,
    /// and would put it up again.
    private func show(_ step: SecurityKeyStep) {
        shown = step
        if isCancelled || watching && !touched { return }
        prompter?.securityKey(showing: step)
    }

    /// The person used the key: while watching, the prompter hears it once, and everything shows from here on.
    private func useKey() {
        guard !touched else { return }
        touched = true
        log.append("touched")
        if watching {
            prompter?.securityKeyTouched()
            show(.working) // what it showed silently is over: the touch was it
        }
    }

    /// While watching, before the PIN or a request that checks a fingerprint itself: a touch that says the person
    /// chose the key (authenticatorSelection on CTAP 2.1 keys; on 2.0 ones, the zero-length pinUvAuthParam that makes
    /// a key wait for a touch). A wait the key gives up on asks again, until the ceremony is cancelled.
    private func waitForTouch(_ client: CTAP2Client, _ info: AuthenticatorInfo, rpId: String) async throws {
        guard watching, !touched else { return }
        while true {
            try stillOn()
            do {
                try await blocking { try client.select(rpId: rpId, ctap21: info.versions.contains("FIDO_2_1")) }
                useKey()
                return
            } catch let f as CTAP2Failure where f.status == CTAP2Failure.userActionTimeout || f.status == CTAP2Failure.actionTimeout {
                continue
            }
        }
    }

    /// `blocking`, tried again for a moment while another app's request holds the key.
    private func whenFree<T>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
        for _ in 0..<3 {
            do {
                return try await blocking(work)
            } catch let e as FileKeyError where e == CTAPHID.busy {
                try? await Task.sleep(nanoseconds: 500_000_000)
            }
        }
        return try await blocking(work)
    }

    /// One blocking exchange with the key, on the session's queue. Each is numbered, so the key's notices can be
    /// matched to the exchange they came in.
    private func blocking<T>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
        try stillOn()
        exchanges += 1
        let number = exchanges
        inFlight = number
        defer { if inFlight == number { inFlight = nil } }
        let running = self.running
        return try await withCheckedThrowingContinuation { continuation in
            queue.async {
                running.value = number
                continuation.resume(with: Result { try work() })
            }
        }
    }

    /// The exchange in progress (on the main actor), and the one the queue is running (read by the key's notices).
    private var exchanges = 0
    private var inFlight: Int?
    private let running = Running()

    /// The keys plugged in now, each opened (nil for one that wouldn't open).
    nonisolated static func pluggedIn() throws -> [HIDReportLink?] {
        let devices = SecurityKeyFinder().devices
        guard devices.count == 1 else { return Array(repeating: nil, count: devices.count) }
        return [try IOKitHIDLink(devices[0])]
    }
}

/// The first of two answers to a question: the prompter's, or the cancel's.
@MainActor
private final class Race<T> {
    var continuation: CheckedContinuation<T?, Never>?
    private(set) var done = false

    func finish(_ value: T?) {
        guard !done else { return }
        done = true
        continuation?.resume(returning: value)
        continuation = nil
    }
}

/// The number of the exchange the session's queue is running, read from the key's notices.
private final class Running: @unchecked Sendable {
    private let lock = NSLock()
    private var number = 0
    var value: Int {
        get { lock.withLock { number } }
        set { lock.withLock { number = newValue } }
    }
}
