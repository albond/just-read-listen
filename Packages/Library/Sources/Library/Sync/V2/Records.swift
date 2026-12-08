import Compression
import Foundation

// The files of sync format 2 and their codecs. Every record is canonical JSON (keys sorted, integers exact, dates
// as whole milliseconds since 1970) inside the envelope, so one value always gives the same bytes. Decoding is
// strict: anything unexpected makes the file "not readable yet" rather than half-read.

/// `library.json`, plain JSON outside any envelope.
public struct LibraryInfo: Sendable, Hashable {
    public var format: Int
    public var minReader: Int
    public var library: UUID
    public var created: Date
    /// The library was made by migrating a library of format 1 in this folder, so the folders of format 1 here are
    /// its own and may be swept once nothing needs them (`sweepLegacy`). Absent in libraries made otherwise, or
    /// migrated by builds that did not say: their folders are never swept.
    public var fromFormat1 = false

    public init(format: Int = 2, minReader: Int = 2, library: UUID, created: Date, fromFormat1: Bool = false) {
        self.format = format
        self.minReader = minReader
        self.library = library
        self.created = Self.wholeMilliseconds(created)
        self.fromFormat1 = fromFormat1
    }

    static func wholeMilliseconds(_ date: Date) -> Date {
        Date(timeIntervalSince1970: (date.timeIntervalSince1970 * 1000).rounded() / 1000)
    }

    public var json: JSONValue {
        // Whole seconds from the formatter, milliseconds written by hand: the formatter truncates them.
        let ms = Int64((created.timeIntervalSince1970 * 1000).rounded())
        let q = ms >= 0 ? ms / 1000 : (ms - 999) / 1000
        let whole = Date(timeIntervalSince1970: Double(q)).formatted(Date.ISO8601FormatStyle()).dropLast()
        let text = whole + String(format: ".%03dZ", Int(ms - q * 1000))
        var o: [String: JSONValue] = ["format": .int(Int64(format)), "minReader": .int(Int64(minReader)),
                                      "library": .string(library.uuidString), "created": .string(String(text))]
        if fromFormat1 { o["fromFormat1"] = .bool(true) }
        return .object(o)
    }

    public init(json: JSONValue) throws {
        let r = Reader(json, "library")
        format = try r.int("format")
        minReader = try r.int("minReader")
        library = try r.uuid("library")
        let text = try r.string("created")
        let iso = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
        guard let date = (try? iso.parse(text)) ?? (try? Date.ISO8601FormatStyle().parse(text)) else {
            throw RecordError.malformed("library.created")
        }
        created = Self.wholeMilliseconds(date)
        fromFormat1 = r.optional("fromFormat1")?.bool ?? false
    }
}

/// `heads/<dev>.jrh`: the one file a device rewrites. It names what the device has published and carries the
/// newest ops directly.
public struct Head: Sendable, Hashable {
    public struct Base: Sendable, Hashable {
        /// The newest snapshot merged (its file name), and its `vv[me]`.
        public var snap: String
        public var vvMe: UInt64
        public init(snap: String, vvMe: UInt64) { self.snap = snap; self.vvMe = vvMe }
    }

    public struct SegmentRef: Sendable, Hashable {
        public var from: UInt64
        public var to: UInt64
        public var path: String
        public var bytes: Int64
        public init(from: UInt64, to: UInt64, path: String, bytes: Int64) {
            self.from = from
            self.to = to
            self.path = path
            self.bytes = bytes
        }
    }

    public struct Want: Sendable, Hashable {
        public var h: String
        public var b: UUID
        public var at: Date
        /// The reader asked for it (opened the book, tapped "Get it"), not a background fetch:
        /// such a request jumps every queue on the holder and may be relayed through the library store. Nil in
        /// heads of earlier builds, which asked only when the reader did.
        public var u: Bool?
        /// Where the asker takes the file from: `store` (only a files store it reaches) or `relay` (the library store
        /// too). Nil in heads of earlier builds, which take it from the library store as before.
        public var r: String?
        public init(h: String, b: UUID, at: Date, u: Bool? = nil, r: String? = nil) {
            self.h = h
            self.b = b
            self.at = at
            self.u = u
            self.r = r
        }

