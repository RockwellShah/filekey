// FileKey core for macOS: a Swift port of reference/src (identity, wire format, metadata,
// suite 0x02 self-encryption, and decryption of suites 0x01 and 0x02), on CryptoKit only.
// The TypeScript core and SPEC.md are the source of truth. test/vectors.json and
// mac/Tests/interop.sh keep the two cores byte-compatible.
import CryptoKit
import Foundation

public enum FK {
    public static let magic = ascii("FKEY")
    /// FileKey Vault packages start with this magic and also use the .filekey extension.
    public static let vaultMagic = ascii("FKSP")
    public static let formatVersion: UInt8 = 0x01
    public static let suiteHPKE: UInt8 = 0x01
    public static let suiteSelf: UInt8 = 0x02
    public static let headerLen = 12
    public static let pkLen = 65
    public static let encLen = 65
    public static let nsTagLen = 4
    public static let aadLen = 142
    public static let chunkSize = 65_536
    public static let tagLen = 16
    public static let maxChunks: UInt64 = 1 << 32
    public static let selfSaltLen = 32
    public static let metadataPlaintextMax = 1_048_576
    public static let metadataCtMax: UInt32 = 1_048_592
    public static let metadataCtMin: UInt32 = 17
    public static let metadataVersion: UInt8 = 0x01
    public static let maxSafeInteger: UInt64 = 9_007_199_254_740_991
    public static let defaultRpId = "filekey.app"
    static let metadataNonce = Data(count: 12)
    static let labelPrfInput = "FILEKEY-v1/prf-input/identity"
    static let labelMasterPrk = "FILEKEY-v1/master-prk"
    static let labelIdentityKem = "FILEKEY-v1/identity-kem"
    static let labelHpkeInfo = "FILEKEY-v1/hpke-info"
    static let labelPayloadKey = "FILEKEY-v1 payload-key"
    static let labelMetadataKey = "FILEKEY-v1 metadata-key"
    static let labelSelfPayloadKey = "FILEKEY-v1/self-payload-key"
    static let labelSelfMetadataKey = "FILEKEY-v1/self-metadata-key"
    static let labelFingerprint = "FILEKEY-v1/fingerprint"
    /// The constant 32-byte WebAuthn PRF input (SPEC 4.1). Hand it to the passkey API raw, never pre-hashed:
    /// the WebAuthn PRF hashing happens below that API, exactly as it does for Safari.
    public static let prfInputSalt = sha256(ascii(labelPrfInput))
}

// MARK: - Namespace (SPEC 4.4, 8.5)

public struct Namespace: Equatable {
    public let rpId: String
    public let rpIdBytes: Data
    public let tag: Data

    public init(_ rpId: String) throws {
        rpIdBytes = try validateCanonicalRpId(rpId)
        self.rpId = rpId
        tag = Data(sha256(rpIdBytes).prefix(FK.nsTagLen))
    }
}

func validateCanonicalRpId(_ rpId: String) throws -> Data {
    let bytes = ascii(rpId)
    guard (1...253).contains(bytes.count) else { throw FileKeyError("rpid_length") }
    let allowed = bytes.allSatisfy { (0x61...0x7a).contains($0) || (0x30...0x39).contains($0) || $0 == 0x2e || $0 == 0x2d }
    guard allowed else { throw FileKeyError("rpid_charset") }
    guard bytes.last != 0x2e else { throw FileKeyError("rpid_trailing_dot") }
    for label in rpId.split(separator: ".", omittingEmptySubsequences: false) {
        let l = Array(label.utf8)
        guard (1...63).contains(l.count) else { throw FileKeyError("rpid_label") }
        guard l.first != 0x2d, l.last != 0x2d else { throw FileKeyError("rpid_label_hyphen") }
        if l.count >= 4, l[2] == 0x2d, l[3] == 0x2d, !label.hasPrefix("xn--") { throw FileKeyError("rpid_reserved_prefix") }
    }
    return bytes
}

// MARK: - HKDF + identity (SPEC 4.2, 4.3)

