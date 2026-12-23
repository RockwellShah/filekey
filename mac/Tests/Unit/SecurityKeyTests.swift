// Security keys over USB (Sources/SecurityKey): the CBOR, the PIN/UV auth protocols checked against LibreSSL's own
// SHA-256, HMAC, AES and ECDH (an implementation that shares nothing with CryptoKit's or CommonCrypto's use here),
// the WebAuthn PRF salt against a value worked out apart, and whole ceremonies against SoftSecurityKey: CTAPHID
// framing, fingerprint and PIN verification, saving a passkey and signing in, several passkeys, and the failures a
// person can meet.
import CryptoKit
import Foundation

@MainActor
func securityKeyTests() {
    cborTests()
    pinUvAuthOracleTests()
    ceremonyTests()
}

// MARK: CBOR

@MainActor
private func cborTests() {
    // RFC 8949 Appendix A.
    let vectors: [(CBOR, String)] = [
        (0, "00"), (23, "17"), (24, "1818"), (100, "1864"), (1000, "1903e8"), (1_000_000, "1a000f4240"),
        (.int(1_000_000_000_000), "1b000000e8d4a51000"), (-1, "20"), (-100, "3863"), (-1000, "3903e7"),
        ("", "60"), ("a", "6161"), ("IETF", "6449455446"), (.bytes(Data([1, 2, 3, 4])), "4401020304"),
        (.array([]), "80"), (.array([1, 2, 3]), "83010203"), (.map([:]), "a0"), (.map([1: 2, 3: 4]), "a201020304"),
        (true, "f5"), (false, "f4"), (.null, "f6"),
    ]
    expect("SK-01", "CBOR encodes the RFC 8949 examples byte for byte",
           vectors.allSatisfy { $0.0.encoded.hex == $0.1 })
    expect("SK-01", "...and reads each back to the same value",
           try vectors.allSatisfy { try CBOR.decode(Data(hex: $0.1)!) == $0.0 })
    // CTAP2's canonical order: shorter encoded keys first, then byte by byte.
    let m: CBOR = .map(["b": 1, "a": 2, 3: 0, "aa": 0, -1: 0])
    expect("SK-01", "a map's keys go in CTAP2's canonical order", m.encoded.hex == "a50300200061610261620162616100")
    expect("SK-01", "...the lower major type first, even when its key is longer (24 before -1)",
           CBOR.map([24: 0, -1: 0]).encoded.hex == "a21818002000")
    func refused(_ hex: String) -> Bool { (try? CBOR.decode(Data(hex: hex)!)) == nil }
    expect("SK-01", "indefinite lengths, tags, floats, a key twice, a cut-short item and bytes left over are refused",
           refused("5f4101ff") && refused("c000") && refused("f93c00") && refused("a201020103")
               && refused("4401") && refused("0000") && refused("9b00000000ffffffff"))
    expect("SK-01", "text with broken UTF-8 (a name a key cut short) is read, with a replacement",
           (try? CBOR.decode(Data(hex: "63616263")!)) == .text("abc") && (try? CBOR.decode(Data(hex: "6261c3")!))?.textValue == "a\u{FFFD}")
    var deep = Data()
    for _ in 0..<40 { deep.append(0x81) }
    deep.append(0x00)
    expect("SK-01", "nesting past the depth limit is refused", (try? CBOR.decode(deep)) == nil)
    let (prefix, used) = (try? CBOR.decodePrefix(Data(hex: "a1010200ff")!)) ?? (.null, 0)
    expect("SK-01", "an item at the start of more bytes is read with its length", prefix == .map([1: 2]) && used == 3)
}

// MARK: PIN/UV auth protocols vs LibreSSL

/// /usr/bin/openssl (LibreSSL) with `input` on stdin; its stdout, or nil if it failed.
private func openssl(_ arguments: [String], _ input: Data = Data()) -> Data? {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/openssl")
    p.arguments = arguments
    let stdin = Pipe(), stdout = Pipe()
    p.standardInput = stdin
    p.standardOutput = stdout
    p.standardError = FileHandle.nullDevice
    do { try p.run() } catch { return nil }
    stdin.fileHandleForWriting.write(input)
    try? stdin.fileHandleForWriting.close()
    let out = stdout.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    return p.terminationStatus == 0 ? out : nil
}

private func opensslHMAC(_ key: Data, _ message: Data) -> Data? {
    openssl(["dgst", "-sha256", "-mac", "HMAC", "-macopt", "hexkey:\(key.hex)", "-binary"], message)
}