        /// The asker takes a copy relayed through the library store: it said so, or it is an earlier build.
        public var takesRelay: Bool { r != Want.store }
        /// The reader is waiting for it here: asked by the reader, or by an earlier build, which asked only so.
        public var userAsked: Bool { u ?? true }
        public static let store = "store"
        public static let relay = "relay"

        var json: JSONValue {
            var o: [String: JSONValue] = ["h": .string(h), "b": .string(b.uuidString), "at": .date(at)]
            if let u { o["u"] = .bool(u) }
            if let r { o["r"] = .string(r) }
            return .object(o)
        }
    }

    public struct PresenceRef: Sendable, Hashable {
        public var path: String
        public var n: Int
        public init(path: String, n: Int) { self.path = path; self.n = n }
    }

    /// The device's last real reading, for the offer to continue another book where another device left it.
    public struct LastReading: Sendable, Hashable {
        public var b: UUID
        public var pos: FilePos
        public var at: Date
        public init(b: UUID, pos: FilePos, at: Date) { self.b = b; self.pos = pos; self.at = at }
    }

    public static let maxBytes = 8 * 1024
    public static let maxCurrent = 20

    public var dev: Dev
    public var inst: String
    /// The device's name as the system gives it.
    public var name: String
    /// The name the user gave the device here (Settings › Devices); absent = the system name. Old builds ignore it.
    public var nm: String?
    /// The name to show: the user's own, else the system's, whole.
    public var shownName: String { nm.flatMap { $0.isEmpty ? nil : $0 } ?? name }
    public var kind: String
    public var app: String
    public var fmt: Int = 2
    public var seq: UInt64
    public var hlc: HLC
    public var at: Date
    public var base: Base?
    public var segs: [SegmentRef] = []
    public var tail: Tail
    public var seen: VersionVector = [:]
    public var cur: [UUID] = []
    public var want: [Want] = []
    public var pres: PresenceRef?
    public var reach: [String] = []
    public var serves: Bool = false
    public var free: Int64?
    public var migrating: Bool = false
    public var last: LastReading?
    /// Written by an app in the foreground or a running Mac app (true), or on leaving (false); nil in heads of
    /// earlier builds. A holder in the foreground serves a request first.
    public var fg: Bool?
    /// The hashes of the files this device serves now: the other holders wait for it before serving them too.
    public var srv: [String] = []
    /// Why this device does not serve a request now, by the hash asked for (`HoldReason`: `wifi`, `lowdata`,
    /// `space`, `quota`). The asker shows it instead of "open Just Read there".
    public var hr: [String: String] = [:]
    /// The newest snapshot form this device reads; heads of earlier builds do not say, and read only the rows.
    public var snapForm: Int = Snapshot.tablesForm
    /// The rules this device's janitor deletes by (`Head.janitorRules`); heads of earlier builds do not say, and
    /// read as 0. No device deletes while a device heard from lately runs older rules than its own.
    public var rules: Int = Head.janitorRules
    /// The janitor rules of this build: 1 keeps a library copy while no device has confirmed a copy of its own, keeps
    /// every pin while a list of current books may be cut, and never sweeps the book files of format 1.
    public static let janitorRules = 1
    /// What this device reads (`Head.readerLevel`); heads of earlier builds do not say, and read as 0. A device
    /// writes a new kind of key only once every device heard from lately announces a level that reads it.
    public var rv: Int = Head.readerLevel
    /// The reader level of this build: 3 keeps registers under keys it does not know, unchanged; 4 is the cover
    /// level (`coverLevel`); 5 is the edit level (`editLevel`); 6 is the holder level (`holdLevel`); 7 is the rule
    /// level (`ruleLevel`); 8 is the merge level (`mergeLevel`).
    public static let readerLevel = 8
    /// The cover level: a device at it takes a re-encoded cover only where its own cover is the one
    /// the re-encode came `from`, keeps its sharper copy of that cover, and looks again for a cover named before its
    /// bytes arrived. Re-encodes and a new book's early `cov` are written only when every device heard from lately
    /// announces it.
    public static let coverLevel = 4
    /// The edit level: a device at it reads a status set automatically (`imp` in `st`: To
    /// read or Paused turned Reading by reading) as one an explicit status set elsewhere beats, and a mark's edit
    /// time (`et`). Both value fields are written only when every device heard from lately announces it; without
    /// them a status is explicit and a mark was edited when its op was made.
    public static let editLevel = 5
    /// The holder level: a device at it answers a release intent (`rel.<sha>.<place>`)
    /// for a file it holds with a custody hold, a `keep` and an `ack` in its presence, and evaluates open intents
    /// on every pass. Intents are written, and a store copy is released through them, only when every device heard
    /// from lately announces it.
    public static let holdLevel = 6
    /// The rule level: a device at it reads the files rule (`L.rule`) and pins
    /// (`b.<id>.keep`), uploads by the rule, and keeps a copy the rule no longer wants until it leaves through a
    /// release. The rule and pins are written, and a copy is released because the rule no longer wants it, only when
    /// every device heard from lately announces it; until then each device keeps its own rule and pins its current
    /// books in its head as before.
    public static let ruleLevel = 7
    /// The merge level: a device at it, told that a book went into a book of the
    /// same files, first moves the merged book's bytes to the keeper's file where the keeper's copy is not here, and
    /// lets the merged book go without Recently Deleted. Books of the same files are merged automatically only when
    /// every device heard from lately announces it; an earlier build would keep the merged book's bytes only in
    /// Recently Deleted and purge them later.
    public static let mergeLevel = 8
    /// The first level that keeps registers under keys it does not know; an earlier build rejects a whole head,
    /// segment or snapshot holding one.
    public static let unknownKeysLevel = 3
    /// The levels whose writes bring keys an earlier build does not know (`rel.`, `L.rule`, `b.<id>.keep`): they wait
    /// for every known device below `unknownKeysLevel`, however long ago it was heard from.
    public static let keyLevels: Set<Int> = [holdLevel, ruleLevel]