func hkdfExtract(salt: Data, ikm: Data) -> Data {
    Data(HKDF<SHA256>.extract(inputKeyMaterial: SymmetricKey(data: ikm), salt: salt))
}

func hkdfExpand(_ prk: Data, _ info: Data, _ n: Int) -> Data {
    HKDF<SHA256>.expand(pseudoRandomKey: prk, info: info, outputByteCount: n).withUnsafeBytes { Data($0) }
}

private let hpkeV1 = ascii("HPKE-v1")
private let kemSuiteId = Data([0x4b, 0x45, 0x4d, 0x00, 0x10]) // "KEM" || I2OSP(0x0010, 2): DHKEM(P-256)
private let p256Order = Data(hex: "ffffffff00000000ffffffffffffffffbce6faada7179e84f3b9cac2fc632551")!

/// RFC 9180 DeriveKeyPair for DHKEM(P-256, HKDF-SHA256), as identity.ts does it. The intermediate
/// secrets are wiped before returning, the way identity.ts scrubs dkpPrk and sk.
func deriveP256PrivateKey(ikm: Data) throws -> P256.KeyAgreement.PrivateKey {
    var labeledIkm = hpkeV1 + kemSuiteId + ascii("dkp_prk")
    labeledIkm.append(ikm)
    var dkpPrk = hkdfExtract(salt: Data(), ikm: labeledIkm)
    wipe(&labeledIkm)
    defer { wipe(&dkpPrk) }
    for counter in 0...255 {
        var info = Data([0x00, 0x20])
        info.append(hpkeV1)
        info.append(kemSuiteId)
        info.append(ascii("candidate"))
        info.append(UInt8(counter))
        var candidate = hkdfExpand(dkpPrk, info, 32)
        defer { wipe(&candidate) }
        if !constantTimeIsZero(candidate) && constantTimeLess(candidate, p256Order) {
            return try P256.KeyAgreement.PrivateKey(rawRepresentation: candidate)
        }
    }
    throw FileKeyError("derive_keypair", "failed to derive a P-256 key pair from IKM")
}

public struct Fingerprint: Equatable {
    /// Canonical 6-word form (SPEC 4.7).
    public let words: String
    /// First 4 bytes of the fingerprint hash, lowercase hex.
    public let hex: String
    /// How filekey.app shows it under "Your FileKey": uppercase, split 4 + 4.
    public var display: String {
        let u = hex.uppercased()
        return "\(u.prefix(4)) \(u.suffix(4))"
    }
}

/// SHA-256("FILEKEY-v1/fingerprint" || static_pk); the top 66 bits as 6 BIP39 words, plus 4 bytes of hex.
public func identityFingerprint(_ staticPk: Data) -> Fingerprint {
    let h = Array(sha256(ascii(FK.labelFingerprint) + staticPk))
    func bit(_ i: Int) -> Int { Int(h[i / 8] >> UInt8(7 - i % 8)) & 1 }
    let words = (0..<6).map { k -> String in
        var idx = 0
        for j in 0..<11 { idx = idx << 1 | bit(11 * k + j) }
        return bip39English[idx]
    }
    return Fingerprint(words: words.joined(separator: " "), hex: Data(h.prefix(4)).hex)
}

/// A FileKey identity in one namespace. master_prk lives in a CryptoKit SymmetricKey,
/// which zeroes its storage when released; nothing here is ever written to disk.
public final class Identity: @unchecked Sendable {
    public let namespace: Namespace
    let masterPrk: SymmetricKey
    let privateKey: P256.KeyAgreement.PrivateKey
    public let staticPk: Data

    private init(namespace: Namespace, masterPrk: Data, privateKey: P256.KeyAgreement.PrivateKey) {
        self.namespace = namespace
        self.masterPrk = SymmetricKey(data: masterPrk)
        self.privateKey = privateKey
        staticPk = privateKey.publicKey.x963Representation
    }

