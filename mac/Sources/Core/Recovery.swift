// Recovery codes (SPEC 4.6): master_prk written as 24 BIP39 English words, or as a self-describing Bech32m
// string ("fkeyrec1…") that also names its namespace. A port of reference/src/recovery.ts with the same
// error codes; Tests/interop.sh checks the two against each other, both ways.
//
// A recovery code opens every file its identity can open, so the copies made here are wiped once used, as far
// as Swift allows (the words themselves are Strings, which can't be wiped).
import CryptoKit
import Foundation

public enum RecoveryCode {
    public static let hrp = "fkeyrec"
    public static let version: UInt8 = 0x01
    /// How long a Bech32m string recovery.ts accepts before refusing it (its BECH32_LIMIT).
    static let bech32Limit = 1023
    static let bech32mConstant: UInt32 = 0x2bc8_30a3
    static let charset = Array("qpzry9x8gf2tvdw0s3jn54khce6mua7l".utf8)

    // MARK: BIP39, 24 words (SPEC 4.6.2)

    /// master_prk as 24 words from the BIP39 English list, separated by single spaces.
    public static func bip39(_ masterPrk: Data) throws -> String {
        guard masterPrk.count == 32 else {
            throw FileKeyError("master_prk_length", "master_prk must be 32 bytes, got \(masterPrk.count)")
        }
        // 256 bits of entropy and the first 8 bits of its SHA-256: 264 bits, 24 groups of 11. Room for all 33
        // bytes first, so adding the last doesn't move the key and leave a copy behind.
        var bits = [UInt8]()
        bits.reserveCapacity(33)
        bits.append(contentsOf: masterPrk)
        bits.append(sha256(masterPrk).first!)
        defer { wipe(&bits) }
        var words: [String] = []
        words.reserveCapacity(24)
        for k in 0..<24 {
            var index = 0
            for j in 0..<11 {
                let i = 11 * k + j
                index = index << 1 | Int(bits[i / 8] >> UInt8(7 - i % 8)) & 1
            }
            words.append(bip39English[index])
        }
        return words.joined(separator: " ")
    }

    /// 24 words back to master_prk. As recovery.ts does: split on whitespace (JavaScript's, see `jsWords`),
    /// exactly 24 words, every word in the list (compared after NFKD, as @scure/bip39 does, and case-sensitively),
    /// and the checksum must hold. The words carry no namespace.
    public static func fromBip39(_ phrase: String) throws -> Data {
        let words = jsWords(phrase).map { $0.decomposedStringWithCompatibilityMapping }
        guard words.count == 24 else {
            throw FileKeyError("bip39_word_count", "unsupported recovery phrase length \(words.count) (must be 24 words)")
        }
        var bits = [UInt8](repeating: 0, count: 33)
        defer { wipe(&bits) }
        for (k, word) in words.enumerated() {
            guard let index = bip39Index[word] else {
                throw FileKeyError("bip39_invalid", "invalid BIP39 recovery phrase: word \(k + 1) isn't in the BIP39 English list")
            }
            for j in 0..<11 where index >> (10 - j) & 1 == 1 {
                let i = 11 * k + j
                bits[i / 8] |= UInt8(0x80) >> UInt8(i % 8)
            }
        }
        var entropy = Data(bits[0..<32])
        guard sha256(entropy).first == bits[32] else {
            wipe(&entropy)
            throw FileKeyError("bip39_invalid", "invalid BIP39 recovery phrase: the checksum doesn't match")
        }
        return entropy
    }

    /// Whether `word` is one of the 2048 words (exactly as written).
    public static func isWord(_ word: String) -> Bool { bip39Index[word] != nil }

    static let bip39Index: [String: Int] = Dictionary(uniqueKeysWithValues: bip39English.enumerated().map { ($1, $0) })

    // MARK: Bech32m, self-describing (SPEC 4.6.3)

