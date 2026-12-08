import Foundation

// The values of sync format 2 as plain JSON, with one canonical text per value: object keys sorted, integers kept
// exact, every other number written as its shortest round-trip form. Equal values always give equal bytes, so
// hashes, ties and golden files are stable on every device.

/// A JSON value. Integers and other numbers are kept apart so that a sequence number or a byte count survives
/// any number of round trips unchanged.
public enum JSONValue: Sendable, Hashable {
    case null
    case bool(Bool)
    case int(Int64)
    case double(Double)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])

    public var isNull: Bool { if case .null = self { true } else { false } }

    public subscript(key: String) -> JSONValue? {
        if case .object(let fields) = self { fields[key] } else { nil }
    }

    public var string: String? { if case .string(let s) = self { s } else { nil } }
    public var bool: Bool? { if case .bool(let b) = self { b } else { nil } }
    public var int: Int64? {
        switch self {
        case .int(let i): i
        case .double(let d) where d.rounded() == d && abs(d) < 9.0e15: Int64(d)
        default: nil
        }
    }
    public var double: Double? {
        switch self {
        case .int(let i): Double(i)
        case .double(let d): d
        default: nil
        }
    }
    public var array: [JSONValue]? { if case .array(let a) = self { a } else { nil } }
    public var object: [String: JSONValue]? { if case .object(let o) = self { o } else { nil } }
}

// MARK: - Canonical text

extension JSONValue {
    /// The canonical UTF-8 text of the value.
    public var canonicalData: Data {
        var out = [UInt8]()
        out.reserveCapacity(64)
        write(into: &out)
        return Data(out)
    }

    public var canonicalString: String { String(decoding: canonicalData, as: UTF8.self) }

    func write(into out: inout [UInt8]) {
        switch self {
        case .null: out.append(contentsOf: "null".utf8)
        case .bool(let b): out.append(contentsOf: (b ? "true" : "false").utf8)
        case .int(let i): out.append(contentsOf: String(i).utf8)
        case .double(let d): out.append(contentsOf: Self.text(of: d).utf8)
        case .string(let s): Self.writeString(s, into: &out)
        case .array(let items):
            out.append(UInt8(ascii: "["))
            var first = true
            for item in items {
                if !first { out.append(UInt8(ascii: ",")) }
                first = false
                item.write(into: &out)
            }
            out.append(UInt8(ascii: "]"))
        case .object(let fields):
            out.append(UInt8(ascii: "{"))
            // Sorted by the UTF-8 bytes of the key, which is the same on every platform and locale.
            var keys: [[UInt8]] = []
            keys.reserveCapacity(fields.count)
            for key in fields.keys { keys.append(Array(key.utf8)) }
            keys.sort { $0.lexicographicallyPrecedes($1) }
            var first = true
            for key in keys {
                if !first { out.append(UInt8(ascii: ",")) }
                first = false
                let text = String(decoding: key, as: UTF8.self)
                Self.writeString(text, into: &out)
                out.append(UInt8(ascii: ":"))
                fields[text]!.write(into: &out)
            }
            out.append(UInt8(ascii: "}"))
        }
    }

    /// A number other than an integer. JSON has no infinity or NaN, so those are written as `null`; the values
    /// the app syncs never hold them.
    static func text(of d: Double) -> String {
        guard d.isFinite else { return "null" }
        // Swift writes "1e-05" or "2.0"; both are valid JSON and parse back as a non-integer number. Negative
        // zero equals zero, so it is written the same way.
        return d == 0 ? "0.0" : "\(d)"
    }

    static func writeString(_ s: String, into out: inout [UInt8]) {
        out.append(UInt8(ascii: "\""))
        for byte in s.utf8 {
            switch byte {
            case UInt8(ascii: "\""): out.append(contentsOf: [92, 34])
            case UInt8(ascii: "\\"): out.append(contentsOf: [92, 92])
            case 0x0A: out.append(contentsOf: [92, UInt8(ascii: "n")])
            case 0x0D: out.append(contentsOf: [92, UInt8(ascii: "r")])
            case 0x09: out.append(contentsOf: [92, UInt8(ascii: "t")])
            case 0..<0x20:
                let hex = Array("0123456789abcdef".utf8)
                out.append(contentsOf: [92, UInt8(ascii: "u"), 48, 48, hex[Int(byte >> 4)], hex[Int(byte & 15)]])
            default: out.append(byte)
            }
        }
        out.append(UInt8(ascii: "\""))
    }
}

// MARK: - Parsing

public enum JSONParseError: Error, Sendable, Equatable {
    case invalid(at: Int)
    case tooDeep
}

extension JSONValue {
    /// The deepest nesting a parsed value may have. Sync values are shallow; the limit keeps a hostile or damaged
    /// file from exhausting the stack.
    public static let maxDepth = 64

