// The CTAP2 commands FileKey sends a security key (CTAP 2.1, §6): what it can do (getInfo), the PIN/UV auth token
// that proves the person verified (clientPIN, by fingerprint or PIN), saving a passkey on it (makeCredential), and
// signing in with one (getAssertion, getNextAssertion). The hmac-secret extension rides on the last two; the
// SecurityKey session puts it together.
import CryptoKit
import Foundation

/// A CTAP2 status other than success, as the key sent it. The session turns the ones a person can act on into words.
struct CTAP2Failure: Error, CustomStringConvertible {
    let status: UInt8
    let command: UInt8
    var description: String { String(format: "ctap2 status 0x%02x for command 0x%02x", status, command) }

    static let invalidParameter: UInt8 = 0x02
    static let credentialExcluded: UInt8 = 0x19
    static let unsupportedAlgorithm: UInt8 = 0x26
    static let operationDenied: UInt8 = 0x27
    static let keyStoreFull: UInt8 = 0x28
    static let unsupportedOption: UInt8 = 0x2B
    static let keepaliveCancel: UInt8 = 0x2D
    static let noCredentials: UInt8 = 0x2E
    static let userActionTimeout: UInt8 = 0x2F
    static let notAllowed: UInt8 = 0x30
    static let pinInvalid: UInt8 = 0x31
    static let pinBlocked: UInt8 = 0x32
    static let pinAuthInvalid: UInt8 = 0x33
    static let pinAuthBlocked: UInt8 = 0x34
    static let pinNotSet: UInt8 = 0x35
    static let puatRequired: UInt8 = 0x36
    static let pinPolicyViolation: UInt8 = 0x37
    static let actionTimeout: UInt8 = 0x3A
    static let upRequired: UInt8 = 0x3B
    static let uvBlocked: UInt8 = 0x3C
    static let uvInvalid: UInt8 = 0x3F
    static let unauthorizedPermission: UInt8 = 0x40
}

/// What authenticatorGetInfo says about a key.
struct AuthenticatorInfo {
    var versions: [String] = []
    var extensions: [String] = []
    var options: [String: Bool] = [:]
    var pinUvAuthProtocols: [Int] = []
    var maxMessageSize: Int?
    var minPINLength = 4
    var firmwareVersion: Int?
    var aaguid = Data()
    /// The PIN must be changed before it can be used again.
    var forcePINChange = false
    /// How many fingerprint tries a platform should make before it asks for the PIN.
    var preferredUVAttempts: Int?

    init(_ cbor: CBOR) throws {
        guard cbor.mapValue != nil, let versions = cbor[1]?.arrayValue else { throw CBOR.malformed }
        self.versions = versions.compactMap(\.textValue)
        extensions = cbor[2]?.arrayValue?.compactMap(\.textValue) ?? []
        aaguid = cbor[3]?.bytesValue ?? Data()
        for (k, v) in cbor[4]?.mapValue ?? [:] {
            if let name = k.textValue, let on = v.boolValue { options[name] = on }
        }
        maxMessageSize = cbor[5]?.intValue
        pinUvAuthProtocols = cbor[6]?.arrayValue?.compactMap(\.intValue) ?? []
        if let n = cbor[0x0D]?.intValue, n >= 4 { minPINLength = n }
        firmwareVersion = cbor[0x0E]?.intValue
        forcePINChange = cbor[0x0C]?.boolValue == true
        if let n = cbor[0x11]?.intValue, n > 0 { preferredUVAttempts = n } // preferredPlatformUvAttempts (0x10 is another)
    }

