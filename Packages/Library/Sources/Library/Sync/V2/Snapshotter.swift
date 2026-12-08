import Foundation

// Snapshots, compaction and the garbage collection of logs and snapshots. A snapshot is the join of
// everything one device held, minus what may be forgotten; every device joins every snapshot a head names, which
// is how a purge reaches the devices that were already up to date. A head builds on the newest snapshot that holds
// its device's ops, so it names only the segments after it, and the older segments go once that snapshot has been
// known for a while.

/// When snapshots are due and how long the files they replace are kept. The defaults are the specification's;
/// tests shrink them.
public struct SnapshotPolicy: Sendable, Hashable {
    /// A snapshot is due once this many ops, or this many bytes of segments and tails, came after the newest one.
    public var maxOps = 5000
    public var maxBytes = 256 * 1024
    /// Or once the newest is this old and anything changed since.
    public var maxAge: TimeInterval = 14 * 24 * 3600
    /// The writer is the smallest id among devices whose head is this recent, a Mac first.
    public var writerRecent: TimeInterval = 7 * 24 * 3600
    /// Any device writes one when the newest snapshot is this old.
    public var anyWriterAfter: TimeInterval = 21 * 24 * 3600
    /// A device whose head is older than this no longer holds back a purge.
    public var activeFor: TimeInterval = 180 * 24 * 3600
    /// A cleared register is dropped only when it is older than this.
    public var tombstoneAge: TimeInterval = 30 * 24 * 3600
    /// A segment the base holds goes once the base has been known this long.
    public var segmentGrace: TimeInterval = 3 * 24 * 3600
    /// A segment no head names goes once it has been seen so this long.
    public var orphanGrace: TimeInterval = 24 * 3600
    /// A snapshot goes once a newer one that holds all of it has been known this long.
    public var snapshotGrace: TimeInterval = 7 * 24 * 3600
    /// The folders `log/<me>/` and `snap/` are listed at most this often.
    public var sweepEvery: TimeInterval = 24 * 3600
    /// At least this many snapshots stay.
    public var keepSnapshots = 2
    /// A presence list the head no longer names goes after this long.
    public var presenceGrace: TimeInterval = 72 * 3600
    /// The newest snapshot form this device reads, which its head announces.
    public var readsForm = Snapshot.tablesForm

    // The janitor.

    /// It runs this often.
    public var janitorEvery: TimeInterval = 30 * 24 * 3600
    /// It is the smallest id among devices heard from within this long that reach the store.
    public var janitorActive: TimeInterval = 14 * 24 * 3600
    /// A blob or cover goes once the janitor has seen it unreferenced this long.
    public var unreferencedGrace: TimeInterval = 14 * 24 * 3600
    /// A pinned copy goes once no current book or request has named it this long.
    public var pinGrace: TimeInterval = 7 * 24 * 3600
    /// Another device's staging file goes after this long.
    public var stagingGrace: TimeInterval = 24 * 3600
    /// The folders of format 1 go once nothing has needed them this long.
    public var legacyGrace: TimeInterval = 60 * 24 * 3600
    /// A device's current books count while its head was heard within this long.
    public var currentFor: TimeInterval = 30 * 24 * 3600
    /// A request counts while its head was heard within this long.
    public var wantFor: TimeInterval = 14 * 24 * 3600

    public init() {}
}

/// What a device knows of one snapshot.
struct SnapInfo: Sendable, Hashable {
    enum Kind: String, Sendable {
        /// Read and joined.
        case joined
        /// Read to learn what it holds, not joined: one no head named.
        case read
        /// A snapshot that a joined one takes in whole; never read.
        case over
        /// Not there, or of another library.
        case missing
    }

    var kind: Kind
    var vv: VersionVector?
    /// When this device first knew of it; ages are never taken from remote dates.
    var seen: Date
}

/// The ops a restored copy made again under its new id: new number to old number, and the old id.
struct Copied: Sendable, Hashable {
    var old: Dev
    var seqs: [UInt64: UInt64]
}

