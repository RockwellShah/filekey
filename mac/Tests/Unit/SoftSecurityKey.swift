// A USB security key in software, for the unit tests: CTAPHID packets in and out, and the CTAP2 commands FileKey
// sends, answered as CTAP 2.1 says an authenticator answers them. It keeps its passkeys, checks the PIN, the
// fingerprint and the tokens, and makes hmac-secret outputs from a random secret per passkey (a different one
// without verification, as real keys do). Settings make it a fingerprint key like a YubiKey Bio, a PIN-only CTAP 2.0
// key, a key with no PIN set, and so on; it can also misbehave on purpose.
import CryptoKit
import Foundation

final class SoftSecurityKey: HIDReportLink, @unchecked Sendable {
    struct Config {
        var versions = ["FIDO_2_0", "FIDO_2_1"]
        var protocols = [2, 1]
        var builtInUV: Bool? = true
        var clientPin: Bool? = true
        var tokens = true
        var hmacSecret = true
        var credProtect = true
        var pin = "1234"
        /// Fingerprints that don't match before one does.
        var fingerprintMisses = 0
        /// KEEPALIVE "touch needed" packets before an answer that needs a touch.
        var keepalives = 2
        /// Wait for a touch that never comes, until CANCEL.
        var neverTouched = false
        /// Answers without the UV flag (a broken key).
        var dropUVFlag = false
        /// Leaves hmac-secret out of getNextAssertion answers.
        var noHmacSecretOnNext = false
        /// Answers without the UP flag (a broken key).
        var dropUPFlag = false
        /// getInfo says the PIN must be changed first.
        var forcePINChange = false
        /// getInfo says a PIN token can't be used for passkeys (noMcGaPermissionsWithClientPin).
        var noPINForPasskeys = false
        /// getInfo's preferredPlatformUvAttempts.
        var uvAttempts: Int?
        /// A fingerprint ask that times out (USER_ACTION_TIMEOUT) instead of reading a finger, this many times.
        var fingerprintTimeouts = 0
        /// With neverTouched: answers the request after all when CANCEL comes, as when a touch crosses it.
        var succeedAfterCancel = false
        /// Sends only the first packet of a long answer, then other apps' packets without end.
        var floodMidAnswer = false
        /// Answers this many INITs with CHANNEL_BUSY on the broadcast channel instead.
        var busyInits = 0
        /// A CTAP 2.0 fingerprint key whose fingerprints fail: the uv option gets PUAT_REQUIRED.
        var uvOptionFails = false
        /// The last packet of this CTAP command's request (when it takes several) arrives, but its write is reported
        /// as failed.
        var failLastWriteOf: UInt8?
        /// The fingerprint reader was blocked before (no tries left): it says so at once, with no touch.
        var fingerprintsBlocked = false
        /// PIN tries left.
        var pinTries = 8
        /// Asked for the PIN tries left, it's busy with another app's request this many times first.
        var busyPINTries = 0
        /// It takes no PIN until it's unplugged, and says so with the tries left (CTAP 2.1's powerCycleState).
        var unplugFirst = false
        /// Once touched, the CTAP 2.0 touch request gets PIN_AUTH_INVALID, not PIN_INVALID, as from many keys.
        var touchSaysAuthInvalid = false
        /// The CTAP 2.0 touch request gets OPERATION_DENIED this many times first, as from a Titan v2 nobody touches.
        var touchDenials = 0
    }

    struct Passkey {
        let id: Data
        let rpId: String
        let userID: Data
        let name: String
        let withUV: Data
        let withoutUV: Data
        let hmacSecret: Bool
        let credProtect: Int
    }

    var config: Config
    let product = "Soft key"
    private(set) var passkeys: [Passkey] = []
    /// What came in, in order: "getInfo", "clientPIN 6", "makeCredential", "getAssertion allow=1", "cancel", ...
    private(set) var log: [String] = []
    private(set) var closed = false

