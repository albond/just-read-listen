import Foundation

// One device's replica of the library in sync format 2, and its traffic with the library backend: local edits
// become ops in the journal, `push` publishes them through this device's head, and `pull` takes in the other
// devices' heads. Everything the shelf shows is derived from `state`.

/// What a replica needs from the world, so a test can run many of them on one simulated clock.
public struct ReplicaEnvironment: Sendable {
    public var now: @Sendable () -> Date
    /// Mints a device id, for a device that finds it is a copy of another.
    public var newDevice: @Sendable () -> Dev
    /// How many files are read at once.
    public var parallel: Int
    /// A head that changed only in what the device has seen is rewritten at most this often.
    public var seenRefresh: TimeInterval
    /// When snapshots are due, and how long old files are kept.
    public var snapshots: SnapshotPolicy

    public init(now: @escaping @Sendable () -> Date = { Date() }, newDevice: @escaping @Sendable () -> Dev = { Dev.random() },
                parallel: Int = 6, seenRefresh: TimeInterval = 6 * 3600, snapshots: SnapshotPolicy = SnapshotPolicy()) {
        self.now = now
        self.newDevice = newDevice
        self.parallel = max(1, parallel)
        self.seenRefresh = seenRefresh
        self.snapshots = snapshots
    }
}

public struct PushReport: Sendable, Hashable {
    public enum Skipped: Sendable, Hashable {
        /// Nothing new to publish.
        case nothing
        /// The device has not finished one full read pass yet.
        case firstPass
        /// Another push is running; it pushes again when done.
        case busy
    }

    public var skipped: Skipped?
    public var segments = 0
    public var headBytes = 0
    /// The `seq` of the head written.
    public var seq: UInt64 = 0
}

/// A device that found it is a copy of another took a new id, and made its unpublished ops again under it.
public struct Restamp: Sendable, Hashable {
    public var old: Dev
    public var new: Dev
    /// Each unpublished op, as it was and as it is now.
    public var ops: [Pair]

    public struct Pair: Sendable, Hashable {
        public var old: Op
        public var new: Op
    }
}

public struct PullReport: Sendable, Hashable {
    public var headsRead = 0
    public var segmentsRead = 0
    public var snapshotsRead = 0
    /// Keys whose register changed, for the projection into the library.
    public var changedKeys: Set<String> = []
    /// False when some head or segment could not be read yet; those are tried again on the next pull.
    public var complete = true
    /// Some head, segment or snapshot is on its way to this device (`ReadResult.pending`): it exists, but cannot be
    /// read here yet.
    public var waiting = false
    public var restamp: Restamp?
    /// This device's own head as listed, when the provider has it here but has not uploaded it (a full iCloud):
    /// nothing written here since reaches another device until it is. Nil when it is uploaded or was not listed.
    public var ownHeadWaiting: OwnHeadWaiting?

    public struct OwnHeadWaiting: Sendable, Hashable {
        public var path: String
        public var error: SyncError?
    }
}

