import Foundation

// Typed forms of the register values the sync core itself reasons about. Dates are whole milliseconds since 1970
// on the wire. Registers it only carries (meta, covers, layout details, settings) stay plain JSON here and are
// typed by the projection.

/// `b.<B>.life`: whether a book is on the shelf, in the trash, gone for good, or merged into another book.
public struct BookLife: Codable, Sendable, Hashable {
    public enum State: String, Codable, Sendable { case live, trash, gone, into }
    public var s: State
    public var to: UUID?
    public var at: Date

    public init(_ s: State, to: UUID? = nil, at: Date) {
        self.s = s
        self.to = to
        self.at = at
    }

    /// Reads the register's value directly, as `decode(as:)` would, without a JSON decoder: the derivations read
    /// every book's life on each pass.
    public init?(json: JSONValue) {
        guard case .object(let o) = json, let state = o["s"]?.string.flatMap(State.init(rawValue:)), case .int(let ms)? = o["at"]
        else { return nil }
        var to: UUID?
        if let t = o["to"], !t.isNull {
            guard let id = t.string.flatMap(UUID.init(uuidString:)) else { return nil }
            to = id
        }
        guard o.keys.allSatisfy({ ["s", "to", "at"].contains($0) }) else { return nil }
        self.init(state, to: to, at: Date(timeIntervalSince1970: Double(ms) / 1000))
    }

    /// Encodes the register's value directly without `JSONEncoder`.
    public var json: JSONValue {
        var o: [String: JSONValue] = ["s": .string(s.rawValue), "at": .date(at)]
        if let to { o["to"] = .string(to.uuidString) }
        return .object(o)
    }
}

/// How a reading place was reached. Reading goes forward, so a place reached by plain reading that is behind
/// another device's place does not pull the book back; an explicit jump does.
public enum PlaceMove: String, Codable, Sendable, Hashable {
    /// Sequential reading or listening.
    case read
    /// Contents, search, a bookmark, the scroll bar, or a big jump back.
    case jump
}

/// A reading place inside one file of a book, so that it survives regrouping of the book's files.
public struct FilePos: Codable, Sendable, Hashable {
    /// The file.
    public var f: UUID
    /// The chapter within the file.
    public var c: Int
    /// The block within the chapter.
    public var k: Int
    /// The fraction of the chapter.
    public var x: Double
    /// The character offset, when known.
    public var o: Int?
    /// The fraction of the whole book, used when the file is no longer part of the book.
    public var bf: Double
    /// A short snippet of the text (at most 48 characters).
    public var sn: String
    /// The chapter title (at most 48 characters).
    public var ct: String
    /// When it was last read, as the user sees it.
    public var lr: Date
    /// How it was reached; a missing value means `read`.
    public var h: PlaceMove?
    /// The exact character from the start of the chapter text (`ReadingPosition.char`), when known. Peers that
    /// predate it ignore it; it is written only when set, so places without it keep their bytes.
    public var ci: Int?
    /// The counted seconds of the reading session that made this place real (`RealReading`); present = published
    /// by the reading rule. Present without `rt`, the place is not real: it was published only because this
    /// device had no real place of the book yet.
    public var rs: Int?
    /// When the real place was reached, as clock text (`HLC.text`): the order other devices compare with their
    /// own last real reading. The register's own clock moves when only `u` changes.
    public var rt: String?
    /// When the session began, as clock text: the scope of "Stay here".
    public var ss: String?
    /// While this device reads the book aloud: when the voice started, as clock text. The other devices offer
    /// "Listen here", and a device whose voice started earlier in the same book pauses (one voice per book).
    /// Old builds ignore it.
    public var al: String?
    /// The latest place that did not pass the reading rule (a glance, a stray turn, minutes listened past the sleep
    /// timer), without its own `u`, `rs`, `rt` or `ss`. Excluded from offers, projection and the
    /// furthest position. Old builds ignore these fields.
    public var u: FilePos? {
        get { unreal?.value }
        set { unreal = newValue.map { Unreal(value: $0.plain) } }
    }
    private var unreal: Unreal?

    /// A box for `u`: a struct cannot hold itself.
    private final class Unreal: Codable, Sendable, Hashable {
        let value: FilePos
        init(value: FilePos) { self.value = value }
        required init(from decoder: any Decoder) throws { value = try FilePos(from: decoder) }
        func encode(to encoder: any Encoder) throws { try value.encode(to: encoder) }
        static func == (a: Unreal, b: Unreal) -> Bool { a.value == b.value }
        func hash(into hasher: inout Hasher) { hasher.combine(value) }
    }

    private enum CodingKeys: String, CodingKey {
        case f, c, k, x, o, bf, sn, ct, lr, h, ci, rs, rt, ss, al
        case unreal = "u"
    }

    /// Whether the place may be offered, projected and counted: a place from a build before the reading rule (no
    /// `rs`), or one the rule made real (`rt`).
    public var isReal: Bool { rs == nil || rt != nil }

    /// When the place became real, for the order between devices: `rt`, or for places without it the time read.
    public var realAt: Date {
        if let rt, let clock = HLC(text: rt) { return Date(timeIntervalSince1970: Double(clock.ms) / 1000) }
        return lr
    }

    /// The place alone, without the reading rule's fields.
    public var plain: FilePos {
        var p = self
        p.rs = nil
        p.rt = nil
        p.ss = nil
        p.al = nil
        p.unreal = nil
        return p
    }

    /// Whether two places name the same spot of the text (ignoring when and how they were reached).
    public func sameSpot(_ other: FilePos) -> Bool {
        guard f == other.f, c == other.c else { return false }
        if let a = ci, let b = other.ci { return a == b }
        return k == other.k && o == other.o && abs(x - other.x) < 0.0005
    }