    private let lock = NSLock()
    private var outbox: [[UInt8]] = []
    private let cid: [UInt8] = [0x0A, 0x0B, 0x0C, 0x0D]
    private var assembling: (command: UInt8, length: Int, data: [UInt8], sequence: UInt8)?
    private let agreementKey = P256.KeyAgreement.PrivateKey()
    private var pinRetries = 8
    private var uvRetries = 3
    private var misses = 0
    private var token: Data?
    private var tokenVersion = 0
    private var tokenPermissions = 0
    private var tokenRpId: String?
    private var tokenPresence = false
    private var waitingForCancel = false
    private var held: CBOR?
    private var flooding = false
    private var next: [(Passkey, uv: Bool, salts: Data?, shared: PinUvSharedSecret?)] = []

    /// Told (on the session's queue) when the first packet of a request that takes several comes in.
    var startedLongRequest: (@Sendable () -> Void)?

    init(_ config: Config = Config()) {
        self.config = config
        pinRetries = config.pinTries
        if config.fingerprintsBlocked { uvRetries = 0 }
    }

    /// The PRF result a passkey of this key gives for a WebAuthn PRF input, with verification (as FileKey asks).
    func expectedPRF(_ id: Data, input: Data) -> Data? {
        guard let p = passkeys.first(where: { $0.id == id }) else { return nil }
        return Data(HMAC<SHA256>.authenticationCode(for: SecurityKeySession.hmacSalt(input), using: SymmetricKey(data: p.withUV)))
    }

    func addPasskey(rpId: String, name: String, hmacSecret: Bool = true) -> Data {
        let p = Passkey(id: Data((0..<32).map { _ in UInt8.random(in: 0...255) }), rpId: rpId, userID: Data([1, 2, 3]),
                        name: name, withUV: random32(), withoutUV: random32(), hmacSecret: hmacSecret, credProtect: 1)
        passkeys.insert(p, at: 0) // newest first, as keys list them
        return p.id
    }

    // MARK: HIDReportLink

    func send(_ report: [UInt8], until deadline: Date) throws {
        lock.lock()
        defer { lock.unlock() }
        guard report.count == 64 else { return }
        let channel = Array(report[0..<4])
        let command = report[4]
        if command & 0x80 != 0 {
            let length = Int(report[5]) << 8 | Int(report[6])
            let data = Array(report[7..<min(7 + length, 64)])
            if command == CTAPHID.cmdInit, channel == CTAPHID.broadcast {
                log.append("init")
                if config.busyInits > 0 {
                    config.busyInits -= 1
                    outbox += packets(CTAPHID.cmdError, [0x06], on: CTAPHID.broadcast)
                    return
                }
                outbox += packets(CTAPHID.cmdInit, data + cid + [2, 5, 6, 4, 0x05], on: CTAPHID.broadcast)
                return
            }
            guard channel == cid else { return }
            if command == CTAPHID.cmdCancel {
                log.append("cancel")
                if waitingForCancel {
                    waitingForCancel = false
                    if config.succeedAfterCancel, let held {
                        answer(0, held)
                    } else {
                        answer(CTAP2Failure.keepaliveCancel)
                    }
                }
                return
            }
            if data.count >= length {
                handle(command, data)
            } else {
                assembling = (command, length, data, 0)
                startedLongRequest?()
            }
        } else {
            guard var a = assembling, channel == cid, command == a.sequence else { return }
            a.data += report[5..<min(5 + a.length - a.data.count, 64)]
            a.sequence += 1
            if a.data.count >= a.length {
                assembling = nil
                handle(a.command, a.data)
                if let failing = config.failLastWriteOf, a.data.first == failing { throw CTAPHID.noAnswer }
            } else {
                assembling = a
            }
        }
    }

    func receive(until deadline: Date) throws -> [UInt8]? {
        lock.lock()
        if !outbox.isEmpty {
            defer { lock.unlock() }
            return outbox.removeFirst()
        }
        let flood = flooding
        lock.unlock()
        if flood { // another app's channel, without end
            Thread.sleep(forTimeInterval: 0.001)
            return [0x01, 0x02, 0x03, 0x04, 0xBB, 0, 1, 2] + [UInt8](repeating: 0, count: 56)
        }
        Thread.sleep(forTimeInterval: 0.002)
        return nil
    }