    public init(dev: Dev, inst: String, name: String, kind: String, app: String, seq: UInt64, hlc: HLC, at: Date,
                tail: Tail) {
        self.dev = dev
        self.inst = inst
        self.name = name
        self.kind = kind
        self.app = app
        self.seq = seq
        self.hlc = hlc
        self.at = at
        self.tail = tail
    }

    public var json: JSONValue {
        var o: [String: JSONValue] = [
            "v": 2, "dev": .string(dev.text), "inst": .string(inst), "name": .string(name), "kind": .string(kind),
            "app": .string(app), "fmt": .int(Int64(fmt)), "seq": .seq(seq), "hlc": .string(hlc.text), "at": .date(at),
            "segs": .array(segs.map { .array([.seq($0.from), .seq($0.to), .string($0.path), .int($0.bytes)]) }),
            "tail": tail.json, "seen": .vector(seen), "cur": .array(cur.map { .string($0.uuidString) }),
            "want": .array(want.map(\.json)),
            "reach": .array(reach.map(JSONValue.string)), "serves": .bool(serves),
        ]
        if let base { o["base"] = .object(["snap": .string(base.snap), "vvMe": .seq(base.vvMe)]) }
        if let pres { o["pres"] = .object(["path": .string(pres.path), "n": .int(Int64(pres.n))]) }
        if let free { o["free"] = .int(free) }
        if migrating { o["migrating"] = true }
        o["sf"] = .int(Int64(snapForm))
        if rules > 0 { o["jr"] = .int(Int64(rules)) }
        if rv > 0 { o["rv"] = .int(Int64(rv)) }
        if let nm, !nm.isEmpty { o["nm"] = .string(nm) }
        if let fg { o["fg"] = .bool(fg) }
        if !srv.isEmpty { o["srv"] = .array(srv.map(JSONValue.string)) }
        if !hr.isEmpty { o["hr"] = .object(hr.mapValues(JSONValue.string)) }
        if let last, let pos = last.pos.jsonOrNil {
            o["last"] = .object(["b": .string(last.b.uuidString), "pos": pos, "at": .date(last.at)])
        }
        return .object(o)
    }