    public init(f: UUID, c: Int, k: Int, x: Double, o: Int? = nil, bf: Double, sn: String = "", ct: String = "",
                lr: Date, h: PlaceMove? = nil, ci: Int? = nil) {
        self.f = f
        self.c = c
        self.k = k
        self.x = x
        self.o = o
        self.bf = bf
        self.sn = String(sn.prefix(48))
        self.ct = String(ct.prefix(48))
        self.lr = lr
        self.h = h
        self.ci = ci
    }

    public var move: PlaceMove { h ?? .read }

    private static func jsonNumber(_ d: Double) -> JSONValue {
        if d.isFinite, d.rounded(.towardZero) == d, abs(d) <= 9_007_199_254_740_992 {
            return .int(Int64(d))
        }
        return .double(d)
    }

    /// Direct JSON representation matching `JSONEncoder` wire form (`0` and `1` as `.int`, optionals omitted when nil).
    public var json: JSONValue {
        var fields: [String: JSONValue] = [
            "f": .string(f.uuidString),
            "c": .int(Int64(c)),
            "k": .int(Int64(k)),
            "x": Self.jsonNumber(x),
            "bf": Self.jsonNumber(bf),
            "sn": .string(sn),
            "ct": .string(ct),
            "lr": .date(lr),
        ]
        if let o { fields["o"] = .int(Int64(o)) }
        if let h { fields["h"] = .string(h.rawValue) }
        if let ci { fields["ci"] = .int(Int64(ci)) }
        if let rs { fields["rs"] = .int(Int64(rs)) }
        if let rt { fields["rt"] = .string(rt) }
        if let ss { fields["ss"] = .string(ss) }
        if let al { fields["al"] = .string(al) }
        if let u, let value = u.jsonOrNil { fields["u"] = value }
        return .object(fields)
    }

    /// Direct JSON representation, or nil if floating-point fields are non-finite.
    public var jsonOrNil: JSONValue? {
        guard x.isFinite, bf.isFinite else { return nil }
        return json
    }

    /// Direct JSON representation throwing when floating-point fields are non-finite.
    public func encodedJSON() throws -> JSONValue {
        guard let value = jsonOrNil else { throw RecordError.malformed("FilePos.float") }
        return value
    }

    /// Decodes a `FilePos` directly from `JSONValue` without `JSONDecoder`.
    public init?(json: JSONValue) {
        guard case .object(let fields) = json,
              let fileText = fields["f"]?.string, let file = UUID(uuidString: fileText),
              case .int(let c64)? = fields["c"], let chapter = Int(exactly: c64),
              case .int(let k64)? = fields["k"], let block = Int(exactly: k64),
              let xVal = fields["x"]?.double, xVal.isFinite,
              let bfVal = fields["bf"]?.double, bfVal.isFinite,
              let snippet = fields["sn"]?.string,
              let chapterTitle = fields["ct"]?.string,
              case .int(let lrMs)? = fields["lr"]
        else { return nil }

        var offset: Int?
        if let ov = fields["o"], !ov.isNull {
            guard case .int(let o64) = ov, let parsed = Int(exactly: o64) else { return nil }
            offset = parsed
        }
        var move: PlaceMove?
        if let hv = fields["h"], !hv.isNull {
            guard let text = hv.string, let parsed = PlaceMove(rawValue: text) else { return nil }
            move = parsed
        }
        var charIndex: Int?
        if let civ = fields["ci"], !civ.isNull {
            guard case .int(let ci64) = civ, let parsed = Int(exactly: ci64) else { return nil }
            charIndex = parsed
        }

        self.f = file
        self.c = chapter
        self.k = block
        self.x = xVal
        self.o = offset
        self.bf = bfVal
        self.sn = snippet
        self.ct = chapterTitle
        self.lr = Date(timeIntervalSince1970: Double(lrMs) / 1000)
        self.h = move
        self.ci = charIndex
        // The reading rule's fields are read leniently: one that cannot be read is left out, never the place.
        if case .int(let rs64)? = fields["rs"] { rs = Int(exactly: rs64) }
        if let text = fields["rt"]?.string, HLC(text: text) != nil { rt = text }
        if let text = fields["ss"]?.string, HLC(text: text) != nil { ss = text }
        if let text = fields["al"]?.string, HLC(text: text) != nil { al = text }
        if let value = fields["u"], let place = FilePos(json: value) { u = place }
    }

    public init(parsing json: JSONValue) throws {
        guard let decoded = Self(json: json) else { throw RecordError.malformed("FilePos") }
        self = decoded
    }
}

/// `f.<F>.blob`: which bytes a file is. `h` is the SHA-256 in hex, or `"v1:<storedName>"` until the file is hashed.
public struct FileBlob: Codable, Sendable, Hashable {
    public var h: String
    public var x: String
    public var fmt: String
    public var n: String
    public var b: Int64
    public var ch: Int
    public var ad: Date

    public init(h: String, x: String, fmt: String, n: String, b: Int64, ch: Int, ad: Date) {
        self.h = h
        self.x = x
        self.fmt = fmt
        self.n = n
        self.b = b
        self.ch = ch
        self.ad = ad
    }
}

/// `b.<B>.opt`. A book of fixed pages that chose how its pages are shown also carries `pg`, the chosen fields of
/// its `PageSettings` (see `Projection.pageSettingsValue(_:)`); readers that do not know it ignore it.
public struct BookOptions: Codable, Sendable, Hashable {
    /// Kept apart from automatic merging.
    public var ap: Bool
    /// The layout of the files is set by hand.
    public var man: Bool

    public init(ap: Bool = false, man: Bool = false) {
        self.ap = ap
        self.man = man
    }
}
