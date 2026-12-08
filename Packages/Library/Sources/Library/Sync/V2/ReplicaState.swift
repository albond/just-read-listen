import CryptoKit
import Foundation

// The pure core of sync format 2: a map of last-writer-wins registers with a version vector as its causal
// context. It changes only through `apply`, `cover` and `join`; everything the shelf shows is derived from it.

public struct ReplicaState: Sendable, Hashable {
    public private(set) var regs: [String: Reg]
    public private(set) var vv: VersionVector

    public init(regs: [String: Reg] = [:], vv: VersionVector = [:]) {
        self.regs = regs
        self.vv = vv.filter { $0.value > 0 }
    }

    /// Takes in one op made by `d`. Idempotent and independent of order. A key that is absent although the op is
    /// already covered was purged after the op was superseded, so the op is ignored. Returns true when the state
    /// changed.
    @discardableResult
    public mutating func apply(_ op: Op, from d: Dev) -> Bool {
        let r = Reg(v: op.v, t: op.t, d: d, s: op.s)
        if let cur = regs[op.k] {
            guard r.isNewer(than: cur) else { return false }
        } else if vv.covers(r.dot) {
            return false
        }
        regs[op.k] = r
        return true
    }

    /// Records that every op of `d` up to `seq` is reflected. Called only for a contiguous range that was read
    /// in full.
    public mutating func cover(_ d: Dev, through seq: UInt64) {
        guard seq > 0 else { return }
        vv[d] = Swift.max(vv[d, default: 0], seq)
    }

    /// The join of two full states: commutative, associative and idempotent. A register held by one side only is
    /// kept unless the other side has already covered its op, which means it superseded or purged it there.
    public static func join(_ a: ReplicaState, _ b: ReplicaState) -> ReplicaState {
        var out = a
        out.join(b)
        return out
    }

    public mutating func join(_ other: ReplicaState) {
        let mine = vv
        for (k, a) in regs where other.regs[k] == nil && other.vv.covers(a.dot) {
            regs[k] = nil
        }
        for (k, b) in other.regs {
            if let a = regs[k] {
                if b.isNewer(than: a) { regs[k] = b }
            } else if !mine.covers(b.dot) {
                regs[k] = b
            }
        }
        vv.merge(other.vv, uniquingKeysWith: Swift.max)
    }

    /// A stable hash of the whole state, equal on every device that holds the same registers and vector.
    public var stateHash: String {
        var hasher = SHA256()
        var bytes: [UInt8] = []
        bytes.reserveCapacity(256)
        for k in regs.keys.sorted() {
            let r = regs[k]!
            bytes.removeAll(keepingCapacity: true)
            bytes.append(contentsOf: k.utf8)
            bytes.append(0)
            r.v.write(into: &bytes)
            bytes.append(0)
            withUnsafeBytes(of: r.t.raw.bigEndian) { bytes.append(contentsOf: $0) }
            bytes.append(contentsOf: r.d.text.utf8)
            withUnsafeBytes(of: r.s.bigEndian) { bytes.append(contentsOf: $0) }
            hasher.update(data: bytes)
        }
        for d in vv.keys.sorted() { hasher.update(data: Data("\(d.text)=\(vv[d]!);".utf8)) }
        return SHA256Hex.hex(hasher.finalize().prefix(16))
    }

    public subscript(key: String) -> Reg? { regs[key] }

    /// Sets a register to what another history holds; for a restored copy's ops only (see `LocalReplica.settleCopy`).
    mutating func settle(_ key: String, _ reg: Reg?) { regs[key] = reg }

    /// Drops a register this state covers, because an op it also covers and that is newer was purged here: the key
    /// stands as the purge left it on every device that joined the snapshot. Returns whether it was dropped.
    @discardableResult
    mutating func dropPurged(_ key: String) -> Bool {
        guard let r = regs[key], vv.covers(r.dot) else { return false }
        regs[key] = nil
        return true
    }

    /// The value of a key, nil when it is absent or cleared.
    public func value(_ key: String) -> JSONValue? {
        guard let v = regs[key]?.v, !v.isNull else { return nil }
        return v
    }
}

// MARK: - Compaction

/// What the compactor knows about one active device: the `seq` of the head it read this round and the vector
/// that head reported as seen.
public struct DeviceView: Sendable, Hashable {
    public var seq: UInt64
    public var seen: VersionVector

