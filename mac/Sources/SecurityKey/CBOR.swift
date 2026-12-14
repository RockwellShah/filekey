// The CBOR that CTAP2 speaks (RFC 8949), and nothing more: integers, byte and text strings, arrays, maps, true,
// false and null, in definite lengths. Requests are encoded the CTAP2 canonical way (shortest forms, map keys sorted
// by major type, then encoded length, then byte by byte), which security keys require. Answers are read strictly enough to be
// safe (no tags, floats or indefinite lengths, no duplicate keys, a depth limit) and leniently where real keys
// differ: a text string with broken UTF-8 (a user name a key cut short mid-character) is read with replacements.
import Foundation

indirect enum CBOR: Hashable {
    case int(Int)
    case bytes(Data)
    case text(String)
    case array([CBOR])
    case map([CBOR: CBOR])
    case bool(Bool)
    case null

    subscript(key: Int) -> CBOR? {
        if case .map(let m) = self { return m[.int(key)] }
        return nil
    }

    subscript(key: String) -> CBOR? {
        if case .map(let m) = self { return m[.text(key)] }
        return nil
    }

    var intValue: Int? { if case .int(let v) = self { return v }; return nil }
    var bytesValue: Data? { if case .bytes(let v) = self { return v }; return nil }
    var textValue: String? { if case .text(let v) = self { return v }; return nil }
    var arrayValue: [CBOR]? { if case .array(let v) = self { return v }; return nil }
    var mapValue: [CBOR: CBOR]? { if case .map(let v) = self { return v }; return nil }
    var boolValue: Bool? { if case .bool(let v) = self { return v }; return nil }

    // MARK: Encoding

    /// The canonical CTAP2 encoding.
    var encoded: Data {
        var out = Data()
        encode(into: &out)
        return out
    }

    private func encode(into out: inout Data) {
        switch self {
        case .int(let v):
            if v >= 0 { Self.head(0, UInt64(v), into: &out) } else { Self.head(1, UInt64(-1 - v), into: &out) }
        case .bytes(let d):
            Self.head(2, UInt64(d.count), into: &out)
            out.append(d)
        case .text(let s):
            let d = Data(s.utf8)
            Self.head(3, UInt64(d.count), into: &out)
            out.append(d)
        case .array(let items):
            Self.head(4, UInt64(items.count), into: &out)
            for item in items { item.encode(into: &out) }
        case .map(let m):
            Self.head(5, UInt64(m.count), into: &out)
            // CTAP2's canonical order (CTAP 2.1 §8): the lower major type first, then the shorter encoded key, then
            // byte by byte.
            let pairs = m.map { (key: $0.key.encoded, value: $0.value) }.sorted { a, b in
                let (ma, mb) = (a.key[a.key.startIndex] >> 5, b.key[b.key.startIndex] >> 5)
                if ma != mb { return ma < mb }
                return a.key.count != b.key.count ? a.key.count < b.key.count : a.key.lexicographicallyPrecedes(b.key)
            }
            for pair in pairs {
                out.append(pair.key)
                pair.value.encode(into: &out)
            }
        case .bool(let b):
            out.append(b ? 0xF5 : 0xF4)
        case .null:
            out.append(0xF6)
        }
    }

    /// A major type and its argument, in the shortest form.
    private static func head(_ major: UInt8, _ value: UInt64, into out: inout Data) {
        let m = major << 5
        switch value {
        case 0..<24: out.append(m | UInt8(value))
        case 24...0xFF: out.append(contentsOf: [m | 24, UInt8(value)])
        case 0x100...0xFFFF: out.append(contentsOf: [m | 25, UInt8(value >> 8), UInt8(value & 0xFF)])
        case 0x1_0000...0xFFFF_FFFF:
            out.append(m | 26)
            for shift in stride(from: 24, through: 0, by: -8) { out.append(UInt8((value >> UInt64(shift)) & 0xFF)) }
        default:
            out.append(m | 27)
            for shift in stride(from: 56, through: 0, by: -8) { out.append(UInt8((value >> UInt64(shift)) & 0xFF)) }
        }
    }

    // MARK: Decoding

    static let malformed = FileKeyError("security_key_reply", "The security key sent an answer FileKey can't read")

    /// One whole CBOR item that is all of `data`.
    static func decode(_ data: Data) throws -> CBOR {
        var reader = Reader(Array(data))
        let item = try reader.item(depth: 0)
        guard reader.at == reader.bytes.count else { throw malformed }
        return item
    }

    /// The first CBOR item in `data`, and how many bytes it took (authenticator data has one inside it, followed by
    /// more).
    static func decodePrefix(_ data: Data) throws -> (item: CBOR, length: Int) {
        var reader = Reader(Array(data))
        let item = try reader.item(depth: 0)
        return (item, reader.at)
    }

    private struct Reader {
        let bytes: [UInt8]
        var at = 0
        static let maxDepth = 16

        init(_ bytes: [UInt8]) { self.bytes = bytes }

        mutating func byte() throws -> UInt8 {
            guard at < bytes.count else { throw CBOR.malformed }
            defer { at += 1 }
            return bytes[at]
        }

        mutating func take(_ n: Int) throws -> [UInt8] {
            guard n >= 0, n <= bytes.count - at else { throw CBOR.malformed }
            defer { at += n }
            return Array(bytes[at..<(at + n)])
        }

        /// The argument that follows an initial byte's additional information. Indefinite lengths (31) and the
        /// reserved values (28-30) are refused.
        mutating func argument(_ info: UInt8) throws -> UInt64 {
            switch info {
            case 0..<24: return UInt64(info)
            case 24: return UInt64(try byte())
            case 25, 26, 27:
                let n = info == 25 ? 2 : info == 26 ? 4 : 8
                return try take(n).reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
            default: throw CBOR.malformed
            }
        }

        mutating func length(_ info: UInt8) throws -> Int {
            let n = try argument(info)
            guard n <= UInt64(bytes.count - at) else { throw CBOR.malformed } // can't be longer than what's left
            return Int(n)
        }

        mutating func item(depth: Int) throws -> CBOR {
            guard depth <= Self.maxDepth else { throw CBOR.malformed }
            let initial = try byte()
            let major = initial >> 5
            let info = initial & 0x1F
            switch major {
            case 0:
                let v = try argument(info)
                guard v <= UInt64(Int.max) else { throw CBOR.malformed }
                return .int(Int(v))
            case 1:
                let v = try argument(info)
                guard v <= UInt64(Int.max) else { throw CBOR.malformed }
                return .int(-1 - Int(v))
            case 2:
                return .bytes(Data(try take(try length(info))))
            case 3:
                return .text(String(decoding: try take(try length(info)), as: UTF8.self))
            case 4:
                let n = try length(info) // each item takes a byte at least
                var items: [CBOR] = []
                items.reserveCapacity(n)
                for _ in 0..<n { items.append(try item(depth: depth + 1)) }
                return .array(items)
            case 5:
                let n = try length(info)
                var m: [CBOR: CBOR] = [:]
                for _ in 0..<n {
                    let key = try item(depth: depth + 1)
                    let value = try item(depth: depth + 1)
                    guard m.updateValue(value, forKey: key) == nil else { throw CBOR.malformed } // a key twice
                }
                return .map(m)
            case 7:
                switch info {
                case 20: return .bool(false)
                case 21: return .bool(true)
                case 22: return .null
                default: throw CBOR.malformed // floats, undefined, other simple values
                }
            default:
                throw CBOR.malformed // tags
            }
        }
    }
}

extension CBOR: ExpressibleByIntegerLiteral, ExpressibleByStringLiteral, ExpressibleByBooleanLiteral {
    init(integerLiteral value: Int) { self = .int(value) }
    init(stringLiteral value: String) { self = .text(value) }
    init(booleanLiteral value: Bool) { self = .bool(value) }
}