    /// PRF output (32 bytes) -> master_prk -> identity (SPEC 4.2, 4.3). The PRF stays in a SymmetricKey
    /// (zeroed on release) and the plain copies made on the way are wiped.
    public static func fromPrf(_ prf: SymmetricKey, namespace: Namespace) throws -> Identity {
        guard prf.bitCount == 256 else {
            throw FileKeyError("prf_secret_length", "prf_secret must be 32 bytes, got \(prf.bitCount / 8)")
        }
        var masterPrk = Data(HKDF<SHA256>.extract(inputKeyMaterial: prf, salt: ascii(FK.labelMasterPrk)))
        defer { wipe(&masterPrk) }
        return try fromMasterPrk(masterPrk, namespace: namespace)
    }

    /// Test drivers hand the PRF over as bytes; the caller owns (and wipes) them.
    public static func fromPrf(_ prfSecret: Data, namespace: Namespace) throws -> Identity {
        guard prfSecret.count == 32 else {
            throw FileKeyError("prf_secret_length", "prf_secret must be 32 bytes, got \(prfSecret.count)")
        }
        return try fromPrf(SymmetricKey(data: prfSecret), namespace: namespace)
    }

    public static func fromMasterPrk(_ masterPrk: Data, namespace: Namespace) throws -> Identity {
        guard masterPrk.count == 32 else { throw FileKeyError("master_prk_length") }
        var ikm = hkdfExpand(masterPrk, ascii(FK.labelIdentityKem) + namespace.rpIdBytes, 32)
        defer { wipe(&ikm) }
        return Identity(namespace: namespace, masterPrk: masterPrk, privateKey: try deriveP256PrivateKey(ikm: ikm))
    }

    public var fingerprint: Fingerprint { identityFingerprint(staticPk) }

    /// For the test vectors and the recovery code (Recovery.swift). Whoever takes a copy wipes it.
    var masterPrkBytes: Data { masterPrk.withUnsafeBytes { Data($0) } }
}

// MARK: - Wire format (SPEC 5, 6)

func buildHeader(tag: Data, suite: UInt8) -> Data {
    FK.magic + Data([FK.formatVersion, suite, 0x00, 0x00]) + tag
}

public struct ParsedHeader {
    public let suite: UInt8
    public let tag: Data
}

/// Validate and parse a 12-byte header (SPEC 7.2 step 1), with the TS core's error codes.
public func parseHeader(_ header: Data) throws -> ParsedHeader {
    let h = Array(header)
    guard h.count == FK.headerLen else { throw FileKeyError("header_length") }
    guard h[0..<4].elementsEqual(FK.magic) else { throw FileKeyError("bad_magic", "not an FKEY file") }
    guard h[4] == FK.formatVersion else { throw FileKeyError("format_version") }
    guard h[5] == FK.suiteHPKE || h[5] == FK.suiteSelf else { throw FileKeyError("suite_id") }
    guard h[6] == 0x00 else { throw FileKeyError("flags_nonzero") }
    guard h[7] == 0x00 else { throw FileKeyError("reserved_nonzero") }
    return ParsedHeader(suite: h[5], tag: Data(h[8..<12]))
}

func buildInfo(header: Data, senderPk: Data, recipientPk: Data, rpIdBytes: Data) throws -> Data {
    guard rpIdBytes.count <= 255 else { throw FileKeyError("rpid_length") }
    var info = ascii(FK.labelHpkeInfo)
    info.append(header)
    info.append(senderPk)
    info.append(recipientPk)
    info.append(UInt8(rpIdBytes.count))
    info.append(rpIdBytes)
    return info
}

/// chunk_nonce(i, is_last) = I2OSP(i, 11) || (0x01 if last else 0x00).
func chunkNonce(_ index: UInt64, last: Bool) -> Data { be(index, 11) + Data([last ? 0x01 : 0x00]) }