    public init(seq: UInt64, seen: VersionVector) {
        self.seq = seq
        self.seen = seen
    }
}

public struct CompactionPolicy: Sendable {
    public var now: Date
    /// The active devices (head written within 180 days), including the compacting device itself.
    public var active: [Dev: DeviceView]
    public var tombstoneAge: TimeInterval = 30 * 24 * 3600

    public init(now: Date, active: [Dev: DeviceView], tombstoneAge: TimeInterval = 30 * 24 * 3600) {
        self.now = now
        self.active = active
        self.tombstoneAge = tombstoneAge
    }
}

extension ReplicaState {
    /// True when no active device can still hold or send an older value for the register of `dot`: every active
    /// device has seen the op, and this state holds every op those devices had made by the time they reported it.
    /// The second half is what keeps a dropped tombstone from being undone by an older edit that was still on
    /// its way.
    public func isStable(_ dot: Dot, in policy: CompactionPolicy) -> Bool {
        guard vv.covers(dot) else { return false }
        return policy.active.allSatisfy { dev, view in
            vv[dev, default: 0] >= view.seq && view.seen.covers(dot)
        }
    }

    /// The state with what may be forgotten dropped: cleared marks, replacements, settings, `x` records and
    /// stats days that are old and stable, and every register of a gone book once its `gone` is stable. Only
    /// registers whose op this state covers are dropped, so a join with any other state never brings one back.
    public func compacted(_ policy: CompactionPolicy) -> ReplicaState {
        var out = self
        let nowMs = HybridClock.wallMs(policy.now)
        let ageMs = UInt64(max(0, policy.tombstoneAge * 1000))
        var gone: Set<UUID> = []
        for (k, r) in regs {
            if case .book(let b, "life") = SyncKey.parse(k), r.v["s"]?.string == BookLife.State.gone.rawValue,
               isStable(r.dot, in: policy) {
                gone.insert(b)
            }
        }
        let index = Index(self)
        for (k, r) in regs where vv.covers(r.dot) {
            if r.v.isNull, SyncKey.isPurgeableWhenNull(k), r.t.ms &+ ageMs < nowMs, isStable(r.dot, in: policy) {
                out.regs[k] = nil
                continue
            }
            guard !gone.isEmpty else { continue }
            switch SyncKey.parse(k) {
            case .book(_, "life"): continue
            case .book(let b, _), .replacement(let b, _), .position(let b, _), .furthest(let b, _), .history(let b, _), .mark(let b, _):
                if gone.contains(b) { out.regs[k] = nil }
            case .file(let f, _):
                if let b = index.fileBook[f], gone.contains(resolve(b, index)) { out.regs[k] = nil }
            default: continue
            }
        }
        return out
    }

    /// A device heard from lately, as its head tells: when it wrote the head and what it had seen then.
    public struct HeardHead: Sendable {
        public var dev: Dev
        public var at: Date
        public var seq: UInt64
        public var seen: VersionVector
        public init(dev: Dev, at: Date, seq: UInt64, seen: VersionVector) {
            self.dev = dev
            self.at = at
            self.seq = seq
            self.seen = seen
        }

        func holds(_ dot: Dot) -> Bool { seen.covers(dot) || (dot.dev == dev && seq >= dot.seq) }
    }

    /// Ops the compacting device should record now: books in Recently Deleted whose time is over become gone, and
    /// this device's own stats days older than 400 days are folded into their months. A book's time is the
    /// retention in force when it was removed; it becomes gone a week after that, and only once every device heard
    /// from lately (`heard`) has written a head after its time that still holds it in the trash, so a restore made
    /// in its last hours anywhere wins.
    public func maintenanceEdits(me: Dev, now: Date, retention: TrashRetention = .standard, heard: [HeardHead] = [],
                                 calendar: Calendar = Calendar(identifier: .gregorian)) -> [(key: String, value: JSONValue)] {
        var edits: [(key: String, value: JSONValue)] = []
        var months: [String: JSONValue] = [:]
        var folded: [String] = []
        let dayLimit = Self.dayKey(now.addingTimeInterval(-400 * 24 * 3600), calendar: calendar)
        for (k, r) in regs {
            switch SyncKey.parse(k) {
            case .book(let b, "life"):
                if let life = BookLife(json: r.v), life.s == .trash {
                    let expiry = life.at.addingTimeInterval(Double(retention.days(at: life.at)) * 24 * 3600)
                    guard now >= expiry.addingTimeInterval(DeletedBook.grace),
                          heard.allSatisfy({ $0.dev == me || ($0.at > expiry && $0.holds(r.dot)) }) else { break }
                    edits.append((SyncKey.life(b), BookLife(.gone, at: now).json))
                }
            case .stats(me, let period) where period.count == 8 && period < dayLimit && !r.v.isNull:
                let month = SyncKey.stats(me, String(period.prefix(6)))
                months[month] = Self.add(months[month] ?? value(month) ?? .object([:]), r.v)
                folded.append(k)
            default: break
            }
        }
        for (k, v) in months { edits.append((k, v)) }
        for k in folded { edits.append((k, .null)) }
        return edits.sorted { $0.key < $1.key }
    }