    public init(json: JSONValue) throws {
        let r = Reader(json, "head")
        guard try r.int("v") == 2 else { throw RecordError.malformed("head.v") }
        dev = try r.dev("dev")
        inst = try r.string("inst")
        name = try r.string("name")
        kind = try r.string("kind")
        app = try r.string("app")
        fmt = try r.int("fmt")
        seq = try r.seq("seq")
        hlc = try r.hlc("hlc")
        at = try r.date("at")
        if let b = r.optional("base") {
            let br = Reader(b, "head.base")
            base = Base(snap: try br.string("snap"), vvMe: try br.seq("vvMe"))
        }
        segs = try r.array("segs").map { item in
            guard case .array(let a) = item, a.count == 4, let from = a[0].seq, let to = a[1].seq, from <= to,
                  let path = a[2].string, let bytes = a[3].int else { throw RecordError.malformed("head.segs") }
            return SegmentRef(from: from, to: to, path: path, bytes: bytes)
        }
        tail = try Tail(json: try r.value("tail"))
        seen = try r.vector("seen")
        cur = try r.array("cur").map { guard let u = $0.uuid else { throw RecordError.malformed("head.cur") }; return u }
        want = try r.array("want").map { item in
            let wr = Reader(item, "head.want")
            return Want(h: try wr.string("h"), b: try wr.uuid("b"), at: try wr.date("at"), u: wr.optional("u")?.bool,
                        r: wr.optional("r")?.string)
        }
        if let p = r.optional("pres") {
            let pr = Reader(p, "head.pres")
            pres = PresenceRef(path: try pr.string("path"), n: try pr.int("n"))
        }
        reach = try r.array("reach").map { guard let s = $0.string else { throw RecordError.malformed("head.reach") }; return s }
        serves = try r.bool("serves")
        free = r.optional("free")?.int
        migrating = r.optional("migrating")?.bool ?? false
        snapForm = r.optional("sf")?.int.flatMap { Int(exactly: $0) } ?? Snapshot.rowsForm
        rules = r.optional("jr")?.int.flatMap { Int(exactly: $0) } ?? 0
        rv = r.optional("rv")?.int.flatMap { Int(exactly: $0) } ?? 0
        nm = r.optional("nm")?.string.flatMap { $0.isEmpty ? nil : $0 }
        fg = r.optional("fg")?.bool
        srv = (r.optional("srv")?.array ?? []).compactMap(\.string)
        hr = (r.optional("hr")?.object ?? [:]).compactMapValues(\.string)
        if let l = r.optional("last") {
            let lr = Reader(l, "head.last")
            last = LastReading(b: try lr.uuid("b"), pos: try FilePos(parsing: lr.value("pos")), at: try lr.date("at"))
        }
        guard tail.from <= seq + 1, tail.ops.allSatisfy({ $0.s <= seq }) else { throw RecordError.malformed("head.tail") }
    }

    public func encoded() throws -> Data { try Envelope.seal(json.canonicalData, kind: .head) }
    public init(file: Data) throws { try self.init(json: JSONValue(parsing: Envelope.open(file, expecting: .head))) }
}

/// The ops a head carries directly: every op of the device in `(from - 1, seq]` that is not superseded, newest
/// per key, ordered by `seq`, stored as zlib-compressed JSON in Base64.
public struct Tail: Sendable, Hashable {
    /// The first sequence number the tail covers.
    public let from: UInt64
    public let ops: [Op]
    /// The ops compressed, as the head carries them; made once.
    public let compressed: Data

    /// The most a tail may take compressed before the oldest ops are sealed into a segment.
    public static let maxCompressed = 4 * 1024

    public init(from: UInt64, ops: [Op]) {
        self.from = from
        self.ops = ops.sorted { $0.s < $1.s }
        compressed = (try? Envelope.deflate(JSONValue.array(self.ops.map(\.json)).canonicalData)) ?? Data()
    }

    public var rawOps: Data { JSONValue.array(ops.map(\.json)).canonicalData }

    public var json: JSONValue {
        .object(["from": .seq(from), "ops": .string(compressed.base64EncodedString())])
    }

    // Equal ops are equal tails, however they were compressed.
    public static func == (a: Tail, b: Tail) -> Bool { a.from == b.from && a.ops == b.ops }
    public func hash(into hasher: inout Hasher) {
        hasher.combine(from)
        hasher.combine(ops)
    }