@MainActor
private func pinUvAuthOracleTests() {
    let z = Data((0..<32).map { _ in UInt8.random(in: 0...255) })
    expect("SK-02", "protocol 1's shared secret is SHA-256 of the ECDH x-coordinate (LibreSSL agrees)",
           PinUvAuth.kdf(version: 1, z: z) == openssl(["dgst", "-sha256", "-binary"], z))
    // HKDF-SHA-256 by hand with LibreSSL's HMAC: extract with 32 zero bytes, expand one block per label.
    let prk = opensslHMAC(Data(count: 32), z) ?? Data()
    let hmacKey = opensslHMAC(prk, Data("CTAP2 HMAC key".utf8) + Data([1])) ?? Data()
    let aesKey = opensslHMAC(prk, Data("CTAP2 AES key".utf8) + Data([1])) ?? Data()
    expect("SK-02", "protocol 2's shared secret is HKDF's \"CTAP2 HMAC key\" then \"CTAP2 AES key\" (LibreSSL agrees)",
           !prk.isEmpty && PinUvAuth.kdf(version: 2, z: z) == hmacKey + aesKey)

    let key = Data((0..<32).map { _ in UInt8.random(in: 0...255) })
    let iv = Data((0..<16).map { _ in UInt8.random(in: 0...255) })
    let plain = Data((0..<64).map { _ in UInt8.random(in: 0...255) })
    let ours = try? PinUvAuth.aesCBC(encrypt: true, key: key, iv: iv, plain)
    let theirs = openssl(["enc", "-aes-256-cbc", "-K", key.hex, "-iv", iv.hex, "-nopad"], plain)
    expect("SK-02", "AES-256-CBC with no padding matches LibreSSL's, and decrypts back",
           ours != nil && ours == theirs && (try? PinUvAuth.aesCBC(encrypt: false, key: key, iv: iv, ours!)) == plain)
    let message = Data("clientDataHash".utf8)
    let mac = opensslHMAC(key, message)
    expect("SK-02", "authenticate is HMAC-SHA-256: cut to 16 bytes in protocol 1, whole in protocol 2 (LibreSSL agrees)",
           mac != nil && PinUvAuth.authenticate(key: key, message, version: 1) == mac!.prefix(16)
               && PinUvAuth.authenticate(key: key, message, version: 2) == mac!)

    // Each version's encrypt, decrypt and authenticate with a shared secret: version 1 with a zero IV (so LibreSSL
    // can redo it), version 2 with a random IV in front.
    let s1 = PinUvSharedSecret(version: 1, secret: key)
    let s2 = PinUvSharedSecret(version: 2, secret: hmacKey + aesKey)
    let e1 = try? s1.encrypt(plain)
    let e2 = try? s2.encrypt(plain)
    expect("SK-02", "protocol 1 encrypts with a zero IV, as LibreSSL does it",
           e1 != nil && e1 == openssl(["enc", "-aes-256-cbc", "-K", key.hex, "-iv", String(repeating: "0", count: 32), "-nopad"], plain))
    expect("SK-02", "protocol 2 puts a random IV in front and encrypts with the AES key, as LibreSSL does it",
           e2 != nil && e2!.count == 80
               && e2!.dropFirst(16) == openssl(["enc", "-aes-256-cbc", "-K", aesKey.hex, "-iv", Data(e2!.prefix(16)).hex, "-nopad"], plain)
               && (try? s2.decrypt(e2!)) == plain && s2.authenticate(message) == opensslHMAC(hmacKey, message))

    // ECDH: CryptoKit's shared secret is the x-coordinate LibreSSL derives from the same two keys.
    let a = P256.KeyAgreement.PrivateKey(), b = P256.KeyAgreement.PrivateKey()
    let dir = scratchFolder("ecdh")
    let aPem = dir.appendingPathComponent("a.pem"), bPem = dir.appendingPathComponent("b.pem")
    try? a.pemRepresentation.write(to: aPem, atomically: true, encoding: .utf8)
    try? b.publicKey.pemRepresentation.write(to: bPem, atomically: true, encoding: .utf8)
    let derived = openssl(["pkeyutl", "-derive", "-inkey", aPem.path, "-peerkey", bPem.path])
    let x = try? a.sharedSecretFromKeyAgreement(with: b.publicKey).withUnsafeBytes { Data($0) }
    expect("SK-02", "the ECDH secret is the x-coordinate LibreSSL derives", derived != nil && derived == x)
    let cose = PinUvAuth.cose(b.publicKey)
    expect("SK-02", "FileKey's key agreement key goes as COSE EC2 P-256 with alg -25, and reads back the same",
           cose[1] == 2 && cose[3] == -25 && cose[-1] == 1
               && (try? PinUvAuth.publicKey(fromCOSE: cose))?.rawRepresentation == b.publicKey.rawRepresentation)
    var offCurve = cose.mapValue ?? [:]
    offCurve[-3] = .bytes(Data(repeating: 7, count: 32))
    expect("SK-02", "a key agreement point that isn't on the curve is refused", (try? PinUvAuth.publicKey(fromCOSE: .map(offCurve))) == nil)

    // The PRF input becomes hmac-secret's salt as WebAuthn says (worked out apart, with Python's hashlib).
    expect("SK-03", "FileKey's PRF input maps to the hmac-secret salt Chrome and Safari send",
           SecurityKeySession.hmacSalt(FK.prfInputSalt).hex == "7241956391272851ecf3734a25f57eb405240cdbdae25f3ff9f6303a16be13b1")
}

// MARK: Ceremonies

@MainActor
private final class TestPrompter: SecurityKeyPrompter {
    /// Everything it heard, in order: "step <step>", "touched", "pin", "pick".
    var heard: [String] = []
    var steps: [SecurityKeyStep] = [] {
        didSet { if let last = steps.last, steps.count > oldValue.count { heard.append("step \(last)") } }
    }
    var asks: [SecurityKeyPINAsk] = []
    var pins: [String] = []
    var picks: [[String]] = []
    var pick: Int? = 0
    func securityKey(showing step: SecurityKeyStep) { steps.append(step) }
    func securityKeyPIN(_ ask: SecurityKeyPINAsk, minimum: Int) async -> String? {
        asks.append(ask)
        heard.append("pin")
        return pins.isEmpty ? nil : pins.removeFirst()
    }
    func securityKeyPick(_ names: [String]) async -> Int? {
        picks.append(names)
        return pick
    }
    var touches = 0
    func securityKeyTouched() {
        touches += 1
        heard.append("touched")
    }
}

/// A prompter whose person never answers the PIN box or the picker.
@MainActor
private final class SilentPrompter: SecurityKeyPrompter {
    var picks = 0
    func securityKey(showing step: SecurityKeyStep) {}
    func securityKeyPIN(_ ask: SecurityKeyPINAsk, minimum: Int) async -> String? {
        await withCheckedContinuation { (_: CheckedContinuation<Void, Never>) in } // never
        return nil
    }
    func securityKeyPick(_ names: [String]) async -> Int? {
        picks += 1
        await withCheckedContinuation { (_: CheckedContinuation<Void, Never>) in }
        return nil
    }
    func securityKeyTouched() {}
}

/// A prompter whose person cancels the session while typing the PIN, and then gives it anyway.
@MainActor
private final class CancellingPrompter: SecurityKeyPrompter {
    let base = TestPrompter()
    weak var session: SecurityKeySession?
    func securityKey(showing step: SecurityKeyStep) { base.securityKey(showing: step) }
    func securityKeyPIN(_ ask: SecurityKeyPINAsk, minimum: Int) async -> String? {
        session?.cancel()
        return "1234"
    }
    func securityKeyPick(_ names: [String]) async -> Int? { 0 }
    func securityKeyTouched() {}
}

