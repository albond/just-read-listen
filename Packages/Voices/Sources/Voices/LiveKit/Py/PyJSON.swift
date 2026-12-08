import Foundation

/// A JSON value that keeps its keys in the order they were written and encodes the way Python's `json.dumps`
/// does, so a request body can match the bytes a Python client sends.
///
/// `json.dumps(obj)` with no options (as aiohttp's `json=`, `ws.send_json` and most plugins use it): separators
/// `", "` and `": "`, `ensure_ascii=True`, floats as `repr(float)`, `NaN`/`Infinity` allowed. Other clients
/// (httpx 0.28 and later, for example) write compact separators without escaping non-ASCII; use `.compact`.
/// `JSONSerialization` and `JSONEncoder` produce neither form.
public indirect enum PyJSON: Sendable, Hashable {
    case null
    case bool(Bool)
    case int(Int)
    case float(Double)
    case string(String)
    case array([PyJSON])
    case object([(String, PyJSON)])

    public struct Style: Sendable, Hashable {
        public var itemSeparator: String
        public var keySeparator: String
        public var ensureASCII: Bool

        public init(itemSeparator: String, keySeparator: String, ensureASCII: Bool) {
            self.itemSeparator = itemSeparator
            self.keySeparator = keySeparator
            self.ensureASCII = ensureASCII
        }

        /// `json.dumps(obj)`.
        public static let python = Style(itemSeparator: ", ", keySeparator: ": ", ensureASCII: true)
        /// `json.dumps(obj, separators=(",", ":"), ensure_ascii=False)`.
        public static let compact = Style(itemSeparator: ",", keySeparator: ":", ensureASCII: false)
        /// `json.dumps(obj, separators=(",", ":"))`.
        public static let compactASCII = Style(itemSeparator: ",", keySeparator: ":", ensureASCII: true)
    }

    public func encoded(_ style: Style = .python) -> String {
        var out = ""
        write(into: &out, style)
        return out
    }

    public func data(_ style: Style = .python) -> Data { Data(encoded(style).utf8) }

    private func write(into out: inout String, _ style: Style) {
        switch self {
        case .null: out += "null"
        case .bool(let b): out += b ? "true" : "false"
        case .int(let i): out += String(i)
        case .float(let d):
            if d.isNaN { out += "NaN" } else if d.isInfinite { out += d < 0 ? "-Infinity" : "Infinity" } else { out += PyString.repr(d) }
        case .string(let s): Self.writeString(s, into: &out, ensureASCII: style.ensureASCII)
        case .array(let items):
            out += "["
            for (i, item) in items.enumerated() {
                if i > 0 { out += style.itemSeparator }
                item.write(into: &out, style)
            }
            out += "]"
        case .object(let pairs):
            out += "{"
            for (i, pair) in pairs.enumerated() {
                if i > 0 { out += style.itemSeparator }
                Self.writeString(pair.0, into: &out, ensureASCII: style.ensureASCII)
                out += style.keySeparator
                pair.1.write(into: &out, style)
            }
            out += "}"
        }
    }

    /// `json.encoder.py_encode_basestring_ascii` / `py_encode_basestring`.
    static func writeString(_ s: String, into out: inout String, ensureASCII: Bool) {
        out += "\""
        for c in s.unicodeScalars {
            switch c {
            case "\\": out += "\\\\"
            case "\"": out += "\\\""
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            case "\u{08}": out += "\\b"
            case "\u{0C}": out += "\\f"
            default:
                if c.value < 0x20 {
                    out += String(format: "\\u%04x", c.value)
                } else if ensureASCII && c.value > 0x7E {
                    // ESCAPE_ASCII is `[^\ -~]`, so DEL (0x7F) is escaped too.
                    if c.value >= 0x10000 {
                        let v = c.value - 0x10000
                        out += String(format: "\\u%04x\\u%04x", 0xD800 | (v >> 10), 0xDC00 | (v & 0x3FF))
                    } else {
                        out += String(format: "\\u%04x", c.value)
                    }
                } else {
                    out.unicodeScalars.append(c)
                }
            }
        }
        out += "\""
    }

    public static func == (lhs: PyJSON, rhs: PyJSON) -> Bool {
        switch (lhs, rhs) {
        case (.null, .null):
            return true
        case (.bool(let a), .bool(let b)):
            return a == b
        case (.int(let a), .int(let b)):
            return a == b
        case (.float(let a), .float(let b)):
            return (a.isNaN && b.isNaN) || a == b
        case (.string(let a), .string(let b)):
            return a == b
        case (.array(let a), .array(let b)):
            return a == b
        case (.object(let a), .object(let b)):
            guard a.count == b.count else { return false }
            return zip(a, b).allSatisfy { $0.0 == $1.0 && $0.1 == $1.1 }
        default:
            return false
        }
    }

    public func hash(into hasher: inout Hasher) {
        switch self {
        case .null:
            hasher.combine(0 as UInt8)
        case .bool(let b):
            hasher.combine(1 as UInt8)
            hasher.combine(b)
        case .int(let i):
            hasher.combine(2 as UInt8)
            hasher.combine(i)
        case .float(let d):
            hasher.combine(3 as UInt8)
            if d == 0 {
                hasher.combine(0.0)
            } else if d.isNaN {
                hasher.combine(UInt64.max)
            } else {
                hasher.combine(d)
            }
        case .string(let s):
            hasher.combine(4 as UInt8)
            hasher.combine(s)
        case .array(let items):
            hasher.combine(5 as UInt8)
            hasher.combine(items)
        case .object(let pairs):
            hasher.combine(6 as UInt8)
            hasher.combine(pairs.count)
            for (key, value) in pairs {
                hasher.combine(key)
                hasher.combine(value)
            }
        }
    }
}