    /// "fkeyrec1" and 66 more characters: rec_version, the namespace tag and master_prk, with a Bech32m checksum.
    public static func bech32m(_ masterPrk: Data, namespace: Namespace) throws -> String {
        guard masterPrk.count == 32 else {
            throw FileKeyError("master_prk_length", "master_prk must be 32 bytes, got \(masterPrk.count)")
        }
        var payload = Data(capacity: 1 + namespace.tag.count + masterPrk.count)
        payload.append(version)
        payload.append(namespace.tag)
        payload.append(masterPrk)
        var words = toWords(payload)
        defer {
            wipe(&payload)
            wipe(&words)
        }
        return bech32Encode(hrp: hrp, words: words, constant: bech32mConstant)
    }

    /// A Bech32m code back to master_prk and the namespace it names, which must be one of `namespaces`. The checks
    /// and their order (and so the error codes) are recovery.ts's.
    public static func fromBech32m(_ code: String, namespaces: [Namespace]) throws -> (masterPrk: Data, namespace: Namespace) {
        guard var decoded = bech32Decode(code, limit: bech32Limit, constant: bech32mConstant) else {
            throw FileKeyError("bech32m_decode", "recovery code is not valid Bech32m")
        }
        defer { wipe(&decoded.words) }
        guard decoded.prefix == hrp else { throw FileKeyError("wrong_hrp", "recovery HRP \"\(decoded.prefix)\" != \"\(hrp)\"") }
        guard var payload = fromWords(decoded.words) else {
            throw FileKeyError("bech32m_decode", "recovery payload is not valid Bech32m data")
        }
        defer { wipe(&payload) }
        let expected = 1 + FK.nsTagLen + 32
        guard payload.count == expected else { throw FileKeyError("payload_length", "recovery payload length \(payload.count) != \(expected)") }
        guard payload[0] == version else {
            throw FileKeyError("rec_version", "unsupported rec_version 0x\(String(payload[0], radix: 16))")
        }
        let tag = Data(payload[1...FK.nsTagLen])
        guard let namespace = namespaces.first(where: { $0.tag == tag }) else {
            throw FileKeyError("wrong_namespace", "recovery code is for a namespace not configured (tag 0x\(tag.hex))")
        }
        return (Data(payload[(1 + FK.nsTagLen)...]), namespace)
    }

    // MARK: Either form

    /// Either form, told apart as recovery.ts tells them: a string starting "fkeyrec1" (any case) is Bech32m, 12 or
    /// more words are BIP39 (which then needs exactly 24), and anything else is refused. BIP39 gives no namespace.
    public static func decode(_ input: String, namespaces: [Namespace]) throws -> (masterPrk: Data, namespace: Namespace?) {
        let trimmed = jsTrim(input)
        if startsWithCodePrefix(trimmed) {
            let r = try fromBech32m(trimmed, namespaces: namespaces)
            return (r.masterPrk, r.namespace)
        }
        if jsWords(trimmed).count >= 12 {
            return (try fromBip39(trimmed), nil)
        }
        throw FileKeyError("unknown_recovery_format", "unsupported recovery code format (expected 24-word BIP39 or fkeyrec1… Bech32m)")
    }

    // MARK: Text as JavaScript reads it

    /// Whitespace as JavaScript has it (what its trim() strips and its \s matches). Not Swift's: it includes
    /// U+FEFF, the byte order mark, and leaves out U+0085, which Swift counts as a line break.
    static func isJSWhitespace(_ s: Unicode.Scalar) -> Bool {
        switch s.value {
        case 0x09...0x0D, 0x20, 0xA0, 0x1680, 0x2000...0x200A, 0x2028, 0x2029, 0x202F, 0x205F, 0x3000, 0xFEFF: true
        default: false
        }
    }

    /// `text.trim()` as JavaScript does it.
    static func jsTrim(_ text: String) -> String {
        let scalars = text.unicodeScalars
        guard let first = scalars.firstIndex(where: { !isJSWhitespace($0) }),
              let last = scalars.lastIndex(where: { !isJSWhitespace($0) }) else { return "" }
        return String(String.UnicodeScalarView(scalars[first...last]))
    }