    func close() {
        lock.lock()
        closed = true
        lock.unlock()
    }

    // MARK: Packets

    private func packets(_ command: UInt8, _ data: [UInt8], on channel: [UInt8]) -> [[UInt8]] {
        func pad(_ p: [UInt8]) -> [UInt8] { p + [UInt8](repeating: 0, count: 64 - p.count) }
        var out = [pad(channel + [command, UInt8(data.count >> 8), UInt8(data.count & 0xFF)] + data.prefix(57))]
        var offset = 57
        var sequence: UInt8 = 0
        while offset < data.count {
            let end = min(offset + 59, data.count)
            out.append(pad(channel + [sequence] + data[offset..<end]))
            offset = end
            sequence += 1
        }
        return out
    }

    private func answer(_ status: UInt8, _ body: CBOR? = nil) {
        let all = packets(CTAPHID.cmdCBOR, [status] + (body.map { Array($0.encoded) } ?? []), on: cid)
        if config.floodMidAnswer, all.count > 1 {
            outbox.append(all[0])
            flooding = true // only once the first packet is read: see receive
            return
        }
        outbox += all
    }

    /// The key waits for a touch: KEEPALIVE "touch needed" a few times (it comes at once in the tests).
    private func touch() {
        for _ in 0..<config.keepalives { outbox += packets(CTAPHID.cmdKeepalive, [CTAPHID.upNeeded], on: cid) }
    }

    // MARK: CTAP2

    private func handle(_ command: UInt8, _ data: [UInt8]) {
        guard command == CTAPHID.cmdCBOR, let ctap = data.first else { return }
        let parameters = data.count > 1 ? try? CBOR.decode(Data(data.dropFirst())) : nil
        switch ctap {
        case CTAP2Client.getInfoCommand:
            log.append("getInfo")
            getInfo()
        case CTAP2Client.clientPINCommand:
            log.append("clientPIN \(parameters?[2]?.intValue ?? -1)")
            clientPIN(parameters)
        case CTAP2Client.makeCredentialCommand:
            log.append("makeCredential")
            makeCredential(parameters)
        case CTAP2Client.getAssertionCommand:
            log.append("getAssertion allow=\(parameters?[3]?.arrayValue?.count ?? 0)")
            getAssertion(parameters)
        case CTAP2Client.getNextAssertionCommand:
            log.append("getNextAssertion")
            getNextAssertion()
        case CTAP2Client.selectionCommand:
            log.append("selection")
            guard config.versions.contains("FIDO_2_1") else { return answer(0x01) }
            touch()
            if config.neverTouched {
                waitingForCancel = true
                return
            }
            if config.fingerprintTimeouts > 0 {
                config.fingerprintTimeouts -= 1
                return answer(CTAP2Failure.userActionTimeout)
            }
            answer(0)
        default:
            answer(0x01)
        }
    }

    private func getInfo() {
        var options: [CBOR: CBOR] = ["rk": true, "up": true, "plat": false]
        if let uv = config.builtInUV { options["uv"] = .bool(uv) }
        if let pin = config.clientPin { options["clientPin"] = .bool(pin) }
        if config.tokens { options["pinUvAuthToken"] = true }
        if config.noPINForPasskeys { options["noMcGaPermissionsWithClientPin"] = true }
        var extensions: [CBOR] = []
        if config.hmacSecret { extensions.append("hmac-secret") }
        if config.credProtect { extensions.append("credProtect") }
        var info: [CBOR: CBOR] = [1: .array(config.versions.map { .text($0) }), 2: .array(extensions),
                                  3: .bytes(Data(count: 16)), 4: .map(options)]
        if !config.protocols.isEmpty { info[6] = .array(config.protocols.map { .int($0) }) }
        if config.forcePINChange { info[0x0C] = true }
        if let n = config.uvAttempts { info[0x11] = .int(n) }
        info[0x10] = 5 // maxRPIDsForSetMinPINLength, which is no fingerprint count
        answer(0, .map(info))
    }