/// A 65-byte uncompressed SEC1 P-256 point; CryptoKit rejects off-curve points.
@discardableResult
func validateUncompressedPk(_ raw: Data, _ what: String) throws -> P256.KeyAgreement.PublicKey {
    guard raw.count == FK.pkLen else { throw FileKeyError("pk_length", "\(what) length \(raw.count) != 65") }
    guard raw.first == 0x04 else { throw FileKeyError("pk_prefix", "\(what) leading byte != 0x04") }
    do {
        return try P256.KeyAgreement.PublicKey(x963Representation: raw)
    } catch {
        throw FileKeyError("pk_invalid", "\(what) is not a valid P-256 point")
    }
}

// MARK: - Metadata (SPEC 5.4.1)

public struct Metadata {
    public var filename: String
    public var mimeType: String
    /// original_plaintext_size: authoritative, enforced at decryption.
    public var originalSize: UInt64
    /// created_at_unix_ms; 0 = unknown.
    public var createdAtUnixMs: UInt64
    /// Ordered application-defined extras.
    public var extras: [(key: String, value: Data)]

    public init(filename: String, mimeType: String, originalSize: UInt64 = 0, createdAtUnixMs: UInt64, extras: [(key: String, value: Data)] = []) {
        self.filename = filename
        self.mimeType = mimeType
        self.originalSize = originalSize
        self.createdAtUnixMs = createdAtUnixMs
        self.extras = extras
    }
}

private func validateFilenameBytes(_ b: Data) throws {
    if b.isEmpty { return }
    for x in b {
        if x <= 0x1f || x == 0x7f { throw FileKeyError("filename_control") }
        if x == 0x2f || x == 0x5c { throw FileKeyError("filename_separator") }
    }
    if b.first == 0x20 || b.last == 0x20 { throw FileKeyError("filename_space") }
    guard let s = decodeUTF8Strict(b) else { throw FileKeyError("filename_utf8") }
    if s == "." || s == ".." { throw FileKeyError("filename_dotdot") }
}

func encodeMetadata(_ m: Metadata) throws -> Data {
    let fn = ascii(m.filename)
    guard fn.count <= 65_535 else { throw FileKeyError("filename_length") }
    try validateFilenameBytes(fn)
    let mime = ascii(m.mimeType)
    guard mime.count <= 256 else { throw FileKeyError("mime_length") }
    guard m.originalSize <= FK.maxSafeInteger else { throw FileKeyError("size_invalid") }
    guard m.createdAtUnixMs <= FK.maxSafeInteger else { throw FileKeyError("created_invalid") }
    guard m.extras.count <= 256 else { throw FileKeyError("extras_count") }
    var out = Data([FK.metadataVersion])
    out.append(be(UInt64(fn.count), 4))
    out.append(fn)
    out.append(be(UInt64(mime.count), 4))
    out.append(mime)
    out.append(be(m.originalSize, 8))
    out.append(be(m.createdAtUnixMs, 8))
    out.append(be(UInt64(m.extras.count), 2))
    var seen = Set<[UInt16]>()
    for (key, value) in m.extras {
        let kb = ascii(key)
        guard (1...256).contains(kb.count) else { throw FileKeyError("extras_key_length") }
        guard value.count <= 65_536 else { throw FileKeyError("extras_value_length") }
        guard seen.insert(Array(key.utf16)).inserted else { throw FileKeyError("extras_duplicate") }
        out.append(be(UInt64(kb.count), 2))
        out.append(kb)
        out.append(be(UInt64(value.count), 4))
        out.append(value)
    }
    guard out.count <= FK.metadataPlaintextMax else { throw FileKeyError("metadata_too_large") }
    return out
}