/// What a replica keeps about snapshots and old files between launches.
struct Maintenance: Sendable, Hashable {
    var library: UUID?
    var base: Head.Base?
    var snaps: [String: SnapInfo] = [:]
    var retired: [String: UInt64] = [:]
    var logOrphans: [String: Date] = [:]
    var lastLogSweep: Date?
    var lastSnapSweep: Date?
    var created: Date?
    var genesisPending = false
    var purged: [String: Reg] = [:]
    var copied: Copied?
    var copyBoundary: UInt64?
    var blobs = BlobUpkeep()
    /// This device's publication starts over in another instance of the library's store (`SyncReplica.reseal`):
    /// set until a head of the new publication is written.
    var reseal = false

    var json: JSONValue {
        var o: [String: JSONValue] = [:]
        if let library { o["lib"] = .string(library.uuidString) }
        if let base { o["base"] = .object(["snap": .string(base.snap), "vvMe": .seq(base.vvMe)]) }
        o["snaps"] = .object(snaps.mapValues { info in
            var s: [String: JSONValue] = ["k": .string(info.kind.rawValue), "seen": .date(info.seen)]
            if let vv = info.vv { s["vv"] = .vector(vv) }
            return .object(s)
        })
        o["retired"] = .object(retired.mapValues(JSONValue.seq))
        o["orphans"] = .object(logOrphans.mapValues(JSONValue.date))
        if let lastLogSweep { o["logSweep"] = .date(lastLogSweep) }
        if let lastSnapSweep { o["snapSweep"] = .date(lastSnapSweep) }
        if let created { o["created"] = .date(created) }
        if genesisPending { o["genesis"] = true }
        if !purged.isEmpty {
            o["purged"] = .object(purged.mapValues { .array([$0.v, .string($0.t.text), .string($0.d.text), .seq($0.s)]) })
        }
        if let copied {
            o["copied"] = .object(["old": .string(copied.old.text),
                                   "seqs": .array(copied.seqs.sorted { $0.key < $1.key }.map { .array([.seq($0.key), .seq($0.value)]) })])
        }
        if let copyBoundary { o["copyBoundary"] = .seq(copyBoundary) }
        if blobs != BlobUpkeep() { o["blobs"] = blobs.json }
        if reseal { o["reseal"] = .bool(true) }
        return .object(o)
    }

    init(library: UUID? = nil, base: Head.Base? = nil, snaps: [String: SnapInfo] = [:], retired: [String: UInt64] = [:],
         logOrphans: [String: Date] = [:], lastLogSweep: Date? = nil, lastSnapSweep: Date? = nil, created: Date? = nil,
         genesisPending: Bool = false, purged: [String: Reg] = [:], copied: Copied? = nil, copyBoundary: UInt64? = nil) {
        self.library = library
        self.base = base
        self.snaps = snaps
        self.retired = retired
        self.logOrphans = logOrphans
        self.lastLogSweep = lastLogSweep
        self.lastSnapSweep = lastSnapSweep
        self.created = created
        self.genesisPending = genesisPending
        self.purged = purged
        self.copied = copied
        self.copyBoundary = copyBoundary
    }