/// A prompter whose person cancels the session as it first says to touch the key.
@MainActor
private final class TouchCancellingPrompter: SecurityKeyPrompter {
    let base = TestPrompter()
    weak var session: SecurityKeySession?
    func securityKey(showing step: SecurityKeyStep) {
        base.securityKey(showing: step)
        if step == .touch { session?.cancel() }
    }
    func securityKeyPIN(_ ask: SecurityKeyPINAsk, minimum: Int) async -> String? { "1234" }
    func securityKeyPick(_ names: [String]) async -> Int? { 0 }
    func securityKeyTouched() {}
}

@MainActor
private final class KeyOutcome<T> { var result: Result<T, Error>? }

/// Runs `body` on the main actor and spins the main run loop until it's done (the session's work hops to its own
/// queue and back).
@MainActor
private func run<T>(_ body: @escaping @MainActor () async throws -> T) -> Result<T, Error> {
    let box = KeyOutcome<T>()
    Task { @MainActor in
        do { box.result = .success(try await body()) } catch { box.result = .failure(error) }
    }
    let limit = Date().addingTimeInterval(30)
    while box.result == nil, Date() < limit { RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.005)) }
    return box.result ?? .failure(FileKeyError("test_timeout"))
}

/// A count kept across threads (the session finds keys on its own queue).
private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var n = 0
    func next() -> Int { lock.withLock { n += 1; return n } }
}

private func code<T>(_ r: Result<T, Error>) -> String? {
    guard case .failure(let e) = r else { return nil }
    return (e as? FileKeyError)?.code ?? "\(e)"
}

@MainActor
private func session(_ key: SoftSecurityKey, _ prompter: TestPrompter) -> SecurityKeySession {
    let s = SecurityKeySession(prompter: prompter)
    s.connect = { return [key] }
    return s
}

