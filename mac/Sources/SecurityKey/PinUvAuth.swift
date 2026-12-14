// CTAP2's PIN/UV auth protocols one and two (CTAP 2.1, §6.5.6 and §6.5.7): a secret shared with the security key by
// P-256 ECDH with its key agreement key, then encrypt, decrypt and authenticate with it. The PIN, the PIN/UV auth
// token and the hmac-secret salts and outputs all travel this way. Version 1 is what keys made before CTAP 2.1 speak;
// version 2 is preferred whenever the key lists it.
import CommonCrypto
import CryptoKit
import Foundation

/// A secret shared with one security key for one PIN/UV auth protocol. Its bytes are wiped when it goes.
final class PinUvSharedSecret: @unchecked Sendable { // immutable after it's made
    let version: Int
    /// Version 1: SHA-256 of the ECDH x-coordinate, the key for both. Version 2: the HMAC key, then the AES key.
    private var secret: Data

    init(version: Int, secret: Data) {
        self.version = version
        self.secret = secret
    }

    deinit { wipe(&secret) }

    private var hmacKey: Data { version == 1 ? secret : secret.prefix(32) }
    private var aesKey: Data { version == 1 ? secret : secret.suffix(32) }

    /// AES-256-CBC with no padding: version 1 with an all-zero IV, version 2 with a random IV in front.
    func encrypt(_ plaintext: Data) throws -> Data {
        guard plaintext.count % 16 == 0 else { throw PinUvAuth.cryptoFailed }
        if version == 1 { return try PinUvAuth.aesCBC(encrypt: true, key: aesKey, iv: Data(count: 16), plaintext) }
        let iv = try secureRandom(16)
        return iv + (try PinUvAuth.aesCBC(encrypt: true, key: aesKey, iv: iv, plaintext))
    }

    func decrypt(_ ciphertext: Data) throws -> Data {
        if version == 1 {
            guard ciphertext.count % 16 == 0 else { throw PinUvAuth.cryptoFailed }
            return try PinUvAuth.aesCBC(encrypt: false, key: aesKey, iv: Data(count: 16), ciphertext)
        }
        guard ciphertext.count >= 16, (ciphertext.count - 16) % 16 == 0 else { throw PinUvAuth.cryptoFailed }
        let body = ciphertext.dropFirst(16)
        return try PinUvAuth.aesCBC(encrypt: false, key: aesKey, iv: Data(ciphertext.prefix(16)), Data(body))
    }

    /// HMAC-SHA-256 with the shared secret's HMAC key: cut to 16 bytes in version 1, whole in version 2.
    func authenticate(_ message: Data) -> Data { PinUvAuth.authenticate(key: hmacKey, message, version: version) }
}

enum PinUvAuth {
    static let cryptoFailed = FileKeyError("security_key_crypto", "FileKey couldn't talk to the security key securely")

    /// The platform's half of a key agreement with the security key, whose key agreement key is `peer` (the COSE
    /// key getKeyAgreement answers with): FileKey's own new key, as COSE to send back, and the shared secret.
    static func agree(version: Int, peer: CBOR) throws -> (platformKey: CBOR, shared: PinUvSharedSecret) {
        guard version == 1 || version == 2 else { throw cryptoFailed }
        let theirs = try publicKey(fromCOSE: peer)
        let mine = P256.KeyAgreement.PrivateKey()
        var z = try mine.sharedSecretFromKeyAgreement(with: theirs).withUnsafeBytes { Data($0) }
        defer { wipe(&z) }
        return (cose(mine.publicKey), PinUvSharedSecret(version: version, secret: kdf(version: version, z: z)))
    }

    /// The shared secret from the ECDH x-coordinate `z`: SHA-256 of it (version 1), or two HKDF-SHA-256 keys with an
    /// all-zero salt, "CTAP2 HMAC key" and then "CTAP2 AES key" (version 2).
    static func kdf(version: Int, z: Data) -> Data {
        if version == 1 { return sha256(z) }
        var prk = hkdfExtract(salt: Data(count: 32), ikm: z)
        defer { wipe(&prk) }
        return hkdfExpand(prk, ascii("CTAP2 HMAC key"), 32) + hkdfExpand(prk, ascii("CTAP2 AES key"), 32)
    }

    /// HMAC-SHA-256 of `message` with `key` (a shared secret's HMAC key, or a PIN/UV auth token): cut to 16 bytes in
    /// version 1, whole in version 2.
    static func authenticate(key: Data, _ message: Data, version: Int) -> Data {
        let mac = Data(HMAC<SHA256>.authenticationCode(for: message, using: SymmetricKey(data: key)))
        return version == 1 ? mac.prefix(16) : mac
    }

    /// A P-256 public key as the COSE key CTAP2 sends: EC2, P-256, and the algorithm number the spec gives the
    /// platform's key agreement key (-25, ECDH-ES + HKDF-256), in both versions.
    static func cose(_ key: P256.KeyAgreement.PublicKey) -> CBOR {
        let raw = key.rawRepresentation // x then y, 32 bytes each
        return .map([1: 2, 3: -25, -1: 1, -2: .bytes(raw.prefix(32)), -3: .bytes(raw.suffix(32))])
    }

    /// The security key's key agreement key, from its COSE form: EC2 on P-256, for ECDH-ES + HKDF-256 (-25) if it
    /// names an algorithm at all (the algorithm is fixed by the protocol, and a key that leaves it out works the
    /// same). CryptoKit refuses a point that isn't on the curve.
    static func publicKey(fromCOSE key: CBOR) throws -> P256.KeyAgreement.PublicKey {
        guard key[1]?.intValue == 2, key[-1]?.intValue == 1, key[3] == nil || key[3]?.intValue == -25,
              let x = key[-2]?.bytesValue, let y = key[-3]?.bytesValue, x.count == 32, y.count == 32
        else { throw cryptoFailed }
        do {
            return try P256.KeyAgreement.PublicKey(x963Representation: Data([0x04]) + x + y)
        } catch {
            throw cryptoFailed
        }
    }

    static func aesCBC(encrypt: Bool, key: Data, iv: Data, _ input: Data) throws -> Data {
        guard key.count == 32, iv.count == 16, input.count % 16 == 0 else { throw cryptoFailed }
        var out = Data(count: input.count)
        var moved = 0
        let status = out.withUnsafeMutableBytes { o in
            input.withUnsafeBytes { i in
                key.withUnsafeBytes { k in
                    iv.withUnsafeBytes { v in
                        CCCrypt(CCOperation(encrypt ? kCCEncrypt : kCCDecrypt), CCAlgorithm(kCCAlgorithmAES), 0, // CBC, no padding
                                k.baseAddress, key.count, v.baseAddress, i.baseAddress, input.count,
                                o.baseAddress, input.count, &moved)
                    }
                }
            }
        }
        guard status == kCCSuccess, moved == input.count else {
            wipe(&out)
            throw cryptoFailed
        }
        return out
    }
}