    public init(json: JSONValue) throws {
        let r = Reader(json, "tail")
        from = try r.seq("from")
        guard from >= 1, let packed = Data(base64Encoded: try r.string("ops")) else { throw RecordError.malformed("tail.ops") }
        compressed = packed
        let raw = try Envelope.inflateUnknown(packed, limit: 1 << 20)
        guard case .array(let items) = try JSONValue(parsing: raw) else { throw RecordError.malformed("tail.ops") }
        ops = try items.map(Op.init(json:))
        guard zip(ops, ops.dropFirst()).allSatisfy({ $0.s < $1.s }), ops.allSatisfy({ $0.s >= from }),
              Set(ops.map(\.k)).count == ops.count else { throw RecordError.malformed("tail.order") }
    }
}

/// `log/<dev>/<from>-<to>-<h8>.jrs`: an immutable run of one device's ops.
public struct Segment: Sendable, Hashable {
    public var dev: Dev
    public var from: UInt64
    public var to: UInt64
    public var ops: [Op]

    public init(dev: Dev, from: UInt64, to: UInt64, ops: [Op]) {
        self.dev = dev
        self.from = from
        self.to = to
        self.ops = ops.sorted { $0.s < $1.s }
    }

    public var json: JSONValue {
        .object(["dev": .string(dev.text), "from": .seq(from), "to": .seq(to), "ops": .array(ops.map(\.json))])
    }

    public init(json: JSONValue) throws {
        let r = Reader(json, "segment")
        dev = try r.dev("dev")
        from = try r.seq("from")
        to = try r.seq("to")
        ops = try r.array("ops").map(Op.init(json:))
        guard from >= 1, from <= to, zip(ops, ops.dropFirst()).allSatisfy({ $0.s < $1.s }),
              ops.allSatisfy({ $0.s >= from && $0.s <= to }) else { throw RecordError.malformed("segment.range") }
    }

    public func encoded() throws -> Data { try Envelope.seal(json.canonicalData, kind: .segment) }
    public init(file: Data) throws { try self.init(json: JSONValue(parsing: Envelope.open(file, expecting: .segment))) }

    /// The file name for this segment's bytes.
    public static func path(dev: Dev, from: UInt64, to: UInt64, file: Data) -> String {
        "log/\(dev.text)/\(hex16(from))-\(hex16(to))-\(Envelope.h8(file)).jrs"
    }
}

/// `snap/<hlc>-<dev>-<h8>.jrz`: a full state.
public struct Snapshot: Sendable, Hashable {
    public var library: UUID
    public var by: Dev
    public var hlc: HLC
    public var state: ReplicaState
    /// Earlier snapshots this one takes in whole: their writer had joined them, so a reader that joins this one
    /// need not read them. Written only when not empty.
    public var over: [String] = []

    public init(library: UUID, by: Dev, hlc: HLC, state: ReplicaState, over: [String] = []) {
        self.library = library
        self.by = by
        self.hlc = hlc
        self.state = state
        self.over = over.sorted()
    }

    public var json: JSONValue {
        let (devs, index) = deviceIndex
        let regs: [JSONValue] = state.regs.keys.sorted().map { k in
            let r = state.regs[k]!
            return .array([.string(k), r.v, .string(r.t.text), .int(Int64(index[r.d]!)), .seq(r.s)])
        }
        var o = header(devs)
        o["regs"] = .array(regs)
        return .object(o)
    }

    /// Every device a register or the version vector names, sorted, and the index of each.
    private var deviceIndex: (devs: [Dev], index: [Dev: Int]) {
        let devs = Set(state.regs.values.map(\.d)).union(state.vv.keys).sorted()
        return (devs, Dictionary(uniqueKeysWithValues: devs.enumerated().map { ($1, $0) }))
    }

    private func header(_ devs: [Dev]) -> [String: JSONValue] {
        var o: [String: JSONValue] = ["v": 2, "library": .string(library.uuidString), "by": .string(by.text), "hlc": .string(hlc.text),
                                      "vv": .vector(state.vv), "devs": .array(devs.map { .string($0.text) })]
        if !over.isEmpty { o["over"] = .array(over.map(JSONValue.string)) }
        return o
    }