/// Decode and fully validate metadata plaintext (every rule in SPEC 5.4.1, same order and codes as metadata.ts).
func decodeMetadata(_ plaintext: Data) throws -> Metadata {
    guard plaintext.count <= FK.metadataPlaintextMax else { throw FileKeyError("metadata_too_large") }
    var r = ByteReader(plaintext)
    guard try r.u8() == FK.metadataVersion else { throw FileKeyError("metadata_version") }

    let fnLen = try r.u32()
    guard fnLen <= 65_535 else { throw FileKeyError("filename_length") }
    let fnBytes = try r.take(Int(fnLen))
    try validateFilenameBytes(fnBytes)
    let filename = fnLen == 0 ? "" : (decodeUTF8Strict(fnBytes) ?? "")

    let mimeLen = try r.u32()
    guard mimeLen <= 256 else { throw FileKeyError("mime_length") }
    guard let mimeType = decodeUTF8Strict(try r.take(Int(mimeLen))) else { throw FileKeyError("mime_utf8") }

    let originalSize = try r.u64()
    let createdAt = try r.u64()

    let extrasCount = try r.u16()
    guard extrasCount <= 256 else { throw FileKeyError("extras_count") }
    var extras: [(key: String, value: Data)] = []
    var seen = Set<[UInt16]>() // compare as UTF-16 code units, the way a JS Set of strings does
    for _ in 0..<extrasCount {
        let keyLen = try r.u16()
        guard (1...256).contains(keyLen) else { throw FileKeyError("extras_key_length") }
        guard let key = decodeUTF8Strict(try r.take(Int(keyLen))) else { throw FileKeyError("extras_key_utf8") }
        guard seen.insert(Array(key.utf16)).inserted else { throw FileKeyError("extras_duplicate") }
        let valueLen = try r.u32()
        guard valueLen <= 65_536 else { throw FileKeyError("extras_value_length") }
        extras.append((key, try r.take(Int(valueLen))))
    }
    guard r.remaining == 0 else { throw FileKeyError("metadata_trailing", "\(r.remaining) trailing bytes") }
    guard originalSize <= FK.maxSafeInteger else { throw FileKeyError("size_too_large") }
    guard createdAt <= FK.maxSafeInteger else { throw FileKeyError("created_too_large") }
    return Metadata(filename: filename, mimeType: mimeType, originalSize: originalSize, createdAtUnixMs: createdAt, extras: extras)
}

// MARK: - AEAD

func aesSeal(_ key: SymmetricKey, nonce: Data, aad: Data, _ plaintext: Data) throws -> Data {
    let box = try AES.GCM.seal(plaintext, using: key, nonce: AES.GCM.Nonce(data: nonce), authenticating: aad)
    return box.ciphertext + box.tag
}

func aesOpen(_ key: SymmetricKey, nonce: Data, aad: Data, _ ciphertext: Data) throws -> Data {
    let c = Data(ciphertext)
    guard c.count >= FK.tagLen else { throw FileKeyError("incomplete_chunk") }
    do {
        let box = try AES.GCM.SealedBox(nonce: AES.GCM.Nonce(data: nonce), ciphertext: c.prefix(c.count - FK.tagLen), tag: c.suffix(FK.tagLen))
        return try AES.GCM.open(box, using: key, authenticating: aad)
    } catch {
        throw FileKeyError("auth_failed", "AEAD authentication failed")
    }
}

// MARK: - Suite 0x02 self-encryption (SPEC 5.6, 6.5)

/// k = HKDF-Expand(master_prk, label || I2OSP(len(rp_id), 1) || rp_id || file_salt, 32)
func deriveSelfKeys(masterPrk: SymmetricKey, rpIdBytes: Data, fileSalt: Data) throws -> (payload: SymmetricKey, metadata: SymmetricKey) {
    guard masterPrk.bitCount == 256 else { throw FileKeyError("master_prk_length") }
    guard rpIdBytes.count <= 255 else { throw FileKeyError("rpid_length") }
    guard fileSalt.count == FK.selfSaltLen else { throw FileKeyError("self_salt_length") }
    let tail = Data([UInt8(rpIdBytes.count)]) + rpIdBytes + fileSalt
    let payload = HKDF<SHA256>.expand(pseudoRandomKey: masterPrk, info: ascii(FK.labelSelfPayloadKey) + tail, outputByteCount: 32)
    let metadata = HKDF<SHA256>.expand(pseudoRandomKey: masterPrk, info: ascii(FK.labelSelfMetadataKey) + tail, outputByteCount: 32)
    return (payload, metadata)
}