    var speaksCTAP2: Bool { versions.contains { $0.hasPrefix("FIDO_2_") } }
    var hmacSecret: Bool { extensions.contains("hmac-secret") }
    var credProtect: Bool { extensions.contains("credProtect") }
    var residentKeys: Bool { options["rk"] == true }
    /// A PIN is set (true), can be set (false), or the key has no PIN at all (nil).
    var clientPin: Bool? { options["clientPin"] }
    /// Built-in verification, such as a fingerprint, is set up (true), could be (false), or the key has none (nil).
    var builtInUV: Bool? { options["uv"] }
    /// CTAP 2.1's tokens with permissions, by built-in verification or by PIN.
    var tokens: Bool { options["pinUvAuthToken"] == true }
    /// A token by PIN can't be used to save or sign in with a passkey on this key (neither getPinToken nor the 2.1
    /// token with permissions): only its own verification can.
    var noPINForPasskeys: Bool { options["noMcGaPermissionsWithClientPin"] == true }

    /// The PIN/UV auth protocol to use: 2 when the key lists it, else 1 (a CTAP 2.0 key with a PIN may list none).
    var pinUvProtocol: Int? {
        if pinUvAuthProtocols.contains(2) { return 2 }
        if pinUvAuthProtocols.contains(1) { return 1 }
        if pinUvAuthProtocols.isEmpty, clientPin != nil || builtInUV != nil { return 1 }
        return nil
    }
}

/// Authenticator data (WebAuthn §6.1): the RP ID hash, flags, counter, and after them the new credential (on a save)
/// and the extension outputs.
struct AuthenticatorData {
    let rpIdHash: Data
    let flags: UInt8
    let credentialID: Data?
    let extensions: CBOR?

    var userPresent: Bool { flags & 0x01 != 0 }
    var userVerified: Bool { flags & 0x04 != 0 }

    init(_ data: Data) throws {
        let b = [UInt8](data)
        guard b.count >= 37 else { throw CBOR.malformed }
        rpIdHash = Data(b[0..<32])
        flags = b[32]
        var at = 37
        if flags & 0x40 != 0 { // attested credential data: AAGUID, ID length, ID, public key (COSE)
            guard b.count >= at + 18 else { throw CBOR.malformed }
            let length = Int(b[at + 16]) << 8 | Int(b[at + 17])
            at += 18
            guard length > 0, b.count >= at + length else { throw CBOR.malformed }
            credentialID = Data(b[at..<(at + length)])
            at += length
            let (_, used) = try CBOR.decodePrefix(Data(b[at...]))
            at += used
        } else {
            credentialID = nil
        }
        if flags & 0x80 != 0 {
            let (ext, used) = try CBOR.decodePrefix(Data(b[at...]))
            guard ext.mapValue != nil else { throw CBOR.malformed }
            at += used
            extensions = ext
        } else {
            extensions = nil
        }
        guard at == b.count else { throw CBOR.malformed }
    }
}

/// One sign-in answer (getAssertion or getNextAssertion).
struct CTAP2Assertion {
    let credentialID: Data
    let authData: AuthenticatorData
    let userID: Data?
    let userName: String?
    let userDisplayName: String?
    /// How many of this site's passkeys answered, on the first answer of a sign-in with no list.
    let count: Int
}

/// A PIN/UV auth token, wiped when it goes. It only ever signs requests (`pinUvAuthParam`).
final class PinUvToken: @unchecked Sendable { // immutable after it's made
    let version: Int
    private var bytes: Data

    init(version: Int, bytes: Data) {
        self.version = version
        self.bytes = bytes
    }

    deinit { wipe(&bytes) }

    /// pinUvAuthParam for `message` (the client data hash).
    func authenticate(_ message: Data) -> Data { PinUvAuth.authenticate(key: bytes, message, version: version) }
}

/// Typed CTAP2 commands on one channel.
final class CTAP2Client: @unchecked Sendable { // used from one queue at a time
    let channel: CTAPHIDChannel
    let cancel: CancelSignal
    /// Hears the key's KEEPALIVE status (CTAPHID.upNeeded: it wants a touch).
    var keepalive: @Sendable (UInt8) -> Void = { _ in }

    static let getInfoCommand: UInt8 = 0x04
    static let makeCredentialCommand: UInt8 = 0x01
    static let getAssertionCommand: UInt8 = 0x02
    static let clientPINCommand: UInt8 = 0x06
    static let getNextAssertionCommand: UInt8 = 0x08
    static let selectionCommand: UInt8 = 0x0B

