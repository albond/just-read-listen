import Foundation

// Ops and registers of sync format 2, and the keys they live under.

/// One edit: register `k` set to `v` (`.null` clears it) at clock `t`, as op number `s` of the device that made it.
/// On the wire it is the JSON array `[s, "t13", "key", value]`; the device is known from the file it came in.
public struct Op: Sendable, Hashable {
    public var s: UInt64
    public var t: HLC
    public var k: String
    public var v: JSONValue

    public init(s: UInt64, t: HLC, k: String, v: JSONValue) {
        self.s = s
        self.t = t
        self.k = k
        self.v = v
    }

    public var json: JSONValue { .array([.int(Int64(bitPattern: s)), .string(t.text), .string(k), v]) }

    public init(json: JSONValue) throws {
        guard case .array(let a) = json, a.count == 4, case .int(let s) = a[0], s > 0,
              case .string(let t) = a[1], let hlc = HLC(text: t),
              case .string(let k) = a[2], SyncKey.isValid(k)
        else { throw RecordError.malformed("op") }
        self.init(s: UInt64(s), t: hlc, k: k, v: a[3])
    }
}

/// The value of one key with the op that last set it.
public struct Reg: Sendable, Hashable {
    public var v: JSONValue
    public var t: HLC
    public var d: Dev
    public var s: UInt64

    public init(v: JSONValue, t: HLC, d: Dev, s: UInt64) {
        self.v = v
        self.t = t
        self.d = d
        self.s = s
    }

    public var dot: Dot { Dot(d, s) }

    /// The total order of edits: by clock, then device. Two different ops cannot share both, since a device's
    /// clock never repeats; the sequence number and the value are compared after them only so that even a damaged
    /// pair has one answer on every device.
    public func isNewer(than other: Reg) -> Bool {
        if t != other.t { return t > other.t }
        if d != other.d { return d > other.d }
        if s != other.s { return s > other.s }
        let a = v.canonicalData, b = other.v.canonicalData
        return b.lexicographicallyPrecedes(a)
    }
}

public enum RecordError: Error, Sendable, Equatable {
    case malformed(String)
}