/// Streaming self-encryption. Emits header || file_salt || u32(metaCtLen) || metaCt, then 64 KiB chunks,
/// byte-identical to the TS core's selfEncryptStream. `metadata.originalSize` is set from the source.
public func selfEncrypt(
    identity: Identity,
    source: ByteSource,
    metadata: Metadata,
    saltForTest: Data? = nil,
    progress: ((UInt64) throws -> Void)? = nil,
    write: (Data) throws -> Void
) throws {
    var meta = metadata
    meta.originalSize = source.size
    try selfEncrypt(identity: identity, source: source, metadataPlaintext: try encodeMetadata(meta),
                    saltForTest: saltForTest, progress: progress, write: write)
}

/// The encryption itself, given already-encoded metadata. Internal: tests use it to make files whose
/// metadata authenticates but breaks a SPEC 5.4.1 rule, which the encoder above would refuse to write.
func selfEncrypt(
    identity: Identity,
    source: ByteSource,
    metadataPlaintext: Data,
    saltForTest: Data? = nil,
    progress: ((UInt64) throws -> Void)? = nil,
    write: (Data) throws -> Void
) throws {
    let size = source.size
    let ns = identity.namespace
    let header = buildHeader(tag: ns.tag, suite: FK.suiteSelf)
    let salt = try saltForTest ?? secureRandom(FK.selfSaltLen)
    let keys = try deriveSelfKeys(masterPrk: identity.masterPrk, rpIdBytes: ns.rpIdBytes, fileSalt: salt)
    let aad = header + salt

    let metaCt = try aesSeal(keys.metadata, nonce: FK.metadataNonce, aad: aad, metadataPlaintext)
    guard (Int(FK.metadataCtMin)...Int(FK.metadataCtMax)).contains(metaCt.count) else { throw FileKeyError("metadata_ct_bounds") }
    try write(header + salt + be(UInt64(metaCt.count), 4) + metaCt)

    let chunk = UInt64(FK.chunkSize)
    let total = size == 0 ? 1 : (size + chunk - 1) / chunk
    guard total <= FK.maxChunks else { throw FileKeyError("chunk_overflow") }
    for i in 0..<total {
        let start = i * chunk
        let end = min(start + chunk, size)
        let plaintext = try source.read(at: start, count: Int(end - start))
        guard plaintext.count == Int(end - start) else {
            throw FileKeyError("source_short_read", "read \(plaintext.count) bytes, expected \(end - start)")
        }
        try write(try aesSeal(keys.payload, nonce: chunkNonce(i, last: i == total - 1), aad: aad, plaintext))
        try progress?(end)
    }
}

// MARK: - Decryption (SPEC 7.2), both suites

public struct OpenedFile {
    public let metadata: Metadata
    public let suite: UInt8
    public let namespace: Namespace
    /// Suite 0x01: the authenticated sender's static_pk. Suite 0x02: your own (there is no sender field).
    public let senderPk: Data
    public let selfEncrypted: Bool
    let payloadStart: UInt64
    let payloadKey: SymmetricKey
    let aad: Data
}