    init(json: JSONValue) throws {
        let r = Reader(json, "maint")
        library = r.optional("lib")?.uuid
        if let b = r.optional("base") {
            let br = Reader(b, "maint.base")
            base = Head.Base(snap: try br.string("snap"), vvMe: try br.seq("vvMe"))
        }
        for (path, value) in r.optional("snaps")?.object ?? [:] {
            let sr = Reader(value, "maint.snaps")
            guard let kind = SnapInfo.Kind(rawValue: try sr.string("k")) else { throw RecordError.malformed("maint.snaps") }
            snaps[path] = SnapInfo(kind: kind, vv: sr.optional("vv") == nil ? nil : try sr.vector("vv"), seen: try sr.date("seen"))
        }
        for (path, value) in r.optional("retired")?.object ?? [:] {
            guard let to = value.seq else { throw RecordError.malformed("maint.retired") }
            retired[path] = to
        }
        let orphans = Reader(r.optional("orphans") ?? .object([:]), "maint.orphans")
        for key in orphans.fields.keys { logOrphans[key] = try orphans.date(key) }
        lastLogSweep = r.optional("logSweep") == nil ? nil : try r.date("logSweep")
        lastSnapSweep = r.optional("snapSweep") == nil ? nil : try r.date("snapSweep")
        created = r.optional("created") == nil ? nil : try r.date("created")
        genesisPending = r.optional("genesis")?.bool ?? false
        for (key, value) in r.optional("purged")?.object ?? [:] {
            guard let a = value.array, a.count == 4, let t = a[1].string.flatMap(HLC.init(text:)), let d = a[2].string.flatMap(Dev.init),
                  let s = a[3].seq else { throw RecordError.malformed("maint.purged") }
            purged[key] = Reg(v: a[0], t: t, d: d, s: s)
        }
        if let c = r.optional("copied") {
            let cr = Reader(c, "maint.copied")
            var seqs: [UInt64: UInt64] = [:]
            for pair in try cr.array("seqs") {
                guard let a = pair.array, a.count == 2, let n = a[0].seq, let o = a[1].seq else { throw RecordError.malformed("maint.copied") }
                seqs[n] = o
            }
            copied = Copied(old: try cr.dev("old"), seqs: seqs)
        }
        copyBoundary = r.optional("copyBoundary")?.seq
        blobs = try r.optional("blobs").map(BlobUpkeep.init(json:)) ?? BlobUpkeep()
        reseal = r.optional("reseal")?.bool ?? false
    }
}

/// What one round of maintenance did.
public struct MaintenanceReport: Sendable, Hashable {
    /// Ops the compactor recorded: books in the trash for 30 days made gone, old stats days folded.
    public var ops: [Op] = []
    /// The snapshot written, if one was.
    public var snapshot: String?
    /// Files deleted: this device's old segments and snapshots nobody needs.
    public var removed: [String] = []
    /// Registers changed by joining a snapshot found while sweeping.
    public var changedKeys: Set<String> = []
}

extension SyncReplica {
    // MARK: Joining

    /// The newest joined snapshot: the one that holds the most ops, of equals the one known here last. Names are
    /// not trusted for this, as a clock far ahead names an old snapshot after every newer one.
    var newestSnapshot: (path: String, vv: VersionVector, seen: Date)? {
        snaps.compactMap { path, info -> (path: String, vv: VersionVector, seen: Date, total: UInt64)? in
            guard info.kind == .joined, let vv = info.vv else { return nil }
            return (path, vv, info.seen, vv.values.reduce(0, &+))
        }
        .max { ($0.total, $0.seen, $0.path) < ($1.total, $1.seen, $1.path) }
        .map { ($0.path, $0.vv, $0.seen) }
    }

    /// Reads and joins one snapshot, or with `join` false only learns what it holds. Returns false when it cannot be
    /// read now (it is tried again later); a missing one, or one of another library, is remembered as missing.
    @discardableResult
    func takeSnapshot(_ path: String, _ report: inout PullReport, join: Bool = true) async throws -> Bool {
        let now = env.now()
        switch try await library.read(path, ifNot: nil) {
        case .data(let data, _):
            guard let snapshot = try? Snapshot(file: data) else {
                report.complete = false
                return false
            }
            report.snapshotsRead += 1
            if let libraryID, snapshot.library != libraryID {
                snaps[path] = SnapInfo(kind: .missing, vv: nil, seen: now)
                return false
            }
            // Known since it was first heard of, except one found missing before: known from now.
            let seen = snaps[path].flatMap { $0.kind == .missing ? nil : $0.seen } ?? now
            guard join else {
                snaps[path] = SnapInfo(kind: .read, vv: snapshot.state.vv, seen: seen)
                return true
            }
            let old = replica.state
            replica.join(snapshot.state, wallMs: wallMs())
            storedIndex = nil
            if let copied {
                // This device's copies of the original's ops take what the snapshot holds of them.
                for op in journal.pending where op.s > (lastHead?.seq ?? 0) {
                    guard let n = copied.seqs[op.s], snapshot.state.vv[copied.old, default: 0] >= n else { continue }
                    replica.settleCopy(op.k, seq: op.s, as: snapshot.state.regs[op.k])
                }
            }
            report.changedKeys.formUnion(Self.changedKeys(old, replica.state))
            for op in journal.pending where replica.state.regs[op.k] == nil {
                if let gone = old.regs[op.k], gone.isNewer(than: purged[op.k] ?? gone) || purged[op.k] == nil { purged[op.k] = gone }
            }
            snaps[path] = SnapInfo(kind: .joined, vv: snapshot.state.vv, seen: seen)
            for other in snapshot.over where snaps[other] == nil { snaps[other] = SnapInfo(kind: .over, vv: nil, seen: now) }
            return true
        case .missing:
            snaps[path] = SnapInfo(kind: .missing, vv: nil, seen: now)
            return false
        case .pending:
            // On its way: not missing, whatever an earlier read found.
            if snaps[path]?.kind == .missing { snaps[path] = nil }
            report.complete = false
            report.waiting = true
            return false
        case .unchanged:
            report.complete = false
            return false
        }
    }