/// The keys of the replicated state. Book, file, mark and replacement ids are upper-case UUID text.
public enum SyncKey {
    public static func life(_ b: UUID) -> String { "b.\(b.uuidString).life" }
    public static func meta(_ b: UUID) -> String { "b.\(b.uuidString).meta" }
    public static func series(_ b: UUID) -> String { "b.\(b.uuidString).ser" }
    public static func cover(_ b: UUID) -> String { "b.\(b.uuidString).cov" }
    public static func status(_ b: UUID) -> String { "b.\(b.uuidString).st" }
    public static func options(_ b: UUID) -> String { "b.\(b.uuidString).opt" }
    /// How a book of pages with text is shown, Original or Adapted (`PageSettings.layout`). A key of its own, not a
    /// field of `opt`: builds before it never write it, so their edits of `opt` cannot drop the choice.
    public static func pageLayout(_ b: UUID) -> String { "b.\(b.uuidString).pl" }
    /// The page settings build 5ed301a0 does not know (`PageSettings.newerFields`), beside `pg` in `opt`: that build
    /// writes `opt` back with only the fields it knows, and never writes this key, so its edits cannot drop them.
    public static func pageSettings(_ b: UUID) -> String { "b.\(b.uuidString).pgs" }
    public static func replacement(_ b: UUID, _ r: UUID) -> String { "b.\(b.uuidString).r.\(r.uuidString)" }
    public static func position(_ b: UUID, _ dev: Dev) -> String { "b.\(b.uuidString).p.\(dev.text)" }
    /// The furthest place `dev` has reached in the book; it only ever grows.
    public static func furthest(_ b: UUID, _ dev: Dev) -> String { "b.\(b.uuidString).far.\(dev.text)" }
    /// A legacy per-device jump-history register.
    public static func history(_ b: UUID, _ dev: Dev) -> String { "b.\(b.uuidString).ph.\(dev.text)" }
    public static func blob(_ f: UUID) -> String { "f.\(f.uuidString).blob" }
    public static func fileBook(_ f: UUID) -> String { "f.\(f.uuidString).book" }
    public static func order(_ f: UUID) -> String { "f.\(f.uuidString).ord" }
    public static func hidden(_ f: UUID) -> String { "f.\(f.uuidString).hide" }
    public static func titles(_ f: UUID) -> String { "f.\(f.uuidString).ttl" }
    public static func fileOptions(_ f: UUID) -> String { "f.\(f.uuidString).opt" }
    public static func mark(_ b: UUID, _ m: UUID) -> String { "m.\(b.uuidString).\(m.uuidString)" }
    public static func setting(_ name: String) -> String { "s.\(name)" }
    /// "Forget device": the device's head and presence no longer count, up to the op number it had reached.
    public static func forgot(_ dev: Dev) -> String { "s.forgot.\(dev.text)" }
    /// The device a "forget device" setting names, or nil for any other setting.
    public static func forgotten(inSetting name: String) -> Dev? {
        guard name.hasPrefix("forgot.") else { return nil }
        let text = String(name.dropFirst(7))
        guard let dev = Dev(text), dev.text == text else { return nil }
        return dev
    }
    public static let filesLocation = "L.files"
    /// The files rule (`FileRule`). Written only at the rule level (`Head.ruleLevel`).
    public static let fileRule = "L.rule"
    /// A book pinned in storage for every device (`BookPin`). Written only at the rule level (`Head.ruleLevel`).
    public static func pin(_ b: UUID) -> String { "b.\(b.uuidString).keep" }
    public static func stored(_ sha: String, _ place: String) -> String { "x.\(sha).\(place)" }
    public static func stats(_ dev: Dev, _ period: String) -> String { "t.\(dev.text).\(period)" }
    /// The release intent of the copy of a blob at a place: `rel.<sha>.<place>`, the place's `:`
    /// written as `-`, as a key of a build that does not know it keeps only letters, digits, `.`, `_` and `-`.
    /// Written only at the holder level (`Head.holdLevel`).
    public static func release(_ sha: String, _ place: String) -> String {
        "rel.\(sha).\(place.replacingOccurrences(of: ":", with: "-"))"
    }
    /// The place a release key's last part names.
    static func releasePlace(_ part: String) -> String {
        part.hasPrefix("files-") ? "files:" + part.dropFirst(6) : part
    }

    /// The longest key accepted from a file.
    public static let maxLength = 256

    /// What a key names, read back from its text.
    public enum Parsed: Sendable, Hashable {
        case book(UUID, field: String)
        case replacement(UUID, UUID)
        case position(UUID, Dev)
        case furthest(UUID, Dev)
        case history(UUID, Dev)
        case file(UUID, field: String)
        case mark(UUID, UUID)
        case setting(String)
        case filesLocation
        /// The files rule (`fileRule`).
        case fileRule
        /// A book's pin in storage (`pin(_:)`). Not a field of the book: it never reaches the shelf.
        case pin(UUID)
        case stored(sha: String, place: String)
        case stats(Dev, period: String)
        /// A release intent of the copy of a blob at a place (`release(_:_:)`).
        case release(sha: String, place: String)
        /// A well-formed key this build does not know, written by a newer one: its register is stored, merged,
        /// compacted and carried like any other, and never put on the shelf.
        case unknown
    }

    public static let bookFields: Set<String> = ["life", "meta", "ser", "cov", "st", "opt", "pl", "pgs"]
    public static let fileFields: Set<String> = ["blob", "book", "ord", "hide", "ttl", "opt"]

    /// What a key names; `.unknown` for a well-formed key this build does not know, nil for one that is not a key.
    public static func parse(_ key: String) -> Parsed? {
        guard !key.isEmpty, key.utf8.count <= maxLength else { return nil }
        if let known = parseKnown(key) { return known }
        return isWellFormed(key) ? .unknown : nil
    }