    /// The form a snapshot file carries: the same registers in tables by key shape, with every id written once
    /// and values field by field (see `SnapshotColumns`). For 3000 books it is about half the compressed size of
    /// `json`. Readers also take `json`, and the earlier `rows` form, in which each clock and sequence number is
    /// the difference from the previous register of the same device.
    public var compactJSON: JSONValue {
        let (devs, index) = deviceIndex
        let encoded = SnapshotColumns.encode(state.regs, devIndex: index)
        var o = header(devs)
        o["ids"] = .string(encoded.ids)
        o["tabs"] = .array(encoded.tabs)
        return .object(o)
    }

    public init(json: JSONValue) throws {
        let r = Reader(json, "snapshot")
        guard try r.int("v") == 2 else { throw RecordError.malformed("snapshot.v") }
        library = try r.uuid("library")
        by = try r.dev("by")
        hlc = try r.hlc("hlc")
        let vv = try r.vector("vv")
        let devs: [Dev] = try r.array("devs").map { guard let d = $0.string.flatMap(Dev.init) else { throw RecordError.malformed("snapshot.devs") }; return d }
        var regs: [String: Reg] = [:]
        if let tabs = r.optional("tabs") {
            guard r.optional("regs") == nil, r.optional("rows") == nil, let list = tabs.array else { throw RecordError.malformed("snapshot.tabs") }
            regs = try SnapshotColumns.decode(ids: try r.string("ids"), tabs: list, devs: devs)
        }
        var previous: String?
        let compact = r.optional("rows") != nil
        var last: [Int: (t: UInt64, s: UInt64)] = [:]
        for item in r.optional("tabs") != nil ? [] : try r.array(compact ? "rows" : "regs") {
            guard case .array(let a) = item, a.count == 5, let k = a[0].string, SyncKey.isValid(k),
                  let i = a[3].int.flatMap({ Int(exactly: $0) }), i >= 0, i < devs.count else { throw RecordError.malformed("snapshot.regs") }
            let t: HLC
            let s: UInt64
            if compact {
                guard case .int(let dt) = a[2], case .int(let ds) = a[4] else { throw RecordError.malformed("snapshot.rows") }
                let before = last[i] ?? (0, 0)
                t = HLC(raw: before.t &+ UInt64(bitPattern: dt))
                s = before.s &+ UInt64(bitPattern: ds)
                last[i] = (t.raw, s)
            } else {
                guard let text = a[2].string.flatMap(HLC.init(text:)), let seq = a[4].seq else { throw RecordError.malformed("snapshot.regs") }
                t = text
                s = seq
            }
            guard s >= 1 else { throw RecordError.malformed("snapshot.regs") }
            guard previous.map({ $0 < k }) ?? true else { throw RecordError.malformed("snapshot.order") }
            previous = k
            regs[k] = Reg(v: a[1], t: t, d: devs[i], s: s)
        }
        state = ReplicaState(regs: regs, vv: vv)
        over = try r.optional("over").map { value in
            try (value.array ?? []).map { guard let s = $0.string else { throw RecordError.malformed("snapshot.over") }; return s }
        } ?? []
    }

    /// The form builds before the tables read: each clock and sequence number written as the difference from the
    /// previous register of the same device. Written while any device's head does not say it reads the tables.
    public var rowsJSON: JSONValue {
        guard case .object(var o) = json, let regs = o["regs"]?.array else { return json }
        var last: [Int64: (t: UInt64, s: UInt64)] = [:]
        let rows: [JSONValue] = regs.map { item in
            guard case .array(let a) = item, let i = a[3].int, let t = a[2].string.flatMap(HLC.init(text:)), let s = a[4].seq else { return item }
            let before = last[i] ?? (0, 0)
            last[i] = (t.raw, s)
            return .array([a[0], a[1], .int(Int64(bitPattern: t.raw &- before.t)), a[3], .int(Int64(bitPattern: s &- before.s))])
        }
        o["regs"] = nil
        o["rows"] = .array(rows)
        return .object(o)
    }

    /// The snapshot forms, as a head announces the newest it reads: 1 the rows, 2 the tables.
    public static let rowsForm = 1
    public static let tablesForm = 2

    /// The file, in the tables unless a device that may read it does not take them.
    public func encoded(form: Int = Snapshot.tablesForm) throws -> Data {
        try Envelope.seal((form >= Self.tablesForm ? compactJSON : rowsJSON).canonicalData, kind: .snapshot)
    }
    public init(file: Data) throws { try self.init(json: JSONValue(parsing: Envelope.open(file, expecting: .snapshot))) }