    /// Joins every snapshot the heads build on that this device has not seen yet, newest first. One a joined
    /// snapshot takes in whole is never read: a new device reads one snapshot, however many heads name others.
    func joinSnapshots(of heads: [Head], _ report: inout PullReport) async throws {
        let now = env.now()
        // One found missing is looked for again after an hour: on iCloud it may only have been on its way.
        func unseen(_ path: String) -> Bool {
            guard let info = snaps[path] else { return true }
            return info.kind == .read || (info.kind == .missing && now.timeIntervalSince(info.seen) > 3600)
        }
        let wanted = Set(heads.compactMap(\.base?.snap)).filter(unseen)
        for path in wanted.sorted(by: >) where unseen(path) {
            try await takeSnapshot(path, &report)
        }
        if !awaitsSnapshot(of: heads) { adoptBase() }
    }

    /// Whether a head builds on a snapshot holding ops of its device that this device lacks, and that snapshot can
    /// still come (it was on its way, or could not be read yet; not found missing): a base taken now would be one
    /// that head is known to be ahead of.
    func awaitsSnapshot(of heads: [Head]) -> Bool {
        heads.contains { head in
            guard let base = head.base, replica.state.vv[head.dev, default: 0] < base.vvMe else { return false }
            guard let info = snaps[base.snap] else { return true }
            return info.kind == .read
        }
    }

    /// Makes sure this device holds `dev`'s ops through `seq`, as a head that builds on a snapshot says it should.
    /// The snapshot it names comes first; if that one is gone, any snapshot that holds as much will do, as one is
    /// deleted only after a newer snapshot that holds all of it exists. No base is taken while a snapshot one of
    /// `heads` builds on is still on its way, as in `joinSnapshots`.
    func joinCovering(_ dev: Dev, through seq: UInt64, preferring path: String, among heads: [Head],
                      _ report: inout PullReport) async throws -> Bool {
        func covered() -> Bool { replica.state.vv[dev, default: 0] >= seq }
        if covered() { return true }
        // Read again a snapshot joined before that holds those ops while the state no longer does: a restored copy
        // that took a new id gave back what it held of its old id's ops.
        let lost = snaps[path].map { $0.kind == .joined && ($0.vv?[dev] ?? 0) >= seq } ?? false
        if snaps[path] == nil || lost { try await takeSnapshot(path, &report) }
        if covered() { return true }
        guard snaps[path]?.kind == .missing else { return false }
        if snapListing == nil {
            let items = try await library.list("snap").filter { !$0.isFolder && $0.name.hasSuffix(".jrz") }
            snapListing = Dictionary(items.map { ("snap/" + $0.name, $0.signature) }, uniquingKeysWith: { a, _ in a })
        }
        // The snapshot the head names, found missing before, is read again as soon as the listing shows it, not an
        // hour later: on iCloud a snapshot only CloudKit holds can arrive after a head that names it came through
        // iCloud Drive, and until it is joined this device lacks every op of every device it holds. One the listing
        // shows that still reads as missing is read again only once the listing shows another version of it.
        if let signature = snapListing?[path], relisted[path] != signature {
            try await takeSnapshot(path, &report)
            if covered() {
                if !awaitsSnapshot(of: heads) { adoptBase() }
                return true
            }
            switch snaps[path]?.kind {
            case nil:
                // On its way after all: waited for, never stood in for by an older one.
                return false
            case .missing?:
                relisted[path] = signature
            default:
                break
            }
        }
        for candidate in (snapListing ?? [:]).keys.sorted(by: >) where snaps[candidate] == nil || snaps[candidate]?.kind == .read {
            try await takeSnapshot(candidate, &report)
            if covered() { break }
        }
        if !awaitsSnapshot(of: heads) { adoptBase() }
        return covered()
    }