@MainActor
private func ceremonyTests() {
    let rp = "filekey.app"
    let salt = FK.prfInputSalt

    // A fingerprint key like a YubiKey Bio: protocol 2, tokens, one fingerprint to save and one to sign in.
    do {
        let key = SoftSecurityKey()
        let p = TestPrompter()
        let s = session(key, p)
        let made = run { try await s.create(rpId: rp, name: "FileKey · Dec 13, 2026") }
        let id = (try? made.get())?.credentialID ?? Data()
        expect("SK-04", "a fingerprint key saves a passkey that can make FileKey's key, kept on the key, with credProtect",
               (try? made.get())?.prf == true && key.passkeys.first?.credProtect == 2 && key.passkeys.first?.name == "FileKey · Dec 13, 2026")
        expect("SK-04", "...verified by fingerprint (a token for this site), with no PIN asked",
               key.log.contains("clientPIN 6") && p.asks.isEmpty && p.steps.contains(.fingerprint(misses: 0, left: nil)))
        let answer = run { try await s.signInOne(rpId: rp, salt1: salt, allow: [id]) }
        let got = (try? answer.get())?.first.withUnsafeBytes { Data($0) }
        expect("SK-05", "signing in gives the passkey's hmac-secret of WebAuthn's salt, with verification: FileKey's key",
               got != nil && got == key.expectedPRF(id, input: salt))
        expect("SK-05", "...over protocol 2, the fingerprint step staying up while the key waits for the finger",
               key.log.contains("getAssertion allow=1") && !p.steps.contains(.touch))
        let two = run { try await s.signInOne(rpId: rp, salt1: salt, salt2: Data(repeating: 9, count: 32), allow: [id]) }
        let second = (try? two.get())?.second?.withUnsafeBytes { Data($0) }
        expect("SK-05", "a second PRF input gets its own result",
               second != nil && second == key.expectedPRF(id, input: Data(repeating: 9, count: 32)))
    }

    // An older key: CTAP 2.0, PIN only, protocol 1, no tokens (getPinToken). A wrong PIN first.
    do {
        var c = SoftSecurityKey.Config()
        c.versions = ["U2F_V2", "FIDO_2_0"]
        c.protocols = [1]
        c.builtInUV = nil
        c.tokens = false
        c.credProtect = false
        let key = SoftSecurityKey(c)
        let p = TestPrompter()
        p.pins = ["0000", "1234", "1234"]
        let s = session(key, p)
        let made = run { try await s.create(rpId: rp, name: "Old key") }
        let id = (try? made.get())?.credentialID ?? Data()
        expect("SK-06", "a PIN key asks for the PIN in FileKey's window, says a wrong one with the tries left, and saves",
               (try? made.get())?.prf == true && p.asks == [.enter(left: 8), .wrong(left: 7)] && key.log.contains("clientPIN 5"))
        let answer = run { try await s.signInOne(rpId: rp, salt1: salt, allow: [id]) }
        let got = (try? answer.get())?.first.withUnsafeBytes { Data($0) }
        expect("SK-06", "...and signs in over protocol 1 with FileKey's key", got != nil && got == key.expectedPRF(id, input: salt))
        expect("SK-06", "...after the PIN, the key's KEEPALIVEs show as \"touch your key\"", p.steps.contains(.touch))
        p.pins = ["12"]
        let short = run { try await s.signInOne(rpId: rp, salt1: salt, allow: [id]) }
        expect("SK-06", "a PIN shorter than the key's least is asked again, not sent; Cancel then ends it",
               code(short) == "cancelled" && p.asks.suffix(2) == [.enter(left: 8), .tooShort(minimum: 4, left: 8)])
        c.pinTries = 1
        let last = SoftSecurityKey(c)
        _ = last.addPasskey(rpId: rp, name: "x")
        let q = TestPrompter()
        q.pins = ["12", "1234"]
        let kept = run { try await session(last, q).signInOne(rpId: rp, salt1: salt) }
        expect("SK-06", "...and on the key's last try, that's still said after a PIN too short to send",
               (try? kept.get()) != nil && q.asks == [.enter(left: 1), .tooShort(minimum: 4, left: 1)])
        c.busyPINTries = 1
        let shared = SoftSecurityKey(c)
        _ = shared.addPasskey(rpId: rp, name: "x")
        let t = TestPrompter()
        t.pins = ["1234"]
        let after = run { try await session(shared, t).signInOne(rpId: rp, salt1: salt) }
        expect("SK-06", "...even when another app holds the key a moment as FileKey asks how many are left",
               (try? after.get()) != nil && t.asks == [.enter(left: 1)])
    }

    // A CTAP 2.1 PIN key (tokens by PIN with permissions).
    do {
        var c = SoftSecurityKey.Config()
        c.builtInUV = nil
        let key = SoftSecurityKey(c)
        let id = key.addPasskey(rpId: rp, name: "Work")
        let p = TestPrompter()
        p.pins = ["1234"]
        let s = session(key, p)
        let answer = run { try await s.signInOne(rpId: rp, salt1: salt, allow: [id]) }
        expect("SK-06", "a CTAP 2.1 PIN key gets a token for this site by PIN, then FileKey's key",
               (try? answer.get())?.first.withUnsafeBytes { Data($0) } == key.expectedPRF(id, input: salt) && key.log.contains("clientPIN 9"))
    }

    // A fingerprint that doesn't match, then one that does.
    do {
        var c = SoftSecurityKey.Config()
        c.fingerprintMisses = 1
        let key = SoftSecurityKey(c)
        let id = key.addPasskey(rpId: rp, name: "Bio")
        let p = TestPrompter()
        let s = session(key, p)
        let answer = run { try await s.signInOne(rpId: rp, salt1: salt, allow: [id]) }
        expect("SK-07", "a fingerprint the key doesn't know says so with the tries left, and the next one works",
               (try? answer.get()) != nil && p.steps.contains(.fingerprint(misses: 1, left: 2)) && p.asks.isEmpty)
    }

    // Fingerprints used up: the PIN instead.
    do {
        var c = SoftSecurityKey.Config()
        c.fingerprintMisses = 3
        let key = SoftSecurityKey(c)
        let id = key.addPasskey(rpId: rp, name: "Bio")
        let p = TestPrompter()
        p.pins = ["1234"]
        let s = session(key, p)
        let answer = run { try await s.signInOne(rpId: rp, salt1: salt, allow: [id]) }
        expect("SK-07", "after the key stops taking fingerprints, its PIN works instead, with the same key",
               (try? answer.get())?.first.withUnsafeBytes { Data($0) } == key.expectedPRF(id, input: salt) && p.asks.count == 1)
    }

    // Several FileKey passkeys on the key: every one answers in one touch, and the person picks.
    do {
        let key = SoftSecurityKey()
        let a = key.addPasskey(rpId: rp, name: "Older")
        _ = key.addPasskey(rpId: "example.com", name: "Not FileKey's")
        let b = key.addPasskey(rpId: rp, name: "Newer")
        let p = TestPrompter()
        p.pick = 1
        let s = session(key, p)
        let all = run { try await s.signIn(rpId: rp, salt1: salt) }
        let answers = (try? all.get()) ?? []
        expect("SK-08", "a sign-in with no list gets every FileKey passkey on the key, newest first, each with its key",
               answers.map(\.credentialID) == [b, a] && answers.map(\.name) == ["Newer", "Older"]
                   && answers.allSatisfy { $0.first.withUnsafeBytes { Data($0) } == key.expectedPRF($0.credentialID, input: salt) }
                   && key.log.contains("getNextAssertion"))
        let one = run { try await s.signInOne(rpId: rp, salt1: salt) }
        expect("SK-08", "...and with more than one, the person picks by name", (try? one.get())?.credentialID == a && p.picks.last == ["Newer", "Older"])
        p.pick = nil
        expect("SK-08", "...or cancels", code(run { try await s.signInOne(rpId: rp, salt1: salt) }) == "cancelled")
        key.config.noHmacSecretOnNext = true
        let partial = run { try await s.signIn(rpId: rp, salt1: salt) }
        expect("SK-08", "a passkey that answers without FileKey's key is left out", (try? partial.get())?.map(\.credentialID) == [b])
    }

    // Keys and passkeys FileKey can't use.
    do {
        var c = SoftSecurityKey.Config()
        c.builtInUV = nil
        c.clientPin = false
        let p = TestPrompter()
        expect("SK-09", "a key with no PIN set and no fingerprint: set a PIN first",
               code(run { try await session(SoftSecurityKey(c), p).create(rpId: rp, name: "x") }) == "security_key_no_pin")
        c.clientPin = nil
        expect("SK-09", "a key that can't verify anyone is refused",
               code(run { try await session(SoftSecurityKey(c), p).create(rpId: rp, name: "x") }) == "security_key_no_uv")
        var d = SoftSecurityKey.Config()
        d.hmacSecret = false
        expect("SK-09", "a key without hmac-secret is refused before any touch",
               code(run { try await session(SoftSecurityKey(d), p).create(rpId: rp, name: "x") }) == "security_key_no_prf")
        let empty = SoftSecurityKey()
        _ = empty.addPasskey(rpId: "example.com", name: "Not FileKey's")
        expect("SK-09", "no FileKey passkey on the key says so",
               code(run { try await session(empty, p).signIn(rpId: rp, salt1: salt) }) == "security_key_no_passkey")
        let noPRF = SoftSecurityKey()
        let id = noPRF.addPasskey(rpId: rp, name: "No hmac", hmacSecret: false)
        expect("SK-09", "a passkey made without hmac-secret can't make FileKey's key",
               code(run { try await session(noPRF, p).signIn(rpId: rp, salt1: salt, allow: [id]) }) == "no_prf")
        var e = SoftSecurityKey.Config()
        e.dropUVFlag = true
        let broken = SoftSecurityKey(e)
        let bid = broken.addPasskey(rpId: rp, name: "Broken")
        expect("SK-09", "an answer without the verified flag is never used (it would be a different key)",
               code(run { try await session(broken, p).signIn(rpId: rp, salt1: salt, allow: [bid]) }) == "security_key_not_verified")
    }

    // A wrong PIN too many times: the key's own lock.
    do {
        var c = SoftSecurityKey.Config()
        c.builtInUV = nil
        let key = SoftSecurityKey(c)
        let id = key.addPasskey(rpId: rp, name: "x")
        let p = TestPrompter()
        p.pins = Array(repeating: "9999", count: 8)
        let r = run { try await session(key, p).signIn(rpId: rp, salt1: salt, allow: [id]) }
        expect("SK-09", "the PIN's last try locks it, and FileKey says so", code(r) == "security_key_pin_blocked" && p.asks.last == .wrong(left: 1))
        c.pinTries = 0
        let locked = SoftSecurityKey(c)
        _ = locked.addPasskey(rpId: rp, name: "x")
        let q = TestPrompter()
        q.pins = ["1234"]
        expect("SK-09", "...and one whose PIN was locked before isn't asked for a PIN",
               code(run { try await session(locked, q).signIn(rpId: rp, salt1: salt) }) == "security_key_pin_blocked" && q.asks.isEmpty)
        c.pinTries = 5
        c.unplugFirst = true
        let resting = SoftSecurityKey(c)
        _ = resting.addPasskey(rpId: rp, name: "x")
        expect("SK-09", "...nor is one that takes no PIN, right or wrong, until it's unplugged: FileKey says to unplug it",
               code(run { try await session(resting, q).signIn(rpId: rp, salt1: salt) }) == "security_key_pin_auth_blocked" && q.asks.isEmpty)
    }

    // Cancel while the key waits for a touch: CANCEL goes to the key, and the session ends "cancelled".
    do {
        var c = SoftSecurityKey.Config()
        c.builtInUV = nil
        c.neverTouched = true
        let key = SoftSecurityKey(c)
        let id = key.addPasskey(rpId: rp, name: "x")
        let p = TestPrompter()
        p.pins = ["1234"]
        let s = session(key, p)
        Task { @MainActor in
            while !key.log.contains(where: { $0.hasPrefix("getAssertion") }) { try? await Task.sleep(nanoseconds: 5_000_000) }
            s.cancel()
        }
        let r = run { try await s.signIn(rpId: rp, salt1: salt, allow: [id]) }
        expect("SK-10", "Cancel while the key waits for a touch tells the key, and ends as cancelled", code(r) == "cancelled" && key.log.contains("cancel"))
        let until = Date().addingTimeInterval(2) // let go on the session's queue, just after
        while !key.closed, Date() < until { RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.005)) }
        expect("SK-10", "...and the key is let go", key.closed)
    }

    // A key whose PIN must be changed first, and one that takes only fingerprints for passkeys.
    do {
        var c = SoftSecurityKey.Config()
        c.builtInUV = nil
        c.forcePINChange = true
        let key = SoftSecurityKey(c)
        let id = key.addPasskey(rpId: rp, name: "x")
        let p = TestPrompter()
        p.pins = ["1234"]
        let r = run { try await session(key, p).signIn(rpId: rp, salt1: salt, allow: [id]) }
        expect("SK-09", "a key whose PIN must be changed first says so, and no PIN is asked or sent",
               code(r) == "security_key_change_pin" && p.asks.isEmpty && !key.log.contains("clientPIN 9"))
        var d = SoftSecurityKey.Config()
        d.noPINForPasskeys = true
        d.fingerprintMisses = 3
        let bio = SoftSecurityKey(d)
        let bid = bio.addPasskey(rpId: rp, name: "x")
        let q = TestPrompter()
        q.pins = ["1234"]
        let b = run { try await session(bio, q).signIn(rpId: rp, salt1: salt, allow: [bid]) }
        expect("SK-07", "a key that takes no PIN for passkeys doesn't ask for one when its fingerprints run out",
               code(b) == "security_key_needs_fingerprint" && q.asks.isEmpty)
        var e = SoftSecurityKey.Config()
        e.fingerprintMisses = 2
        e.uvAttempts = 2
        let two = SoftSecurityKey(e)
        let tid = two.addPasskey(rpId: rp, name: "x")
        let t = TestPrompter()
        t.pins = ["1234"]
        let r2 = run { try await session(two, t).signInOne(rpId: rp, salt1: salt, allow: [tid]) }
        expect("SK-07", "after as many fingerprint tries as the key suggests, the PIN is asked",
               (try? r2.get()) != nil && t.asks.count == 1 && two.log.filter { $0 == "clientPIN 6" }.count == 2)
    }

    // A key that asks to be asked for a fingerprint just once (it retries a finger itself), and getInfo's 0x10 isn't
    // that count (it's maxRPIDsForSetMinPINLength).
    do {
        var c = SoftSecurityKey.Config()
        c.uvAttempts = 1
        c.fingerprintMisses = 1
        let key = SoftSecurityKey(c)
        let id = key.addPasskey(rpId: rp, name: "x")
        let p = TestPrompter()
        p.pins = ["1234"]
        let r = run { try await session(key, p).signInOne(rpId: rp, salt1: salt, allow: [id]) }
        expect("SK-07", "a key that suggests one fingerprint ask gets one, then the PIN",
               (try? r.get()) != nil && key.log.filter { $0 == "clientPIN 6" }.count == 1 && p.asks.count == 1)
        var d = SoftSecurityKey.Config()
        d.uvAttempts = 1
        d.fingerprintTimeouts = 1
        let slow = SoftSecurityKey(d)
        let sid = slow.addPasskey(rpId: rp, name: "x")
        let q = TestPrompter()
        q.pins = ["1234"]
        let t = run { try await session(slow, q).signInOne(rpId: rp, salt1: salt, allow: [sid]) }
        expect("SK-07", "...and when that one ask times out, it ends as not touched in time, with no second ask or PIN",
               code(t) == "security_key_timeout" && slow.log.filter { $0 == "clientPIN 6" }.count == 1 && q.asks.isEmpty)
        let info = run { try await session(SoftSecurityKey(), TestPrompter()).info() }
        expect("SK-07", "getInfo's 0x10 isn't read as the fingerprint count", (try? info.get())?.preferredUVAttempts == nil)
    }

    // The ceremony's own time limit ends what's pending: a touch, the PIN box, the picker.
    do {
        var c = SoftSecurityKey.Config()
        c.neverTouched = true
        let key = SoftSecurityKey(c)
        let id = key.addPasskey(rpId: rp, name: "x")
        let s = session(key, TestPrompter())
        s.deadline = Date().addingTimeInterval(0.3)
        let started = Date()
        let r = run { try await s.signIn(rpId: rp, salt1: salt, allow: [id]) }
        expect("SK-10", "the time limit cancels a touch the key waits for", code(r) == "cancelled" && Date().timeIntervalSince(started) < 3 && key.log.contains("cancel"))
        var d = SoftSecurityKey.Config()
        d.builtInUV = nil
        let pinKey = SoftSecurityKey(d)
        let pid = pinKey.addPasskey(rpId: rp, name: "x")
        let silent = SilentPrompter()
        let ps = SecurityKeySession(prompter: silent)
        ps.connect = { return [pinKey] }
        ps.deadline = Date().addingTimeInterval(0.3)
        let p = run { try await ps.signIn(rpId: rp, salt1: salt, allow: [pid]) }
        expect("SK-10", "...the PIN box, with nothing sent to the key", code(p) == "cancelled" && !pinKey.log.contains("clientPIN 9"))
        let many = SoftSecurityKey()
        _ = many.addPasskey(rpId: rp, name: "One")
        _ = many.addPasskey(rpId: rp, name: "Two")
        let ms = SecurityKeySession(prompter: silent)
        ms.connect = { return [many] }
        ms.deadline = Date().addingTimeInterval(0.5)
        let m = run { try await ms.signInOne(rpId: rp, salt1: salt) }
        expect("SK-10", "...and the picker, with no key returned", code(m) == "cancelled" && silent.picks == 1)
    }

    // A CTAP 2.0 fingerprint key that checks in the request itself: its PIN when the fingerprints fail.
    do {
        var c = SoftSecurityKey.Config()
        c.versions = ["FIDO_2_0"]
        c.protocols = [1]
        c.tokens = false
        c.credProtect = false
        let key = SoftSecurityKey(c)
        let p = TestPrompter()
        let s = session(key, p)
        let made = run { try await s.create(rpId: rp, name: "Old bio") }
        let id = (try? made.get())?.credentialID ?? Data()
        let answer = run { try await s.signInOne(rpId: rp, salt1: salt, allow: [id]) }
        expect("SK-07", "a CTAP 2.0 fingerprint key verifies in the request itself, with no PIN asked",
               (try? answer.get())?.first.withUnsafeBytes { Data($0) } == key.expectedPRF(id, input: salt) && p.asks.isEmpty)
        key.config.uvOptionFails = true
        p.pins = ["1234", "1234"]
        let again = run { try await s.signInOne(rpId: rp, salt1: salt, allow: [id]) }
        expect("SK-07", "...and when its fingerprints fail, its PIN, and the sign-in again without the uv option",
               (try? again.get())?.first.withUnsafeBytes { Data($0) } == key.expectedPRF(id, input: salt) && p.asks.count == 1 && key.log.contains("clientPIN 5"))
        let second = run { try await s.create(rpId: rp, name: "Old bio 2") }
        expect("SK-07", "...the same for a save", (try? second.get())?.prf == true && p.asks.count == 2)
    }

    // A PIN of combining characters: four code points the key counts, two characters on screen.
    do {
        var c = SoftSecurityKey.Config()
        c.builtInUV = nil
        c.pin = "a\u{0338}b\u{0338}"
        let key = SoftSecurityKey(c)
        let id = key.addPasskey(rpId: rp, name: "x")
        let p = TestPrompter()
        p.pins = ["a\u{0338}b\u{0338}"]
        let r = run { try await session(key, p).signIn(rpId: rp, salt1: salt, allow: [id]) }
        expect("SK-06", "a PIN's length is counted in code points, as the key counts it", (try? r.get()) != nil && p.asks.count == 1)
    }

    // A broken key: verified but not present.
    do {
        var c = SoftSecurityKey.Config()
        c.dropUPFlag = true
        let key = SoftSecurityKey(c)
        let id = key.addPasskey(rpId: rp, name: "x")
        let p = TestPrompter()
        expect("SK-09", "an answer without the user-present flag is never used",
               code(run { try await session(key, p).signIn(rpId: rp, salt1: salt, allow: [id]) }) == "security_key_not_verified")
        expect("SK-09", "...nor a save", code(run { try await session(key, p).create(rpId: rp, name: "x") }) == "security_key_not_verified")
    }

    // Cancel races: nothing after a cancel goes to the key, and nothing the key answers after one is used.
    do {
        var c = SoftSecurityKey.Config()
        c.builtInUV = nil
        let key = SoftSecurityKey(c)
        let id = key.addPasskey(rpId: rp, name: "x")
        let p = CancellingPrompter()
        let s = session(key, p.base)
        p.session = s
        s.prompter = p
        let r = run { try await s.signIn(rpId: rp, salt1: salt, allow: [id]) }
        expect("SK-10", "a cancel while the PIN is typed sends nothing more to the key, even with a PIN given",
               code(r) == "cancelled" && !key.log.contains("clientPIN 9") && !key.log.contains(where: { $0.hasPrefix("getAssertion") }))
        var d = SoftSecurityKey.Config()
        d.builtInUV = nil // a PIN, so it's the sign-in that waits for the touch
        d.neverTouched = true
        d.succeedAfterCancel = true
        let late = SoftSecurityKey(d)
        let lid = late.addPasskey(rpId: rp, name: "x")
        let q = TestPrompter()
        q.pins = ["1234"]
        let ls = session(late, q)
        Task { @MainActor in
            while !late.log.contains(where: { $0.hasPrefix("getAssertion") }) { try? await Task.sleep(nanoseconds: 5_000_000) }
            ls.cancel()
        }
        expect("SK-10", "a key that answers after all once cancelled: the answer isn't used",
               code(run { try await ls.signIn(rpId: rp, salt1: salt, allow: [lid]) }) == "cancelled" && late.log.contains("cancel"))
        let saving = SoftSecurityKey(d)
        let t = TestPrompter()
        t.pins = ["1234"]
        let ss = session(saving, t)
        Task { @MainActor in
            while !saving.log.contains("makeCredential") { try? await Task.sleep(nanoseconds: 5_000_000) }
            ss.cancel()
        }
        let made = run { try await ss.create(rpId: rp, name: "x") }
        expect("SK-10", "...but a passkey it saved as the cancel came is given back, as it's on the key now",
               saving.log.contains("cancel") && saving.passkeys.count == 1 && (try? made.get())?.credentialID == saving.passkeys.first?.id)
    }

    // The key's notices on their way as the ceremony is cancelled, and its window closed.
    do {
        var c = SoftSecurityKey.Config()
        c.builtInUV = nil
        c.neverTouched = true
        c.keepalives = 20
        let key = SoftSecurityKey(c)
        let id = key.addPasskey(rpId: rp, name: "x")
        let p = TouchCancellingPrompter()
        let s = session(key, p.base)
        p.session = s
        s.prompter = p
        let r = run { try await s.signIn(rpId: rp, salt1: salt, allow: [id]) }
        for _ in 0..<20 { RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.005)) }
        expect("SK-10", "nothing shows once it's cancelled: the key's notices still on their way don't bring its window back",
               code(r) == "cancelled" && p.base.steps.filter { $0 == .touch }.count == 1 && p.base.steps.last == .touch)
    }

    // A cancel while a long request is still going out: the rest of it never goes, so the key never acts on it.
    do {
        let key = SoftSecurityKey()
        let s = session(key, TestPrompter())
        key.startedLongRequest = { [weak s] in s?.cancel() }
        let r = run { try await s.create(rpId: rp, name: "A passkey name long enough to take several packets") }
        expect("SK-10", "a cancel during the first packet of a long request stops it there, and nothing is saved",
               code(r) == "cancelled" && !key.log.contains("makeCredential") && key.passkeys.isEmpty)
    }

    // A write reported as failed after the whole request reached the key: it gets a CANCEL, and its answer isn't used.
    do {
        var c = SoftSecurityKey.Config()
        c.failLastWriteOf = CTAP2Client.makeCredentialCommand
        c.neverTouched = true
        c.builtInUV = nil // a PIN, so it's the save that waits for the touch
        let key = SoftSecurityKey(c)
        let p = TestPrompter()
        p.pins = ["1234"]
        let r = run { try await session(key, p).create(rpId: rp, name: "A passkey name long enough to take several packets") }
        expect("SK-10", "a request whose last write fails after reaching the key is cancelled on the key, and fails",
               code(r) == "security_key_no_answer" && key.log.contains("makeCredential") && key.log.contains("cancel") && key.passkeys.isEmpty)
    }
    expect("SK-10", "IOKit's write timeout goes in milliseconds: 2 s is 2000, CANCEL's half second 500",
           IOKitHIDLink.ioKitTimeout(2) == 2000 && IOKitHIDLink.ioKitTimeout(0.5) == 500)

    // Other apps' packets: a flood mid-answer can't keep FileKey waiting, and a busy key is tried again.
    do {
        var c = SoftSecurityKey.Config()
        c.floodMidAnswer = true
        let key = SoftSecurityKey(c)
        let p = TestPrompter()
        let started = Date()
        let r = run { try await session(key, p).info() }
        expect("SK-11", "an answer cut short by a flood of other apps' packets ends within seconds, not never",
               code(r) == "security_key_no_answer" && Date().timeIntervalSince(started) < 5)
        var d = SoftSecurityKey.Config()
        d.busyInits = 1
        let busy = SoftSecurityKey(d)
        let b = run { try await session(busy, p).info() }
        expect("SK-11", "a key busy with another app when FileKey says hello is asked again",
               (try? b.get()) != nil && busy.log.filter { $0 == "init" }.count == 2)
    }

    // Watching: Apple's window is up too. Nothing shows until the key is used; then the prompter hears it first.
    do {
        let key = SoftSecurityKey()
        let id = key.addPasskey(rpId: rp, name: "Bio")
        let p = TestPrompter()
        let s = session(key, p)
        s.watching = true
        let r = run { try await s.signInOne(rpId: rp, salt1: salt) }
        expect("SK-12", "watching a fingerprint key: one fingerprint is the choice and the sign-in, and nothing shows before it",
               (try? r.get())?.first.withUnsafeBytes { Data($0) } == key.expectedPRF(id, input: salt)
                   && p.touches == 1 && p.heard.first == "touched" && !key.log.contains("selection"))

        var c = SoftSecurityKey.Config()
        c.builtInUV = nil
        let pinKey = SoftSecurityKey(c)
        let pid = pinKey.addPasskey(rpId: rp, name: "PIN")
        let q = TestPrompter()
        q.pins = ["1234"]
        let ps = session(pinKey, q)
        ps.watching = true
        let pr = run { try await ps.signInOne(rpId: rp, salt1: salt) }
        expect("SK-12", "watching a PIN key: a touch picks it (authenticatorSelection), then the PIN, then the sign-in",
               (try? pr.get())?.first.withUnsafeBytes { Data($0) } == pinKey.expectedPRF(pid, input: salt)
                   && q.heard.prefix(2) == ["touched", "step working"] && q.heard.contains("pin") && pinKey.log.contains("selection"))

        var d = SoftSecurityKey.Config()
        d.versions = ["FIDO_2_0"]
        d.builtInUV = nil
        d.tokens = false
        d.protocols = [1]
        let oldKey = SoftSecurityKey(d)
        let oid = oldKey.addPasskey(rpId: rp, name: "Old")
        let o = TestPrompter()
        o.pins = ["1234"]
        let os = session(oldKey, o)
        os.watching = true
        let or = run { try await os.signInOne(rpId: rp, salt1: salt) }
        expect("SK-12", "watching a CTAP 2.0 PIN key: its zero-length touch request picks it, then the PIN",
               (try? or.get())?.first.withUnsafeBytes { Data($0) } == oldKey.expectedPRF(oid, input: salt)
                   && o.heard.first == "touched" && oldKey.log.contains("touch-request") && oldKey.passkeys.count == 1)
        /// A sign-in on such a key while watching, with these settings: what it gave, the key and what the prompter heard.
        func watched(_ config: SoftSecurityKey.Config) -> (result: Result<SecurityKeyAnswer, Error>, key: SoftSecurityKey, prompter: TestPrompter) {
            let key = SoftSecurityKey(config)
            _ = key.addPasskey(rpId: rp, name: "Old")
            let prompter = TestPrompter()
            prompter.pins = ["1234"]
            let s = session(key, prompter)
            s.watching = true
            return (run { try await s.signInOne(rpId: rp, salt1: salt) }, key, prompter)
        }
        d.touchSaysAuthInvalid = true
        let solo = watched(d)
        expect("SK-12", "...also one that then says PIN auth invalid, as many do (older YubiKey 5s, SoloKeys, Nitrokeys)",
               (try? solo.result.get()) != nil && solo.prompter.heard.first == "touched" && solo.key.passkeys.count == 1)
        d.touchDenials = 2
        let no = watched(d)
        expect("SK-12", "...while a no on the key's own screen ends the watch, with nothing shown",
               code(no.result) == "security_key_denied" && no.prompter.heard.isEmpty && no.key.log.filter { $0 == "touch-request" }.count == 1)
        let limit = CTAP2Client.gaveUpAfter
        CTAP2Client.gaveUpAfter = 0
        let titan = watched(d)
        CTAP2Client.gaveUpAfter = limit
        expect("SK-12", "...and one that says that when nobody has touched it in its time (Google's Titan v2) is asked again until someone does",
               (try? titan.result.get()) != nil && titan.prompter.heard.first == "touched"
                   && titan.key.log.filter { $0 == "touch-request" }.count == 3)

        let made = TestPrompter()
        let ms = session(SoftSecurityKey(), made)
        ms.watching = true
        let m = run { try await ms.create(rpId: rp, name: "New on the key") }
        expect("SK-12 BK-04 PK-24", "watching while Apple's save window is up: a fingerprint saves the passkey on the key instead",
               (try? m.get())?.prf == true && made.heard.first == "touched")
    }

    // A key whose fingerprint reader was blocked before says so at once: that's no touch, so it doesn't take over from
    // Apple's window. Its PIN's own touch (authenticatorSelection) picks it.
    do {
        var c = SoftSecurityKey.Config()
        c.fingerprintsBlocked = true
        c.neverTouched = true
        let key = SoftSecurityKey(c)
        _ = key.addPasskey(rpId: rp, name: "x")
        let p = TestPrompter()
        p.pins = ["1234"]
        let s = session(key, p)
        s.watching = true
        Task { @MainActor in
            while !key.log.contains("selection") { try? await Task.sleep(nanoseconds: 5_000_000) }
            s.cancel() // nobody touched it; Apple's window answered
        }
        let r = run { try await s.signIn(rpId: rp, salt1: salt) }
        expect("SK-12", "watching a key whose fingerprint reader is blocked: no take-over until a touch picks it, and none came",
               code(r) == "cancelled" && p.touches == 0 && p.heard.isEmpty && p.asks.isEmpty)
        key.config.neverTouched = false
        let t = TestPrompter()
        t.pins = ["1234"]
        let ts = session(key, t)
        ts.watching = true
        let r2 = run { try await ts.signInOne(rpId: rp, salt1: salt) }
        expect("SK-12", "...and with a touch, it's picked, then its PIN",
               (try? r2.get()) != nil && t.heard.first == "touched" && t.asks.count == 1)
    }

    // Watching ends quietly when there's nothing to watch or nobody touches.
    do {
        let p = TestPrompter()
        let none = SecurityKeySession(prompter: p)
        none.connect = { return [] }
        none.watching = true
        let started = Date()
        expect("SK-12", "watching with no key plugged in ends at once, with nothing shown",
               code(run { try await none.signIn(rpId: rp, salt1: salt) }) == "security_key_not_touched" && p.heard.isEmpty
                   && Date().timeIntervalSince(started) < 1)
        let several = SecurityKeySession(prompter: p)
        several.connect = { return [nil, nil] }
        several.watching = true
        expect("SK-12", "...and with several", code(run { try await several.signIn(rpId: rp, salt1: salt) }) == "security_key_not_touched" && p.heard.isEmpty)
        var c = SoftSecurityKey.Config()
        c.hmacSecret = false
        let old = session(SoftSecurityKey(c), p)
        old.watching = true
        let r = run { try await old.signIn(rpId: rp, salt1: salt) }
        expect("SK-12", "...and with a key FileKey can't use, before it blinks", code(r) == "security_key_no_prf" && p.heard.isEmpty && p.touches == 0)
        var d = SoftSecurityKey.Config()
        d.fingerprintTimeouts = 3
        let idle = SoftSecurityKey(d)
        _ = idle.addPasskey(rpId: rp, name: "x")
        let w = session(idle, p)
        w.watching = true
        expect("SK-12", "...and when nobody touches it, after the key's own number of asks",
               code(run { try await w.signIn(rpId: rp, salt1: salt) }) == "security_key_not_touched" && p.heard.isEmpty)
        var e = SoftSecurityKey.Config()
        e.neverTouched = true
        e.builtInUV = nil
        let waiting = SoftSecurityKey(e)
        let ws = session(waiting, p)
        ws.watching = true
        Task { @MainActor in
            while !waiting.log.contains("selection") { try? await Task.sleep(nanoseconds: 5_000_000) }
            ws.cancel() // Apple's window answered
        }
        expect("SK-12", "...and when Apple's window answers first, the key is told to stop waiting",
               code(run { try await ws.signIn(rpId: rp, salt1: salt) }) == "cancelled" && waiting.log.contains("cancel") && p.heard.isEmpty)
    }

    // No key plugged in, then several, then one.
    do {
        let key = SoftSecurityKey()
        let id = key.addPasskey(rpId: rp, name: "x")
        let p = TestPrompter()
        let s = SecurityKeySession(prompter: p)
        let calls = Counter()
        s.connect = {
            switch calls.next() {
            case 1: return []
            case 2: return [nil, nil]
            default: return [key]
            }
        }
        let r = run { try await s.signInOne(rpId: rp, salt1: salt, allow: [id]) }
        expect("SK-11", "with no key it asks for one, with two it asks for just one, and goes on once there's one",
               (try? r.get()) != nil && p.steps.prefix(2) == [.plugIn, .several])
        let none = SecurityKeySession(prompter: p)
        none.connect = { return [] }
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 50_000_000)
            none.cancel()
        }
        expect("SK-11", "Cancel while it waits for a key ends it", code(run { try await none.signIn(rpId: rp, salt1: salt) }) == "cancelled")
    }
}