    /// Permissions a PIN/UV auth token is asked for (CTAP 2.1 §6.5.5.7).
    static let permissionMakeCredential = 0x01
    static let permissionGetAssertion = 0x02

    /// How long a request that needs a touch may take in all; a key gives up on its own after about 30 s.
    static let touchTimeout: TimeInterval = 60
    static let quickTimeout: TimeInterval = 10

    /// The most of one site's passkeys a sign-in with no list goes through.
    static let mostPasskeys = 256

    init(channel: CTAPHIDChannel, cancel: CancelSignal) {
        self.channel = channel
        self.cancel = cancel
    }

    /// Sends one command; returns its CBOR answer (nil if empty) or throws the key's status. `saves`: a success counts even
    /// when it comes after a cancel (see `CTAPHIDChannel.cbor`).
    func request(_ command: UInt8, _ parameters: CBOR?, timeout: TimeInterval, saves: Bool = false) throws -> CBOR? {
        let (status, body) = try channel.cbor(command, parameters, timeout: timeout, cancel: cancel, saves: saves, keepalive: keepalive)
        guard status == 0 else {
            if status == CTAP2Failure.keepaliveCancel, cancel.isCancelled { throw CTAPHID.cancelled }
            throw CTAP2Failure(status: status, command: command)
        }
        return body.isEmpty ? nil : try CBOR.decode(body)
    }

    func getInfo() throws -> AuthenticatorInfo {
        guard let answer = try request(Self.getInfoCommand, nil, timeout: Self.quickTimeout) else { throw CBOR.malformed }
        return try AuthenticatorInfo(answer)
    }

    // MARK: clientPIN

    private func clientPIN(_ version: Int, _ subcommand: Int, _ more: [CBOR: CBOR] = [:], timeout: TimeInterval = quickTimeout) throws -> CBOR? {
        var parameters: [CBOR: CBOR] = [1: .int(version), 2: .int(subcommand)]
        parameters.merge(more) { $1 }
        return try request(Self.clientPINCommand, .map(parameters), timeout: timeout)
    }

    /// A fresh key agreement with the key: FileKey's half to send, and the shared secret.
    func keyAgreement(_ version: Int) throws -> (platformKey: CBOR, shared: PinUvSharedSecret) {
        guard let peer = try clientPIN(version, 0x02)?[1] else { throw CBOR.malformed }
        return try PinUvAuth.agree(version: version, peer: peer)
    }

    /// PIN tries left before the key locks for good, and whether it takes no PIN, right or wrong, until it's unplugged and
    /// plugged back in (CTAP 2.1's powerCycleState, after a few wrong ones in a row).
    func pinRetries(_ version: Int) throws -> (left: Int, unplugFirst: Bool) {
        guard let answer = try clientPIN(version, 0x01), let n = answer[3]?.intValue else { throw CBOR.malformed }
        return (n, answer[4]?.boolValue == true)
    }

    /// Fingerprint tries left before the key asks for its PIN instead.
    func uvRetries(_ version: Int) throws -> Int {
        guard let n = try clientPIN(version, 0x07)?[5]?.intValue else { throw CBOR.malformed }
        return n
    }

    /// A token by the key's own verification (a fingerprint), for these permissions on `rpId`. Waits for the touch.
    func tokenByBuiltInUV(_ version: Int, permissions: Int, rpId: String) throws -> PinUvToken {
        let (platformKey, shared) = try keyAgreement(version)
        let answer = try clientPIN(version, 0x06, [3: platformKey, 9: .int(permissions), 0x0A: .text(rpId)], timeout: Self.touchTimeout)
        return try token(from: answer, shared)
    }