    /// The secret shared with the platform, from the COSE key it sent: the authenticator's side of PinUvAuth.agree.
    private func shared(_ version: Int, _ platformKey: CBOR?) -> PinUvSharedSecret? {
        guard let platformKey, let theirs = try? PinUvAuth.publicKey(fromCOSE: platformKey),
              let z = try? agreementKey.sharedSecretFromKeyAgreement(with: theirs).withUnsafeBytes({ Data($0) })
        else { return nil }
        return PinUvSharedSecret(version: version, secret: PinUvAuth.kdf(version: version, z: z))
    }

    private func clientPIN(_ p: CBOR?) {
        guard let version = p?[1]?.intValue, config.protocols.contains(version) || config.protocols.isEmpty,
              let sub = p?[2]?.intValue
        else { return answer(CTAP2Failure.invalidParameter) }
        switch sub {
        case 0x01:
            if config.busyPINTries > 0 {
                config.busyPINTries -= 1
                outbox += packets(CTAPHID.cmdError, [0x06], on: cid)
                return
            }
            answer(0, .map(config.unplugFirst ? [3: .int(pinRetries), 4: true] : [3: .int(pinRetries)]))
        case 0x02:
            answer(0, .map([1: PinUvAuth.cose(agreementKey.publicKey)]))
        case 0x07:
            answer(0, .map([5: .int(uvRetries)]))
        case 0x05, 0x09:
            guard config.clientPin == true else { return answer(CTAP2Failure.pinNotSet) }
            guard pinRetries > 0 else { return answer(CTAP2Failure.pinBlocked) }
            guard let s = shared(version, p?[3]), let enc = p?[6]?.bytesValue, let hash = try? s.decrypt(enc) else {
                return answer(CTAP2Failure.invalidParameter)
            }
            guard !(config.noPINForPasskeys && (sub == 0x05 || (p?[9]?.intValue ?? 0) & 0x03 != 0)) else {
                return answer(CTAP2Failure.unauthorizedPermission)
            }
            guard hash == Data(sha256(Data(config.pin.utf8)).prefix(16)) else {
                pinRetries -= 1
                return answer(pinRetries == 0 ? CTAP2Failure.pinBlocked : CTAP2Failure.pinInvalid)
            }
            pinRetries = 8
            issueToken(version, s, permissions: sub == 0x05 ? 0x03 : p?[9]?.intValue ?? 0, rpId: p?[0x0A]?.textValue, presence: false)
        case 0x06:
            guard config.builtInUV == true, config.tokens else { return answer(0x01) }
            guard uvRetries > 0 else { return answer(CTAP2Failure.uvBlocked) }
            guard let s = shared(version, p?[3]) else { return answer(CTAP2Failure.invalidParameter) }
            touch()
            if config.fingerprintTimeouts > 0 {
                config.fingerprintTimeouts -= 1
                return answer(CTAP2Failure.userActionTimeout)
            }
            if config.neverTouched {
                waitingForCancel = true
                return
            }
            if misses < config.fingerprintMisses {
                misses += 1
                uvRetries -= 1
                return answer(uvRetries == 0 ? CTAP2Failure.uvBlocked : CTAP2Failure.uvInvalid)
            }
            uvRetries = 3
            issueToken(version, s, permissions: p?[9]?.intValue ?? 0, rpId: p?[0x0A]?.textValue, presence: true)
        default:
            answer(0x3E)
        }
    }

    private func issueToken(_ version: Int, _ s: PinUvSharedSecret, permissions: Int, rpId: String?, presence: Bool) {
        let t = random32()
        token = t
        tokenVersion = version
        tokenPermissions = permissions
        tokenRpId = rpId
        tokenPresence = presence
        guard let enc = try? s.encrypt(t) else { return answer(0x7F) }
        answer(0, .map([2: .bytes(enc)]))
    }