    /// Builds this device's head on the joined snapshot that holds the most of its ops; of equals, on its own
    /// newest, else on the one that holds the most ops of all devices, else on the one it came to know last. So the
    /// head names only the segments after it, a snapshot stays named by its writer, whose purges every device then
    /// joins, and a new device builds on the newest snapshot, never on an older one it happened to read first.
    func adoptBase() {
        let mark = "-\(me.text)-"
        func rank(_ path: String, _ info: SnapInfo) -> (UInt64, Int, UInt64, Date, String)? {
            guard info.kind == .joined, let vv = info.vv else { return nil }
            return (vv[me, default: 0], path.contains(mark) ? 1 : 0, vv.values.reduce(0, &+), info.seen, path)
        }
        func less(_ a: (UInt64, Int, UInt64, Date, String), _ b: (UInt64, Int, UInt64, Date, String)) -> Bool {
            (a.0, a.1, a.2, a.3, a.4) < (b.0, b.1, b.2, b.3, b.4)
        }
        guard let best = snaps.compactMap({ rank($0.key, $0.value) }).max(by: less) else { return }
        if let base, let info = snaps[base.snap], let current = rank(base.snap, info), !less(current, best) { return }
        base = Head.Base(snap: best.4, vvMe: best.0)
    }

    // MARK: Maintenance

    /// The devices whose heads were written recently enough to hold back a purge, with what each has seen.
    func activeViews(_ now: Date) -> [Dev: DeviceView] {
        var views: [Dev: DeviceView] = [me: DeviceView(seq: replica.state.vv[me, default: 0], seen: replica.state.vv)]
        for (dev, head) in devices where now.timeIntervalSince(lastHeard(dev) ?? head.at) <= env.snapshots.activeFor {
            views[dev] = DeviceView(seq: head.seq, seen: head.seen)
        }
        return views
    }

    /// Whether this device is the one to write snapshots: the smallest id among devices with a recent head,
    /// preferring a Mac; any device once the newest snapshot is old.
    func isSnapshotWriter(_ now: Date) -> Bool {
        let policy = env.snapshots
        var pool: [(dev: Dev, kind: String)] = [(me, info.kind)]
        for (dev, head) in devices where now.timeIntervalSince(lastHeard(dev) ?? head.at) <= policy.writerRecent && !head.migrating {
            pool.append((dev, head.kind))
        }
        let macs = pool.filter { $0.kind == "mac" }
        if (macs.isEmpty ? pool : macs).min(by: { $0.dev < $1.dev })?.dev == me { return true }
        let since = newestSnapshot?.seen ?? created ?? now
        return now.timeIntervalSince(since) > policy.anyWriterAfter
    }

    /// Ops and bytes published since the newest snapshot, and its age.
    func sinceSnapshot(_ now: Date) -> (ops: UInt64, bytes: Int, age: TimeInterval) {
        let newest = newestSnapshot
        let held = newest?.vv ?? [:]
        var ops: UInt64 = 0
        for (dev, n) in replica.state.vv where n > held[dev, default: 0] { ops += n - held[dev, default: 0] }
        var bytes = 0
        var heads = Array(devices.values)
        if let lastHead { heads.append(lastHead) }
        for head in heads {
            bytes += head.segs.filter { $0.to > held[head.dev, default: 0] }.reduce(0) { $0 + Int($1.bytes) }
            bytes += head.tail.compressed.count
        }
        return (ops, bytes, now.timeIntervalSince(newest?.seen ?? created ?? now))
    }

    func snapshotDue(_ now: Date) -> Bool {
        let policy = env.snapshots
        let since = sinceSnapshot(now)
        guard since.ops > 0 else { return false }
        return since.ops > UInt64(policy.maxOps) || since.bytes > policy.maxBytes || since.age > policy.maxAge
    }