    public static func path(hlc: HLC, by: Dev, file: Data) -> String { "snap/\(hlc.text)-\(by.text)-\(Envelope.h8(file)).jrz" }
}

/// `pres/<dev>-<h8>.jrp`: the files one device holds, as the first 8 bytes of each SHA-256, sorted and packed
/// in Base64.
public struct Presence: Sendable, Hashable {
    public var dev: Dev
    public var at: Date
    public var have: [UInt64]
    /// The files this device will not let go by itself: imported here, only here, kept by the
    /// "all files" setting, held for a release intent. Packed as `have`; absent in earlier builds = none.
    public var keep: [UInt64] = []
    /// The release intents this device answered: the intent's id and when this device hashed its copy again.
    public var ack: [Ack] = []

    public struct Ack: Sendable, Hashable {
        public var id: String
        public var v: Date
        public init(id: String, v: Date) { self.id = id; self.v = v }
    }

    public init(dev: Dev, at: Date, have: some Sequence<UInt64>, keep: some Sequence<UInt64> = [UInt64](), ack: [Ack] = []) {
        self.dev = dev
        self.at = at
        self.have = Array(Set(have)).sorted()
        self.keep = Array(Set(keep)).sorted()
        self.ack = ack.sorted { $0.id < $1.id }
    }

    /// Whether the device keeps the file of this hash.
    public func keeps(_ sha: String) -> Bool {
        guard let k = Self.key(ofHex: sha) else { return false }
        return Self.contains(keep, k)
    }

    /// When the device answered the intent `id` by hashing its copy again; nil when it did not.
    public func acked(_ id: String) -> Date? { ack.first { $0.id == id }?.v }

    static func contains(_ sorted: [UInt64], _ k: UInt64) -> Bool {
        var lo = 0, hi = sorted.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if sorted[mid] < k { lo = mid + 1 } else { hi = mid }
        }
        return lo < sorted.count && sorted[lo] == k
    }

    static func pack(_ keys: [UInt64]) -> String {
        var packed = Data(capacity: keys.count * 8)
        for k in keys { withUnsafeBytes(of: k.bigEndian) { packed.append(contentsOf: $0) } }
        return packed.base64EncodedString()
    }

    static func unpack(_ text: String, _ field: String) throws -> [UInt64] {
        guard let packed = Data(base64Encoded: text), packed.count % 8 == 0 else { throw RecordError.malformed("presence.\(field)") }
        let bytes = [UInt8](packed)
        let keys = stride(from: 0, to: bytes.count, by: 8).map { i in bytes[i..<i + 8].reduce(0) { $0 << 8 | UInt64($1) } }
        guard zip(keys, keys.dropFirst()).allSatisfy({ $0 < $1 }) else { throw RecordError.malformed("presence.order") }
        return keys
    }

    /// The presence key of a SHA-256 in hex.
    public static func key(ofHex sha: String) -> UInt64? {
        guard sha.utf8.count >= 16 else { return nil }
        return UInt64(sha.prefix(16), radix: 16)
    }

    public func holds(_ sha: String) -> Bool {
        guard let k = Self.key(ofHex: sha) else { return false }
        return Self.contains(have, k)
    }

    public var json: JSONValue {
        var o: [String: JSONValue] = ["dev": .string(dev.text), "at": .date(at), "have": .string(Self.pack(have))]
        if !keep.isEmpty { o["keep"] = .string(Self.pack(keep)) }
        if !ack.isEmpty { o["ack"] = .array(ack.map { .object(["id": .string($0.id), "v": .date($0.v)]) }) }
        return .object(o)
    }

    public init(json: JSONValue) throws {
        let r = Reader(json, "presence")
        dev = try r.dev("dev")
        at = try r.date("at")
        have = try Self.unpack(try r.string("have"), "have")
        // The fields of the holder level, read leniently: a damaged one counts as none, never as a keep or an ack.
        keep = r.optional("keep")?.string.flatMap { try? Self.unpack($0, "keep") } ?? []
        ack = (r.optional("ack")?.array ?? []).compactMap { item in
            let a = Reader(item, "presence.ack")
            guard let id = try? a.string("id"), let v = try? a.date("v") else { return nil }
            return Ack(id: id, v: v)
        }
    }

    public func encoded() throws -> Data { try Envelope.seal(json.canonicalData, kind: .presence) }
    public init(file: Data) throws { try self.init(json: JSONValue(parsing: Envelope.open(file, expecting: .presence))) }
}