    /// Parses strict JSON (RFC 8259) with nothing but whitespace around the value.
    public init(parsing data: Data) throws {
        var parser = Parser(bytes: [UInt8](data))
        self = try parser.parseDocument()
    }

    public init(parsing text: String) throws { try self.init(parsing: Data(text.utf8)) }

    struct Parser {
        let bytes: [UInt8]
        var at = 0

        mutating func parseDocument() throws -> JSONValue {
            skipSpace()
            let value = try parseValue(depth: 0)
            skipSpace()
            guard at == bytes.count else { throw JSONParseError.invalid(at: at) }
            return value
        }

        mutating func skipSpace() {
            while at < bytes.count {
                switch bytes[at] {
                case 0x20, 0x09, 0x0A, 0x0D: at += 1
                default: return
                }
            }
        }

        func fail() -> JSONParseError { .invalid(at: at) }

        mutating func expect(_ word: String) throws {
            let w = Array(word.utf8)
            guard at + w.count <= bytes.count, Array(bytes[at..<at + w.count]) == w else { throw fail() }
            at += w.count
        }

        mutating func parseValue(depth: Int) throws -> JSONValue {
            guard depth < JSONValue.maxDepth else { throw JSONParseError.tooDeep }
            guard at < bytes.count else { throw fail() }
            switch bytes[at] {
            case UInt8(ascii: "n"): try expect("null"); return .null
            case UInt8(ascii: "t"): try expect("true"); return .bool(true)
            case UInt8(ascii: "f"): try expect("false"); return .bool(false)
            case UInt8(ascii: "\""): return .string(try parseString())
            case UInt8(ascii: "["):
                at += 1
                var items: [JSONValue] = []
                skipSpace()
                if at < bytes.count, bytes[at] == UInt8(ascii: "]") { at += 1; return .array(items) }
                while true {
                    skipSpace()
                    items.append(try parseValue(depth: depth + 1))
                    skipSpace()
                    guard at < bytes.count else { throw fail() }
                    if bytes[at] == UInt8(ascii: ",") { at += 1; continue }
                    if bytes[at] == UInt8(ascii: "]") { at += 1; return .array(items) }
                    throw fail()
                }
            case UInt8(ascii: "{"):
                at += 1
                var fields: [String: JSONValue] = [:]
                skipSpace()
                if at < bytes.count, bytes[at] == UInt8(ascii: "}") { at += 1; return .object(fields) }
                while true {
                    skipSpace()
                    guard at < bytes.count, bytes[at] == UInt8(ascii: "\"") else { throw fail() }
                    let key = try parseString()
                    skipSpace()
                    guard at < bytes.count, bytes[at] == UInt8(ascii: ":") else { throw fail() }
                    at += 1
                    skipSpace()
                    // A repeated key is ambiguous, so it is refused rather than guessed.
                    guard fields[key] == nil else { throw fail() }
                    fields[key] = try parseValue(depth: depth + 1)
                    skipSpace()
                    guard at < bytes.count else { throw fail() }
                    if bytes[at] == UInt8(ascii: ",") { at += 1; continue }
                    if bytes[at] == UInt8(ascii: "}") { at += 1; return .object(fields) }
                    throw fail()
                }
            default: return try parseNumber()
            }
        }

        mutating func parseNumber() throws -> JSONValue {
            let start = at
            var integral = true
            if at < bytes.count, bytes[at] == UInt8(ascii: "-") { at += 1 }
            guard at < bytes.count, isDigit(bytes[at]) else { throw fail() }
            if bytes[at] == UInt8(ascii: "0") { at += 1 } else { while at < bytes.count, isDigit(bytes[at]) { at += 1 } }
            if at < bytes.count, bytes[at] == UInt8(ascii: ".") {
                integral = false
                at += 1
                guard at < bytes.count, isDigit(bytes[at]) else { throw fail() }
                while at < bytes.count, isDigit(bytes[at]) { at += 1 }
            }
            if at < bytes.count, bytes[at] == UInt8(ascii: "e") || bytes[at] == UInt8(ascii: "E") {
                integral = false
                at += 1
                if at < bytes.count, bytes[at] == UInt8(ascii: "+") || bytes[at] == UInt8(ascii: "-") { at += 1 }
                guard at < bytes.count, isDigit(bytes[at]) else { throw fail() }
                while at < bytes.count, isDigit(bytes[at]) { at += 1 }
            }
            let text = String(decoding: bytes[start..<at], as: UTF8.self)
            if integral, let i = Int64(text) { return .int(i) }
            guard let d = Double(text), d.isFinite else { throw JSONParseError.invalid(at: start) }
            return .double(d)
        }

        func isDigit(_ b: UInt8) -> Bool { b >= 48 && b <= 57 }