    /// One round of upkeep, after a pull and a push: the compactor's edits and a snapshot when one is due and this
    /// device is the writer, then the deletion of what nobody needs any more.
    @discardableResult
    public func maintain() async throws -> MaintenanceReport {
        var report = MaintenanceReport()
        guard firstPassDone, !restoredCopy else { return report }
        let now = env.now()
        if snapshotDue(now), isSnapshotWriter(now) {
            // Every head resolved this round: a pull a moment ago, or one now.
            if !lastPullComplete || lastPullAt.map({ abs(now.timeIntervalSince($0)) > 60 }) ?? true {
                report.changedKeys.formUnion(try await pull().changedKeys)
            }
        }
        if lastPullComplete, snapshotDue(now), isSnapshotWriter(now) {
            let heard = devices.compactMap { dev, head -> ReplicaState.HeardHead? in
                guard now.timeIntervalSince(lastHeard(dev) ?? head.at) <= env.snapshots.janitorActive else { return nil }
                return ReplicaState.HeardHead(dev: dev, at: head.at, seq: head.seq, seen: head.seen)
            }
            let edits = replica.state.maintenanceEdits(me: me, now: now, retention: TrashRetention.read(from: replica.state), heard: heard)
            if !edits.isEmpty {
                report.ops = try record(edits)
                report.changedKeys.formUnion(edits.map(\.key))
                try await push()
            }
            if journal.pending.isEmpty, (lastHead?.seq ?? 0) >= highWater,
               replica.state.vv.dominates(newestSnapshot?.vv ?? [:]) {
                report.snapshot = try await writeSnapshot(now)
            }
        }
        try await sweepLogs(now, &report)
        try await sweepSnapshots(now, &report)
        try await sweepPresence(now, &report)
        return report
    }

    /// Writes the snapshot of everything held minus what may be forgotten, joins it here (which is the purge on
    /// this device), and publishes a head that builds on it.
    private func writeSnapshot(_ now: Date) async throws -> String {
        let policy = CompactionPolicy(now: now, active: activeViews(now), tombstoneAge: env.snapshots.tombstoneAge)
        let compacted = replica.state.compacted(policy)
        let over = snaps.filter { $0.value.kind != .missing }.keys
        let snapshot = Snapshot(library: libraryID ?? UUID(uuid: UUID_NULL), by: me, hlc: replica.clock.last, state: compacted,
                                over: Array(over))
        // The tables only once every device with a head here reads them: a device on an earlier build must still
        // be able to join the snapshot its peers build on.
        let form = devices.values.map(\.snapForm).reduce(min(env.snapshots.readsForm, Snapshot.tablesForm), min)
        let data = try snapshot.encoded(form: form)
        let path = Snapshot.path(hlc: snapshot.hlc, by: me, file: data)
        try await writeImmutable(data, to: path, folder: "snap")
        replica.join(compacted, wallMs: wallMs())
        storedIndex = nil
        snaps[path] = SnapInfo(kind: .joined, vv: compacted.vv, seen: now)
        adoptBase()
        try save()
        try await push()
        return path
    }

    /// Writes a file that never changes; one already there with the same size is these bytes.
    func writeImmutable(_ data: Data, to path: String, folder: String) async throws {
        if folder == "snap", !snapFolderReady {
            try await library.ensureFolder(folder)
            snapFolderReady = true
        }
        let created = try await library.write(data, to: path, mode: .createOnly)
        if !created, let item = try await library.stat(path), item.size != data.count {
            try await library.write(data, to: path, mode: .replace)
        }
    }

