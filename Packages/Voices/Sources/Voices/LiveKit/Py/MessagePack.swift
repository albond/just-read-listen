// Adapted from LiveKit Agents (https://github.com/livekit/agents), Apache License 2.0; modified.
// Source: livekit-plugins/livekit-plugins-fishaudio/livekit/plugins/fishaudio/tts.py, which sends
// `msgpack.packb(obj, use_bin_type=True)` and reads `msgpack.unpackb(data, raw=False)`. This is that encoding as
// msgpack-python's packer writes it, not LiveKit's own code.

import Foundation

/// A MessagePack value, keeping a map's key order.
public indirect enum MessagePack: Sendable, Hashable {
    case `nil`
    case bool(Bool)
    case int(Int64)
    case uint(UInt64)
    case double(Double)
    case string(String)
    case binary(Data)
    case array([MessagePack])
    case map([(MessagePack, MessagePack)])
    /// An extension type the decoder met; never written.
    case ext(Int8, Data)

    public enum Failure: Error, Sendable, Hashable { case truncated, unknownFormat(UInt8), badString, tooDeep }

    /// `msgpack.packb(obj, use_bin_type=True)`: the smallest integer form, floats as float64, `str 8` allowed,
    /// `bytes` as `bin`.
    public func packed() -> Data {
        var out = Data()
        write(into: &out)
        return out
    }

    /// A Python value as it would be packed: dict → map in order, list → array, str → str, None → nil.
    public init(_ json: PyJSON) {
        switch json {
        case .null: self = .nil
        case .bool(let b): self = .bool(b)
        case .int(let i): self = .int(Int64(i))
        case .float(let d): self = .double(d)
        case .string(let s): self = .string(s)
        case .array(let items): self = .array(items.map(MessagePack.init))
        case .object(let pairs): self = .map(pairs.map { (.string($0.0), MessagePack($0.1)) })
        }
    }

    private func write(into out: inout Data) {
        switch self {
        case .nil: out.append(0xC0)
        case .bool(let b): out.append(b ? 0xC3 : 0xC2)
        case .int(let i):
            if i >= 0 { Self.writeUnsigned(UInt64(i), into: &out) } else { Self.writeNegative(i, into: &out) }
        case .uint(let u): Self.writeUnsigned(u, into: &out)
        case .double(let d):
            out.append(0xCB)
            Self.append(d.bitPattern, bytes: 8, into: &out)
        case .string(let s):
            let bytes = Data(s.utf8)
            let n = bytes.count
            if n < 32 { out.append(0xA0 | UInt8(n)) }
            else if n <= 0xFF { out.append(0xD9); out.append(UInt8(n)) }
            else if n <= 0xFFFF { out.append(0xDA); Self.append(UInt64(n), bytes: 2, into: &out) }
            else { out.append(0xDB); Self.append(UInt64(n), bytes: 4, into: &out) }
            out.append(bytes)
        case .binary(let bytes):
            let n = bytes.count
            if n <= 0xFF { out.append(0xC4); out.append(UInt8(n)) }
            else if n <= 0xFFFF { out.append(0xC5); Self.append(UInt64(n), bytes: 2, into: &out) }
            else { out.append(0xC6); Self.append(UInt64(n), bytes: 4, into: &out) }
            out.append(bytes)
        case .array(let items):
            Self.writeHeader(items.count, fix: 0x90, sixteen: 0xDC, thirtyTwo: 0xDD, into: &out)
            for item in items { item.write(into: &out) }
        case .map(let pairs):
            Self.writeHeader(pairs.count, fix: 0x80, sixteen: 0xDE, thirtyTwo: 0xDF, into: &out)
            for (key, value) in pairs {
                key.write(into: &out)
                value.write(into: &out)
            }
        case .ext(let type, let data):
            let n = data.count
            if n <= 0xFF {
                out.append(0xC7)
                out.append(UInt8(n))
            } else if n <= 0xFFFF {
                out.append(0xC8)
                Self.append(UInt64(n), bytes: 2, into: &out)
            } else {
                out.append(0xC9)
                Self.append(UInt64(n), bytes: 4, into: &out)
            }
            out.append(UInt8(bitPattern: type))
            out.append(data)
        }
    }

    private static func writeHeader(_ n: Int, fix: UInt8, sixteen: UInt8, thirtyTwo: UInt8, into out: inout Data) {
        if n < 16 { out.append(fix | UInt8(n)) }
        else if n <= 0xFFFF { out.append(sixteen); append(UInt64(n), bytes: 2, into: &out) }
        else { out.append(thirtyTwo); append(UInt64(n), bytes: 4, into: &out) }
    }

    private static func writeUnsigned(_ u: UInt64, into out: inout Data) {
        if u < 0x80 { out.append(UInt8(u)) }
        else if u <= 0xFF { out.append(0xCC); out.append(UInt8(u)) }
        else if u <= 0xFFFF { out.append(0xCD); append(u, bytes: 2, into: &out) }
        else if u <= 0xFFFF_FFFF { out.append(0xCE); append(u, bytes: 4, into: &out) }
        else { out.append(0xCF); append(u, bytes: 8, into: &out) }
    }

    private static func writeNegative(_ i: Int64, into out: inout Data) {
        let bits = UInt64(bitPattern: i)
        if i >= -32 { out.append(UInt8(truncatingIfNeeded: bits)) }
        else if i >= -0x80 { out.append(0xD0); out.append(UInt8(truncatingIfNeeded: bits)) }
        else if i >= -0x8000 { out.append(0xD1); append(bits, bytes: 2, into: &out) }
        else if i >= -0x8000_0000 { out.append(0xD2); append(bits, bytes: 4, into: &out) }
        else { out.append(0xD3); append(bits, bytes: 8, into: &out) }
    }

    /// Big-endian, the low `bytes` bytes of `value`.
    private static func append(_ value: UInt64, bytes: Int, into out: inout Data) {
        for shift in stride(from: (bytes - 1) * 8, through: 0, by: -8) {
            out.append(UInt8(truncatingIfNeeded: value >> UInt64(shift)))
        }
    }

    // MARK: Reading

    /// `msgpack.unpackb(data, raw=False)`: one value; strings must be UTF-8.
    public static func unpack(_ data: Data) throws(Failure) -> MessagePack {
        var reader = Reader(bytes: [UInt8](data))
        return try reader.value()
    }

    /// The value under a string key of a map.
    public subscript(key: String) -> MessagePack? {
        guard case .map(let pairs) = self else { return nil }
        return pairs.first { $0.0 == .string(key) }?.1
    }

    public var stringValue: String? { if case .string(let s) = self { s } else { nil } }
    public var dataValue: Data? { if case .binary(let d) = self { d } else { nil } }

    /// Python's truthiness, as `if audio:` reads it.
    public var isTruthy: Bool {
        switch self {
        case .nil: false
        case .bool(let b): b
        case .int(let i): i != 0
        case .uint(let u): u != 0
        case .double(let d): d != 0
        case .string(let s): !s.isEmpty
        case .binary(let d): !d.isEmpty
        case .array(let a): !a.isEmpty
        case .map(let m): !m.isEmpty
        case .ext: true
        }
    }

    /// `str(value)` of the decoded Python object, for error bodies.
    public var pythonDescription: String {
        switch self {
        case .nil: "None"
        case .bool(let b): b ? "True" : "False"
        case .int(let i): String(i)
        case .uint(let u): String(u)
        case .double(let d): PyString.repr(d)
        case .string(let s): PyString.repr(s)
        case .binary(let d): "b'" + d.map { $0 >= 0x20 && $0 < 0x7F && $0 != 0x27 && $0 != 0x5C ? String(UnicodeScalar($0)) : String(format: "\\x%02x", $0) }.joined() + "'"
        case .array(let a): "[" + a.map(\.pythonDescription).joined(separator: ", ") + "]"
        case .map(let m): "{" + m.map { "\($0.0.pythonDescription): \($0.1.pythonDescription)" }.joined(separator: ", ") + "}"
        case .ext(let t, let d): "ExtType(code=\(t), data=\(MessagePack.binary(d).pythonDescription))"
        }
    }

    public static func == (lhs: MessagePack, rhs: MessagePack) -> Bool {
        switch (lhs, rhs) {
        case (.nil, .nil):
            return true
        case (.bool(let a), .bool(let b)):
            return a == b
        case (.int(let a), .int(let b)):
            return a == b
        case (.uint(let a), .uint(let b)):
            return a == b
        case (.int(let i), .uint(let u)), (.uint(let u), .int(let i)):
            return i >= 0 && UInt64(i) == u
        case (.double(let a), .double(let b)):
            return (a.isNaN && b.isNaN) || a == b
        case (.string(let a), .string(let b)):
            return a == b
        case (.binary(let a), .binary(let b)):
            return a == b
        case (.array(let a), .array(let b)):
            return a == b
        case (.map(let a), .map(let b)):
            guard a.count == b.count else { return false }
            return zip(a, b).allSatisfy { $0.0 == $1.0 && $0.1 == $1.1 }
        case (.ext(let ta, let da), .ext(let tb, let db)):
            return ta == tb && da == db
        default:
            return false
        }
    }

    public func hash(into hasher: inout Hasher) {
        switch self {
        case .nil:
            hasher.combine(0 as UInt8)
        case .bool(let b):
            hasher.combine(1 as UInt8)
            hasher.combine(b)
        case .int(let i):
            if i >= 0 {
                hasher.combine(2 as UInt8)
                hasher.combine(UInt64(i))
            } else {
                hasher.combine(3 as UInt8)
                hasher.combine(i)
            }
        case .uint(let u):
            hasher.combine(2 as UInt8)
            hasher.combine(u)
        case .double(let d):
            hasher.combine(4 as UInt8)
            if d == 0 {
                hasher.combine(0.0)
            } else if d.isNaN {
                hasher.combine(UInt64.max)
            } else {
                hasher.combine(d)
            }
        case .string(let s):
            hasher.combine(5 as UInt8)
            hasher.combine(s)
        case .binary(let d):
            hasher.combine(6 as UInt8)
            hasher.combine(d)
        case .array(let items):
            hasher.combine(7 as UInt8)
            hasher.combine(items)
        case .map(let pairs):
            hasher.combine(8 as UInt8)
            hasher.combine(pairs.count)
            for (key, value) in pairs {
                hasher.combine(key)
                hasher.combine(value)
            }
        case .ext(let type, let data):
            hasher.combine(9 as UInt8)
            hasher.combine(type)
            hasher.combine(data)
        }
    }

    private struct Reader {
        static let maxDepth = 128
        let bytes: [UInt8]
        var index = 0

        mutating func byte() throws(Failure) -> UInt8 {
            guard index < bytes.count else { throw .truncated }
            defer { index += 1 }
            return bytes[index]
        }

        mutating func take(_ n: Int) throws(Failure) -> [UInt8] {
            guard n >= 0, index + n <= bytes.count else { throw .truncated }
            defer { index += n }
            return Array(bytes[index..<(index + n)])
        }

        mutating func unsigned(_ n: Int) throws(Failure) -> UInt64 {
            try take(n).reduce(0) { $0 << 8 | UInt64($1) }
        }

        mutating func string(_ n: Int) throws(Failure) -> MessagePack {
            guard let s = String(bytes: try take(n), encoding: .utf8) else { throw .badString }
            return .string(s)
        }

        mutating func array(_ n: Int, depth: Int) throws(Failure) -> MessagePack {
            guard depth < Self.maxDepth else { throw .tooDeep }
            var items: [MessagePack] = []
            for _ in 0..<n { items.append(try value(depth: depth + 1)) }
            return .array(items)
        }

        mutating func map(_ n: Int, depth: Int) throws(Failure) -> MessagePack {
            guard depth < Self.maxDepth else { throw .tooDeep }
            var pairs: [(MessagePack, MessagePack)] = []
            for _ in 0..<n { pairs.append((try value(depth: depth + 1), try value(depth: depth + 1))) }
            return .map(pairs)
        }

        mutating func ext(_ n: Int) throws(Failure) -> MessagePack {
            let type = Int8(bitPattern: try byte())
            return .ext(type, Data(try take(n)))
        }

        mutating func value(depth: Int = 0) throws(Failure) -> MessagePack {
            let b = try byte()
            switch b {
            case 0x00...0x7F: return .int(Int64(b))
            case 0x80...0x8F: return try map(Int(b & 0x0F), depth: depth)
            case 0x90...0x9F: return try array(Int(b & 0x0F), depth: depth)
            case 0xA0...0xBF: return try string(Int(b & 0x1F))
            case 0xC0: return .nil
            case 0xC2: return .bool(false)
            case 0xC3: return .bool(true)
            case 0xC4: return .binary(Data(try take(Int(try unsigned(1)))))
            case 0xC5: return .binary(Data(try take(Int(try unsigned(2)))))
            case 0xC6: return .binary(Data(try take(Int(try unsigned(4)))))
            case 0xC7: return try ext(Int(try unsigned(1)))
            case 0xC8: return try ext(Int(try unsigned(2)))
            case 0xC9: return try ext(Int(try unsigned(4)))
            case 0xCA: return .double(Double(Float(bitPattern: UInt32(try unsigned(4)))))
            case 0xCB: return .double(Double(bitPattern: try unsigned(8)))
            case 0xCC: return .int(Int64(try unsigned(1)))
            case 0xCD: return .int(Int64(try unsigned(2)))
            case 0xCE: return .int(Int64(try unsigned(4)))
            case 0xCF:
                let u = try unsigned(8)
                return u <= UInt64(Int64.max) ? .int(Int64(u)) : .uint(u)
            case 0xD0: return .int(Int64(Int8(bitPattern: UInt8(try unsigned(1)))))
            case 0xD1: return .int(Int64(Int16(bitPattern: UInt16(try unsigned(2)))))
            case 0xD2: return .int(Int64(Int32(bitPattern: UInt32(try unsigned(4)))))
            case 0xD3: return .int(Int64(bitPattern: try unsigned(8)))
            case 0xD4: return try ext(1)
            case 0xD5: return try ext(2)
            case 0xD6: return try ext(4)
            case 0xD7: return try ext(8)
            case 0xD8: return try ext(16)
            case 0xD9: return try string(Int(try unsigned(1)))
            case 0xDA: return try string(Int(try unsigned(2)))
            case 0xDB: return try string(Int(try unsigned(4)))
            case 0xDC: return try array(Int(try unsigned(2)), depth: depth)
            case 0xDD: return try array(Int(try unsigned(4)), depth: depth)
            case 0xDE: return try map(Int(try unsigned(2)), depth: depth)
            case 0xDF: return try map(Int(try unsigned(4)), depth: depth)
            case 0xE0...0xFF: return .int(Int64(Int8(bitPattern: b)))
            default: throw .unknownFormat(b)
            }
        }
    }
}
