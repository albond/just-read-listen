import Foundation

// Clocks and names of sync format 2: the hybrid logical clock that orders every edit, and the device id that
// breaks its ties.

/// Crockford base32, lower case. Its alphabet is in ASCII order, so fixed-width names sort like their numbers.
enum Base32 {
    static let alphabet = Array("0123456789abcdefghjkmnpqrstvwxyz".utf8)

    /// The value of each byte, 0xFF for none: upper case and the usual look-alikes (`o` for 0, `i` and `l` for 1)
    /// are accepted.
    static let values: [UInt8] = {
        var table = [UInt8](repeating: 0xFF, count: 256)
        for (i, c) in alphabet.enumerated() {
            table[Int(c)] = UInt8(i)
            if c >= 97 && c <= 122 { table[Int(c) - 32] = UInt8(i) }
        }
        for c in "oO" { table[Int(c.asciiValue!)] = 0 }
        for c in "iIlL" { table[Int(c.asciiValue!)] = 1 }
        return table
    }()

    /// The value of one character.
    static func digit(_ c: UInt8) -> UInt64? {
        let v = values[Int(c)]
        return v == 0xFF ? nil : UInt64(v)
    }

    /// `value` in exactly `width` characters, the most significant first.
    static func encode(_ value: UInt64, width: Int) -> String {
        var out = [UInt8](repeating: alphabet[0], count: width)
        var v = value
        for i in stride(from: width - 1, through: 0, by: -1) {
            out[i] = alphabet[Int(v & 31)]
            v >>= 5
        }
        return String(decoding: out, as: UTF8.self)
    }

    /// The value of a name of exactly `width` characters, or nil if it is not one or does not fit in `bits`.
    static func decode(_ text: String, width: Int, bits: Int) -> UInt64? {
        let bytes = Array(text.utf8)
        guard bytes.count == width else { return nil }
        var v: UInt64 = 0
        var high: UInt64 = 0
        for b in bytes {
            guard let d = digit(b) else { return nil }
            high = (high << 5) | (v >> 59)
            v = (v << 5) | d
        }
        guard high == 0, bits >= 64 || v >> UInt64(bits) == 0 else { return nil }
        return v
    }
}

/// A hybrid logical clock value: 48 bits of Unix milliseconds and a 16-bit counter for events in the same
/// millisecond. The text form is 13 characters of base32, so names that carry it sort by time.
public struct HLC: Sendable, Hashable, Comparable, Codable, CustomStringConvertible {
    public var raw: UInt64

    public init(raw: UInt64) { self.raw = raw }
    public init(ms: UInt64, counter: UInt16) { raw = (ms & Self.msMask) << 16 | UInt64(counter) }

    public static let zero = HLC(raw: 0)
    static let msMask: UInt64 = (1 << 48) - 1

    public var ms: UInt64 { raw >> 16 }
    public var counter: UInt16 { UInt16(truncatingIfNeeded: raw) }

    public static func < (a: HLC, b: HLC) -> Bool { a.raw < b.raw }

    public var text: String { Base32.encode(raw, width: 13) }
    public init?(text: String) {
        guard let raw = Base32.decode(text, width: 13, bits: 64) else { return nil }
        self.raw = raw
    }

    public var description: String { text }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.singleValueContainer()
        guard let value = HLC(text: try c.decode(String.self)) else {
            throw DecodingError.dataCorruptedError(in: c, debugDescription: "Not a clock value.")
        }
        self = value
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.singleValueContainer()
        try c.encode(text)
    }
}

/// The clock one device keeps. It never runs backwards, and it never clamps a value it receives: a clamped clock
/// could order a causally later edit before an earlier one.
public struct HybridClock: Sendable, Hashable, Codable {
    public private(set) var last: HLC

    /// How far ahead of the wall clock a received value may be before it is worth a diagnostic.
    public static let skewWarning: UInt64 = 24 * 3600 * 1000

    public init(last: HLC = .zero) { self.last = last }

    /// A new value for a local event: later than every value seen so far.
    public mutating func tick(wallMs: UInt64) -> HLC {
        let wall = min(wallMs, HLC.msMask)
        if wall > last.ms {
            last = HLC(ms: wall, counter: 0)
        } else if last.counter == .max {
            last = HLC(ms: last.ms + 1, counter: 0)
        } else {
            last = HLC(ms: last.ms, counter: last.counter + 1)
        }
        return last
    }

    /// Takes in a value seen in another device's op. Returns true when that value is far ahead of the wall clock,
    /// for diagnostics only; the value is taken in either way.
    @discardableResult
    public mutating func receive(_ remote: HLC, wallMs: UInt64) -> Bool {
        if remote > last { last = remote }
        return remote.ms > wallMs &+ Self.skewWarning
    }

    public static func wallMs(_ date: Date = .now) -> UInt64 {
        UInt64(max(0, (date.timeIntervalSince1970 * 1000).rounded()))
    }
}

/// A device id: 10 characters of base32 (50 random bits). Ids compare as text, which is the same as by number.
public struct Dev: Sendable, Hashable, Comparable, Codable, CustomStringConvertible {
    public let text: String

    public init?(_ text: String) {
        guard let value = Base32.decode(text, width: 10, bits: 50) else { return nil }
        self.text = Base32.encode(value, width: 10)
    }

    public init(value: UInt64) { text = Base32.encode(value & ((1 << 50) - 1), width: 10) }

    public static func random() -> Dev { Dev(value: UInt64.random(in: 0..<(1 << 50))) }
    public static func random(using rng: inout some RandomNumberGenerator) -> Dev {
        Dev(value: UInt64.random(in: 0..<(1 << 50), using: &rng))
    }

    public static func < (a: Dev, b: Dev) -> Bool { a.text < b.text }
    public var description: String { text }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.singleValueContainer()
        guard let dev = Dev(try c.decode(String.self)) else {
            throw DecodingError.dataCorruptedError(in: c, debugDescription: "Not a device id.")
        }
        self = dev
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.singleValueContainer()
        try c.encode(text)
    }
}

/// One op's identity: the device that made it and its sequence number there.
public struct Dot: Sendable, Hashable, Codable {
    public var dev: Dev
    public var seq: UInt64
    public init(_ dev: Dev, _ seq: UInt64) { self.dev = dev; self.seq = seq }
}

/// A version vector: for each device, every op with `seq` up to the number that has not been superseded is
/// reflected.
public typealias VersionVector = [Dev: UInt64]

extension Dictionary where Key == Dev, Value == UInt64 {
    /// True when this vector has seen everything `other` has.
    public func dominates(_ other: VersionVector) -> Bool {
        other.allSatisfy { self[$0.key, default: 0] >= $0.value }
    }

    public func covers(_ dot: Dot) -> Bool { self[dot.dev, default: 0] >= dot.seq }
}