public actor SyncReplica {
    public private(set) var library: any SyncBackend
    let journal: any OpJournal
    let store: any ReplicaStore
    let env: ReplicaEnvironment
    /// A random value kept only on this device and never in a backup, so a restored copy can tell it is a copy.
    public let inst: String
    public var info: DeviceInfo

    /// How the device describes itself from now on (a name given in Settings › Devices): the next head says so.
    public func describe(_ info: DeviceInfo) {
        if info != self.info { self.info = info }
    }

    var replica: LocalReplica
    /// The head this device last wrote.
    var lastHead: Head?
    var peers: [Dev: Peer] = [:]
    /// The file of each head kept, so saving does not encode them again.
    var files: [Dev: Data] = [:]
    /// What the next head announces besides ops.
    public var announcements = Announcements()
    /// The latest clock value given to an edit by its edit time in this launch: the next such edit goes after it.
    var lastEditStamp: HLC = .zero
    /// This device's publication starts over in another instance of the store (`reseal()`).
    public internal(set) var resealPending = false

    /// True once a pull has read every head; nothing is published before.
    public internal(set) var firstPassDone = false
    var polls = 0
    /// Set after a write, so the next listing takes the head's new signature without reading it back.
    var ownWriteUnseen = false
    var ownSignature: String?
    /// The head must be written again although nothing changed (it went missing, or could not be read back).
    var republish = false
    var pushing = false
    var pushAgain = false
    var pulling = false
    /// Segments read but not yet covered, kept for the next try.
    var segmentCache: [String: Segment] = [:]
    /// The record on disk was written under another inst: this is a restored copy of a device, which takes a new
    /// id before it publishes anything.
    var restoredCopy = false
    /// While a restored copy has not taken its new id: the inst its record was written under, kept there so a
    /// restart still tells it is a copy, and the last number its journal held when it came back. Ops up to that
    /// number came with the backup; the original may have published them itself.
    var copyInst: String?
    var copyBoundary: UInt64?
    /// The listing's signature of this device's head changed although nothing new was written: tags here are not
    /// to be trusted, and the head is checked on full passes only.
    var unstableSignatures = false
    /// `log/<me>/` was made in this launch.
    var logFolderReady = false
    /// The ops of a new id, kept in the record until the journal holds them, so a crash between the two writes
    /// never leaves the journal with ops of the old id.
    var journalRestart: [Op]?

    // Snapshots.

    /// The library the replica belongs to; snapshots of another are not joined.
    public var libraryID: UUID?
    /// The snapshot this device's head builds on.
    var base: Head.Base?
    /// Snapshots this device knows of, by path.
    var snaps: [String: SnapInfo] = [:]
    /// This device's segments its head no longer names, because its base holds them; deleted once the base is old
    /// enough. By path, with the last sequence number each holds.
    var retired: [String: UInt64] = [:]
    /// Files in `log/<me>/` that no head of this device names, with when this device first saw them so.
    var logOrphans: [String: Date] = [:]
    var lastLogSweep: Date?
    var lastSnapSweep: Date?
    /// When the replica was first made, standing in for the age of the newest snapshot while there is none.
    var created: Date?
    /// The last pull listed and resolved every head, and when it ran.
    public internal(set) var lastPullComplete = false
    var lastPullAt: Date?
    var snapFolderReady = false
    /// `snap/` as listed during this pull, when a head's snapshot was missing: each path with its listing's signature.
    var snapListing: [String: String]?
    /// Snapshots found missing that a listing showed, with that listing's signature when each was read again: one
    /// still missing is read once more only when its signature changes, never on every pull.
    var relisted: [String: String] = [:]
    /// Migration markers of other devices, with when this device first saw each.
    var markersSeen: [String: Date] = [:]
    /// Genesis ops are held that no snapshot holds yet; nothing is pushed before one does.
    var genesisPending = false
    /// Registers a joined snapshot purged, on keys this device still has unpublished ops on: those ops are older
    /// than what was purged, and are never published.
    var purged: [String: Reg] = [:]
    /// The ops this device made again under a new id, by new number, with their number under the old id.
    var copied: Copied?

    // Blobs, presence and the janitor.

    var upkeep = BlobUpkeep()
    /// Copies seen whole this session, as "place|sha": what eviction may rely on.
    var verified: Set<String> = []
    /// Presence lists read, by path; they never change.
    var presenceCache: [String: Presence] = [:]
    var presenceFolderReady = false
    /// Cached index of `x.<sha>.<place>` durable copy registers by SHA-256; nil until first requested.
    var storedIndex: [String: [String: StoredCopy]]?

    struct Peer: Sendable, Hashable {
        /// The listing signature and read tag of the head version last taken in completely.
        var signature: String?
        var tag: String?
        var head: Head?
        /// When this device last saw the head move on, by its own clock: ages of other devices are judged by it, as
        /// their clocks may be far off.
        var heard: Date?
    }

    /// When this device last saw `dev`'s head move on; the head's own date for one seen before this was kept.
    func lastHeard(_ dev: Dev) -> Date? { peers[dev].flatMap { $0.heard ?? $0.head?.at } }

    /// When this device last saw each other device's head move on, by its own clock.
    public var heard: [Dev: Date] { peers.compactMapValues { $0.heard ?? $0.head?.at } }

    public init(library: any SyncBackend, journal: any OpJournal, store: any ReplicaStore, device: Dev, inst: String,
                info: DeviceInfo, environment: ReplicaEnvironment = ReplicaEnvironment()) throws {
        self.library = library
        self.journal = journal
        self.store = store
        self.env = environment
        self.inst = inst
        self.info = info
        var replica = LocalReplica(me: device)
        var head: Head?
        var maintenance = Maintenance()
        if let record = try Self.readRecord(store, device: device, now: environment.now()) {
            replica = record.replica
            head = record.lastHead
            peers = record.peers
            maintenance = record.maintenance
            restoredCopy = record.inst != inst
            if restoredCopy {
                copyInst = record.inst
                copyBoundary = record.maintenance.copyBoundary ?? journal.lastSeq
                if record.maintenance.copyBoundary == nil {
                    // Kept under the old inst, so a restart before the new id still knows which ops came with the backup.
                    var kept = record
                    kept.maintenance.copyBoundary = copyBoundary
                    try store.save(kept.data())
                }
            }
            if let ops = record.journalRestart {
                // The device took a new id and stopped before the journal was started over.
                try journal.restart(with: ops)
            }
        } else {
            // A record exists before the first edit is journaled, so a backup that holds edits holds the inst too.
            maintenance.created = environment.now()
            var record = Record(replica: replica, lastHead: nil, peers: [:], inst: inst)
            record.maintenance = maintenance
            try store.save(record.data())
        }
        // Edits made after the record was saved are in the journal; ops the last head carried may still be there
        // if the device stopped before acknowledging them.
        let wall = HybridClock.wallMs(environment.now())
        for op in journal.pending { replica.replay(op, wallMs: wall) }
        let published = head?.seq ?? 0
        if published > 0 { try journal.acknowledge(through: published) }
        lastHead = head
        self.replica = LocalReplica(me: replica.me, state: replica.state, clock: replica.clock,
                                    seq: max(replica.seq, journal.lastSeq, published))
        libraryID = maintenance.library
        base = maintenance.base ?? head?.base
        snaps = maintenance.snaps
        retired = maintenance.retired
        logOrphans = maintenance.logOrphans
        lastLogSweep = maintenance.lastLogSweep
        lastSnapSweep = maintenance.lastSnapSweep
        created = maintenance.created ?? environment.now()
        genesisPending = maintenance.genesisPending
        purged = maintenance.purged
        copied = maintenance.copied
        upkeep = maintenance.blobs
        if let path = upkeep.presencePath { announcements.pres = Head.PresenceRef(path: path, n: upkeep.presenceCount) }
        resealPending = maintenance.reseal
        if resealPending {
            // Stopped between the record and the journal: the journal is started over again (the same ops).
            republish = true
            try journal.restart(with: Self.resealOps(self.replica.state, me: self.replica.me, pending: journal.pending))
        }
    }

    /// The record kept on this device, or nil when there is none. One that cannot be read is kept aside and replaced.
    static func readRecord(_ store: any ReplicaStore, device: Dev, now: Date) throws -> Record? {
        guard let data = try store.load() else { return nil }
        do {
            return try Record(data: data)
        } catch {
            try store.keepUnreadable(data)
            var record = Record(replica: LocalReplica(me: device), lastHead: nil, peers: [:], inst: nil)
            record.maintenance.created = now
            record.maintenance.copyBoundary = 0
            try store.save(record.data())
            return record
        }
    }

    /// The backend to use from now on: the same place, reached again (a new connection, a new security scope).
    public func use(_ backend: any SyncBackend) { library = backend }

    /// Names the library the replica belongs to. Snapshots of another library are never joined.
    public func belong(to library: UUID) throws {
        guard libraryID != library else { return }
        libraryID = library
        try save()
    }

    public var me: Dev { replica.me }
    public var state: ReplicaState { replica.state }
    public var seq: UInt64 { replica.seq }
    public var publishedHead: Head? { lastHead }
    /// The newest head read from each other device.
    public var devices: [Dev: Head] { peers.compactMapValues(\.head) }
    /// How many of each other device's ops its newest head names that this device has not taken in: those whose
    /// segments or snapshot could not be read yet. A device missing here is not behind.
    public var notTakenIn: [Dev: UInt64] {
        var out: [Dev: UInt64] = [:]
        for (dev, head) in devices where dev != me {
            let have = replica.state.vv[dev, default: 0]
            if head.seq > have { out[dev] = head.seq - have }
        }
        return out
    }

    /// The largest `seq` this device has ever used.
    var highWater: UInt64 { max(replica.seq, journal.lastSeq, lastHead?.seq ?? 0) }

    func wallMs() -> UInt64 { HybridClock.wallMs(env.now()) }

    // MARK: Edits

    /// Records local edits: each becomes an op, journaled before it is applied.
    @discardableResult
    public func record(_ edits: [(key: String, value: JSONValue)]) throws -> [Op] {
        var clock = replica.clock
        let wall = wallMs()
        var next = replica.seq
        let ops = edits.map { edit -> Op in
            next += 1
            return Op(s: next, t: clock.tick(wallMs: wall), k: edit.key, v: edit.value)
        }
        try journal.append(ops)
        for op in ops {
            replica.replay(op, wallMs: wall)
            noteStoredKeyChanged(op.k)
        }
        return ops
    }

    @discardableResult
    public func record(_ key: String, _ value: JSONValue) throws -> Op { try record([(key, value)])[0] }

    /// The clock's latest value: everything this device has seen or made so far is at or before it.
    public var clockLast: HLC { replica.clock.last }

    /// The stamp of a value that is no edit of a reader (a setting's default filling what the library lacks): older
    /// than every edit, so any device's edit of the same key, seen yet or not, wins over it.
    public static let oldestStamp = HLC(ms: 1, counter: 0)

    /// How far past the time it is recorded an edit time is taken (a clock set wrong, then right): no further.
    public static let editTimeAhead: TimeInterval = 5 * 60

    /// Records local edits stamped at the time they were made (`editedAt`); the others are stamped now.
    @discardableResult
    public func record(_ edits: [(key: String, value: JSONValue)], editedAt: [String: Date], seen: HLC,
                       oldest: Set<String> = []) throws -> [Op] {
        guard !editedAt.isEmpty || !oldest.isEmpty else { return try record(edits) }
        var clock = replica.clock
        let wall = wallMs()
        let cap = wall + UInt64(Self.editTimeAhead * 1000)
        var floor = max(seen, lastEditStamp)
        var next = replica.seq
        let ops = edits.map { edit -> Op in
            next += 1
            if oldest.contains(edit.key) { return Op(s: next, t: Self.oldestStamp, k: edit.key, v: edit.value) }
            guard let at = editedAt[edit.key] else { return Op(s: next, t: clock.tick(wallMs: wall), k: edit.key, v: edit.value) }
            var stamp = HLC(ms: min(HybridClock.wallMs(at), cap), counter: 0)
            if stamp <= floor {
                stamp = floor.counter == .max ? HLC(ms: floor.ms + 1, counter: 0) : HLC(ms: floor.ms, counter: floor.counter + 1)
            }
            floor = stamp
            clock.receive(stamp, wallMs: wall)
            return Op(s: next, t: stamp, k: edit.key, v: edit.value)
        }
        try journal.append(ops)
        for op in ops {
            replica.replay(op, wallMs: wall)
            noteStoredKeyChanged(op.k)
        }
        lastEditStamp = max(lastEditStamp, floor)
        return ops
    }

    /// Records this device's place in a book. The furthest place is the larger of this device's place and its
    /// `far` register, so `far` is written only when the place goes back from one further than it.
    @discardableResult
    public func recordPlace(_ pos: FilePos, in book: UUID) throws -> [Op] {
        try record(LocalReplica.placeEdits(pos, in: book, me: me, state: replica.state))
    }

    /// What the next head tells besides ops. The presence list is the replica's own, kept when none is given.
    public func announce(_ announcements: Announcements) {
        var next = announcements
        if next.pres == nil { next.pres = self.announcements.pres }
        self.announcements = next
    }

    // MARK: Push

    /// Publishes what the journal holds. One push runs at a time; a push asked for meanwhile runs right after.
    @discardableResult
    public func push() async throws -> PushReport {
        guard firstPassDone else { return PushReport(skipped: .firstPass) }
        guard !pushing else {
            pushAgain = true
            return PushReport(skipped: .busy)
        }
        pushing = true
        defer { pushing = false }
        var report = PushReport(skipped: .nothing)
        repeat {
            pushAgain = false
            if let written = try await pushOnce() { report = written }
        } while pushAgain
        return report
    }

    private func pushOnce() async throws -> PushReport? {
        if genesisPending { try await sealGenesis() }
        // A head written again (it went missing, or the store has an older one) names segments the store may have
        // lost with it: any missing, the publication starts over from the replica.
        if republish, !resealPending, lastHead != nil, try await !ownSegmentsPresent() { try reseal() }
        let published = lastHead?.seq ?? 0
        if let copied {
            // A copy the original published itself is that op: the register takes the original's id and number,
            // as every other device holds it (a snapshot that purged it already took the register away).
            for op in journal.pending where op.s > published {
                guard let old = copied.seqs[op.s], replica.state.vv[copied.old, default: 0] >= old else { continue }
                replica.settleCopy(op.k, seq: op.s, as: Reg(v: op.v, t: op.t, d: copied.old, s: old))
            }
        }
        let state = replica.state
        let me = self.me
        let purged = self.purged
        let copied = self.copied
        // An op of this device that another device's newer edit already superseded is left out: it can never win,
        // and published after that newer edit was purged it would bring the older value back.
        let live: (Op) -> Bool = { op in
            let mine = Reg(v: op.v, t: op.t, d: me, s: op.s)
            if let p = purged[op.k], p.isNewer(than: mine) { return false }
            // A copy of an op the original published itself.
            if let copied, let old = copied.seqs[op.s], state.vv[copied.old, default: 0] >= old { return false }
            guard let r = state.regs[op.k] else { return true }
            return !r.isNewer(than: mine)
        }
        let pending = journal.pending.filter { $0.s > published && live($0) }
        let seen = replica.state.vv
        let now = env.now()
        let stale = lastHead.map { now.timeIntervalSince($0.at) >= env.seenRefresh && $0.seen != seen } ?? true
        let described = lastHead.map {
            Announcements($0) == announcements && $0.name == info.name && $0.nm == info.nm && $0.kind == info.kind && $0.app == info.app
                && $0.base == base
                && $0.rules == Head.janitorRules
        } ?? false
        guard !pending.isEmpty || !described || stale || republish || highWater > published else { return nil }
        let plan = try Pusher.plan(me: me, inst: inst, info: info, previous: lastHead, base: base, pending: pending, seq: highWater,
                                   hlc: replica.clock.last, at: now, seen: seen, announcements: announcements,
                                   snapForm: env.snapshots.readsForm, keep: live)
        if !plan.segments.isEmpty, !logFolderReady {
            // Made once, so the first segment is one PUT rather than a refused PUT, the folders and the PUT again.
            try await library.ensureFolder("log/\(me.text)")
            logFolderReady = true
        }
        for segment in plan.segments {
            let created = try await library.write(segment.data, to: segment.path, mode: .createOnly)
            // A file already there under this name holds these bytes, unless an upload was cut short in it.
            if !created, let item = try await library.stat(segment.path), item.size != segment.data.count {
                try await library.write(segment.data, to: segment.path, mode: .replace)
            }
        }
        let path = Pusher.headPath(me)
        do {
            try await library.write(plan.headData, to: path, mode: .replace)
        } catch {
            // The write may have left part of a head in place; it is written again whatever happens next.
            republish = true
            throw error
        }
        // A pull that ran meanwhile gave this device a new id; its journal was started over, and the new id
        // publishes on the next push.
        guard me == plan.head.dev else { return nil }
        // The head is the commit point: from here the ops are published.
        for seg in lastHead?.segs ?? [] where !plan.head.segs.contains(seg) { retired[seg.path] = seg.to }
        lastHead = plan.head
        resealPending = false
        files[me] = plan.headData
        ownWriteUnseen = true
        republish = false
        upkeep.noteHead(plan.head.seq, at: now)
        try save()
        try journal.acknowledge(through: plan.head.seq)
        if !self.purged.isEmpty {
            let left = Set(journal.pending.map(\.k))
            self.purged = self.purged.filter { left.contains($0.key) }
        }
        if let copied = self.copied {
            let left = Set(journal.pending.map(\.s))
            self.copied = copied.seqs.keys.contains(where: left.contains) ? copied : nil
        }
        if library.caps.contains(.versions) { try await resolveOwnConflicts(path, written: plan.head.seq) }
        return PushReport(skipped: nil, segments: plan.segments.count, headBytes: plan.headData.count, seq: plan.head.seq)
    }

    /// Drops conflicting versions of this device's head once the version in place is the one just written.
    private func resolveOwnConflicts(_ path: String, written seq: UInt64) async throws {
        guard try await !library.conflictVersions(path).isEmpty else { return }
        if case .data(let data, _) = try await library.read(path, ifNot: nil), let head = try? Head(file: data), head.seq == seq,
           head.inst == inst {
            try await library.resolveConflicts(path)
        }
    }

    // MARK: Persistence

    func save() throws {
        var record = Record(replica: replica, lastHead: lastHead, peers: peers, inst: restoredCopy ? copyInst : inst)
        record.journalRestart = journalRestart
        record.maintenance = Maintenance(library: libraryID, base: base, snaps: snaps, retired: retired, logOrphans: logOrphans,
                                         lastLogSweep: lastLogSweep, lastSnapSweep: lastSnapSweep, created: created,
                                         genesisPending: genesisPending, purged: purged, copied: copied,
                                         copyBoundary: restoredCopy ? copyBoundary : nil)
        record.maintenance.blobs = upkeep
        record.maintenance.reseal = resealPending
        try store.save(record.data(files: files))
    }

    // MARK: Another instance of the store

    /// Starts this device's publication over for a store that is another instance than the one it last published to.
    public func reseal() throws {
        guard !restoredCopy else { return }
        resealPending = true
        lastHead = nil
        base = nil
        // What was known of the old store's files is not known of this one: nothing there is swept by it.
        snaps = [:]
        retired = [:]
        logOrphans = [:]
        files[me] = nil
        republish = true
        logFolderReady = false
        snapFolderReady = false
        presenceFolderReady = false
        // The presence list is written again in the new store; nothing of the old one is cleaned up there.
        upkeep.presencePath = nil
        upkeep.presenceDigest = nil
        upkeep.presenceOrphans = [:]
        announcements.pres = nil
        // The record first: once it says the publication starts over, a crash before the journal is rewritten is
        // completed at the next launch.
        try save()
        try journal.restart(with: Self.resealOps(replica.state, me: me, pending: journal.pending))
    }

    /// Every register of `me` as the op that made it, with the unpublished ops of the journal.
    static func resealOps(_ state: ReplicaState, me: Dev, pending: [Op]) -> [Op] {
        var byKey: [String: Op] = [:]
        for (k, r) in state.regs where r.d == me { byKey[k] = Op(s: r.s, t: r.t, k: k, v: r.v) }
        for op in pending where (byKey[op.k]?.s ?? 0) < op.s { byKey[op.k] = op }
        return byKey.values.sorted { $0.s < $1.s }
    }

    /// Whether every segment this device's last head names is in the store; checked before that head is written
    /// again, as a store that lost its head may have lost them too.
    func ownSegmentsPresent() async throws -> Bool {
        guard let segs = lastHead?.segs, !segs.isEmpty else { return true }
        let listed: Set<String>
        do {
            listed = Set(try await library.list("log/\(me.text)").map { "log/\(me.text)/\($0.name)" })
        } catch SyncError.notFound {
            listed = []
        }
        return segs.allSatisfy { listed.contains($0.path) }
    }

    /// Everything but the journal. Written as `v: 1` canonical JSON with the state in rows; read in that form and in
    /// the compressed one (`JRR2`, `v: 2`, columnar state + zlib + SHA-256 checksum) that one build wrote.
    struct Record {
        static let compressedMagic = Array("JRR2".utf8)
        static let compressedHeaderSize = 8

        var replica: LocalReplica
        var lastHead: Head?
        var peers: [Dev: Peer]
        /// The inst of the device that wrote the record.
        var inst: String?
        var journalRestart: [Op]?
        var maintenance = Maintenance()

        /// Plain `v: 1` by default: a device may go back to an older build, and builds before the compressed form
        /// cannot read it, so they would lose the record and rebuild the replica from the cloud. The compressed form
        /// becomes the default a release after every build in use reads it.
        func data(files: [Dev: Data] = [:], compressed: Bool = false) throws -> Data {
            func file(_ head: Head) throws -> String {
                if let data = files[head.dev] { return data.base64EncodedString() }
                return try head.encoded().base64EncodedString()
            }
            let snapshot = Snapshot(library: UUID(uuid: UUID_NULL), by: replica.me, hlc: replica.clock.last, state: replica.state)
            var peerFields: [String: JSONValue] = [:]
            for (dev, peer) in peers {
                var fields: [String: JSONValue] = [:]
                if let signature = peer.signature { fields["sig"] = .string(signature) }
                if let tag = peer.tag { fields["tag"] = .string(tag) }
                if let head = peer.head { fields["head"] = .string(try file(head)) }
                if let heard = peer.heard { fields["heard"] = .date(heard) }
                peerFields[dev.text] = .object(fields)
            }
            var o: [String: JSONValue] = [
                "v": .int(compressed ? 2 : 1),
                "me": .string(replica.me.text),
                "seq": .seq(replica.seq),
                "clock": .string(replica.clock.last.text),
                "state": compressed ? snapshot.compactJSON : snapshot.json,
                "peers": .object(peerFields),
            ]
            if let inst { o["inst"] = .string(inst) }
            if let journalRestart { o["restart"] = .array(journalRestart.map(\.json)) }
            if let lastHead { o["head"] = .string(try file(lastHead)) }
            o["maint"] = maintenance.json
            let raw = JSONValue.object(o).canonicalData
            guard compressed else { return raw }
            // Never refuse to save because of size: that would leave the older record on disk, out of step with the
            // journal. A record past what the compressed reader accepts goes out in the plain form, which has no cap.
            guard raw.count <= Envelope.maxRawLength else { return try data(files: files, compressed: false) }
            var out = Data(Self.compressedMagic)
            withUnsafeBytes(of: UInt32(raw.count).littleEndian) { out.append(contentsOf: $0) }
            out.append(try Envelope.deflate(raw))
            out.append(Envelope.checksum(raw))
            return out
        }

        init(replica: LocalReplica, lastHead: Head?, peers: [Dev: Peer], inst: String?) {
            self.replica = replica
            self.lastHead = lastHead
            self.peers = peers
            self.inst = inst
        }

        init(data: Data) throws {
            let json: JSONValue
            if data.prefix(Self.compressedMagic.count).elementsEqual(Self.compressedMagic) {
                let bytes = [UInt8](data)
                guard bytes.count >= Self.compressedHeaderSize + Envelope.checksumSize else { throw Envelope.Failure.tooShort }
                let rawLength = Int(bytes[4]) | Int(bytes[5]) << 8 | Int(bytes[6]) << 16 | Int(bytes[7]) << 24
                guard rawLength >= 0, rawLength <= Envelope.maxRawLength else { throw Envelope.Failure.tooLarge(rawLength) }
                let payload = Array(bytes[Self.compressedHeaderSize..<(bytes.count - Envelope.checksumSize)])
                let raw = try Envelope.inflate(payload, rawLength: rawLength)
                guard Array(bytes[(bytes.count - Envelope.checksumSize)...]) == Array(Envelope.checksum(raw)) else {
                    throw Envelope.Failure.badChecksum
                }
                json = try JSONValue(parsing: raw)
                let r = Reader(json, "replica")
                guard try r.int("v") == 2 else { throw RecordError.malformed("replica.v") }
            } else {
                json = try JSONValue(parsing: data)
            }
            let r = Reader(json, "replica")
            let version = try r.int("v")
            guard version == 1 || version == 2 else { throw RecordError.malformed("replica.v") }
            let me = try r.dev("me")
            let state = try Snapshot(json: try r.value("state")).state
            replica = LocalReplica(me: me, state: state, clock: HybridClock(last: try r.hlc("clock")), seq: try r.seq("seq"))
            func head(_ value: JSONValue?) throws -> Head? {
                guard let text = value?.string else { return nil }
                guard let data = Data(base64Encoded: text) else { throw RecordError.malformed("replica.head") }
                return try Head(file: data)
            }
            lastHead = try head(r.optional("head"))
            var peers: [Dev: Peer] = [:]
            for (key, value) in try r.value("peers").object ?? [:] {
                guard let dev = Dev(key) else { throw RecordError.malformed("replica.peers") }
                var peer = Peer(signature: value["sig"]?.string, tag: value["tag"]?.string, head: try head(value["head"]))
                if case .int(let ms)? = value["heard"] { peer.heard = Date(timeIntervalSince1970: Double(ms) / 1000) }
                peers[dev] = peer
            }
            self.peers = peers
            inst = r.optional("inst")?.string
            journalRestart = try r.optional("restart")?.array?.map(Op.init(json:))
            maintenance = try r.optional("maint").map(Maintenance.init(json:)) ?? Maintenance()
        }
    }
}
