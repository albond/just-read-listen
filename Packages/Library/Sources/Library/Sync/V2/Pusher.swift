import Foundation

// Publishing this device's ops: the newest op per key goes into the tail of the head, and only when the tail
// grows past 4 KB compressed are its oldest ops sealed into an immutable segment. A page turn is one head write;
// fifty edits are one head write, or one segment and one head.

/// The parts of a head that are not ops: what the device tells the others about itself.
public struct Announcements: Sendable, Hashable {
    /// Books being read now.
    public var cur: [UUID]
    /// Files this device asks for.
    public var want: [Head.Want]
    public var pres: Head.PresenceRef?
    /// The stores this device can reach ("lib", "files:<addrHash>").
    public var reach: [String]
    public var serves: Bool
    public var free: Int64?
    /// The last real reading, for the offer to continue on another device.
    public var last: Head.LastReading?
    public var migrating: Bool
    /// The app is in the foreground (or a Mac app running); nil when not told (`Head.fg`).
    public var fg: Bool?
    /// The hashes this device serves now (`Head.srv`).
    public var srv: [String] = []
    /// Why requests are not served now, by hash (`Head.hr`).
    public var hr: [String: String] = [:]

    public init(cur: [UUID] = [], want: [Head.Want] = [], pres: Head.PresenceRef? = nil, reach: [String] = [], serves: Bool = false,
                free: Int64? = nil, last: Head.LastReading? = nil, migrating: Bool = false, fg: Bool? = nil, srv: [String] = [],
                hr: [String: String] = [:]) {
        self.cur = Array(cur.prefix(Head.maxCurrent))
        self.want = want
        self.pres = pres
        self.reach = reach
        self.serves = serves
        self.free = free
        self.last = last
        self.migrating = migrating
        self.fg = fg
        // A head stays small: only so many hashes are named.
        self.srv = Array(srv.sorted().prefix(Self.maxHashes))
        self.hr = Dictionary(uniqueKeysWithValues: hr.sorted { $0.key < $1.key }.prefix(Self.maxHashes).map { ($0.key, $0.value) })
    }

    /// The most hashes `srv` or `hr` name in a head.
    public static let maxHashes = 16

    init(_ head: Head) {
        self.init(cur: head.cur, want: head.want, pres: head.pres, reach: head.reach, serves: head.serves, free: head.free,
                  last: head.last, migrating: head.migrating, fg: head.fg, srv: head.srv, hr: head.hr)
    }
}

/// How a device names itself in its head.
public struct DeviceInfo: Sendable, Hashable {
    public var name: String
    /// "ipad", "iphone" or "mac".
    public var kind: String
    /// The app's version and build, such as "1.4(210)".
    public var app: String
    /// The name the user gave this device (head `nm`); nil = the system name.
    public var nm: String? {
        didSet {
            let kept = Self.normalized(nm)
            if kept != nm { nm = kept }
        }
    }

    /// The longest name a device can be given, well inside the head's limit.
    public static let nameLimit = 64

    /// A name as given, trimmed and cut to the limit; nil when nothing is left.
    public static func normalized(_ name: String?) -> String? {
        let trimmed = name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? nil : String(trimmed.prefix(nameLimit))
    }

    /// The name to show: the user's own, else the system's.
    public var shownName: String { nm ?? name }

    public init(name: String, kind: String, app: String, nm: String? = nil) {
        self.name = name
        self.kind = kind
        self.app = app
        self.nm = Self.normalized(nm)
    }
}

enum Pusher {
    struct PlannedSegment: Sendable {
        var path: String
        var data: Data
        var ref: Head.SegmentRef
    }

    struct Plan: Sendable {
        var segments: [PlannedSegment]
        var head: Head
        var headData: Data
    }

    /// A segment is sealed with at most this much raw JSON, unless one op alone is larger.
    static let maxSegmentRaw = 64 * 1024

    static func headPath(_ dev: Dev) -> String { "heads/\(dev.text).jrh" }

    /// The newest op per key, ordered by `seq`.
    static func coalesce(_ ops: [Op]) -> [Op] {
        var newest: [String: Op] = [:]
        for op in ops where (newest[op.k]?.s ?? 0) < op.s { newest[op.k] = op }
        return newest.values.sorted { $0.s < $1.s }
    }

    /// The next head after `previous`, carrying `pending` (the journal's ops after what `previous` published), and
    /// the segments to write before it. `base` is the snapshot the head builds on: segments and tail ops it holds
    /// are left out. `keep` drops ops the device knows are superseded by a newer edit of another device; they could
    /// only bring back an older value on a device that purged the newer one.
    static func plan(me: Dev, inst: String, info: DeviceInfo, previous: Head?, base: Head.Base? = nil, pending: [Op], seq: UInt64,
                     hlc: HLC, at: Date, seen: VersionVector, announcements: Announcements, snapForm: Int = Snapshot.tablesForm,
                     keep: (Op) -> Bool = { _ in true }) throws -> Plan {
        let published = previous?.seq ?? 0
        let oldTail = previous?.tail ?? Tail(from: 1, ops: [])
        let inBase = base?.vvMe ?? 0
        var ops = coalesce(oldTail.ops + pending.filter { $0.s > published }).filter { $0.s > inBase && keep($0) }
        var from = max(oldTail.from, inBase + 1)
        var segments: [PlannedSegment] = []
        var segs = (previous?.segs ?? []).filter { $0.to > inBase }
        let headSeq = max(seq, published, ops.last?.s ?? 0)
        if from > headSeq + 1 { from = headSeq + 1 }

        func seal() throws {
            var raw = 64
            var count = 0
            for op in ops {
                let size = op.json.canonicalData.count + 1
                if count > 0, raw + size > maxSegmentRaw { break }
                raw += size
                count += 1
            }
            let sealed = Array(ops.prefix(count))
            let to = sealed.last!.s
            let segment = Segment(dev: me, from: from, to: to, ops: sealed)
            let data = try segment.encoded()
            let path = Segment.path(dev: me, from: from, to: to, file: data)
            let ref = Head.SegmentRef(from: from, to: to, path: path, bytes: Int64(data.count))
            segments.append(PlannedSegment(path: path, data: data, ref: ref))
            segs.append(ref)
            ops.removeFirst(count)
            from = to + 1
        }

        func build() throws -> (Head, Data) {
            var head = Head(dev: me, inst: inst, name: info.name, kind: info.kind, app: info.app, seq: headSeq, hlc: hlc, at: at,
                            tail: Tail(from: from, ops: ops))
            head.nm = info.nm
            head.base = base
            head.snapForm = snapForm
            head.segs = segs
            head.seen = seen
            head.cur = announcements.cur
            head.want = announcements.want
            head.pres = announcements.pres
            head.reach = announcements.reach
            head.serves = announcements.serves
            head.free = announcements.free
            head.last = announcements.last
            head.migrating = announcements.migrating
            head.fg = announcements.fg
            head.srv = announcements.srv
            head.hr = announcements.hr
            return (head, try head.encoded())
        }

        while !ops.isEmpty, Tail(from: from, ops: ops).compressed.count > Tail.maxCompressed { try seal() }
        var (head, data) = try build()
        // The hard cap: with a full tail the head may still be too large (many wants, say); then the tail goes too.
        while data.count > Head.maxBytes, !ops.isEmpty {
            try seal()
            (head, data) = try build()
        }
        return Plan(segments: segments, head: head, headData: data)
    }
}