    static func dayKey(_ date: Date, calendar: Calendar) -> String {
        let c = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d%02d%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0)
    }

    /// Adds two stats values field by field: numbers are summed, objects merged, anything else taken from `b`.
    static func add(_ a: JSONValue, _ b: JSONValue) -> JSONValue {
        switch (a, b) {
        case let (.int(x), .int(y)): return .int(x &+ y)
        case let (.object(x), .object(y)):
            return .object(x.merging(y) { add($0, $1) })
        default:
            if let x = a.double, let y = b.double, a.int == nil || b.int == nil { return .double(x + y) }
            return b
        }
    }
}

// MARK: - Derivations

extension ReplicaState {
    /// One pass over the registers, grouped the way the derivations need them.
    struct Index {
        var life: [UUID: BookLife] = [:]
        var lifeReg: [UUID: Reg] = [:]
        var fileBook: [UUID: UUID] = [:]
        var fileOrder: [UUID: String] = [:]
        var positions: [UUID: [Dev: Reg]] = [:]
        var furthest: [UUID: [Dev: Reg]] = [:]
        /// Devices forgotten in the settings, with the op number each had reached then.
        var forgotten: [Dev: UInt64] = [:]

        init(_ state: ReplicaState) {
            for (k, r) in state.regs {
                switch SyncKey.parse(k) {
                case .book(let b, "life"):
                    if let l = BookLife(json: r.v) { life[b] = l; lifeReg[b] = r }
                case .file(let f, "book"):
                    if let s = r.v.string, let b = UUID(uuidString: s) { fileBook[f] = b }
                case .file(let f, "ord"):
                    if let s = r.v.string { fileOrder[f] = s }
                case .position(let b, let d):
                    if !r.v.isNull { positions[b, default: [:]][d] = r }
                case .furthest(let b, let d):
                    if !r.v.isNull { furthest[b, default: [:]][d] = r }
                case .setting(let name):
                    if let d = SyncKey.forgotten(inSetting: name), let seq = ForgottenDevice(json: r.v)?.seq { forgotten[d] = seq }
                default: break
                }
            }
            // A forgotten device's places no longer pull books anywhere; how far it got still counts.
            if !forgotten.isEmpty {
                for (b, byDev) in positions {
                    for (d, r) in byDev where Self.isForgotten(r, of: d, forgotten) {
                        positions[b]?[d] = nil
                        let far = furthest[b]?[d]?.v["bf"]?.double ?? -1
                        if (r.v["bf"]?.double ?? 0) > far { furthest[b, default: [:]][d] = r }
                    }
                }
            }
        }

        static func isForgotten(_ r: Reg, of d: Dev, _ forgotten: [Dev: UInt64]) -> Bool {
            forgotten[d].map { r.s <= $0 } ?? false
        }
    }

    /// The devices forgotten in the settings, with the op number each had reached when it was forgotten. Heads,
    /// places and presence of such a device count again only once it publishes past that number.
    public var forgottenDevices: [Dev: ForgottenDevice] {
        var out: [Dev: ForgottenDevice] = [:]
        for (k, r) in regs where k.hasPrefix("s.forgot.") {
            guard case .setting(let name)? = SyncKey.parse(k), let d = SyncKey.forgotten(inSetting: name),
                  let value = ForgottenDevice(json: r.v) else { continue }
            out[d] = value
        }
        return out
    }

    func resolve(_ b: UUID, _ index: Index) -> UUID {
        var path: [UUID] = [b]
        var current = b
        while let life = index.life[current], life.s == .into, let next = life.to {
            if let start = path.firstIndex(of: next) {
                // A cycle of merges: every member resolves to the same, smallest id.
                return path[start...].min { $0.uuidString < $1.uuidString }!
            }
            path.append(next)
            current = next
        }
        return current
    }