extension PyJSON: ExpressibleByStringLiteral, ExpressibleByIntegerLiteral, ExpressibleByBooleanLiteral,
    ExpressibleByFloatLiteral, ExpressibleByArrayLiteral, ExpressibleByNilLiteral {
    public init(stringLiteral value: String) { self = .string(value) }
    public init(integerLiteral value: Int) { self = .int(value) }
    public init(booleanLiteral value: Bool) { self = .bool(value) }
    public init(floatLiteral value: Double) { self = .float(value) }
    public init(arrayLiteral elements: PyJSON...) { self = .array(elements) }
    public init(nilLiteral: ()) { self = .null }
}

public extension PyJSON {
    /// Reads JSON text into a value that keeps the key order of the text, for tests and for providers whose
    /// answers are compared field by field.
    static func parse(_ data: Data) throws -> PyJSON {
        var parser = Parser(bytes: Array(data))
        parser.skipSpace()
        let value = try parser.value()
        parser.skipSpace()
        guard parser.index == parser.bytes.count else { throw Parser.Failure.trailing }
        return value
    }

    subscript(key: String) -> PyJSON? {
        if case .object(let pairs) = self { return pairs.first { $0.0 == key }?.1 }
        return nil
    }

    var string: String? { if case .string(let s) = self { s } else { nil } }
    var double: Double? {
        switch self {
        case .int(let i): Double(i)
        case .float(let d): d
        default: nil
        }
    }
    var arrayValue: [PyJSON]? { if case .array(let a) = self { a } else { nil } }
}

private struct Parser {
    static let maxDepth = 128
    enum Failure: Error { case unexpected(Int), trailing, tooDeep(Int) }
    let bytes: [UInt8]
    var index = 0

    mutating func skipSpace() {
        while index < bytes.count, [0x20, 0x09, 0x0A, 0x0D].contains(bytes[index]) { index += 1 }
    }

    mutating func value(depth: Int = 0) throws -> PyJSON {
        guard index < bytes.count else { throw Failure.unexpected(index) }
        switch bytes[index] {
        case UInt8(ascii: "{"):
            guard depth < Self.maxDepth else { throw Failure.tooDeep(index) }
            index += 1
            var pairs: [(String, PyJSON)] = []
            skipSpace()
            if index < bytes.count, bytes[index] == UInt8(ascii: "}") { index += 1; return .object(pairs) }
            while true {
                skipSpace()
                guard case .string(let key) = try value(depth: depth + 1) else { throw Failure.unexpected(index) }
                skipSpace()
                try expect(":")
                skipSpace()
                pairs.append((key, try value(depth: depth + 1)))
                skipSpace()
                if try separator("}") { return .object(pairs) }
            }
        case UInt8(ascii: "["):
            guard depth < Self.maxDepth else { throw Failure.tooDeep(index) }
            index += 1
            var items: [PyJSON] = []
            skipSpace()
            if index < bytes.count, bytes[index] == UInt8(ascii: "]") { index += 1; return .array(items) }
            while true {
                skipSpace()
                items.append(try value(depth: depth + 1))
                skipSpace()
                if try separator("]") { return .array(items) }
            }
        case UInt8(ascii: "\""):
            return .string(try string())
        case UInt8(ascii: "t"): try literal("true"); return .bool(true)
        case UInt8(ascii: "f"): try literal("false"); return .bool(false)
        case UInt8(ascii: "n"): try literal("null"); return .null
        default:
            return try number()
        }
    }