    /// `text.trim().split(/\s+/)` as JavaScript does it, so the words count as recovery.ts counts them: text with
    /// no words in it gives one empty word.
    static func jsWords(_ text: String) -> [String] {
        let words = text.unicodeScalars.split(whereSeparator: isJSWhitespace).map { String(String.UnicodeScalarView($0)) }
        return words.isEmpty ? [""] : words
    }

    /// Whether `text` starts with "fkeyrec1" in any case, as recovery.ts's /^fkeyrec1/i has it: only the ASCII
    /// letters A to Z count as capitals (a Kelvin sign is not a K).
    static func startsWithCodePrefix(_ text: String) -> Bool {
        var chars = text.utf8.makeIterator()
        for want in (hrp + "1").utf8 {
            guard let c = chars.next() else { return false }
            if (c >= 0x41 && c <= 0x5A ? c | 0x20 : c) != want { return false }
        }
        return true
    }

    // MARK: Typed or pasted in

    /// How a recovery code being typed or pasted in stands, for the app's window that takes one. A state never
    /// names a word, so it can go in the log.
    public enum EntryState: Equatable, Sendable {
        /// Nothing typed yet.
        case empty
        /// Fewer than 24 words, each one in the list (the last may still be being typed).
        case words(Int)
        /// Word n, counting from 1, isn't in the list.
        case unknownWord(Int)
        /// More than 24 words.
        case tooMany(Int)
        /// 24 words from the list that don't fit together (the checksum fails): one is mistyped or out of place.
        case checksum
        /// The same, but the text ends in the middle of the last word, which could still become a longer one ("gas"
        /// on the way to "gasp"), so this may just be typing that isn't done.
        case checksumTyping
        /// A fkeyrec1… code still being typed, and how many characters it has so far (a whole one has 74).
        case codeLength(Int)
        /// A fkeyrec1… code that doesn't check out: a character mistyped, or not a FileKey recovery code at all.
        case codeInvalid
        /// A fkeyrec1… code for a different FileKey site.
        case wrongSite
        /// A fkeyrec1… code from a newer version of FileKey.
        case newerVersion
        /// A whole recovery code.
        case valid

        /// A short code for the log.
        public var tag: String {
            switch self {
            case .empty: "empty"
            case .words(let n): "words-\(n)"
            case .unknownWord(let n): "unknown-word-\(n)"
            case .tooMany(let n): "too-many-\(n)"
            case .checksum: "checksum"
            case .checksumTyping: "checksum-typing"
            case .codeLength(let n): "code-length-\(n)"
            case .codeInvalid: "code-invalid"
            case .wrongSite: "wrong-site"
            case .newerVersion: "newer-version"
            case .valid: "valid"
            }
        }
    }

    public struct Entry {
        public let state: EntryState
        /// master_prk, for a whole code only. Whoever uses it wipes it.
        public var masterPrk: Data?
        /// The namespace a fkeyrec1… code names. The words name none.
        public let namespace: Namespace?
    }

    /// How many characters a fkeyrec1… code has: the prefix, the separator, 60 for the payload and 6 for the
    /// checksum.
    public static let codeLength = 74