        mutating func parseString() throws -> String {
            at += 1
            var out = [UInt8]()
            while true {
                guard at < bytes.count else { throw fail() }
                let b = bytes[at]
                at += 1
                switch b {
                case UInt8(ascii: "\""):
                    // Invalid UTF-8 is refused, not repaired, so a damaged file never decodes as something else.
                    guard let s = String(validating: out, as: UTF8.self) else { throw fail() }
                    return s
                case UInt8(ascii: "\\"):
                    guard at < bytes.count else { throw fail() }
                    let e = bytes[at]
                    at += 1
                    switch e {
                    case UInt8(ascii: "\""): out.append(34)
                    case UInt8(ascii: "\\"): out.append(92)
                    case UInt8(ascii: "/"): out.append(47)
                    case UInt8(ascii: "b"): out.append(8)
                    case UInt8(ascii: "f"): out.append(12)
                    case UInt8(ascii: "n"): out.append(10)
                    case UInt8(ascii: "r"): out.append(13)
                    case UInt8(ascii: "t"): out.append(9)
                    case UInt8(ascii: "u"):
                        var scalar = try hex4()
                        if (0xD800..<0xDC00).contains(scalar) {
                            try expect("\\u")
                            let low = try hex4()
                            guard (0xDC00..<0xE000).contains(low) else { throw fail() }
                            scalar = 0x10000 + ((scalar - 0xD800) << 10) + (low - 0xDC00)
                        }
                        guard let u = Unicode.Scalar(scalar) else { throw fail() }
                        out.append(contentsOf: Array(String(Character(u)).utf8))
                    default: throw fail()
                    }
                case 0..<0x20: throw fail()
                default: out.append(b)
                }
            }
        }

        mutating func hex4() throws -> UInt32 {
            guard at + 4 <= bytes.count else { throw fail() }
            var v: UInt32 = 0
            for _ in 0..<4 {
                let b = bytes[at]
                at += 1
                let digit: UInt32
                switch b {
                case 48...57: digit = UInt32(b - 48)
                case 65...70: digit = UInt32(b - 55)
                case 97...102: digit = UInt32(b - 87)
                default: throw fail()
                }
                v = v << 4 | digit
            }
            return v
        }
    }
}

// MARK: - Typed values

extension JSONValue {
    /// The JSON of a `Codable` value. Dates are whole milliseconds since 1970, the way every v2 record stores them.
    public init(encoding value: some Encodable) throws {
        if let pos = value as? FilePos {
            self = try pos.encodedJSON()
            return
        }
        if let life = value as? BookLife {
            self = life.json
            return
        }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .custom { date, encoder in
            var c = encoder.singleValueContainer()
            try c.encode(Int64((date.timeIntervalSince1970 * 1000).rounded()))
        }
        self = try JSONValue(parsing: encoder.encode(value))
    }

    /// Decodes a `Codable` value from this JSON.
    public func decode<T: Decodable>(as type: T.Type = T.self) throws -> T {
        if T.self == FilePos.self {
            return try FilePos(parsing: self) as! T
        }
        if T.self == BookLife.self {
            guard let life = BookLife(json: self) else { throw RecordError.malformed("BookLife") }
            return life as! T
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let c = try decoder.singleValueContainer()
            return Date(timeIntervalSince1970: Double(try c.decode(Int64.self)) / 1000)
        }
        return try decoder.decode(T.self, from: canonicalData)
    }
}

extension JSONValue: Codable {
    public init(from decoder: any Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() { self = .null }
        else if let b = try? c.decode(Bool.self) { self = .bool(b) }
        else if let i = try? c.decode(Int64.self) { self = .int(i) }
        else if let d = try? c.decode(Double.self) { self = .double(d) }
        else if let s = try? c.decode(String.self) { self = .string(s) }
        else if let a = try? c.decode([JSONValue].self) { self = .array(a) }
        else { self = .object(try c.decode([String: JSONValue].self)) }
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .null: try c.encodeNil()
        case .bool(let b): try c.encode(b)
        case .int(let i): try c.encode(i)
        case .double(let d): try c.encode(d)
        case .string(let s): try c.encode(s)
        case .array(let a): try c.encode(a)
        case .object(let o): try c.encode(o)
        }
    }
}

extension JSONValue: ExpressibleByStringLiteral, ExpressibleByIntegerLiteral, ExpressibleByBooleanLiteral,
    ExpressibleByFloatLiteral, ExpressibleByNilLiteral, ExpressibleByArrayLiteral, ExpressibleByDictionaryLiteral {
    public init(stringLiteral value: String) { self = .string(value) }
    public init(integerLiteral value: Int64) { self = .int(value) }
    public init(booleanLiteral value: Bool) { self = .bool(value) }
    public init(floatLiteral value: Double) { self = .double(value) }
    public init(nilLiteral: ()) { self = .null }
    public init(arrayLiteral elements: JSONValue...) { self = .array(elements) }
    public init(dictionaryLiteral elements: (String, JSONValue)...) {
        self = .object(Dictionary(elements, uniquingKeysWith: { _, last in last }))
    }
}