    /// A token by PIN: CTAP 2.1's with permissions on `rpId` when the key has them, else CTAP 2.0's getPinToken. The
    /// PIN goes as the first 16 bytes of its SHA-256, encrypted (§6.5.5.7).
    func tokenByPIN(_ version: Int, pin: String, permissions: Int, rpId: String, withPermissions: Bool) throws -> PinUvToken {
        let (platformKey, shared) = try keyAgreement(version)
        var bytes = Data(pin.precomposedStringWithCanonicalMapping.utf8)
        var digest = sha256(bytes)
        var hash = Data(digest.prefix(16))
        defer {
            wipe(&bytes)
            wipe(&digest)
            wipe(&hash)
        }
        let pinHashEnc = try shared.encrypt(hash)
        let answer: CBOR?
        if withPermissions {
            answer = try clientPIN(version, 0x09, [3: platformKey, 6: .bytes(pinHashEnc), 9: .int(permissions), 0x0A: .text(rpId)])
        } else {
            answer = try clientPIN(version, 0x05, [3: platformKey, 6: .bytes(pinHashEnc)])
        }
        return try token(from: answer, shared)
    }

    /// The token in clientPIN's answer, decrypted: 32 bytes in protocol 2, 16 or 32 in protocol 1.
    private func token(from answer: CBOR?, _ shared: PinUvSharedSecret) throws -> PinUvToken {
        guard let encrypted = answer?[2]?.bytesValue else { throw CBOR.malformed }
        var bytes = try shared.decrypt(encrypted)
        guard shared.version == 2 ? bytes.count == 32 : [16, 32].contains(bytes.count) else {
            wipe(&bytes)
            throw CBOR.malformed
        }
        return PinUvToken(version: shared.version, bytes: bytes)
    }

    /// Waits for a touch that picks this key (CTAP 2.1's authenticatorSelection). A CTAP 2.0 key has no such
    /// command: a makeCredential with a zero-length pinUvAuthParam makes it wait for a touch and then refuse, which is
    /// the touch. It should say PIN invalid, or not set, but many keys with a PIN (older YubiKey 5s, SoloKeys,
    /// Nitrokeys, Feitian's) say PIN auth invalid, which Chrome takes as the touch too. Nothing is saved either way.
    ///
    /// Not touched in time, one of them (Google's Titan v2, after 23 seconds) says "denied", as if the person had said
    /// no: after `gaveUpAfter` seconds that's a timeout. Sooner, it's a no, from a key with a screen of its own.
    func select(rpId: String, ctap21: Bool) throws {
        if ctap21 {
            _ = try request(Self.selectionCommand, nil, timeout: Self.touchTimeout)
            return
        }
        let parameters: CBOR = .map([
            1: .bytes(try secureRandom(32)),
            2: .map(["id": .text(rpId), "name": "FileKey"]),
            3: .map(["id": .bytes(try secureRandom(16)), "name": "FileKey", "displayName": "FileKey"]),
            4: .array([.map(["alg": -7, "type": "public-key"])]),
            8: .bytes(Data()),
            9: 1,
        ])
        let asked = ProcessInfo.processInfo.systemUptime
        do {
            _ = try request(Self.makeCredentialCommand, parameters, timeout: Self.touchTimeout)
            throw CBOR.malformed // a key that saved something here isn't behaving
        } catch let f as CTAP2Failure where [CTAP2Failure.pinInvalid, CTAP2Failure.pinAuthInvalid, CTAP2Failure.pinNotSet].contains(f.status) {
            return
        } catch let f as CTAP2Failure where f.status == CTAP2Failure.operationDenied
            && ProcessInfo.processInfo.systemUptime - asked >= Self.gaveUpAfter {
            throw CTAP2Failure(status: CTAP2Failure.userActionTimeout, command: f.command)
        }
    }

    /// How long a CTAP 2.0 key has waited for a touch when its "denied" means that none came (see `select`).
    static var gaveUpAfter: TimeInterval = 20

    // MARK: Passkeys