/// Read the head and metadata, resolving the identity only after the header checks pass.
/// Call `readPayload` next; the file is only trustworthy once that returns without throwing.
public func openHead(source: ByteSource, namespaces: [Namespace], resolveIdentity: (Namespace) throws -> Identity) throws -> OpenedFile {
    // Two configured namespaces with the same 4-byte tag would make dispatch ambiguous; the TS core's
    // NamespaceSet refuses that configuration too. The same RP ID listed twice is one namespace, as there.
    for (i, a) in namespaces.enumerated() {
        for b in namespaces[(i + 1)...] where a.tag == b.tag && a.rpId != b.rpId {
            throw FileKeyError("namespace_tag_collision", "\(a.rpId) and \(b.rpId) share namespace tag \(a.tag.hex)")
        }
    }
    let header = try source.read(at: 0, count: FK.headerLen)
    guard header.count == FK.headerLen else { throw FileKeyError("truncated", "truncated header") }
    let parsed = try parseHeader(header)
    guard let ns = namespaces.first(where: { constantTimeEquals($0.tag, parsed.tag) }) else {
        throw FileKeyError("wrong_namespace", "no configured namespace matches file tag \(parsed.tag.hex)")
    }

    if parsed.suite == FK.suiteSelf {
        let headFixed = FK.headerLen + FK.selfSaltLen + 4
        var r = ByteReader(try source.read(at: 0, count: headFixed))
        _ = try r.take(FK.headerLen)
        let salt = try r.take(FK.selfSaltLen)
        let identity = try resolveIdentity(ns)
        guard identity.namespace.rpId == ns.rpId else { throw FileKeyError("identity_namespace_mismatch") }
        let keys = try deriveSelfKeys(masterPrk: identity.masterPrk, rpIdBytes: ns.rpIdBytes, fileSalt: salt)
        let aad = header + salt
        let metadata = try readMetadata(source, reader: &r, headFixed: headFixed, key: keys.metadata, aad: aad)
        return OpenedFile(metadata: metadata.0, suite: FK.suiteSelf, namespace: ns, senderPk: identity.staticPk,
                          selfEncrypted: true, payloadStart: metadata.1, payloadKey: keys.payload, aad: aad)
    }

    // Suite 0x01: HPKE Auth, DHKEM(P-256, HKDF-SHA256), export-only.
    let headFixed = FK.headerLen + FK.pkLen + FK.encLen + 4
    var r = ByteReader(try source.read(at: 0, count: headFixed))
    _ = try r.take(FK.headerLen)
    let senderPk = try r.take(FK.pkLen)
    let senderKey = try validateUncompressedPk(senderPk, "sender_pk")
    let enc = try r.take(FK.encLen)
    try validateUncompressedPk(enc, "hpke_enc")
    let identity = try resolveIdentity(ns)
    guard identity.namespace.rpId == ns.rpId else { throw FileKeyError("identity_namespace_mismatch") }
    let info = try buildInfo(header: header, senderPk: senderPk, recipientPk: identity.staticPk, rpIdBytes: ns.rpIdBytes)
    let payloadKey: SymmetricKey
    let metadataKey: SymmetricKey
    do {
        let recipient = try HPKE.Recipient(privateKey: identity.privateKey, ciphersuite: .P256_SHA256_AES_GCM_256, info: info,
                                           encapsulatedKey: enc, authenticatedBy: senderKey)
        payloadKey = try recipient.exportSecret(context: ascii(FK.labelPayloadKey), outputByteCount: 32)
        metadataKey = try recipient.exportSecret(context: ascii(FK.labelMetadataKey), outputByteCount: 32)
    } catch {
        throw FileKeyError("hpke_setup_failed", "HPKE SetupAuthR failed: \(error)")
    }
    let aad = header + senderPk + enc
    guard aad.count == FK.aadLen else { throw FileKeyError("aad_length") }
    let metadata = try readMetadata(source, reader: &r, headFixed: headFixed, key: metadataKey, aad: aad)
    return OpenedFile(metadata: metadata.0, suite: FK.suiteHPKE, namespace: ns, senderPk: senderPk,
                      selfEncrypted: constantTimeEquals(senderPk, identity.staticPk),
                      payloadStart: metadata.1, payloadKey: payloadKey, aad: aad)
}

private func readMetadata(_ source: ByteSource, reader r: inout ByteReader, headFixed: Int, key: SymmetricKey, aad: Data) throws -> (Metadata, UInt64) {
    let metaCtLen = try r.u32()
    guard metaCtLen <= FK.metadataCtMax, metaCtLen >= FK.metadataCtMin else {
        throw FileKeyError("metadata_ct_bounds", "metadata_ct_len \(metaCtLen) out of bounds")
    }
    let metaCt = try source.read(at: UInt64(headFixed), count: Int(metaCtLen))
    guard metaCt.count == Int(metaCtLen) else { throw FileKeyError("truncated", "truncated file") }
    let metadata = try decodeMetadata(try aesOpen(key, nonce: FK.metadataNonce, aad: aad, metaCt))
    return (metadata, UInt64(headFixed) + UInt64(metaCtLen))
}