    /// The book `b` ends up in after following merges.
    public func resolve(_ b: UUID) -> UUID { resolve(b, Index(self)) }

    public func life(_ b: UUID) -> BookLife? { value(SyncKey.life(b)).flatMap(BookLife.init(json:)) }

    /// The books on the shelf.
    public var visibleBooks: Set<UUID> { Set(Index(self).life.filter { $0.value.s == .live }.keys) }

    /// The files of `b`, including those of books merged into it, in their order.
    public func files(of b: UUID) -> [UUID] {
        let index = Index(self)
        return index.fileBook.filter { resolve($0.value, index) == b }.keys
            .sorted { (index.fileOrder[$0] ?? "", $0.uuidString) < (index.fileOrder[$1] ?? "", $1.uuidString) }
    }

    /// One device's place in a book.
    public struct Place: Sendable, Hashable {
        public var dev: Dev
        public var book: UUID
        public var pos: FilePos
        public var t: HLC
    }

    /// The hash the library names for a file's bytes; nil when it names none yet.
    public func fileHash(_ f: UUID) -> String? { value(SyncKey.blob(f))?["h"]?.string.flatMap { BlobName.isSHA($0) ? $0 : nil } }

    /// Every device's place in `b`, including places kept on books merged into it, newest first.
    public func places(in b: UUID) -> [Place] {
        let index = Index(self)
        return places(in: b, from: index.positions, index)
    }

    /// Every device's place by the book it ends up in after following merges, each newest first: one pass over the
    /// registers for the whole library.
    public func placesByBook() -> [UUID: [Place]] {
        let index = Index(self)
        var out: [UUID: [Place]] = [:]
        for (book, byDev) in index.positions {
            let into = resolve(book, index)
            for (d, r) in byDev {
                if let pos = FilePos(json: r.v) { out[into, default: []].append(Place(dev: d, book: book, pos: pos, t: r.t)) }
            }
        }
        for key in out.keys { out[key]?.sort { ($0.t, $0.dev) > ($1.t, $1.dev) } }
        return out
    }

    func places(in b: UUID, from source: [UUID: [Dev: Reg]], _ index: Index) -> [Place] {
        var out: [Place] = []
        for (book, byDev) in source where resolve(book, index) == b {
            for (d, r) in byDev {
                if let pos = FilePos(json: r.v) { out.append(Place(dev: d, book: book, pos: pos, t: r.t)) }
            }
        }
        // Newest first by the total order of edits; on equal clocks the device id decides.
        return out.sorted { ($0.t, $0.dev) > ($1.t, $1.dev) }
    }

    /// The place to open `b` at. Places are taken oldest to newest; a newer place replaces the one chosen so far
    /// when it is at or beyond it, or when it was an explicit jump. So a device that drifted back by plain
    /// reading (an accidental open, a stale page) never pulls the book back, while a deliberate jump back does.
    public func currentPlace(in b: UUID) -> Place? { Self.current(of: places(in: b)) }

    /// The rule of `currentPlace(in:)` over places given newest first.
    public static func current(of places: [Place]) -> Place? {
        var chosen: Place?
        // Only qualified reading can move another device.
        for p in places.reversed() where p.pos.isReal {
            guard let c = chosen else { chosen = p; continue }
            if replaces(p.pos, c.pos) { chosen = p }
        }
        return chosen
    }

    /// The forward rule between two places: a newer place replaces an older one when it is at or beyond it, or
    /// when it was reached by an explicit jump.
    public static func replaces(_ newer: FilePos, _ older: FilePos) -> Bool {
        newer.bf >= older.bf || newer.move == .jump
    }

    /// The furthest place reached in `b` on any device. It never goes down: it is the largest of the per-device
    /// `far` registers, which only grow, and of the current places.
    public func furthestPlace(in b: UUID) -> Place? {
        let index = Index(self)
        let candidates = (places(in: b, from: index.furthest, index) + places(in: b, from: index.positions, index)).filter(\.pos.isReal)
        return candidates.max { a, c in (a.pos.bf, a.t, a.dev) < (c.pos.bf, c.t, c.dev) }
    }