    mutating func expect(_ c: Character) throws {
        guard index < bytes.count, bytes[index] == c.asciiValue! else { throw Failure.unexpected(index) }
        index += 1
    }

    mutating func separator(_ close: Character) throws -> Bool {
        guard index < bytes.count else { throw Failure.unexpected(index) }
        if bytes[index] == UInt8(ascii: ",") { index += 1; return false }
        if bytes[index] == close.asciiValue! { index += 1; return true }
        throw Failure.unexpected(index)
    }

    mutating func literal(_ word: String) throws {
        let w = Array(word.utf8)
        guard index + w.count <= bytes.count, Array(bytes[index..<(index + w.count)]) == w else { throw Failure.unexpected(index) }
        index += w.count
    }

    mutating func number() throws -> PyJSON {
        let start = index
        var isFloat = false
        while index < bytes.count {
            let b = bytes[index]
            if (b >= 0x30 && b <= 0x39) || b == UInt8(ascii: "-") || b == UInt8(ascii: "+") {
                index += 1
            } else if b == UInt8(ascii: ".") || b == UInt8(ascii: "e") || b == UInt8(ascii: "E") {
                isFloat = true
                index += 1
            } else {
                break
            }
        }
        guard index > start, let text = String(bytes: bytes[start..<index], encoding: .ascii) else { throw Failure.unexpected(start) }
        if !isFloat, let i = Int(text) { return .int(i) }
        guard let d = Double(text) else { throw Failure.unexpected(start) }
        return .float(d)
    }

    mutating func string() throws -> String {
        index += 1
        var scalars = String.UnicodeScalarView()
        var raw: [UInt8] = []
        func flushRaw() {
            if !raw.isEmpty { scalars.append(contentsOf: String(decoding: raw, as: UTF8.self).unicodeScalars); raw.removeAll() }
        }
        while index < bytes.count {
            let b = bytes[index]
            if b == UInt8(ascii: "\"") {
                index += 1
                flushRaw()
                return String(scalars)
            }
            if b == UInt8(ascii: "\\") {
                flushRaw()
                index += 1
                guard index < bytes.count else { break }
                let e = bytes[index]
                index += 1
                switch e {
                case UInt8(ascii: "n"): scalars.append("\n")
                case UInt8(ascii: "r"): scalars.append("\r")
                case UInt8(ascii: "t"): scalars.append("\t")
                case UInt8(ascii: "b"): scalars.append("\u{08}")
                case UInt8(ascii: "f"): scalars.append("\u{0C}")
                case UInt8(ascii: "u"):
                    var unit = try hex4()
                    if UTF16.isLeadSurrogate(UInt16(unit)), index + 1 < bytes.count, bytes[index] == UInt8(ascii: "\\"), bytes[index + 1] == UInt8(ascii: "u") {
                        let saved = index
                        index += 2
                        let low = try hex4()
                        if UTF16.isTrailSurrogate(UInt16(low)) {
                            unit = 0x10000 + ((unit - 0xD800) << 10) + (low - 0xDC00)
                        } else {
                            index = saved
                        }
                    }
                    scalars.append(Unicode.Scalar(unit) ?? "\u{FFFD}")
                default: scalars.append(Unicode.Scalar(e))
                }
            } else {
                raw.append(b)
                index += 1
            }
        }
        throw Failure.unexpected(index)
    }

    mutating func hex4() throws -> UInt32 {
        guard index + 4 <= bytes.count, let text = String(bytes: bytes[index..<(index + 4)], encoding: .ascii),
              let v = UInt32(text, radix: 16) else { throw Failure.unexpected(index) }
        index += 4
        return v
    }
}