    /// Whether the request proves verification: a pinUvAuthParam from the token, for this permission and site, or
    /// (a key with a fingerprint reader) the uv option. nil: a bad proof, already answered.
    private func verified(_ p: CBOR?, cdh: Data, permission: Int, rpId: String, paramKey: Int, protocolKey: Int, optionsKey: Int) -> Bool? {
        if let param = p?[paramKey]?.bytesValue {
            guard let token, p?[protocolKey]?.intValue == tokenVersion,
                  param == PinUvAuth.authenticate(key: token, cdh, version: tokenVersion)
            else {
                answer(CTAP2Failure.pinAuthInvalid)
                return nil
            }
            guard tokenPermissions & permission != 0, tokenRpId == nil || tokenRpId == rpId else {
                answer(CTAP2Failure.unauthorizedPermission)
                return nil
            }
            return true
        }
        if p?[optionsKey]?["uv"]?.boolValue == true {
            guard config.builtInUV == true else {
                answer(CTAP2Failure.unsupportedOption)
                return nil
            }
            touch()
            if config.uvOptionFails {
                answer(CTAP2Failure.puatRequired)
                return nil
            }
            return true
        }
        return false
    }

    private func makeCredential(_ p: CBOR?) {
        // CTAP 2.0's way to wait for a touch: a zero-length pinUvAuthParam, answered once touched.
        if p?[8]?.bytesValue?.isEmpty == true, config.clientPin != nil {
            log.append("touch-request")
            touch()
            if config.neverTouched {
                waitingForCancel = true
                return
            }
            if config.touchDenials > 0 {
                config.touchDenials -= 1
                return answer(CTAP2Failure.operationDenied)
            }
            guard config.clientPin == true else { return answer(CTAP2Failure.pinNotSet) }
            return answer(config.touchSaysAuthInvalid ? CTAP2Failure.pinAuthInvalid : CTAP2Failure.pinInvalid)
        }
        guard let cdh = p?[1]?.bytesValue, let rpId = p?[2]?["id"]?.textValue, let userID = p?[3]?["id"]?.bytesValue,
              p?[4]?.arrayValue?.contains(where: { $0["alg"]?.intValue == -7 }) == true
        else { return answer(CTAP2Failure.invalidParameter) }
        guard let uv = verified(p, cdh: cdh, permission: 0x01, rpId: rpId, paramKey: 8, protocolKey: 9, optionsKey: 7) else { return }
        guard uv || config.clientPin != true else { return answer(CTAP2Failure.puatRequired) }
        if !tokenPresence { touch() }
        tokenPresence = false
        if config.neverTouched, !config.succeedAfterCancel {
            waitingForCancel = true
            return
        }
        let wantsHmac = p?[6]?["hmac-secret"]?.boolValue == true && config.hmacSecret
        let protect = config.credProtect ? (p?[6]?["credProtect"]?.intValue ?? 1) : 1
        let key = Passkey(id: random32(), rpId: rpId, userID: userID, name: p?[3]?["name"]?.textValue ?? "",
                          withUV: random32(), withoutUV: random32(), hmacSecret: wantsHmac, credProtect: protect)
        passkeys.insert(key, at: 0)
        var ext: [CBOR: CBOR] = [:]
        if wantsHmac { ext["hmac-secret"] = true }
        if config.credProtect, p?[6]?["credProtect"] != nil { ext["credProtect"] = .int(protect) }
        var auth = sha256(Data(rpId.utf8))
        auth.append(flags(uv: uv, attested: true, extensions: !ext.isEmpty))
        auth.append(contentsOf: [0, 0, 0, 1])
        auth.append(Data(count: 16)) // AAGUID
        auth.append(contentsOf: [UInt8(key.id.count >> 8), UInt8(key.id.count & 0xFF)])
        auth.append(key.id)
        auth.append(PinUvAuth.cose(P256.KeyAgreement.PrivateKey().publicKey).encoded) // a public key's shape
        if !ext.isEmpty { auth.append(CBOR.map(ext).encoded) }
        let reply = CBOR.map([1: "none", 2: .bytes(auth), 3: .map([:])])
        if config.neverTouched {
            held = reply
            waitingForCancel = true
            return
        }
        answer(0, reply)
    }