    /// Saves a passkey on the key (ES256, kept on the key when `residentKey`). `uvOption` asks for the key's own
    /// verification in the request itself (a CTAP 2.0 key with a fingerprint and no tokens); otherwise
    /// `pinUvAuthParam` proves it. Waits for the touch. One saved as a cancel comes is still given back.
    func makeCredential(clientDataHash: Data, rpId: String, rpName: String, userID: Data, userName: String,
                        extensions: [CBOR: CBOR], residentKey: Bool, uvOption: Bool,
                        pinUvAuthParam: Data?, pinUvProtocol: Int?) throws -> AuthenticatorData {
        var parameters: [CBOR: CBOR] = [
            1: .bytes(clientDataHash),
            2: .map(["id": .text(rpId), "name": .text(rpName)]),
            3: .map(["id": .bytes(userID), "name": .text(userName), "displayName": .text(userName)]),
            4: .array([.map(["alg": -7, "type": "public-key"])]),
        ]
        if !extensions.isEmpty { parameters[6] = .map(extensions) }
        var options: [CBOR: CBOR] = [:]
        if residentKey { options["rk"] = true }
        if uvOption { options["uv"] = true }
        if !options.isEmpty { parameters[7] = .map(options) }
        if let pinUvAuthParam, let pinUvProtocol {
            parameters[8] = .bytes(pinUvAuthParam)
            parameters[9] = .int(pinUvProtocol)
        }
        guard let answer = try request(Self.makeCredentialCommand, .map(parameters), timeout: Self.touchTimeout, saves: true),
              let authData = answer[2]?.bytesValue
        else { throw CBOR.malformed }
        return try AuthenticatorData(authData)
    }

    /// Signs in with a passkey of `rpId`'s: one of `allow`, or any kept on the key when `allow` is empty, in which
    /// case every one of them answers in turn (getNextAssertion). Waits for the touch.
    func getAssertion(clientDataHash: Data, rpId: String, allow: [Data], extensions: [CBOR: CBOR], uvOption: Bool,
                      pinUvAuthParam: Data?, pinUvProtocol: Int?) throws -> [CTAP2Assertion] {
        var parameters: [CBOR: CBOR] = [1: .text(rpId), 2: .bytes(clientDataHash)]
        if !allow.isEmpty { parameters[3] = .array(allow.map { .map(["id": .bytes($0), "type": "public-key"]) }) }
        if !extensions.isEmpty { parameters[4] = .map(extensions) }
        if uvOption { parameters[5] = .map(["uv": true]) }
        if let pinUvAuthParam, let pinUvProtocol {
            parameters[6] = .bytes(pinUvAuthParam)
            parameters[7] = .int(pinUvProtocol)
        }
        guard let first = try request(Self.getAssertionCommand, .map(parameters), timeout: Self.touchTimeout) else { throw CBOR.malformed }
        var answers = [try assertion(first, allow: allow)]
        let count = answers[0].count
        // Real keys hold a hundred or so; a count past this is a broken key, and a list cut short would hide one.
        guard count >= 1, count <= Self.mostPasskeys else { throw CBOR.malformed }
        if count > 1 {
            for _ in 1..<count {
                guard let next = try request(Self.getNextAssertionCommand, nil, timeout: Self.quickTimeout) else { throw CBOR.malformed }
                answers.append(try assertion(next, allow: allow))
            }
        }
        return answers
    }

    private func assertion(_ answer: CBOR, allow: [Data]) throws -> CTAP2Assertion {
        guard let raw = answer[2]?.bytesValue else { throw CBOR.malformed }
        let authData = try AuthenticatorData(raw)
        // A key may leave out which passkey answered when only one was allowed.
        let id: Data
        if let given = answer[1]?["id"]?.bytesValue {
            id = given
        } else if allow.count == 1 {
            id = allow[0]
        } else {
            throw CBOR.malformed
        }
        guard allow.isEmpty || allow.contains(id) else { throw CBOR.malformed }
        let user = answer[4]
        return CTAP2Assertion(credentialID: id, authData: authData, userID: user?["id"]?.bytesValue,
                              userName: user?["name"]?.textValue, userDisplayName: user?["displayName"]?.textValue,
                              count: answer[5]?.intValue ?? 1)
    }
}