    /// The furthest share of every book, by the rule of `furthestPlace(in:)`, worked out in one pass over the
    /// registers: for progress on the whole shelf.
    public func furthestFractions() -> [UUID: Double] {
        let index = Index(self)
        var out: [UUID: Double] = [:]
        for source in [index.furthest, index.positions] {
            for (book, byDev) in source {
                let b = resolve(book, index)
                for r in byDev.values {
                    // A place that did not pass the reading rule (`rs` without `rt`) never counts.
                    guard let bf = r.v["bf"]?.double, bf.isFinite, r.v["rs"] == nil || r.v["rt"] != nil else { continue }
                    out[b] = max(out[b] ?? 0, min(max(bf, 0), 1))
                }
            }
        }
        return out
    }

    /// Merges the automatic deduplication rule asks for: two live books that share a file's bytes, neither kept
    /// apart nor laid out by hand nor edited by hand. The book whose files hold every other's (a book of two volumes
    /// over a single volume) keeps the others; among such books, or when none holds them all, the one imported first
    /// (by its `life` clock, then id). The rule is the same everywhere, so devices that emit it at once agree.
    public func duplicateMerges() -> [(into: UUID, from: UUID)] {
        let index = Index(self)
        var byHash: [String: Set<UUID>] = [:]
        var hashesOf: [UUID: Set<String>] = [:]
        for (f, b) in index.fileBook {
            guard let h = value(SyncKey.blob(f))?["h"]?.string else { continue }
            let book = resolve(b, index)
            guard index.life[book]?.s == .live else { continue }
            byHash[h, default: []].insert(book)
            hashesOf[book, default: []].insert(h)
        }
        func eligible(_ b: UUID) -> Bool {
            let opt = value(SyncKey.options(b))
            let meta = value(SyncKey.meta(b))
            return opt?["ap"]?.bool != true && opt?["man"]?.bool != true && meta?["ed"]?.bool != true
        }
        func rank(_ b: UUID) -> (HLC, String) { (index.lifeReg[b]?.t ?? .zero, b.uuidString) }
        var pairs: Set<[UUID]> = []
        for books in byHash.values where books.count > 1 {
            let candidates = books.filter(eligible).sorted { rank($0) < rank($1) }
            func holdsAll(_ b: UUID) -> Bool {
                let own = hashesOf[b] ?? []
                return candidates.allSatisfy { $0 == b || (hashesOf[$0] ?? []).isSubset(of: own) }
            }
            guard let keeper = candidates.first(where: holdsAll) ?? candidates.first else { continue }
            for other in candidates where other != keeper { pairs.insert([keeper, other]) }
        }
        return pairs.map { (into: $0[0], from: $0[1]) }.sorted { ($0.into.uuidString, $0.from.uuidString) < ($1.into.uuidString, $1.from.uuidString) }
    }
}

// MARK: - The local replica

/// This device's replica: the state, its clock and its op counter. Local edits enter the state only as ops,
/// exactly as remote ones do.
public struct LocalReplica: Sendable, Hashable {
    public let me: Dev
    public private(set) var state: ReplicaState
    public private(set) var clock: HybridClock
    public private(set) var seq: UInt64

    public init(me: Dev, state: ReplicaState = ReplicaState(), clock: HybridClock = HybridClock(), seq: UInt64 = 0) {
        self.me = me
        self.state = state
        self.clock = clock
        self.seq = Swift.max(seq, state.vv[me, default: 0])
    }

    /// Records a local edit and returns the op to publish.
    @discardableResult
    public mutating func record(_ key: String, _ value: JSONValue, wallMs: UInt64) -> Op {
        seq += 1
        let op = Op(s: seq, t: clock.tick(wallMs: wallMs), k: key, v: value)
        state.apply(op, from: me)
        state.cover(me, through: seq)
        return op
    }

    /// Takes in a register this device brings with it, under a clock it already had (the genesis of a migration,
    /// whose clocks come from the dates of the old format). It becomes this device's next op.
    @discardableResult
    public mutating func adopt(_ key: String, _ value: JSONValue, at t: HLC, wallMs: UInt64) -> Op {
        seq += 1
        let op = Op(s: seq, t: t, k: key, v: value)
        state.apply(op, from: me)
        state.cover(me, through: seq)
        clock.receive(t, wallMs: wallMs)
        return op
    }