    /// What `text` holds so far, as a person types or pastes a code in. The forms are told apart as `decode` tells
    /// them, but how the code is written is forgiven: any case, full-width letters, numbers and punctuation between
    /// the words (a list pasted as "1. abandon 2. ability…"), and spaces, line breaks or invisible characters (a
    /// byte order mark, a zero-width space) inside a fkeyrec1… code. What's left must still pass every check
    /// `decode` makes.
    public static func entry(_ text: String, namespaces: [Namespace]) -> Entry {
        // NFKD first, as @scure/bip39 reads the words: full-width letters and ligatures become plain ones.
        let lower = text.decomposedStringWithCompatibilityMapping.lowercased()
        // No BIP39 word starts with "fk", so that's a fkeyrec1… code on its way.
        let compact = String(String.UnicodeScalarView(lower.unicodeScalars.filter {
            !$0.properties.isWhitespace && !isJSWhitespace($0) && $0.properties.generalCategory != .format
        }))
        if compact.hasPrefix("fk") {
            let length = compact.unicodeScalars.count
            guard length >= codeLength else { return Entry(state: .codeLength(length), masterPrk: nil, namespace: nil) }
            do {
                let r = try fromBech32m(compact, namespaces: namespaces)
                return Entry(state: .valid, masterPrk: r.masterPrk, namespace: r.namespace)
            } catch {
                let state: EntryState = switch (error as? FileKeyError)?.code {
                case "wrong_namespace": .wrongSite
                case "rec_version": .newerVersion
                default: .codeInvalid
                }
                return Entry(state: state, masterPrk: nil, namespace: nil)
            }
        }
        // The words: runs of a to z (every BIP39 English word is lowercase ASCII), anything else between them.
        var words: [String] = []
        var word = String.UnicodeScalarView()
        for s in lower.unicodeScalars {
            if s.value >= 0x61, s.value <= 0x7a {
                word.append(s)
            } else if !word.isEmpty {
                words.append(String(word))
                word = String.UnicodeScalarView()
            }
        }
        // Text that ends in the middle of a word may still be being typed.
        let typing = !word.isEmpty
        if typing { words.append(String(word)) }
        guard let last = words.last else { return Entry(state: .empty, masterPrk: nil, namespace: nil) }
        let partial = typing && bip39Index[last] == nil && bip39English.contains { $0.hasPrefix(last) }
        let whole = partial ? words.count - 1 : words.count
        if let bad = words[..<whole].firstIndex(where: { bip39Index[$0] == nil }) {
            return Entry(state: .unknownWord(bad + 1), masterPrk: nil, namespace: nil)
        }
        if words.count > 24 { return Entry(state: .tooMany(words.count), masterPrk: nil, namespace: nil) }
        if whole < 24 { return Entry(state: .words(whole), masterPrk: nil, namespace: nil) }
        guard let m = try? fromBip39(words.joined(separator: " ")) else {
            // Only a three-letter word can start a longer one (no two words share their first four letters).
            let more = typing && bip39English.contains { $0.count > last.count && $0.hasPrefix(last) }
            return Entry(state: more ? .checksumTyping : .checksum, masterPrk: nil, namespace: nil)
        }
        return Entry(state: .valid, masterPrk: m, namespace: nil)
    }

    // MARK: Bech32 (BIP-173/350), as @scure/base does it

    static func polymod(_ values: [UInt8]) -> UInt32 {
        let generator: [UInt32] = [0x3b6a_57b2, 0x2650_8e6d, 0x1ea1_19fa, 0x3d42_33dd, 0x2a14_62b3]
        var check: UInt32 = 1
        for v in values {
            let top = check >> 25
            check = (check & 0x1ff_ffff) << 5 ^ UInt32(v)
            for i in 0..<5 where (top >> UInt32(i)) & 1 == 1 { check ^= generator[i] }
        }
        return check
    }

    static func expand(_ prefix: [UInt8]) -> [UInt8] {
        prefix.map { $0 >> 5 } + [0] + prefix.map { $0 & 31 }
    }

    /// `words` (5-bit values) under `hrp`, with the checksum for `constant` (1 for Bech32, Bech32m's otherwise).
    /// The working copies of the words are wiped (each buffer is made big enough first, so none moves and leaves
    /// a copy behind); the String returned can't be.
    static func bech32Encode(hrp: String, words: [UInt8], constant: UInt32) -> String {
        let prefix = Array(hrp.utf8)
        var values = [UInt8]()
        values.reserveCapacity(2 * prefix.count + 1 + words.count + 6)
        values += expand(prefix)
        values += words
        values += [0, 0, 0, 0, 0, 0]
        let check = polymod(values) ^ constant
        wipe(&values)
        var chars = [UInt8]()
        chars.reserveCapacity(words.count + 6)
        for w in words { chars.append(charset[Int(w)]) }
        for i in 0..<6 { chars.append(charset[Int((check >> UInt32(5 * (5 - i))) & 31)]) }
        defer { wipe(&chars) }
        return hrp + "1" + String(decoding: chars, as: UTF8.self)
    }