    /// The characters of any key, whatever it names: letters, digits, `.`, `_` and `-`.
    static func isWellFormed(_ key: String) -> Bool {
        key.utf8.allSatisfy { c in
            (c >= UInt8(ascii: "a") && c <= UInt8(ascii: "z")) || (c >= UInt8(ascii: "A") && c <= UInt8(ascii: "Z"))
                || (c >= UInt8(ascii: "0") && c <= UInt8(ascii: "9"))
                || c == UInt8(ascii: ".") || c == UInt8(ascii: "_") || c == UInt8(ascii: "-")
        }
    }

    private static func parseKnown(_ key: String) -> Parsed? {
        let parts = key.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
        switch parts[0] {
        case "b":
            guard parts.count >= 3, let b = UUID(uuidString: parts[1]), b.uuidString == parts[1] else { return nil }
            if parts.count == 3, bookFields.contains(parts[2]) { return .book(b, field: parts[2]) }
            if parts.count == 3, parts[2] == "keep" { return .pin(b) }
            guard parts.count == 4 else { return nil }
            switch parts[2] {
            case "r":
                guard let r = UUID(uuidString: parts[3]), r.uuidString == parts[3] else { return nil }
                return .replacement(b, r)
            case "p", "far", "ph":
                guard let d = Dev(parts[3]), d.text == parts[3] else { return nil }
                switch parts[2] {
                case "p": return .position(b, d)
                case "far": return .furthest(b, d)
                default: return .history(b, d)
                }
            default: return nil
            }
        case "f":
            guard parts.count == 3, let f = UUID(uuidString: parts[1]), f.uuidString == parts[1],
                  fileFields.contains(parts[2]) else { return nil }
            return .file(f, field: parts[2])
        case "m":
            guard parts.count == 3, let b = UUID(uuidString: parts[1]), b.uuidString == parts[1],
                  let m = UUID(uuidString: parts[2]), m.uuidString == parts[2] else { return nil }
            return .mark(b, m)
        case "s":
            let name = String(key.dropFirst(2))
            guard parts.count >= 2, !name.isEmpty else { return nil }
            return .setting(name)
        case "L":
            return key == filesLocation ? .filesLocation : key == fileRule ? .fileRule : nil
        case "x":
            guard parts.count == 3, !parts[1].isEmpty, !parts[2].isEmpty else { return nil }
            return .stored(sha: parts[1], place: parts[2])
        case "rel":
            guard parts.count == 3, BlobName.isSHA(parts[1]), !parts[2].isEmpty, isWellFormed(key) else { return nil }
            return .release(sha: parts[1], place: releasePlace(parts[2]))
        case "t":
            guard parts.count == 3, let d = Dev(parts[1]), d.text == parts[1],
                  parts[2].count == 6 || parts[2].count == 8, parts[2].allSatisfy(\.isASCII), parts[2].allSatisfy(\.isNumber)
            else { return nil }
            return .stats(d, period: parts[2])
        default: return nil
        }
    }

    public static func isValid(_ key: String) -> Bool { parse(key) != nil }

    /// The book a key belongs to directly (`b.<B>.*` and `m.<B>.*`).
    public static func book(of key: String) -> UUID? {
        switch parse(key) {
        case .book(let b, _), .replacement(let b, _), .position(let b, _), .furthest(let b, _), .history(let b, _), .mark(let b, _): b
        default: nil
        }
    }

    /// The file a key belongs to (`f.<F>.*`).
    public static func file(of key: String) -> UUID? {
        if case .file(let f, _) = parse(key) { f } else { nil }
    }

    /// Keys whose cleared (`null`) registers the compactor may drop once nobody can still hold an older value:
    /// marks, text replacements, settings, durable-copy records, and folded stats days. A book's `life` is never
    /// dropped.
    public static func isPurgeableWhenNull(_ key: String) -> Bool {
        switch parse(key) {
        case .mark, .replacement, .setting, .stored, .stats, .release: true
        default: false
        }
    }
}