func hex16(_ v: UInt64) -> String {
    let s = String(v, radix: 16)
    return String(repeating: "0", count: max(0, 16 - s.count)) + s
}

// MARK: - Helpers

extension JSONValue {
    static func seq(_ v: UInt64) -> JSONValue { .int(Int64(clamping: v)) }
    static func date(_ d: Date) -> JSONValue { .int(Int64((d.timeIntervalSince1970 * 1000).rounded())) }
    static func vector(_ vv: VersionVector) -> JSONValue {
        .object(Dictionary(uniqueKeysWithValues: vv.filter { $0.value > 0 }.map { ($0.key.text, JSONValue.seq($0.value)) }))
    }

    var seq: UInt64? { if case .int(let i) = self, i >= 0 { UInt64(i) } else { nil } }
    var uuid: UUID? { string.flatMap { UUID(uuidString: $0) }.flatMap { $0.uuidString == string ? $0 : nil } }
}

/// Reads the fields of one record object, failing with the record's name on anything missing or mistyped.
struct Reader {
    let fields: [String: JSONValue]
    let name: String

    init(_ value: JSONValue, _ name: String) {
        fields = value.object ?? [:]
        self.name = name
    }

    func fail(_ key: String) -> RecordError { .malformed("\(name).\(key)") }
    func value(_ key: String) throws -> JSONValue { guard let v = fields[key] else { throw fail(key) }; return v }
    func optional(_ key: String) -> JSONValue? { fields[key].flatMap { $0.isNull ? nil : $0 } }
    func string(_ key: String) throws -> String { guard let s = fields[key]?.string else { throw fail(key) }; return s }
    func bool(_ key: String) throws -> Bool { guard let b = fields[key]?.bool else { throw fail(key) }; return b }
    func int(_ key: String) throws -> Int {
        guard case .int(let i)? = fields[key], let n = Int(exactly: i) else { throw fail(key) }
        return n
    }
    func seq(_ key: String) throws -> UInt64 { guard let s = fields[key]?.seq else { throw fail(key) }; return s }
    func date(_ key: String) throws -> Date {
        guard case .int(let ms)? = fields[key] else { throw fail(key) }
        return Date(timeIntervalSince1970: Double(ms) / 1000)
    }
    func uuid(_ key: String) throws -> UUID { guard let u = fields[key]?.uuid else { throw fail(key) }; return u }
    func dev(_ key: String) throws -> Dev { guard let d = fields[key]?.string.flatMap(Dev.init) else { throw fail(key) }; return d }
    func hlc(_ key: String) throws -> HLC { guard let h = fields[key]?.string.flatMap(HLC.init(text:)) else { throw fail(key) }; return h }
    func array(_ key: String) throws -> [JSONValue] { guard let a = fields[key]?.array else { throw fail(key) }; return a }
    func vector(_ key: String) throws -> VersionVector {
        guard let o = fields[key]?.object else { throw fail(key) }
        var vv: VersionVector = [:]
        for (k, v) in o {
            guard let d = Dev(k), d.text == k, let s = v.seq else { throw fail(key) }
            if s > 0 { vv[d] = s }
        }
        return vv
    }
}

extension Envelope {
    /// Inflates zlib data whose raw length is not stored, up to `limit` bytes.
    static func inflateUnknown(_ payload: Data, limit: Int) throws -> Data {
        if payload.isEmpty { return Data() }
        var capacity = max(4096, payload.count * 8)
        while true {
            var out = [UInt8](repeating: 0, count: capacity)
            let written = payload.withUnsafeBytes { src in
                compression_decode_buffer(&out, capacity, src.bindMemory(to: UInt8.self).baseAddress!, payload.count, nil,
                                          COMPRESSION_ZLIB)
            }
            if written == 0 { throw Failure.badPayload }
            if written < capacity { return Data(out[0..<written]) }
            guard capacity < limit else { throw Failure.tooLarge(capacity) }
            capacity = min(limit, capacity * 4)
        }
    }
}