    /// Takes back one of this device's own ops, as recovery from the outbox does: the same as recording it again.
    public mutating func replay(_ op: Op, wallMs: UInt64) {
        state.apply(op, from: me)
        state.cover(me, through: op.s)
        seq = Swift.max(seq, op.s)
        clock.receive(op.t, wallMs: wallMs)
    }

    /// The replica under a new id, for a device that found it is a copy of another (a restored backup). Its own ops
    /// after `published` were never published under the old id, whose later numbers belong to the original now, so
    /// they are taken back and made again under `new`: new dots, the same clocks, keys and values. The old id's
    /// coverage drops back to what was published, so the original's later ops are read like any other device's.
    /// Returns the replica and the ops made again, in order.
    public func restamped(as new: Dev, keepingThrough published: UInt64, unpublished: [Op]) -> (LocalReplica, [Op]) {
        let old = me
        let ops = unpublished.sorted { $0.s < $1.s }.enumerated().map { i, op in Op(s: UInt64(i + 1), t: op.t, k: op.k, v: op.v) }
        let regs = state.regs.filter { !($0.value.d == old && $0.value.s > published) }
        var vv = state.vv
        if let mine = vv[old] { vv[old] = Swift.min(mine, published) }
        var fresh = ReplicaState(regs: regs, vv: vv)
        for op in ops { fresh.apply(op, from: new) }
        fresh.cover(new, through: UInt64(ops.count))
        return (LocalReplica(me: new, state: fresh, clock: clock, seq: UInt64(ops.count)), ops)
    }

    /// Records this device's place in a book, and its furthest place when the place goes back from a further one.
    @discardableResult
    public mutating func recordPlace(_ pos: FilePos, in book: UUID, wallMs: UInt64) throws -> [Op] {
        try Self.placeEdits(pos, in: book, me: me, state: state).map { record($0.key, $0.value, wallMs: wallMs) }
    }

    static func placeEdits(_ pos: FilePos, in book: UUID, me: Dev, state: ReplicaState) throws -> [(key: String, value: JSONValue)] {
        var edits: [(key: String, value: JSONValue)] = []
        let here = SyncKey.position(book, me), far = SyncKey.furthest(book, me)
        if let previous = state.value(here), let left = previous["bf"]?.double, left > pos.bf,
           previous["rs"] == nil || previous["rt"] != nil,
           left > (state.value(far)?["bf"]?.double ?? -1) {
            edits.append((far, previous))
        }
        edits.append((here, try pos.encodedJSON()))
        return edits
    }

    /// Takes in another device's op. Returns whether the state changed and whether the op's clock was far ahead.
    @discardableResult
    public mutating func receive(_ op: Op, from d: Dev, wallMs: UInt64) -> (changed: Bool, skewed: Bool) {
        let changed = state.apply(op, from: d)
        let skewed = clock.receive(op.t, wallMs: wallMs)
        return (changed, skewed)
    }

    public mutating func cover(_ d: Dev, through seq: UInt64) { state.cover(d, through: seq) }

    /// Takes in an op of `d` that this replica already covers: it changes nothing, unless it is newer than what the
    /// key holds, which means a snapshot joined here purged it after it superseded that value. Then the older value
    /// goes too, when it is covered, as it did on the device that purged. Returns whether the key changed.
    /// A restored copy's own register on `key`, op `seq`, is the same edit as one the original published: it
    /// becomes what the original's history holds for the key, `settled` (nil when a snapshot purged it).
    @discardableResult
    mutating func settleCopy(_ key: String, seq: UInt64, as settled: Reg?) -> Bool {
        guard let r = state.regs[key], r.d == me, r.s == seq else { return false }
        state.settle(key, settled)
        return true
    }

    mutating func receiveCovered(_ op: Op, from d: Dev, wallMs: UInt64) -> Bool {
        clock.receive(op.t, wallMs: wallMs)
        guard let cur = state.regs[op.k], Reg(v: op.v, t: op.t, d: d, s: op.s).isNewer(than: cur) else { return false }
        if state.dropPurged(op.k) { return true }
        return state.apply(op, from: d)
    }

    public mutating func join(_ other: ReplicaState, wallMs: UInt64) {
        state.join(other)
        seq = Swift.max(seq, state.vv[me, default: 0])
        if let newest = other.regs.values.map(\.t).max() { clock.receive(newest, wallMs: wallMs) }
    }

    public mutating func compact(_ policy: CompactionPolicy) { state = state.compacted(policy) }
}