    private func flags(uv: Bool, attested: Bool = false, extensions: Bool) -> UInt8 {
        var f: UInt8 = config.dropUPFlag ? 0 : 0x01
        if uv, !config.dropUVFlag { f |= 0x04 }
        if attested { f |= 0x40 }
        if extensions { f |= 0x80 }
        return f
    }

    private func getAssertion(_ p: CBOR?) {
        guard let rpId = p?[1]?.textValue, let cdh = p?[2]?.bytesValue else { return answer(CTAP2Failure.invalidParameter) }
        guard let uv = verified(p, cdh: cdh, permission: 0x02, rpId: rpId, paramKey: 6, protocolKey: 7, optionsKey: 5) else { return }
        let allow = p?[3]?.arrayValue?.compactMap { $0["id"]?.bytesValue } ?? []
        var found = passkeys.filter { $0.rpId == rpId }
        if allow.isEmpty {
            found = found.filter { uv || $0.credProtect < 2 }
        } else {
            found = found.filter { allow.contains($0.id) }
        }
        guard !found.isEmpty else { return answer(CTAP2Failure.noCredentials) }
        if !tokenPresence { touch() }
        tokenPresence = false
        var salts: Data?
        var s: PinUvSharedSecret?
        let neverTouched = config.neverTouched
        if let h = p?[4]?["hmac-secret"] {
            let version = h[4]?.intValue ?? 1
            guard let sh = shared(version, h[1]), let enc = h[2]?.bytesValue, let auth = h[3]?.bytesValue,
                  auth == sh.authenticate(enc), let plain = try? sh.decrypt(enc), plain.count == 32 || plain.count == 64
            else { return answer(CTAP2Failure.invalidParameter) }
            salts = plain
            s = sh
        }
        let first = found.removeFirst()
        next = found.map { ($0, uv, salts, s) }
        let reply = assertion(first, uv: uv, salts: salts, shared: s, count: allow.isEmpty && !found.isEmpty ? found.count + 1 : nil)
        if neverTouched {
            held = reply
            waitingForCancel = true
            return
        }
        answer(0, reply)
    }

    private func getNextAssertion() {
        guard !next.isEmpty else { return answer(0x30) }
        let (key, uv, salts, s) = next.removeFirst()
        answer(0, assertion(key, uv: uv, salts: config.noHmacSecretOnNext ? nil : salts, shared: s, count: nil))
    }

    private func assertion(_ key: Passkey, uv: Bool, salts: Data?, shared s: PinUvSharedSecret?, count: Int?) -> CBOR {
        var ext: [CBOR: CBOR] = [:]
        if key.hmacSecret, let salts, let s {
            let secret = SymmetricKey(data: uv ? key.withUV : key.withoutUV)
            var out = Data(HMAC<SHA256>.authenticationCode(for: salts.prefix(32), using: secret))
            if salts.count == 64 { out += Data(HMAC<SHA256>.authenticationCode(for: salts.suffix(32), using: secret)) }
            if let enc = try? s.encrypt(out) { ext["hmac-secret"] = .bytes(enc) }
        }
        var auth = sha256(Data(key.rpId.utf8))
        auth.append(flags(uv: uv, extensions: !ext.isEmpty))
        auth.append(contentsOf: [0, 0, 0, 2])
        if !ext.isEmpty { auth.append(CBOR.map(ext).encoded) }
        var a: [CBOR: CBOR] = [1: .map(["id": .bytes(key.id), "type": "public-key"]), 2: .bytes(auth), 3: .bytes(Data(count: 70))]
        var user: [CBOR: CBOR] = ["id": .bytes(key.userID)]
        if uv { user["name"] = .text(key.name) }
        a[4] = .map(user)
        if let count { a[5] = .int(count) }
        return .map(a)
    }

    private func random32() -> Data { Data((0..<32).map { _ in UInt8.random(in: 0...255) }) }
}