    /// Deletes this device's segments its base holds, once the base has been known long enough, and once a day the
    /// segments no head of this device names (left by a push that stopped before its head).
    private func sweepLogs(_ now: Date, _ report: inout MaintenanceReport) async throws {
        let policy = env.snapshots
        var changed = false
        if let base, let info = snaps[base.snap], now.timeIntervalSince(info.seen) >= policy.segmentGrace,
           retired.values.contains(where: { $0 <= base.vvMe }),
           // Only once the store holds the snapshot: one written here that the provider has not uploaded (a full
           // iCloud) holds the ops for this device alone, and the segments are their only copy anywhere else.
           try await library.stat(base.snap)?.uploaded == true {
            for (path, to) in retired.sorted(by: { $0.key < $1.key }) where to <= base.vvMe {
                try await library.remove(path)
                retired[path] = nil
                report.removed.append(path)
                changed = true
            }
        }
        // When the sweeps last ran is not worth a save of its own: lost in a crash, a sweep only runs once more.
        if lastLogSweep.map({ now.timeIntervalSince($0) >= policy.sweepEvery }) ?? true {
            lastLogSweep = now
            let before = logOrphans
            let named = Set(lastHead?.segs.map(\.path) ?? []).union(retired.keys)
            var present: Set<String> = []
            for item in try await library.list("log/\(me.text)") where !item.isFolder && item.name.hasSuffix(".jrs") {
                let path = "log/\(me.text)/\(item.name)"
                guard !named.contains(path) else { continue }
                present.insert(path)
                let first = logOrphans[path] ?? now
                logOrphans[path] = first
                if now.timeIntervalSince(first) >= policy.orphanGrace {
                    try await library.remove(path)
                    logOrphans[path] = nil
                    present.remove(path)
                    report.removed.append(path)
                }
            }
            logOrphans = logOrphans.filter { present.contains($0.key) }
            if logOrphans != before { changed = true }
        }
        if changed { try save() }
    }

    /// Once a day on every device: joins each snapshot of the library this device has not joined, so a purge made
    /// by a snapshot no head names any more (two written at once, say) still reaches every device. Then, by the
    /// snapshot writer only: deletes snapshots that a newer one holds whole once that one has been known for a
    /// week, keeping at least two and every one an active head builds on.
    private func sweepSnapshots(_ now: Date, _ report: inout MaintenanceReport) async throws {
        let policy = env.snapshots
        guard lastSnapSweep.map({ now.timeIntervalSince($0) >= policy.sweepEvery }) ?? true else { return }
        lastSnapSweep = now
        let listed = try await library.list("snap").filter { !$0.isFolder && $0.name.hasSuffix(".jrz") }
        let paths = listed.map { "snap/" + $0.name }
        // A snapshot holds older ones only once the store holds it: one the provider has not uploaded is no copy.
        let uploaded = Set(listed.filter(\.uploaded).map { "snap/" + $0.name })
        var pull = PullReport()
        let known = snaps
        for path in paths.sorted(by: >) where snaps[path] == nil || snaps[path]?.kind == .read {
            try await takeSnapshot(path, &pull)
        }
        report.changedKeys.formUnion(pull.changedKeys)
        // Not while a snapshot a head builds on is still on its way: an older one found here would be taken for it.
        if !awaitsSnapshot(of: Array(devices.values)) { adoptBase() }
        guard isSnapshotWriter(now) else {
            if snaps != known { try save() }
            return
        }
        var named: Set<String> = Set(base.map { [$0.snap] } ?? [])
        for (dev, head) in devices where now.timeIntervalSince(lastHeard(dev) ?? head.at) <= policy.activeFor {
            if let snap = head.base?.snap { named.insert(snap) }
        }
        var alive = Set(paths)
        // Oldest first, by when this device came to know them.
        func order(_ path: String) -> (Date, String) { (snaps[path]?.seen ?? .distantPast, path) }
        for path in paths.sorted(by: { order($0) < order($1) }) where !named.contains(path) && alive.count > policy.keepSnapshots {
            guard let vv = snaps[path]?.vv else { continue }
            let held = alive.contains { other in
                guard other != path, uploaded.contains(other), let info = snaps[other], info.kind != .missing, let theirs = info.vv,
                      theirs.dominates(vv), now.timeIntervalSince(info.seen) >= policy.snapshotGrace else { return false }
                // Of two that hold the same, the one known first goes.
                return theirs != vv || order(other) > order(path)
            }
            guard held else { continue }
            try await library.remove(path)
            alive.remove(path)
            report.removed.append(path)
        }
        // What is known of snapshots stays bounded: those that exist, and those a head still names.
        snaps = snaps.filter { alive.contains($0.key) || named.contains($0.key) }
        if snaps != known { try save() }
    }
}