/// Stream-decrypt the payload (SPEC 7.2 steps 14 to 17), same invariants and codes as openStream in cipher.ts.
/// Each chunk is authenticated before `write` sees it, but truncation and size are only known at the end,
/// so callers must treat output as untrusted until this returns (write to a temp file, then rename).
public func readPayload(source: ByteSource, opened: OpenedFile, progress: ((UInt64) throws -> Void)? = nil, write: (Data) throws -> Void) throws {
    let total = source.size
    let expected = opened.metadata.originalSize
    var off = opened.payloadStart
    guard off <= total else { throw FileKeyError("truncated", "payload starts past the end of the file") }
    var index: UInt64 = 0
    var decrypted: UInt64 = 0
    while true {
        let remaining = total - off
        if remaining == 0 { throw FileKeyError("no_chunks", "no payload chunks (truncated before first chunk)") }
        if remaining < UInt64(FK.tagLen) { throw FileKeyError("incomplete_chunk", "incomplete final chunk (< 16 bytes)") }
        if index >= FK.maxChunks { throw FileKeyError("chunk_overflow") }
        let toRead = Int(min(remaining, UInt64(FK.chunkSize + FK.tagLen)))
        let ct = try source.read(at: off, count: toRead)
        guard ct.count == toRead else { throw FileKeyError("truncated", "short read (truncated or unstable source)") }
        off += UInt64(toRead)
        let isLast = off >= total
        if !isLast && ct.count < FK.tagLen + 1 { throw FileKeyError("empty_nonfinal_chunk") }
        let plaintext = try aesOpen(opened.payloadKey, nonce: chunkNonce(index, last: isLast), aad: opened.aad, ct)
        if isLast && plaintext.isEmpty && expected != 0 { throw FileKeyError("empty_final_mismatch") }
        decrypted += UInt64(plaintext.count)
        if decrypted > expected { throw FileKeyError("size_overrun") }
        try write(plaintext)
        try progress?(off)
        if isLast { break }
        index += 1
    }
    guard decrypted == expected else { throw FileKeyError("size_mismatch", "decrypted \(decrypted) != original_plaintext_size \(expected)") }
}

// MARK: - Classification (web/app.ts classifyFile + isLegacyName, plus Vault packages)

public enum FileKind: Equatable {
    /// A valid FKEY header this build can open.
    case locked(suite: UInt8)
    /// FKEY magic, but a version or suite this build can't open, or a corrupt header.
    case unsupported(code: String)
    /// A FileKey Vault package (FKSP magic, same .filekey extension).
    case vaultPackage
    /// Named .filekey without FKEY magic: made by the original FileKey (v1.filekey.app).
    case legacyV1
    /// Not a FileKey file.
    case plain
}

public func classify(firstBytes: Data, filename: String) -> FileKind {
    let head = Data(firstBytes.prefix(FK.headerLen))
    do {
        return .locked(suite: try parseHeader(head).suite)
    } catch let e as FileKeyError where e.code == "bad_magic" || e.code == "header_length" {
        if head.count >= 4 && head.prefix(4) == FK.vaultMagic { return .vaultPackage }
        if isLegacyName(filename) {
            // Cut short before the header's end, with as much of FKEY's magic as it has (an empty file too): a damaged
            // file of this format, not an original one, which is longer and never starts that way.
            if e.code == "header_length", FK.magic.starts(with: head.prefix(4)) { return .unsupported(code: e.code) }
            return .legacyV1
        }
        return .plain
    } catch let e as FileKeyError {
        return .unsupported(code: e.code)
    } catch {
        return .unsupported(code: "\(error)")
    }
}

public func isLegacyName(_ name: String) -> Bool {
    name.range(of: #"\.(shared[._])?filekey$"#, options: [.regularExpression, .caseInsensitive]) != nil
}