    /// The prefix (lowercased) and the 5-bit words, or nil for anything @scure/base's decode refuses: a length
    /// outside 8...limit, mixed case, no "1" after a prefix, fewer than 6 data characters, a prefix character
    /// outside 33...126, a character not in the alphabet, or a checksum that isn't for `constant`. The working
    /// copies are wiped; whoever gets the words wipes them.
    static func bech32Decode(_ string: String, limit: Int, constant: UInt32) -> (prefix: String, words: [UInt8])? {
        let length = string.utf16.count
        guard length >= 8, length <= limit else { return nil }
        let lower = string.lowercased()
        guard string == lower || string == string.uppercased() else { return nil }
        var chars = Array(lower.utf8)
        defer { wipe(&chars) }
        guard let separator = chars.lastIndex(of: UInt8(ascii: "1")), separator > 0 else { return nil }
        let prefix = Array(chars[..<separator])
        let dataCount = chars.count - separator - 1
        guard dataCount >= 6, prefix.allSatisfy({ (33...126).contains($0) }) else { return nil }
        // The prefix expanded, then the data characters' values: what the checksum is over.
        var values = [UInt8]()
        values.reserveCapacity(2 * prefix.count + 1 + dataCount)
        values += expand(prefix)
        let start = values.count
        defer { wipe(&values) }
        for c in chars[(separator + 1)...] {
            guard let v = charset.firstIndex(of: c) else { return nil }
            values.append(UInt8(v))
        }
        guard polymod(values) == constant else { return nil }
        return (String(decoding: prefix, as: UTF8.self), Array(values[start..<(values.count - 6)]))
    }

    /// Bytes as 5-bit words, the last one padded with zero bits.
    static func toWords(_ bytes: Data) -> [UInt8] {
        var acc: UInt32 = 0
        var bits = 0
        var out: [UInt8] = []
        out.reserveCapacity((bytes.count * 8 + 4) / 5)
        for b in bytes {
            acc = (acc << 8 | UInt32(b)) & 0x1fff
            bits += 8
            while bits >= 5 {
                bits -= 5
                out.append(UInt8((acc >> UInt32(bits)) & 31))
            }
        }
        if bits > 0 { out.append(UInt8((acc << UInt32(5 - bits)) & 31)) }
        acc = 0
        return out
    }

    /// 5-bit words back to bytes, refusing padding of 5 bits or more and padding that isn't zero.
    static func fromWords(_ words: [UInt8]) -> [UInt8]? {
        var acc: UInt32 = 0
        var bits = 0
        var out: [UInt8] = []
        out.reserveCapacity(words.count * 5 / 8)
        for w in words {
            guard w < 32 else { return nil }
            acc = (acc << 5 | UInt32(w)) & 0xfff
            bits += 5
            while bits >= 8 {
                bits -= 8
                out.append(UInt8((acc >> UInt32(bits)) & 0xff))
            }
        }
        defer { acc = 0 }
        guard bits < 5, acc & ((1 << UInt32(bits)) - 1) == 0 else {
            for i in out.indices { out[i] = 0 }
            return nil
        }
        return out
    }
}

extension Identity {
    /// This identity's recovery code as 24 words (SPEC 4.6.2), the form filekey.app shows.
    public var recoveryWords: String {
        get throws {
            var m = masterPrkBytes
            defer { wipe(&m) }
            return try RecoveryCode.bip39(m)
        }
    }

    /// The Bech32m form, which names this identity's namespace.
    public var recoveryBech32m: String {
        get throws {
            var m = masterPrkBytes
            defer { wipe(&m) }
            return try RecoveryCode.bech32m(m, namespace: namespace)
        }
    }
}
