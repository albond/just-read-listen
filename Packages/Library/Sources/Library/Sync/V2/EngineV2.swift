import Foundation
import ReaderCore
import Synchronization

// `SyncEngine` over sync format 2. Each sync reads `library.json` (migrating a format 1 folder the first time),
// pulls the heads, turns what changed on the shelf since the last sync into ops, projects the registers that
// changed into the shelf, pushes, and keeps the library tidy. Book files still travel under their stored names in
// `files/` and `current/`, as in format 1, until they are hashed.

/// What the engine remembers between syncs of format 2, next to the replica's own record.
struct EngineMemory: Sendable {
    /// What the shelf held of each book after the last sync: a digest of each register, and of its place.
    struct BookMemory: Sendable, Hashable {
        var regs: [String: UInt64]
        var place: UInt64
    }

    var library: UUID?
    var books: [UUID: BookMemory] = [:]
    /// The digest of the settings as last sent or taken.
    var settings: UInt64?
    /// The digest of each setting as last sent or taken, by its path: only the settings changed here since go out.
    var settingLeaves: [String: UInt64] = [:]
    /// The groups of settings this device synced itself at the last sync (`SettingChanges.groups`); nil before the
    /// first sync of a build that keeps them. Builds up to 202612050225 drop it, which only means no group is taken
    /// as switched on at the next sync.
    var ownSettingGroups: Set<String>?
    /// Where this device kept the book files at its last sync ("place|summary").
    var ownFiles: String?
    /// Books whose changes from other devices are still to be put on the shelf.
    var pending: Set<UUID> = []
    /// Covers named by ops of this device that are still to be uploaded.
    var coverUploads: Set<String> = []
    /// Book files known to be on the files backend, by stored name.
    var uploaded: Set<String> = []
    /// Covers that were not there, with when they were last looked for.
    var missingCovers: [String: Date] = [:]
    /// How many times in a row each of those was looked for in vain, which spaces out the next look.
    var missingCoverTries: [String: Int] = [:]
    /// When each of those was first looked for in vain in the store and not found there; a cover found or no longer
    /// named leaves it. After `coverRetakeAfter` the book takes its own file's cover again.
    var coverMissingSince: [String: Date] = [:]
    /// Books that keep the cover they have here until the one the library names (by its local name) has arrived.
    var coverWaits: [UUID: String] = [:]
    /// The repair index: the covers each store is known to hold, by the store's name, so each is looked for
    /// there once.
    var coverIndex: [String: Set<String>] = [:]
    /// Covers re-encoded here to the canonical size whose `cov` op has not gone yet, by book: the cover's name here,
    /// the hash of the cover it replaces, sent as `from`, and the op that named that cover, sent as `fd`.
    var coverFrom: [UUID: CoverFrom] = [:]
    /// The op whose cover this device replaced when it last changed a book's cover (`EngineMemory.dotText`): a
    /// re-encode of that same op's cover, made meanwhile by a device that had not seen the change, loses to it.
    var coverReplaced: [UUID: String] = [:]

    struct CoverFrom: Sendable, Hashable {
        var name: String
        var from: String
        var dot: String
    }

    /// An op's dot as text, "<device>.<seq>".
    static func dotText(_ dot: Dot) -> String { "\(dot.dev.text).\(dot.seq)" }
    /// The edits this device made under format 1 since its last sync there have been taken in.
    var legacyAbsorbed = false
    /// The SHA-256 of book files by file id, worked out here or read from the library, and of covers by name.
    var hashes: [UUID: String] = [:]
    var coverHashes: [String: String] = [:]
    /// Books whose file hashes changed here, to be compared with the library at the next sync.
    var rehashed: Set<UUID> = []
    /// Files this device asks another device for.
    var wants: [Head.Want] = []
    /// This device's last real reading, which its head announces.
    var lastReading: Head.LastReading?
    /// The offer to continue another device's reading was declined, up to that device's reading at this date.
    var silenced: [String: Date] = [:]
    /// Each book's reading by the reading rule (`RealReading`), so a kill between syncs does not reset a session.
    var readings: [UUID: RealReading] = [:]
    /// The instance of the library's store this device last published to: its owner marker's
    /// `instance`, "" for a store without one, nil before the first look.
    var storeInstance: String?
    /// Books this device merged into a book of the same files, by the merged book: the
    /// keeper. Kept until the merge is sent, so a stop between the shelf change and the sync never turns the
    /// merge into a removal.
    var sameFileMerges: [UUID: UUID] = [:]
    /// The id this device had before it was found to be a copy (restored, moved by Quick Start), with that device's
    /// name, until the reader decides about it.
    var copiedFrom: CopiedFrom?
    /// Device ids that never confirm a copy here: ids this device was copied from.
    var unableToAck: Set<String> = []
    /// What the replica held of the other devices' ops when the shelf last followed it. A replica that holds more
    /// at the start of a sync took in changes a sync stopped before putting on the shelf (the system ended the app,
    /// or a step after the pull threw): the whole shelf is compared with it then. Nil before the first sync that
    /// kept it, which so compares the whole shelf once.
    var projected: VersionVector?
    /// When the first sync that waited for what the library lacks began (see `SyncEngine.behindWait`); nil while
    /// none waits. Kept so the wait is bounded across launches too.
    var behindSince: Date?

    struct CopiedFrom: Sendable, Hashable {
        var device: String
        var name: String
        var at: Date
    }

    var json: JSONValue {
        var o: [String: JSONValue] = [
            "books": .object(Dictionary(uniqueKeysWithValues: books.map { id, memory in
                (id.uuidString, JSONValue.object(["r": .object(memory.regs.mapValues { .string(String($0, radix: 36)) }),
                                                  "p": .string(String(memory.place, radix: 36))]))
            })),
            "pending": .array(pending.sorted { $0.uuidString < $1.uuidString }.map { .string($0.uuidString) }),
            "covers": .array(coverUploads.sorted().map(JSONValue.string)),
            "uploaded": .array(uploaded.sorted().map(JSONValue.string)),
            "missing": .object(missingCovers.mapValues(JSONValue.date)),
            "absorbed": .bool(legacyAbsorbed),
            "hashes": .object(Dictionary(uniqueKeysWithValues: hashes.map { ($0.key.uuidString, JSONValue.string($0.value)) })),
            "coverHashes": .object(coverHashes.mapValues(JSONValue.string)),
            "rehashed": .array(rehashed.sorted { $0.uuidString < $1.uuidString }.map { .string($0.uuidString) }),
            "wants": .array(wants.map(\.json)),
            "silenced": .object(silenced.mapValues(JSONValue.date)),
        ]
        if !missingCoverTries.isEmpty { o["missingTries"] = .object(missingCoverTries.mapValues { .int(Int64($0)) }) }
        if !coverMissingSince.isEmpty { o["missingSince"] = .object(coverMissingSince.mapValues(JSONValue.date)) }
        if !coverWaits.isEmpty {
            o["coverWaits"] = .object(Dictionary(uniqueKeysWithValues: coverWaits.map { ($0.key.uuidString, JSONValue.string($0.value)) }))
        }
        if let last = lastReading, let pos = last.pos.jsonOrNil {
            o["last"] = .object(["b": .string(last.b.uuidString), "pos": pos, "at": .date(last.at)])
        }
        if !readings.isEmpty {
            o["readings"] = .object(Dictionary(uniqueKeysWithValues: readings.map { ($0.key.uuidString, $0.value.json) }))
        }
        if !coverIndex.isEmpty { o["coverIndex"] = .object(coverIndex.mapValues { .array($0.sorted().map(JSONValue.string)) }) }
        if !coverFrom.isEmpty {
            o["coverFrom"] = .object(Dictionary(uniqueKeysWithValues: coverFrom.map {
                ($0.key.uuidString, JSONValue.object(["n": .string($0.value.name), "f": .string($0.value.from), "d": .string($0.value.dot)]))
            }))
        }
        if !coverReplaced.isEmpty {
            o["coverReplaced"] = .object(Dictionary(uniqueKeysWithValues: coverReplaced.map { ($0.key.uuidString, JSONValue.string($0.value)) }))
        }
        if let library { o["library"] = .string(library.uuidString) }
        if let settings { o["settings"] = .string(String(settings, radix: 36)) }
        if !settingLeaves.isEmpty { o["settingLeaves"] = .object(settingLeaves.mapValues { .string(String($0, radix: 36)) }) }
        if let ownSettingGroups { o["ownSettingGroups"] = .array(ownSettingGroups.sorted().map(JSONValue.string)) }
        if let ownFiles { o["ownFiles"] = .string(ownFiles) }
        if let storeInstance { o["store"] = .string(storeInstance) }
        if !sameFileMerges.isEmpty {
            o["sameFile"] = .object(Dictionary(uniqueKeysWithValues: sameFileMerges.map { ($0.key.uuidString, JSONValue.string($0.value.uuidString)) }))
        }
        if let copiedFrom {
            o["copiedFrom"] = .object(["d": .string(copiedFrom.device), "n": .string(copiedFrom.name), "at": .date(copiedFrom.at)])
        }
        if !unableToAck.isEmpty { o["unableToAck"] = .array(unableToAck.sorted().map(JSONValue.string)) }
        if let projected {
            o["projected"] = .object(Dictionary(uniqueKeysWithValues: projected.map { ($0.key.text, JSONValue.int(Int64(clamping: $0.value))) }))
        }
        if let behindSince { o["behindSince"] = .date(behindSince) }
        return .object(o)
    }

    init() {}

    init(json: JSONValue) throws {
        let r = Reader(json, "engine")
        library = r.optional("library")?.uuid
        for (key, value) in r.optional("books")?.object ?? [:] {
            guard let id = UUID(uuidString: key), let place = value["p"]?.string.flatMap({ UInt64($0, radix: 36) }) else { continue }
            var regs: [String: UInt64] = [:]
            for (k, v) in value["r"]?.object ?? [:] { if let h = v.string.flatMap({ UInt64($0, radix: 36) }) { regs[k] = h } }
            books[id] = BookMemory(regs: regs, place: place)
        }
        pending = Set((r.optional("pending")?.array ?? []).compactMap(\.uuid))
        coverUploads = Set((r.optional("covers")?.array ?? []).compactMap(\.string))
        uploaded = Set((r.optional("uploaded")?.array ?? []).compactMap(\.string))
        for (key, value) in r.optional("missing")?.object ?? [:] { if case .int(let ms) = value { missingCovers[key] = Date(timeIntervalSince1970: Double(ms) / 1000) } }
        for (key, value) in r.optional("missingTries")?.object ?? [:] { if case .int(let n) = value { missingCoverTries[key] = Int(n) } }
        for (key, value) in r.optional("missingSince")?.object ?? [:] {
            if case .int(let ms) = value { coverMissingSince[key] = Date(timeIntervalSince1970: Double(ms) / 1000) }
        }
        for (key, value) in r.optional("coverWaits")?.object ?? [:] {
            if let id = UUID(uuidString: key), let name = value.string { coverWaits[id] = name }
        }
        for (key, value) in r.optional("coverIndex")?.object ?? [:] { coverIndex[key] = Set((value.array ?? []).compactMap(\.string)) }
        for (key, value) in r.optional("coverFrom")?.object ?? [:] {
            if let id = UUID(uuidString: key), let name = value["n"]?.string, let from = value["f"]?.string, let dot = value["d"]?.string {
                coverFrom[id] = CoverFrom(name: name, from: from, dot: dot)
            }
        }
        for (key, value) in r.optional("coverReplaced")?.object ?? [:] {
            if let id = UUID(uuidString: key), let sha = value.string { coverReplaced[id] = sha }
        }
        legacyAbsorbed = r.optional("absorbed")?.bool ?? false
        settings = r.optional("settings")?.string.flatMap { UInt64($0, radix: 36) }
        for (key, value) in r.optional("settingLeaves")?.object ?? [:] {
            if let h = value.string.flatMap({ UInt64($0, radix: 36) }) { settingLeaves[key] = h }
        }
        if case .array(let groups)? = r.optional("ownSettingGroups") { ownSettingGroups = Set(groups.compactMap(\.string)) }
        ownFiles = r.optional("ownFiles")?.string
        storeInstance = r.optional("store")?.string
        for (key, value) in r.optional("sameFile")?.object ?? [:] {
            if let id = UUID(uuidString: key), let keeper = value.uuid { sameFileMerges[id] = keeper }
        }
        if let c = r.optional("copiedFrom"), let d = c["d"]?.string, case .int(let ms)? = c["at"] {
            copiedFrom = CopiedFrom(device: d, name: c["n"]?.string ?? "", at: Date(timeIntervalSince1970: Double(ms) / 1000))
        }
        unableToAck = Set((r.optional("unableToAck")?.array ?? []).compactMap(\.string))
        if let object = r.optional("projected")?.object {
            var vv: VersionVector = [:]
            for (key, value) in object { if let dev = Dev(key), case .int(let n) = value, n >= 0 { vv[dev] = UInt64(n) } }
            projected = vv
        }
        if case .int(let ms)? = r.optional("behindSince") { behindSince = Date(timeIntervalSince1970: Double(ms) / 1000) }
        for (key, value) in r.optional("hashes")?.object ?? [:] {
            if let id = UUID(uuidString: key), let h = value.string { hashes[id] = h }
        }
        for (key, value) in r.optional("coverHashes")?.object ?? [:] { if let h = value.string { coverHashes[key] = h } }
        rehashed = Set((r.optional("rehashed")?.array ?? []).compactMap(\.uuid))
        wants = (r.optional("wants")?.array ?? []).compactMap { item in
            let w = Reader(item, "engine.wants")
            guard let h = try? w.string("h"), let b = try? w.uuid("b"), let at = try? w.date("at") else { return nil }
            return Head.Want(h: h, b: b, at: at, u: w.optional("u")?.bool, r: w.optional("r")?.string)
        }
        for (key, value) in r.optional("readings")?.object ?? [:] {
            if let id = UUID(uuidString: key), let reading = RealReading(json: value) { readings[id] = reading }
        }
        for (key, value) in r.optional("silenced")?.object ?? [:] {
            if case .int(let ms) = value { silenced[key] = Date(timeIntervalSince1970: Double(ms) / 1000) }
        }
        if let l = r.optional("last") {
            let lr = Reader(l, "engine.last")
            if let b = try? lr.uuid("b"), let posVal = try? lr.value("pos"), let pos = FilePos(json: posVal), let at = try? lr.date("at") {
                lastReading = Head.LastReading(b: b, pos: pos, at: at)
            }
        }
    }

    func data() throws -> Data {
        let raw = json.canonicalData
        var out = Data()
        withUnsafeBytes(of: UInt32(raw.count).littleEndian) { out.append(contentsOf: $0) }
        out.append(try Envelope.deflate(raw))
        return out
    }

    init(data: Data) throws {
        guard data.count >= 4 else { throw RecordError.malformed("engine") }
        let length = data.prefix(4).withUnsafeBytes { Int(UInt32(littleEndian: $0.loadUnaligned(as: UInt32.self))) }
        try self.init(json: JSONValue(parsing: Envelope.inflate([UInt8](data.dropFirst(4)), rawLength: length)))
    }
}

/// The engine's clock as the replica reads it: the time the engine set when it began the step under way.
final class EngineClock: Sendable {
    private let date = Mutex<Date?>(nil)
    func set(_ value: Date) { date.withLock { $0 = value } }
    var now: Date { date.withLock { $0 } ?? Date() }
}

/// The engine's session of format 2 with one library: the replica and what the engine remembers.
@MainActor
final class EngineSession {
    let folder: URL
    let library: UUID
    let replica: SyncReplica
    let clock: EngineClock
    var memory: EngineMemory
    /// The shelf as the last sync left it, to tell which books changed since; nil after a launch.
    var lastShelf: [UUID: Book]?
    /// `library.json` as last read, with its tag and the address of the backend it was read from, so a quiet sync
    /// asks for it only if it changed (a 304 on WebDAV, a look at its size and time on a folder).
    var libraryRead: (address: String, tag: String, info: LibraryInfo)?
    /// What the head announced at the last sync: the books read now, the stores this device reaches.
    var cur: [UUID] = []
    var reach: [String] = [BlobName.library]
    /// Where the files live as this device was set up at the last sync, with the library backend.
    var places: BlobPlaces?
    /// The names in the folder of book files, read once per sync.
    var localFiles: Set<String> = []
    /// Books whose place changed here while they were being read, or whose new cover did not go up, held back from
    /// the last sync.
    var heldBack: Set<UUID> = []
    /// Recorded copies seen whole in a store that uploads later (iCloud Drive) during this session: a record an
    /// earlier build made for a copy that never uploaded is not trusted until it is seen so once.
    var copiesConfirmed: Set<String> = []
    /// Place ops recorded here that go to the key-value store once a head carries them.
    var acceleratedPending: [Op] = []
    /// Whether `learnHashes` has completed its initial full pass over the state in this session.
    var hashesInitialized = false
    /// Whether `applyStats` has populated `ReadingStats.others` at least once in this session.
    var statsApplied = false
    /// Whether `furthestFractions` has populated `SyncEngine.furthest` at least once in this session.
    var furthestComputed = false
    /// The owner marker of the library's store as last read, with its tag, so a quiet sync asks only if it changed.
    var storeMarkerRead: (address: String, tag: String, instance: String)?
    /// The app is in the foreground, as the next head says (`Head.fg`).
    var fg: Bool?
    /// The hashes this device serves now, and why it holds others back (`Head.srv`, `Head.hr`).
    var srv: Set<String> = []
    var hr: [String: String] = [:]
    /// When this device first saw each request of another device ("<dev>|<hash>"), by its own clock: a holder not
    /// chosen to serve takes over once the chosen one stays silent for long enough.
    var wantSeen: [String: Date] = [:]
    /// The books whose files the rule wants in storage at the last sync; nil while every book's files go there.
    var wanted: Set<UUID>?
    /// The hashes of the files the rule wants in storage, Recently Deleted and pins included; nil without a rule.
    var ruleWanted: Set<String>?
    /// Copies the rule no longer wants may be released: a rule is set, every device heard from lately reads it, and
    /// releases are on.
    var ruleLive = false
    /// The rule frees copies at all and every device heard from lately reads it: the grace of unwanted copies is
    /// counted, in the dry run too.
    var ruleCounted = false
    /// The hashes served in this sync, so the user-asked ones served first are not served again.
    var servedThisPass: Set<String> = []
    /// Holds, answers and the copies let go (`holds.json`), read once.
    lazy var holds: CustodyHolds = CustodyHolds.read(folder)

    var hashes: LocalHashes { LocalHashes(files: memory.hashes, covers: memory.coverHashes) }

    /// What the next head announces besides ops.
    var announcements: Announcements {
        Announcements(cur: cur, want: memory.wants, reach: reach, last: memory.lastReading, fg: fg, srv: Array(srv),
                      hr: hr)
    }

    func saveHolds() {
        try? holds.write(folder)
    }

    init(folder: URL, library: UUID, replica: SyncReplica, clock: EngineClock, memory: EngineMemory) {
        self.folder = folder
        self.library = library
        self.replica = replica
        self.clock = clock
        self.memory = memory
    }

    func save() throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try memory.data().write(to: folder.appendingPathComponent("engine.jrm"), options: .atomic)
    }
}

extension SyncEngine {
    /// The setting register that carries the app's settings as one value, until each setting has a key of its own.
    nonisolated static let settingsBlob = "_blob"

    /// The library backend may hold a library this device cannot see yet (its `library.json` has not arrived, or
    /// CloudKit could not be asked): no library is made, and a later sync tries again.
    public nonisolated static let libraryNotHereYet =
        SyncError.other("Looking for your library in iCloud\u{2026}")

    /// Where this device keeps its state of format 2.
    var v2Folder: URL { stateURL.deletingPathExtension().appendingPathExtension("v2") }

    enum LibraryHeaderRead {
        case none
        case legacy(LibraryHeader)
        case current(LibraryInfo, tag: String?)
    }

    /// Reads `library.json`: none in a new folder, the header of format 1, or the library of format 2.
    func readLibraryHeader(_ backend: any SyncBackend) async throws -> LibraryHeaderRead {
        var data: Data
        var tag: String?
        let known = v2?.libraryRead.flatMap { $0.address == backend.address ? $0 : nil }
        switch try await backend.read("library.json", ifNot: known?.tag) {
        case .missing: return .none
        case .unchanged where known != nil:
            return .current(known!.info, tag: known!.tag)
        case .data(let d, let t):
            data = d
            tag = t
        case .pending, .unchanged:
            // Still in the cloud: this file is small, and nothing goes on without it.
            data = try await backend.read("library.json")
        }
        guard let json = try? JSONValue(parsing: data), let format = json["format"]?.int else {
            throw SyncError.other("The sync folder's library.json cannot be read.")
        }
        if format <= 1 { return .legacy(try SyncCoding.decode(LibraryHeader.self, from: data)) }
        let info = try LibraryInfo(json: json)
        guard info.minReader <= 2 else { throw SyncError.other("The sync folder was written by a newer version of the app.") }
        return .current(info, tag: tag)
    }

    /// The session for `library`, opened from what this device keeps, or started afresh when it kept another one.
    func session(for library: UUID, backend: any SyncBackend) throws -> EngineSession {
        if let session = v2, session.library == library { return session }
        let folder = v2Folder
        let fm = FileManager.default
        var memory = (try? Data(contentsOf: folder.appendingPathComponent("engine.jrm"))).flatMap { try? EngineMemory(data: $0) }
        if let kept = memory, kept.library != library {
            // Another library: nothing known of the old one holds here, but its ops not yet sent stay, moved aside.
            try archiveV2(library: kept.library)
            memory = nil
        } else if memory == nil, let kept = Self.keptReplica(in: folder), kept != library {
            // No memory to tell (the first sync stopped before it was saved, or it cannot be read), but a replica or
            // ops of a library that cannot be confirmed as this one: moved aside too, never joined into this one.
            try archiveV2(library: kept)
        }
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let inst = try Self.instance(in: folder)
        var fresh = memory ?? EngineMemory()
        fresh.library = library
        let me = MigrationV1.dev(ofLegacy: Self.safeName(deviceID))
        let clock = EngineClock()
        clock.set(self.clock())
        let replica = try SyncReplica(library: backend, journal: Outbox(url: folder.appendingPathComponent("outbox.jl")),
                                      store: FileReplicaStore(url: folder.appendingPathComponent("replica.jrr")), device: me, inst: inst,
                                      info: deviceInfo, environment: ReplicaEnvironment(now: { clock.now }, snapshots: snapshotPolicy))
        let session = EngineSession(folder: folder, library: library, replica: replica, clock: clock, memory: fresh)
        v2 = session
        return session
    }

    /// What the state folder holds of a replica without its memory: `.some(library)` its record names, `.some(nil)`
    /// for a record that names none or cannot be read, or a journal without a record; nil when there is neither.
    static func keptReplica(in folder: URL) -> UUID?? {
        let fm = FileManager.default
        let record = folder.appendingPathComponent("replica.jrr"), journal = folder.appendingPathComponent("outbox.jl")
        let hasJournal = ((try? fm.attributesOfItem(atPath: journal.path)[.size] as? Int) ?? 0) > 0
        guard let data = try? Data(contentsOf: record) else { return hasJournal ? .some(nil) : nil }
        return .some((try? SyncReplica.Record(data: data))?.maintenance.library)
    }

    /// A random value kept only on this device and never in a backup: a device restored from one makes a new one,
    /// and so tells that it is a copy.
    static func instance(in folder: URL) throws -> String {
        var url = folder.appendingPathComponent("instance")
        if let text = try? String(contentsOf: url, encoding: .utf8), !text.isEmpty { return text }
        let text = String(UInt64.random(in: 1...UInt64.max), radix: 16)
        try text.write(to: url, atomically: true, encoding: .utf8)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? url.setResourceValues(values)
        return text
    }

    func resetV2() {
        let library = v2?.library ?? (try? Data(contentsOf: v2Folder.appendingPathComponent("engine.jrm"))).flatMap { try? EngineMemory(data: $0) }?.library
        v2 = nil
        // Should the move fail, the folder stays where it is: the next session moves it aside or refuses to start.
        try? archiveV2(library: library)
    }

    /// Moves this device's state of format 2 aside instead of deleting it, so ops in its `outbox.jl` that never
    /// reached a library are never lost: `<state>.v2-<library>-<UTC time>` next to it. Nothing is done with the
    /// copy yet; it is kept. Returns where it went, or nil when there was nothing to keep.
    @discardableResult
    func archiveV2(library: UUID?) throws -> URL? {
        let fm = FileManager.default
        let folder = v2Folder
        guard let items = try? fm.contentsOfDirectory(atPath: folder.path) else { return nil }
        guard !items.isEmpty else {
            try? fm.removeItem(at: folder)
            return nil
        }
        let stamp = Date.ISO8601FormatStyle(dateSeparator: .omitted, timeSeparator: .omitted, timeZone: .gmt)
        let base = "\(folder.lastPathComponent)-\(library?.uuidString ?? "unknown")-\(clock().formatted(stamp))"
        var target = folder.deletingLastPathComponent().appendingPathComponent(base)
        var n = 1
        while fm.fileExists(atPath: target.path) {
            n += 1
            target = folder.deletingLastPathComponent().appendingPathComponent("\(base)-\(n)")
        }
        try fm.moveItem(at: folder, to: target)
        // What was known of the old library's files rule goes with it: its unsent pins and unpins (`pin-edits.json`,
        // moved aside above) never reach another library, and its rule as last taken never stands for another's.
        pinEdits = nil
        knownRule = nil
        ruleQuestion = nil
        return target
    }

    // MARK: One sync

    func runV2(_ backend: any SyncBackend, _ mode: FilesMode, current: Set<Book.ID>, _ options: SyncOptions) async throws -> SyncReport {
        let now = clock()
        var report = SyncReport(date: now)
        coversOnlyVisible = options.lowData
        let library: UUID
        var migrated = false
        let knownTag = v2?.libraryRead.flatMap { $0.address == backend.address ? $0.tag : nil }
        let header = try await readLibraryHeader(backend)
        // The same `library.json` as at the last sync, in the same place: the same store (its marker is looked at
        // when the library is read anew, so a quiet sync stays one listing and one 304).
        var libraryUnchanged = false
        if case .current(_, let tag?) = header, tag == knownTag { libraryUnchanged = true }
        switch header {
        case .none:
            // Heads or book maps without `library.json` on a provider that brings files in any order (iCloud
            // Drive): a library is there whose `library.json` has not reached this device yet, and making one now
            // would make a second library. A share or a server shows what it holds at once: there the pointer is
            // gone for good (deleted by hand, a folder half deleted), and waiting would never end.
            if backend.caps.contains(.versions), try await Self.holdsLibraryFiles(backend) { throw Self.libraryNotHereYet }
            // The search for a library ends only on a definite answer: until then the shelf stays usable,
            // and a library is made only when the reader asks for a new one.
            if !startNewLibrary, await !backend.libraryAbsenceIsDefinite() { throw Self.libraryNotHereYet }
            startNewLibrary = false
            let info = LibraryInfo(library: UUID(), created: now)
            if try await backend.write(info.json.canonicalData, to: "library.json", mode: .createOnly) {
                library = info.library
            } else {
                // Another device made it a moment ago.
                guard case .current(let theirs, _) = try await readLibraryHeader(backend) else {
                    throw SyncError.other("The sync folder's library.json cannot be read.")
                }
                library = theirs.library
            }
        case .legacy(let header):
            library = MigrationV1.libraryID(created: header.created)
            guard try await migrate(backend, mode, current: current, options, header: header, library: library, report: &report) else {
                return report
            }
            migrated = true
        case .current(let info, _):
            library = info.library
        }
        progress = 0.1
        if case .current(let info, _) = header { libraryFromFormat1 = info.fromFormat1 } else { libraryFromFormat1 = migrated }
        try await exchange(backend, mode, current: current, options, library: library, migrated: migrated,
                           libraryUnchanged: libraryUnchanged, report: &report)
        if case .current(let info, let tag?) = header, let address = backend.address, v2?.library == info.library {
            v2?.libraryRead = (address, tag, info)
        } else {
            v2?.libraryRead = nil
        }
        return report
    }

    /// Whether a backend without `library.json` holds files only a library writes: a head or log segment of format 2,
    /// or a book map of format 1 (`books/<uuid>.json`). A folder of the user's own files holds none of them.
    nonisolated static func holdsLibraryFiles(_ backend: any SyncBackend) async throws -> Bool {
        func entries(_ folder: String) async throws -> [RemoteItem] {
            do { return try await backend.list(folder) } catch SyncError.notFound { return [] }
        }
        if try await entries("heads").contains(where: { $0.name.hasSuffix(".jrh") }) { return true }
        if try await !entries("log").isEmpty { return true }
        return try await entries("books").contains { item in
            item.name.hasSuffix(".json") && UUID(uuidString: String(item.name.dropLast(5))) != nil
        }
    }

    /// Whether this sync waits for what the library lacks (see `behindWait`), counting the time from the first that
    /// did, on this launch or an earlier one (the time is kept with the session's memory as soon as it is set).
    func waitsBehind(_ behind: Bool, session: EngineSession) -> Bool {
        guard behind else {
            session.memory.behindSince = nil
            return false
        }
        let now = clock()
        // None yet, or one ahead of now (the clock was set back): the wait starts now, and the time kept says so.
        if (session.memory.behindSince ?? .distantFuture) > now {
            session.memory.behindSince = now
            try? session.save()
        }
        return now.timeIntervalSince(session.memory.behindSince ?? now) < behindWait
    }

    /// Whether the replica holds ops of other devices that the shelf has not followed: more than it held when the
    /// shelf last did, or that is not known.
    static func holdsUnprojected(_ replica: SyncReplica, since projected: VersionVector?) async -> Bool {
        guard let projected else { return true }
        let me = await replica.me
        return !projected.dominates(await replica.state.vv.filter { $0.key != me })
    }

    /// The parts the options carry.
    func parts(_ options: SyncOptions) -> SyncParts {
        var parts: SyncParts = [.meta, .layout, .replacements]
        if options.statuses { parts.insert(.status) }
        if options.positions { parts.insert(.places) }
        return parts
    }

    private func exchange(_ backend: any SyncBackend, _ mode: FilesMode, current: Set<Book.ID>, _ options: SyncOptions, library: UUID,
                          migrated: Bool, libraryUnchanged: Bool = false, report: inout SyncReport) async throws {
        let session = try session(for: library, backend: backend)
        session.clock.set(clock())
        let replica = session.replica
        await replica.use(backend)
        try await replica.belong(to: library)
        try await resealIfRestored(session)
        if !libraryUnchanged || session.memory.storeInstance == nil {
            try await checkStoreInstance(backend, library: library, session: session)
        }
        let parts = parts(options)
        let firstHere = session.memory.books.isEmpty && session.lastShelf == nil
        let places = blobPlaces(backend, mode)
        session.places = places
        session.cur = current.sorted { $0.uuidString < $1.uuidString }
        session.reach = places.reach
        session.fg = foreground
        session.servedThisPass = []
        if session.memory.lastReading == nil { session.memory.lastReading = await replica.publishedHead?.last }
        // What this device had seen when its edits since the last sync were made: an edit is ordered after it
        // (edit-time stamping), however late the edit is recorded.
        let seenAtEdit = await replica.clockLast
        // Changes of other devices the replica took in that never reached the shelf: the whole shelf follows it now.
        let unprojected = await Self.holdsUnprojected(replica, since: session.memory.projected)

        // The core pass: pull, project, record, push and publish the places. Covers, book files
        // and requests come after it, so a deadline that ends the sync during a long transfer never drops a place
        // or a status.

        // 1. What the other devices did, and the hashes of book files and covers: those the library names, and
        // the covers held here (book files are hashed after the core pass).
        let pull = try await replica.pull()
        await noteCopied(pull.restamp, session: session)
        // A device that holds nothing of the library yet, behind what the other devices' heads say while what it
        // lacks is on its way: nothing goes on the shelf or out from a state known to be behind (a status of days
        // before would stand on the shelf, and a book here would go out over a newer change), until it arrives or
        // `behindWait` passes. The next sync tries again.
        let lacking = await replica.notTakenIn
        if waitsBehind(firstHere && !migrated && pull.waiting && !lacking.isEmpty, session: session) { throw Self.libraryNotHereYet }
        // The head this device wrote last still waits for the provider (a full iCloud): told like a book file that
        // waits, as nothing written here reaches another device meanwhile.
        if let waiting = pull.ownHeadWaiting { report.noteWaiting(waiting.path, error: waiting.error) }
        // The places the other devices published last, which the key-value store may bring before their heads.
        let accelerated = try await takeAcceleratedPlaces(session)
        let fullHashScan = !session.hashesInitialized || migrated || pull.restamp != nil
        learnHashes(await replica.state, session: session, onlyKeys: fullHashScan ? nil : pull.changedKeys)
        session.hashesInitialized = true
        session.localFiles = localFileNames()
        await hashLocalCovers(session)
        // Every device heard from lately reads the cover level: a new book names its cover at once.
        let coverLevel = await replica.everyHeardReads(Head.coverLevel, clock())
        progress = 0.3

        // 2. What changed here, as ops, against the state the pull left.
        let recorded = try await recordLocalChanges(session, mode: mode, parts: parts, options: options, coverLevel: coverLevel,
                                                    seenAtEdit: seenAtEdit, report: &report)
        let snapshot = recorded.snapshot
        let changes = recorded.changes
        let edits = recorded.edits
        let me = await replica.me
        progress = 0.45

        // 3. What changed, onto the shelf.
        let state = await replica.state
        let allChangedKeys = pull.changedKeys.union(edits.map(\.key)).union(accelerated)
        let needsShelfProjection = firstHere || migrated || unprojected
            || !changes.touched.isEmpty || !changes.project.isEmpty || !session.memory.pending.isEmpty
            || allChangedKeys.contains(where: Self.affectsShelfProjection)
        if needsShelfProjection {
            let shelf = Projection.Shelf(state, hashes: session.hashes)
            var ids = books(touchedBy: allChangedKeys, shelf: shelf)
            ids.formUnion(changes.touched)
            ids.formUnion(changes.project)
            ids.formUnion(session.memory.pending)
            if firstHere || migrated || unprojected || allChangedKeys.contains(where: { $0.hasPrefix("s.forgot.") }) {
                ids.formUnion(shelf.visible)
                ids.formUnion(snapshot.keys)
            }
            try await project(ids, shelf: shelf, parts: parts, snapshot: snapshot, session: session, backend: backend, report: &report)
            // A book kept on this device only is not in the library: nothing of it is remembered as sent, so it goes
            // out whole once the reader adds it.
            for id in localOnlyBooks where session.memory.books[id] != nil { session.memory.books[id] = nil }
        }
        if options.stats {
            // Days taken in before and never applied (a pull of upkeep or the janitor, a sync stopped after its pull)
            // are applied with the rest of what the replica holds.
            if !session.statsApplied || unprojected || pull.restamp != nil || allChangedKeys.contains(where: { $0.hasPrefix("t.") }) {
                applyStats(state: state, me: me)
                session.statsApplied = true
            }
        }
        // After a stop between pull and shelf, settings the replica took in then may not be applied either.
        let settingsChanged = unprojected ? Set(state.regs.keys) : pull.changedKeys.union(edits.map(\.key))
        applySettings(options, state: state, session: session, changed: settingsChanged, report: &report)
        session.memory.projected = state.vv.filter { $0.key != me }
        filesLocation = state.value(SyncKey.filesLocation).flatMap { try? $0.decode(as: FilesLocation.self) }
        report.filesLocation = filesLocation

        // The files rule and pins: what this device announces as read now, and which files go up.
        if !importOnly { try await applyFileRule(session, current: current, places: places, seenAtEdit: seenAtEdit) }

        // Books of the same files become one: the shelf change goes out with this core pass.
        if await mergeSameFiles(session) > 0 {
            guard store.retryUnwrittenShelf() else { throw Self.libraryNotSaved }
            let again = try await recordLocalChanges(session, mode: mode, parts: parts, options: options, coverLevel: coverLevel,
                                                     seenAtEdit: seenAtEdit, report: &report)
            let ids = again.changes.touched.union(again.changes.project)
            if !ids.isEmpty {
                let shelf = Projection.Shelf(await replica.state, hashes: session.hashes)
                try await project(ids, shelf: shelf, parts: parts, snapshot: again.snapshot, session: session, backend: backend, report: &report)
            }
        }

        // 4. The head: the core pass is published.
        await replica.announce(session.announcements)
        try await replica.push()
        await publishAcceleratedPlaces(session)
        await forgetSentMerges(session)
        try session.save()
        // The hashes the library names for the shelf's files are kept with the shelf: an import tells by them a file the
        // library holds already, whether or not its copy is here, also before the next sync has run.
        store.noteFileHashes(session.memory.hashes)
        report.corePassDone = true
        progress = 0.55
        // Out of time (leaving the app): what the core pass published stays; the transfers wait for the next sync.
        try Task.checkCancellation()

        // Serve-first: the files a reader on another device waits for go before every other
        // transfer, so a holder woken for a moment delivers them.
        if options.files, !importOnly {
            let first = try await serveRequests(places, session: session, onlyUserAsked: true, report: &report)
            if !first.isEmpty { try await replica.record(first) }
            await replica.announce(session.announcements)
            if !first.isEmpty { try await replica.push() }
        }

        // 5. Transfers, each queue in the order of `SyncPriority`: book files hashed, covers re-encoded and sent
        // (a cover op held back for its upload goes once the cover is stored), covers fetched, book files to where
        // they are kept, and the files other devices ask for; then what this device holds, and the head again.
        report.filesHashed = await hashLocal(session, current: current)
        if coverLevel, options.coverBackfill, !importOnly, await replica.isJanitor(of: BlobName.library, clock()) {
            report.coversReencoded = await reencodeCovers(state: await replica.state, session: session)
        }
        try await uploadCovers(backend, session: session, report: &report)
        if report.coversReencoded > 0
            || session.heldBack.contains(where: { id in store.book(id)?.coverName.map { !session.memory.coverUploads.contains($0) } ?? false }) {
            // Covers re-encoded or sent now: their ops go with this sync, through the same comparison as any edit.
            let again = try await recordLocalChanges(session, mode: mode, parts: parts, options: options, coverLevel: coverLevel,
                                                     seenAtEdit: seenAtEdit, uploadingTo: backend, report: &report)
            let ids = again.changes.touched.union(again.changes.project)
            if !ids.isEmpty {
                let shelf = Projection.Shelf(await replica.state, hashes: session.hashes)
                try await project(ids, shelf: shelf, parts: parts, snapshot: again.snapshot, session: session, backend: backend, report: &report)
            }
        }
        // Covers that could not be fetched before, looked for again though their books did not change.
        let coverRetry = try await retryMissingCovers(backend: backend, session: session)
        report.coversDown += coverRetry.fetched
        if !coverRetry.arrived.isEmpty {
            let shelf = Projection.Shelf(await replica.state, hashes: session.hashes)
            try await project(coverRetry.arrived, shelf: shelf, parts: parts, snapshot: session.lastShelf ?? snapshot, session: session,
                              backend: backend, report: &report)
        }
        progress = 0.6

        await retakeOwnCovers(session: session, report: &report)
        try await uploadCovers(backend, session: session, report: &report)
        if options.coverBackfill { try await repairCovers(backend, state: await replica.state, session: session, report: &report) }
        countCovers(&report)
        var stored = try await storeFiles(places, session: session, options: options, report: &report)
        if options.files { stored += try await serveRequests(places, session: session, report: &report) }
        if !stored.isEmpty { try await replica.record(stored) }
        try await fulfilRequests(places, session: session, report: &report)
        if !report.requestsFulfilled.isEmpty { session.localFiles = localFileNames() }
        // The release intents this device holds a file for are answered with its presence.
        let answer = await answerReleases(session)
        try await replica.publishPresence(heldHashes(session), keep: answer.keep, ack: session.holds.acks, force: answer.changed)
        await replica.announce(session.announcements)
        try await replica.push()
        progress = 0.7
        // 6. Snapshots, the clean-up of old files, and the janitor.
        let upkeep = try await replica.maintain()
        let janitor = try await replica.runJanitor(janitorStores(places, session: session))
        report.blobsRemoved = janitor.removed.count
        // Release intents, looked at on every sync; the copies this device let go, looked at again in the store; and
        // the books other devices ask this one for.
        if !importOnly {
            report.blobsRemoved += try await evaluateReleases(places, session: session)
            await planFiles(places, session: session)
            await recheckEvicted(places, session: session)
            let asked = await findAskedOfMe(session)
            if asked != askedOfMe { askedOfMe = asked }
        }
        let later = upkeep.changedKeys.union(janitor.ops.map(\.k))
        if !later.isEmpty {
            let laterState = await replica.state
            // Registers that came in with upkeep are not in a later pull's changed keys, so their hashes are taken now.
            learnHashes(laterState, session: session, onlyKeys: later)
            if later.contains(where: Self.affectsShelfProjection) {
                let laterShelf = Projection.Shelf(laterState, hashes: session.hashes)
                var laterIDs = books(touchedBy: later, shelf: laterShelf)
                if later.contains(where: { $0.hasPrefix("s.forgot.") }) {
                    laterIDs.formUnion(laterShelf.visible)
                    if let lastShelf = session.lastShelf { laterIDs.formUnion(lastShelf.keys) }
                }
                // Compare against `session.lastShelf ?? snapshot` (NOT a fresh `store.books` snapshot!) so any
                // shelf edit made by the user during Steps 3-5 is postponed into `pending` instead of overwritten.
                try await project(laterIDs, shelf: laterShelf, parts: parts, snapshot: session.lastShelf ?? snapshot,
                                  session: session, backend: backend, report: &report)
            }
            if options.stats, later.contains(where: { $0.hasPrefix("t.") }) {
                applyStats(state: laterState, me: me)
                session.statsApplied = true
            }
            applySettings(options, state: laterState, session: session, changed: later, report: &report)
        }
        progress = 0.8
        session.memory.legacyAbsorbed = true
        try session.save()
        let combinedChanged = allChangedKeys.union(later)
        if !session.furthestComputed || !changes.places.isEmpty || pull.restamp != nil || combinedChanged.contains(where: Self.affectsFurthest) {
            let reached = await replica.state.furthestFractions()
            if reached != furthest { furthest = reached }
            session.furthestComputed = true
        }
    }


    /// What `recordLocalChanges` recorded.
    struct Recorded {
        var snapshot: [UUID: Book]
        var changes: LocalChanges
        var edits: [(key: String, value: JSONValue)]
    }

    /// Step 2 of a sync: what changed on the shelf since the last sync, as ops against the state the pull left, each
    /// stamped at the time it was made. A `cov` op waits until its cover is in the library: no
    /// device ever reads a cover that is not there and lets its good one go for it.
    /// With `uploadingTo` (after the core pass), the covers the changes name go up before their ops are held back.
    func recordLocalChanges(_ session: EngineSession, mode: FilesMode, parts: SyncParts, options: SyncOptions, coverLevel: Bool,
                            seenAtEdit: HLC, uploadingTo backend: (any SyncBackend)? = nil, report: inout SyncReport) async throws -> Recorded {
        let replica = session.replica
        await replica.describe(deviceInfo)
        let me = await replica.me
        let before = await replica.state
        let editLevel = await replica.everyHeardReads(Head.editLevel, clock())
        let snapshot = Dictionary(store.books.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let stopFile = PendingReadingStops(folder: session.folder)
        let pendingStops = (try? stopFile.load()) ?? [:]
        let superseded = pendingStops.filter { id, stop in
            readings[id]?.supersedes(stop) == true || session.memory.readings[id]?.supersedes(stop) == true
        }
        stopFile.recorded(superseded)
        let stopped = pendingStops.filter { superseded[$0.key] == nil }
        for (id, reading) in stopped where readings[id] == nil { readings[id] = reading }
        // The reading sessions kept before a launch come back; each knows this device's real place of its book.
        for (id, reading) in session.memory.readings {
            if readings[id] == nil {
                readings[id] = reading
            } else if let accepted = reading.acceptedAt, accepted > (readings[id]?.acceptedAt ?? .distantPast) {
                readings[id]?.acceptedAt = accepted
            }
        }
        for id in Array(readings.keys) where readings[id]?.own == nil {
            if let own = before.value(SyncKey.position(id, me)).flatMap(FilePos.init(json:)), own.isReal { readings[id]?.own = own.plain }
        }
        readings = readings.filter { snapshot[$0.key] != nil }
        let due = parts.contains(.places) ? placesDue.union(stopped.keys) : []
        // Books kept on this device only after joining another account's library: one that library has, or one gone
        // from the shelf, leaves the list.
        let localOnly = localOnlyBooks
        let keptLocal = localOnly.filter { snapshot[$0] != nil && before.life($0) == nil }
        if keptLocal != localOnly { localOnlyBooks = keptLocal }
        var changes = localChanges(snapshot, state: before, session: session, parts: parts, me: me, editLevel: editLevel,
                                   localOnly: keptLocal, due: due, stopped: stopped)
        var accepted: [UUID: Date] = [:]
        for id in changes.memory.keys { accepted[id] = readings[id]?.acceptedAt }
        placesDue.subtract(due)
        session.memory.coverUploads.formUnion(changes.covers)
        if let backend { try await uploadCovers(backend, session: session, report: &report) }
        holdBackCovers(&changes, waiting: session.memory.coverUploads, shelf: snapshot, session: session,
                       early: coverLevel ? before : nil)
        let reencodesSent = markReencodes(&changes.edits, shelf: snapshot, session: session)
        var edits = changes.edits
        var editedAt = changes.editedAt
        // A re-encode is no edit of the reader's: stamped now, it yields to a cover picked meanwhile by its `from`.
        for id in reencodesSent { editedAt[SyncKey.cover(id)] = nil }
        let filesLocResult = filesLocationEdits(mode, state: before, previousOwnFiles: session.memory.ownFiles, now: report.date)
        edits += filesLocResult.edits
        if options.stats { edits += statsEdits(state: before, me: me) }
        var stagedSettingsMemory = session.memory
        let settingsBefore = session.memory.settings
        let leavesBefore = session.memory.settingLeaves
        let settings = settingsEdits(options, state: before, memory: &stagedSettingsMemory)
        let settingsMemoryChanged = stagedSettingsMemory.settings != settingsBefore || stagedSettingsMemory.settingLeaves != leavesBefore
            || stagedSettingsMemory.ownSettingGroups != session.memory.ownSettingGroups
        let updatedSettingLeaves = stagedSettingsMemory.settingLeaves.filter { leavesBefore[$0.key] != $0.value }
        let removedSettingLeaves = Set(leavesBefore.keys).subtracting(stagedSettingsMemory.settingLeaves.keys)
        edits += settings.edits
        if let changed = options.settingsEdited?() {
            for edit in settings.edits where !settings.fills.contains(edit.key) { editedAt[edit.key] = changed }
        }
        report.settingsUp = report.settingsUp || !settings.edits.isEmpty
        if !edits.isEmpty { try await replica.record(edits, editedAt: editedAt, seen: seenAtEdit, oldest: settings.fills) }
        noteCoverChanges(edits, before: before, reencodes: reencodesSent, session: session)
        var recordedPlaces: [(book: UUID, pos: FilePos)] = []
        for place in changes.places where readings[place.book]?.acceptedAt == accepted[place.book] {
            let ops = try await replica.recordPlace(place.pos, in: place.book)
            session.acceleratedPending += ops.filter { AcceleratedPlaces.carries($0, of: me) }
            recordedPlaces.append(place)
        }
        changes.places = recordedPlaces
        jumpedPlaces.subtract(changes.places.map(\.book))
        session.heldBack = changes.heldBack
        // Journaled: mutate only the specific fields changed by Step 2 so concurrent `@MainActor` updates to
        // `wants` or `silenced` across `await` suspension points are never overwritten.
        session.memory.ownFiles = filesLocResult.ownFiles
        if settingsMemoryChanged {
            session.memory.settings = stagedSettingsMemory.settings
            for (path, digest) in updatedSettingLeaves { session.memory.settingLeaves[path] = digest }
            for path in removedSettingLeaves { session.memory.settingLeaves[path] = nil }
            session.memory.ownSettingGroups = stagedSettingsMemory.ownSettingGroups
        }
        for (id, var book) in changes.memory {
            if readings[id]?.acceptedAt != accepted[id], let place = session.memory.books[id]?.place {
                book?.place = place
            }
            session.memory.books[id] = book
        }
        session.memory.rehashed.subtract(snapshot.keys)
        // Only a new real place is this device's last reading, which the head announces.
        let realPlaces = changes.places.filter { $0.pos.isReal && !changes.republished.contains($0.book) }
        if let newest = realPlaces.max(by: { $0.pos.lr < $1.pos.lr }), newest.pos.lr > (session.memory.lastReading?.at ?? .distantPast) {
            session.memory.lastReading = Head.LastReading(b: newest.book, pos: newest.pos, at: newest.pos.lr)
        }
        session.lastShelf = snapshot
        let readingsChanged = session.memory.readings != readings
        session.memory.readings = readings
        if !edits.isEmpty || !changes.places.isEmpty || settingsMemoryChanged || readingsChanged { try session.save() }
        if parts.contains(.places) {
            let recorded = changes.unchangedStops.union(changes.places.map(\.book))
            // A book gone, without a place, or kept on this device only has nothing to publish: its stop goes too.
            stopFile.recorded(stopped.filter {
                recorded.contains($0.key) || snapshot[$0.key]?.position == nil || localOnly.contains($0.key)
            })
        }
        // The settings' edits are in the journal and the memory saved: the app may let the reader's changes go.
        if options.settings { options.settingsRecorded?() }
        // An import's folder is not where this device's removals go: they stay to be sent by its own sync.
        if !importOnly { store.forgetRemovals(changes.forget) }
        // A restore is sent, or the library has the book on the shelf already (put back on another device too) or
        // never had it (it goes out as a new book).
        if !importOnly {
            // A book merged into another counts as on the shelf while that merge holds; one whose merge is over is
            // put back like a removed one, so its restore waits to be sent.
            var mergeShelf: Projection.Shelf?
            store.forgetRestored(changes.restored + store.restoredIDs.keys.filter { id in
                guard let life = before.life(id) else { return true }
                guard life.s == .into else { return life.s == .live }
                guard let book = store.book(id) else { return true }
                let shelf = mergeShelf ?? Projection.Shelf(before, hashes: session.hashes)
                mergeShelf = shelf
                return shelf.mergeHolds(id, files: book.files.map(\.id), localHashes: session.hashes.files)
            })
        }
        report.booksUp += changes.touched.count
        report.removed += changes.trashed
        return Recorded(snapshot: snapshot, changes: changes, edits: edits)
    }

    nonisolated static func affectsShelfProjection(_ key: String) -> Bool {
        key.hasPrefix("s.forgot.") || SyncKey.book(of: key) != nil || SyncKey.file(of: key) != nil
    }

    nonisolated static func affectsFurthest(_ key: String) -> Bool {
        if key.hasPrefix("s.forgot.") { return true }
        switch SyncKey.parse(key) {
        case .book(_, "life"), .position, .furthest: return true
        default: return false
        }
    }

    // MARK: Shelf to ops

    struct LocalChanges {
        var edits: [(key: String, value: JSONValue)] = []
        /// Current positions to publish.
        var places: [(book: UUID, pos: FilePos)] = []
        /// Books with ops recorded.
        var touched: Set<UUID> = []
        /// Books to put on the shelf as the library has them.
        var project: Set<UUID> = []
        /// Removals sent, or known already, which the shelf need not remember.
        var forget: [UUID] = []
        /// Books put back from Recently Deleted whose return is sent now.
        var restored: [UUID] = []
        var covers: Set<String> = []
        var trashed = 0
        /// Books whose changed place stays on this device for now: they are being read.
        var heldBack: Set<UUID> = []
        var unchangedStops: Set<UUID> = []
        /// Books whose published place is not a new real place (the real place kept with a new `u`, or one that is
        /// not real yet): they do not count as this device's last reading.
        var republished: Set<UUID> = []
        /// What the memory holds of each book once the edits are journaled; nil forgets a book.
        var memory: [UUID: EngineMemory.BookMemory?] = [:]
        /// When each edit was made here, by its key, where that is known: its op is stamped then.
        var editedAt: [String: Date] = [:]
    }

    /// When the edit a register's new value carries was made on the shelf: the date `LibraryStore` gave the part of
    /// the book it belongs to at the save that changed it. Nil where the shelf keeps no such date.
    nonisolated static func editTime(of key: String, value: JSONValue, in book: Book) -> Date? {
        func part(_ p: BookPart) -> Date? { book.edited[p.rawValue] }
        switch SyncKey.parse(key) {
        case .book(_, "cov"): return book.edited[LibraryStore.coverPart] ?? part(.meta)
        case .book(_, "st"): return part(.status)
        case .book(_, "opt"): return [part(.meta), part(.layout)].compactMap { $0 }.max()
        case .book(_, "pl"), .book(_, "pgs"): return part(.layout)
        case .book(_, "life"): return nil
        case .book: return part(.meta)
        case .replacement: return part(.replacements)
        case .file: return part(.layout)
        case .mark:
            switch value["k"]?.string {
            case "hl": return part(.highlights)
            case "bm": return part(.bookmarks)
            default: return [part(.highlights), part(.bookmarks)].compactMap { $0 }.max()
            }
        default: return nil
        }
    }

    /// Takes the `cov` ops of covers still `waiting` to go up out of the changes: the memory keeps the register as it
    /// was, and the book is looked at again by the next sync, which sends the op once the cover is stored.
    /// With `early` (the state before these changes, when every device heard from lately reads the cover level), the
    /// cover of a book the library has never named one for goes at once with the book: a device without the
    /// bytes shows the likeness and looks again until they land.
    func holdBackCovers(_ changes: inout LocalChanges, waiting: Set<String>, shelf: [UUID: Book], session: EngineSession,
                        early: ReplicaState? = nil) {
        guard !waiting.isEmpty else { return }
        var held: Set<UUID> = []
        changes.edits.removeAll { edit in
            guard case .book(let b, "cov") = SyncKey.parse(edit.key), edit.value["h"]?.string != nil,
                  let name = shelf[b]?.coverName, waiting.contains(name) else { return false }
            if let early, early.value(edit.key) == nil { return false }
            held.insert(b)
            if case .some(.some(var remembered)) = changes.memory[b] {
                remembered.regs[edit.key] = session.memory.books[b]?.regs[edit.key]
                changes.memory[b] = .some(remembered)
            }
            return true
        }
        changes.heldBack.formUnion(held)
    }

    static func memory(of book: Book, hashes: LocalHashes) -> EngineMemory.BookMemory {
        EngineMemory.BookMemory(regs: Projection.registers(of: book, hashes: hashes).mapValues(Projection.digest),
                                place: Projection.digest(Projection.placeValue(of: book)))
    }

    /// The edits made on the shelf since the last sync: each register whose value changed, the places read, books
    /// removed (to the trash, or into the book their files joined), and files taken out of books. A book this
    /// device has no memory of but the library knows is compared with the library: the newer edit wins, by the
    /// dates format 1 kept when that is what the device last synced with.
    func localChanges(_ shelf: [UUID: Book], state: ReplicaState, session: EngineSession, parts: SyncParts, me: Dev,
                      editLevel: Bool = false, localOnly: Set<UUID> = [], due: Set<UUID> = [],
                      stopped: [UUID: RealReading] = [:]) -> LocalChanges {
        var out = LocalChanges()
        let hashes = session.hashes
        var cachedIndex: Projection.Shelf?
        func shelfIndex() -> Projection.Shelf {
            if let existing = cachedIndex { return existing }
            let built = Projection.Shelf(state, hashes: hashes)
            cachedIndex = built
            return built
        }
        var cachedOwner: [UUID: UUID]?
        func fileOwners() -> [UUID: UUID] {
            if let existing = cachedOwner { return existing }
            var map: [UUID: UUID] = [:]
            for book in shelf.values {
                for file in book.files { map[file.id] = book.id }
            }
            cachedOwner = map
            return map
        }
        let legacy = session.memory.legacyAbsorbed ? nil : self.state
        var fileEdits: [(key: String, value: JSONValue)] = []
        var bookEdits: [(key: String, value: JSONValue)] = []
        var lifeEdits: [(key: String, value: JSONValue)] = []
        func enabled(_ key: String) -> Bool { !SyncParts.of(key).isDisjoint(with: parts) }
        var newKeys: [String: UUID] = [:]
        var oldKeys: [String: UUID] = [:]

        func emit(_ key: String, _ value: JSONValue, book: UUID, existing: Bool) {
            var value = value
            let local = shelf[book]
            var stampNow = false
            switch SyncKey.parse(key) {
            case .book(_, "st"):
                let implicit = local.map(LibraryStore.statusIsImplicit) ?? false
                let theirs = state.regs[key]
                let theirsImplicit = theirs?.v["imp"]?.bool == true
                // A status set here by reading (To read or Paused turned Reading) never beats an explicit status
                // set elsewhere that this device had not seen when it read: the shelf takes that one.
                if implicit, existing, let theirs, !theirsImplicit, let remembered = session.memory.books[book]?.regs[key],
                   Projection.digest(Projection.comparable(key, theirs.v)) != remembered {
                    out.project.insert(book)
                    return
                }
                // An explicit status beats one another device set by reading, even a later one: it is stamped now.
                if !implicit, theirsImplicit { stampNow = true }
                if implicit, editLevel, case .object(var o) = value {
                    o["imp"] = true
                    value = .object(o)
                }
                bookEdits.append((key, value))
            case .mark where editLevel:
                // The time of the edit travels with the mark: a device without a memory of the last
                // sync compares it, never the time the mark was made.
                if case .object(var o) = value, let at = local.flatMap({ Self.editTime(of: key, value: value, in: $0) }) {
                    o["et"] = .date(min(at, clock().addingTimeInterval(SyncReplica.editTimeAhead)))
                    value = .object(o)
                }
                bookEdits.append((key, value))
            case .book(_, "meta"):
                // A title or author changed after import marks the book as edited by hand.
                if case .object(var o) = value {
                    let theirs = state.value(key)?.object
                    if theirs?["ed"]?.bool == true || (existing && theirs != nil && (theirs?["t"] != o["t"] || theirs?["a"] != o["a"])) {
                        o["ed"] = true
                    }
                    value = .object(o)
                }
                bookEdits.append((key, value))
            case .book(_, "cov"):
                if value["h"]?.string != nil, let name = shelf[book]?.coverName { out.covers.insert(name) }
                bookEdits.append((key, value))
            case .file:
                fileEdits.append((key, value))
            default:
                bookEdits.append((key, value))
            }
            if !stampNow, let local, let at = Self.editTime(of: key, value: value, in: local) { out.editedAt[key] = at }
            out.touched.insert(book)
        }

        func place(_ book: Book) {
            guard parts.contains(.places), let position = book.position else { return }
            // Published when reading stops; until then the place is kept here only.
            if heldPlaces.contains(book.id), !due.contains(book.id) {
                out.heldBack.insert(book.id)
                return
            }
            let previous = state.value(SyncKey.position(book.id, me)).flatMap(FilePos.init(json:))
            guard var pos = Projection.filePos(position, lastRead: book.lastRead ?? clock(), in: book.files) else { return }
            var jumped = jumpedPlaces.contains(book.id)
            // While the voice reads the book here, the place says since when (`al`): "Listen here" elsewhere.
            let aloud = aloudBooks[book.id].map(HLC.text(of:))
            // A book read here under the reading rule publishes only its real place; the place on screen, when it
            // differs, rides along as the tentative place `u`.
            if let reading = readings[book.id] {
                let shown = pos
                if let real = reading.real ?? stopped[book.id]?.real {
                    pos = real
                    jumped = reading.jumped
                } else if var kept = previous, kept.isReal {
                    // The real place published before stays; republished, it is never a jump again.
                    if kept.sameSpot(shown) && kept.u == nil && kept.al == aloud {
                        if stopped[book.id] != nil { out.unchangedStops.insert(book.id) }
                        return
                    }
                    kept.h = nil
                    pos = kept
                    pos.u = nil
                    if !pos.sameSpot(shown) { pos.u = shown }
                    pos.al = aloud
                    out.places.append((book.id, pos))
                    out.republished.insert(book.id)
                    out.touched.insert(book.id)
                    return
                } else {
                    // No real place here yet: the place goes as one that is not real, so it is kept and listed.
                    pos.rs = Int(reading.counted.rounded())
                    pos.ss = HLC.text(of: reading.start)
                    pos.al = aloud
                    out.places.append((book.id, pos))
                    out.republished.insert(book.id)
                    out.touched.insert(book.id)
                    return
                }
                if !pos.sameSpot(shown) { pos.u = shown }
            }
            pos.al = aloud
            // Reading goes forward; a place reached through the contents, a search or a bookmark, or one well
            // behind this device's own last one, was reached by a jump.
            if jumped || (previous.map { $0.isReal && pos.bf < $0.bf - 0.01 } ?? false) { pos.h = .jump }
            // Reading on from a jump back is still that jump while another device's place lies further on: the
            // book stays where it was taken back to, instead of springing forward again at the next sync.
            if pos.h != .jump, let previous, previous.move == .jump,
               (shelfIndex().places[book.id] ?? []).contains(where: { $0.dev != me && $0.pos.bf > pos.bf + 0.01 }) {
                pos.h = .jump
            }
            out.places.append((book.id, pos))
            out.touched.insert(book.id)
        }

        /// Whether this device's value of a register the library also has, with no memory of the last sync,
        /// is the newer one.
        func localWins(_ key: String, _ book: Book, _ theirs: Reg, _ sections: SyncState.BookSync?) -> Bool {
            let section: [BookPart]
            switch SyncKey.parse(key) {
            case .book(_, "cov"):
                // The cover goes by the time it was chosen here, not by other edits of the book: a book that kept its
                // old cover while the new one was on its way must never send the old one back.
                guard sections == nil else { section = [.meta]; break }
                guard let edited = book.edited[LibraryStore.coverPart], edited > book.added else { return false }
                return HybridClock.wallMs(edited) > theirs.t.ms
            case .book(_, "st"): section = [.status]
            case .book(_, "opt"): section = [.meta, .layout]
            case .book(_, "pl"), .book(_, "pgs"): section = [.layout]
            case .book: section = [.meta]
            case .replacement: section = [.replacements]
            case .file: section = [.layout]
            case .mark(_, let id):
                let known = Set((sections?.bookmarks ?? []) + (sections?.highlights ?? []))
                if let sections {
                    // New here since the last sync of format 1, or changed here while the other side kept it.
                    if !known.contains(id) { return true }
                    let part: BookPart = state.value(key)?["k"]?.string == "hl" ? .highlights : .bookmarks
                    return !theirs.v.isNull && sections.sections[part]?.hash != SyncEngine.hash(part, of: book)
                }
                // Edit times on both sides, never the time the mark was made: this device's last edit of its
                // marks of that kind, and the other side's `et`, else the time of its op (stamped at edit time).
                let bookmark = book.bookmarks.first { $0.id == id }
                let created = bookmark?.created ?? book.highlights.first { $0.id == id }?.created
                let mine = book.edited[(bookmark != nil ? BookPart.bookmarks : BookPart.highlights).rawValue] ?? created
                let theirsAt: UInt64
                if case .int(let ms)? = theirs.v["et"], ms >= 0 { theirsAt = UInt64(ms) } else { theirsAt = theirs.t.ms }
                return (mine.map { HybridClock.wallMs($0) } ?? 0) > theirsAt
            default: section = []
            }
            if let sections { return section.contains { sections.sections[$0]?.hash != SyncEngine.hash($0, of: book) } }
            // A part dated no later than the book was added is as the import made it: a book added here that the
            // library has already (the same file added on another device, `ContentID`) takes the library's.
            guard let edited = section.compactMap({ book.edited[$0.rawValue] }).max(), edited > book.added else { return false }
            return HybridClock.wallMs(edited) > theirs.t.ms
        }

        for book in shelf.values.sorted(by: { $0.id.uuidString < $1.id.uuidString })
            where session.lastShelf?[book.id] != book || session.memory.rehashed.contains(book.id)
                || session.heldBack.contains(book.id) || due.contains(book.id) {
            let regs = Projection.registers(of: book, hashes: hashes)
            let memory = session.memory.books[book.id]
            for key in regs.keys { newKeys[key] = book.id }
            if let memory {
                for key in memory.regs.keys { oldKeys[key] = book.id }
                for (key, value) in regs.sorted(by: { $0.key < $1.key }) where enabled(key) && memory.regs[key] != Projection.digest(value) {
                    emit(key, value, book: book.id, existing: true)
                }
                if due.contains(book.id) || Projection.digest(Projection.placeValue(of: book)) != memory.place { place(book) }
            } else if let life = state.life(book.id) {
                // Put back from Recently Deleted here: the book is live again, and each register the library lacks
                // (dropped while it was away) or holds older goes out again below.
                // A book merged into another of the same files is not put back: its marks and places count for that
                // book, and the shelf follows the merge.
                // One whose merge is over (its keeper gone, or not holding its files) is put back like a removed one.
                let restored = life.s != .live && store.restoredIDs[book.id] != nil
                    && (life.s != .into || !shelfIndex().mergeHolds(book.id, files: book.files.map(\.id), localHashes: hashes.files))
                if restored {
                    lifeEdits.append((SyncKey.life(book.id), BookLife(.live, at: clock()).json))
                    out.editedAt[SyncKey.life(book.id)] = store.restoredIDs[book.id]
                    out.restored.append(book.id)
                }
                guard life.s == .live || restored else {
                    // Removed on another device: the shelf follows.
                    out.project.insert(book.id)
                    continue
                }
                let sections = legacy?.books[book.id]
                for (key, value) in regs.sorted(by: { $0.key < $1.key }) where enabled(key) {
                    guard let theirs = state.regs[key] else {
                        emit(key, value, book: book.id, existing: true)
                        continue
                    }
                    if Projection.digest(Projection.comparable(key, theirs.v)) == Projection.digest(value) { continue }
                    // Its files left the library's list when it was merged: back from a merge that is over, they are
                    // the book's again.
                    if restored, life.s == .into, theirs.v.isNull, case .file(_, "book")? = SyncKey.parse(key) {
                        emit(key, value, book: book.id, existing: true)
                        continue
                    }
                    if localWins(key, book, theirs, sections) { emit(key, value, book: book.id, existing: true) } else { out.project.insert(book.id) }
                }
                if parts.contains(.places), book.position != nil {
                    if let current = shelfIndex().currentPlace(book.id) {
                        let changed = sections.map { $0.sections[.position]?.hash != SyncEngine.hash(.position, of: book) }
                            ?? ((book.lastRead ?? .distantPast) > current.pos.lr)
                        if changed { place(book) } else { out.project.insert(book.id) }
                    } else {
                        place(book)
                    }
                }
            } else if localOnly.contains(book.id) {
                // Kept on this device only: never uploaded unasked.
                continue
            } else {
                // A book new to the library.
                for (key, value) in regs.sorted(by: { $0.key < $1.key }) where enabled(key) { emit(key, value, book: book.id, existing: false) }
                lifeEdits.append((SyncKey.life(book.id), BookLife(.live, at: book.added).json))
                place(book)
                out.touched.insert(book.id)
            }
            var remembered = Self.memory(of: book, hashes: hashes)
            // A place held back is still to be sent.
            if out.heldBack.contains(book.id) { remembered.place = memory?.place ?? 0 }
            out.memory[book.id] = remembered
        }

        // Books gone from the shelf: removed here, or only missing (put back from the library).
        let removed = store.removedIDs
        for (id, memory) in session.memory.books where shelf[id] == nil {
            guard removed[id] != nil else {
                out.project.insert(id)
                continue
            }
            for key in memory.regs.keys { oldKeys[key] = id }
            if state.life(id)?.s == .live, let keeper = session.memory.sameFileMerges[id] {
                // Merged into a book of the same files: its files leave the library's list of
                // the keeper's, as the keeper has the same bytes; then the book itself goes into the keeper. Its
                // marks and places stay in the library and count for the keeper.
                for key in memory.regs.keys.sorted() {
                    if case .file(_, "book") = SyncKey.parse(key) { fileEdits.append((key, .null)) }
                }
                // Stamped now, after everything this device has seen: the merge is made with the merged book's
                // registers known, so it goes after them.
                lifeEdits.append((SyncKey.life(id), BookLife(.into, to: keeper, at: clock()).json))
                out.touched.insert(id)
            } else if state.life(id)?.s == .live {
                let owner = fileOwners()
                // Merged by hand: every file it had is now in one other book.
                let files = memory.regs.keys.compactMap { key -> UUID? in
                    if case .file(let f, "book") = SyncKey.parse(key) { return f }
                    return nil
                }
                let targets = Set(files.compactMap { owner[$0] })
                let life = targets.count == 1 && files.allSatisfy({ owner[$0] != nil }) && targets.first != id
                    ? BookLife(.into, to: targets.first, at: clock()) : BookLife(.trash, at: clock())
                lifeEdits.append((SyncKey.life(id), life.json))
                // Removed when the reader removed it, though sent only now.
                out.editedAt[SyncKey.life(id)] = removed[id]
                out.trashed += 1
                out.touched.insert(id)
            }
            out.memory[id] = .some(nil)
            out.forget.append(id)
        }
        for id in removed.keys where shelf[id] == nil && !out.forget.contains(id) {
            if state.life(id)?.s == .live {
                lifeEdits.append((SyncKey.life(id), BookLife(.trash, at: clock()).json))
                out.editedAt[SyncKey.life(id)] = removed[id]
                out.trashed += 1
                out.touched.insert(id)
            }
            out.forget.append(id)
        }

        // Marks and replacements taken out of a book, and files taken out of the library.
        for (key, book) in oldKeys.sorted(by: { $0.key < $1.key }) where newKeys[key] == nil && enabled(key) && shelf[book] != nil {
            switch SyncKey.parse(key) {
            case .mark, .replacement:
                if let theirs = state.value(key) {
                    bookEdits.append((key, .null))
                    if let local = shelf[book], let at = Self.editTime(of: key, value: theirs, in: local) { out.editedAt[key] = at }
                }
                out.touched.insert(book)
            case .file(let f, "book") where fileOwners()[f] == nil:
                fileEdits.append((key, .null))
                out.touched.insert(book)
            case .book(_, "pgs"):
                // The newer page settings all set back to automatic: the library's are cleared, not kept.
                if let theirs = state.value(key), !theirs.isNull {
                    bookEdits.append((key, .null))
                    out.touched.insert(book)
                }
            default:
                continue
            }
        }
        // Files first, so a merge never shows a book without them; a book's life last.
        out.edits = fileEdits + bookEdits + lifeEdits
        return out
    }

    /// The books a set of changed keys touches: the book a register belongs to and the one it ends up in, and for a
    /// file, the book it is in now and the one it was in here.
    func books(touchedBy keys: Set<String>, shelf: Projection.Shelf) -> Set<UUID> {
        var owner: [UUID: UUID] = [:]
        var out: Set<UUID> = []
        var needsOwners = false
        for key in keys where SyncKey.file(of: key) != nil { needsOwners = true; break }
        if needsOwners { for book in store.books { for file in book.files { owner[file.id] = book.id } } }
        for key in keys {
            if let b = SyncKey.book(of: key) {
                out.insert(b)
                out.insert(shelf.state.resolve(b, shelf.index))
            } else if let f = SyncKey.file(of: key) {
                if let b = shelf.book(ofFile: f) { out.insert(b) }
                if let b = shelf.index.fileBook[f] { out.insert(b) }
                if let b = owner[f] { out.insert(b) }
            }
        }
        return out
    }

    // MARK: Ops to shelf

    /// Puts the books as the library has them on the shelf. Their covers come first. A book changed here while the
    /// sync ran waits for the next sync, so no edit made meanwhile is lost.
    func project(_ ids: Set<UUID>, shelf: Projection.Shelf, parts: SyncParts, snapshot: [UUID: Book], session: EngineSession,
                 backend: any SyncBackend, report: inout SyncReport) async throws {
        guard !ids.isEmpty else { return }
        var applies: [UUID: Book] = [:]
        var removals: Set<UUID> = []
        // Books whose cover changed here wins over a re-encode made meanwhile: their `cov` is sent again.
        var resendCovers: Set<UUID> = []
        // Books added here before the date the library has, by that date: the earlier one stays and is sent again.
        var earlierAdded: [UUID: Date] = [:]
        let me = await session.replica.me
        for id in ids.sorted(by: { $0.uuidString < $1.uuidString }) {
            let local = snapshot[id]
            if var projected = shelf.book(id, local: local, parts: parts) {
                // Another device's place never becomes this device's place: a book with a place here keeps it
                // (moved to the new layout of its files), and the choice after switching devices offers the others.
                // Only a book without a place here opens where the other devices read; and a place this device
                // published under the id it had before its record was rebuilt is its own. An import of a library
                // folder (the user's own act) takes the newer place as before.
                let current = shelf.currentPlace(id)
                let formerSelf = current.map { $0.dev != me && shelf.state.regs[SyncKey.position($0.book, $0.dev)]?.d == me } ?? false
                let keeps = importOnly ? current?.dev == me : !formerSelf
                // This device's own newest place, read in a copy of the book since merged into it (the same file added
                // twice): it is this device's place in the book now.
                let ownFolded = current.map { $0.dev == me && $0.book != id } ?? false
                if let local, heldPlaces.contains(id) || (local.position != nil && keeps && !ownFolded) {
                    projected.position = local.position
                    projected.lastRead = local.lastRead
                    if let position = local.position, local.files != projected.files {
                        let moved = LibraryStore.moved(position, from: local.files, to: projected.files)
                        if moved.chapter != position.chapter || moved.block != position.block { projected.position = moved }
                    }
                }
                // A cover chosen here that has not gone up yet is not named in the library yet: the book keeps it.
                if let local, let name = local.coverName, session.memory.coverUploads.contains(name) {
                    projected.coverName = name
                    projected.coverPrint = local.coverPrint
                    projected.coverSeed = local.coverSeed
                    projected.coverThumb = local.coverThumb
                    projected.coverSource = local.coverSource
                }
                // A re-encoded cover (`from`): taken only where this device's cover is the one it came from, and
                // even then this device keeps showing the sharper file it holds.
                let coverRegister = shelf.state.regs[SyncKey.cover(id)]
                switch reencodeTake(id, register: coverRegister, local: local, me: me, session: session) {
                case .keepSharper(let name)?:
                    projected.coverName = name
                    if let sha = coverRegister?.v["h"]?.string { session.memory.coverHashes[name] = sha }
                case .keepMine?:
                    if let local {
                        projected.coverName = local.coverName
                        projected.coverPrint = local.coverPrint
                        projected.coverSeed = local.coverSeed
                        projected.coverThumb = local.coverThumb
                        projected.coverSource = local.coverSource
                    }
                    resendCovers.insert(id)
                case nil:
                    break
                }
                // The same book added on two devices at once (`ContentID`), each with its own date: the book keeps the
                // earliest, so this device's earlier date stays and goes out again.
                if let local, parts.contains(.meta), HybridClock.wallMs(local.added) < HybridClock.wallMs(projected.added) {
                    earlierAdded[id] = projected.added
                    projected.added = local.added
                }
                if local.map({ !Projection.same(projected, $0, parts: parts, hashes: shelf.hashes) }) ?? true { applies[id] = projected }
            } else if let life = shelf.life(id), life.s != .live {
                // An import only adds: a book its folder holds as removed stays here.
                if local != nil, !importOnly { removals.insert(id) }
            }
        }
        let names = Set(applies.values.compactMap(\.coverName))
        report.coversDown += try await downloadCovers(names, backend: backend, session: session)
        // A cover that is not here yet does not replace a good one: the book keeps the cover it has, and its file,
        // until the new one has arrived (`retryMissingCovers`). Its other changes are taken now.
        let coversFolder = store.coversFolder
        func here(_ name: String) -> Bool { FileManager.default.fileExists(atPath: coversFolder.appendingPathComponent(name).path) }
        for id in ids { session.memory.coverWaits[id] = nil }
        for (id, projected) in applies {
            guard let name = projected.coverName, !here(name),
                  let local = snapshot[id], let old = local.coverName, old != name, here(old) else { continue }
            var keeping = projected
            keeping.coverName = old
            keeping.coverThumb = local.coverThumb
            keeping.coverSource = local.coverSource
            session.memory.coverWaits[id] = name
            if Projection.same(keeping, local, parts: parts, hashes: shelf.hashes) { applies[id] = nil } else { applies[id] = keeping }
        }
        // A book merged into another of the same files: the bytes here of both are hashed now, before the shelf is
        // compared, so nothing waits between that and the removal.
        var mergeLinks: [UUID: (link: (keeper: UUID, files: [UUID: UUID], hashes: [UUID: String]), merged: Set<UUID>, keeper: Set<UUID>)] = [:]
        for id in removals.sorted(by: { $0.uuidString < $1.uuidString }) {
            guard let life = shelf.life(id), life.s == .into, let local = snapshot[id] else { continue }
            let keeperID = shelf.state.resolve(id)
            let keeperBook = applies[keeperID] ?? store.book(keeperID)
            guard let link = sameFileLink(local, keeper: keeperID, keeperBook: keeperBook, state: shelf.state, session: session)
            else { continue }
            let checked = await checkSameFileBytes(local, link: link, keeperBook: keeperBook)
            mergeLinks[id] = (link, checked.merged, checked.keeper)
        }
        // The shelf as it is now: a book that changed since the snapshot waits.
        var postponed: Set<UUID> = []
        let shelfNow = Dictionary(store.books.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        for id in ids where shelfNow[id] != snapshot[id] { postponed.insert(id) }
        // A book removed into another that waits keeps its place too: until the other lists its files here, the
        // removal would delete the stored copies it hands over.
        func owner(of file: BookFile, besides id: UUID) -> UUID? {
            guard let owner = shelf.index.fileBook[file.id].map({ shelf.state.resolve($0, shelf.index) }), owner != id else { return nil }
            return owner
        }
        for id in removals.subtracting(postponed) {
            let waits = snapshot[id]?.files.contains { file in owner(of: file, besides: id).map(postponed.contains) ?? false } ?? false
            if waits { postponed.insert(id) }
        }
        // A book open here that another device removed stays until it is closed; the reader is told meanwhile. One
        // merged into a book of the same files was not removed: the reader goes on in the keeper.
        let heldOpen = removals.intersection(openBooks)
        postponed.formUnion(heldOpen)
        for id in heldOpen {
            if let life = shelf.life(id), life.s == .into, case let keeper = shelf.state.resolve(id), keeper != id {
                mergedWhileOpen[id] = keeper
            } else {
                removedWhileOpen.insert(id)
            }
        }
        // Removed now, or back on the shelf of the library (restored elsewhere): no longer waiting.
        removedWhileOpen.subtract(ids.subtracting(heldOpen))
        for id in ids.subtracting(heldOpen) { mergedWhileOpen[id] = nil }
        let applying = applies.filter { !postponed.contains($0.key) }
        let removing = removals.subtracting(postponed)
        // Apply books first, then removals. Books that could not be written stay in `pending` and the sync stops.
        guard store.applyRemote(applying.values.sorted { $0.id.uuidString < $1.id.uuidString }, keepingOldCovers: importOnly) else {
            session.memory.pending.formUnion(ids)
            try? session.save()
            throw Self.libraryNotSaved
        }
        for id in removing.sorted(by: { $0.uuidString < $1.uuidString }) {
            // Merged into a book of the same files: its checked bytes go to the keeper's
            // file first, and it leaves without Recently Deleted when the keeper's copy here holds the same bytes.
            if let merge = mergeLinks[id],
               store.removeMergedSameFiles(id, into: merge.link.keeper, files: merge.link.files, link: merge.merged,
                                           keeperChecked: merge.keeper) {
                session.memory.sameFileMerges[id] = nil
                continue
            }
            // One the owner lists here is in use and stays anyway.
            let handedOver = (snapshot[id]?.files ?? []).filter { owner(of: $0, besides: id) != nil }
            // Its time in Recently Deleted runs from the library's removal, not from when it is heard of here. One
            // whose record could not be written stays and waits for the next sync.
            if !store.removeRemote(id, keepingFiles: Set(handedOver.map(\.storedName)), keepingCover: false,
                                   removedAt: shelf.life(id)?.at) {
                postponed.insert(id)
            }
        }
        let shelfAfter = Dictionary(store.books.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        for id in ids where !postponed.contains(id) {
            if let book = shelfAfter[id] {
                var remembered = Self.memory(of: book, hashes: session.hashes)
                // The place of a book being read is still this device's own, to be sent when reading stops.
                if heldPlaces.contains(id), let old = session.memory.books[id] { remembered.place = old.place }
                // So is a cover that has not gone up yet: its `cov` op is still to be sent.
                if let name = book.coverName, session.memory.coverUploads.contains(name) {
                    remembered.regs[SyncKey.cover(id)] = session.memory.books[id]?.regs[SyncKey.cover(id)]
                }
                // An earlier date added differs from the library's: the next sync sends it again.
                if let theirs = earlierAdded[id] {
                    var sent = book
                    sent.added = theirs
                    if let value = Projection.registers(of: sent, parts: .meta, hashes: session.hashes)[SyncKey.meta(id)] {
                        remembered.regs[SyncKey.meta(id)] = Projection.digest(value)
                        session.memory.rehashed.insert(id)
                        report.changesDuringSync = true
                    }
                }
                // A cover kept against a re-encode differs from the library's: the next sync sends it again.
                if resendCovers.contains(id), let value = shelf.state.value(SyncKey.cover(id)) {
                    remembered.regs[SyncKey.cover(id)] = Projection.digest(value)
                    session.memory.rehashed.insert(id)
                    report.changesDuringSync = true
                }
                session.memory.books[id] = remembered
                session.lastShelf?[id] = book
            } else if removing.contains(id) || shelf.life(id).map({ $0.s != .live }) ?? false {
                session.memory.books[id] = nil
                session.lastShelf?[id] = nil
            }
        }
        session.memory.pending.subtract(ids)
        session.memory.pending.formUnion(postponed)
        if !postponed.isEmpty { report.changesDuringSync = true }
        report.booksDown += applying.count
        report.removed += removing.subtracting(postponed).count
    }

    // MARK: Files location, statistics, settings

    func filesLocationEdits(_ mode: FilesMode, state: ReplicaState, previousOwnFiles: String?, now: Date)
        -> (edits: [(key: String, value: JSONValue)], ownFiles: String) {
        let here = FilesLocation(place: mode.place, summary: mode.summary, changed: now, device: deviceID)
        let recorded = state.value(SyncKey.filesLocation).flatMap { try? $0.decode(as: FilesLocation.self) }
        let changedHere = previousOwnFiles != nil && previousOwnFiles != mode.key
        // Written when the library does not say yet, or when it was changed here; a device that only joins leaves
        // what another device set.
        guard recorded == nil || (changedHere && recorded?.isSamePlace(as: here) != true),
              let value = try? JSONValue(encoding: here) else { return ([], mode.key) }
        return ([(SyncKey.filesLocation, value)], mode.key)
    }

    /// This device's own days that differ from what the library holds. Days the compactor folded stay folded.
    func statsEdits(state: ReplicaState, me: Dev) -> [(key: String, value: JSONValue)] {
        let limit = ReplicaState.dayKey(clock().addingTimeInterval(-395 * 24 * 3600), calendar: Calendar(identifier: .gregorian))
        var out: [(key: String, value: JSONValue)] = []
        for (day, stats) in stats.days.sorted(by: { $0.key < $1.key }) {
            guard let key = MigrationV1.statsKey(me, day), key.suffix(8) >= limit else { continue }
            let value = MigrationV1.statsValue(stats)
            if state.value(key) != value { out.append((key, value)) }
        }
        return out
    }

    /// The other devices' days, as `ReadingStats` adds them on top of this device's own.
    func applyStats(state: ReplicaState, me: Dev) {
        var others: [String: DayStats] = [:]
        for (key, reg) in state.regs where key.hasPrefix("t.") {
            guard case .stats(let dev, let period)? = SyncKey.parse(key), dev != me, !reg.v.isNull,
                  let day = MigrationV1.statsDay(period), let stats = MigrationV1.dayStats(reg.v) else { continue }
            ReadingStats.add(stats, forDay: day, into: &others)
        }
        if others != self.stats.others { self.stats.setOthers(others) }
    }

    // MARK: Covers and files

    /// Uploads the covers this device's ops name, by their hash; one that is there already is left as it is.
    func uploadCovers(_ backend: any SyncBackend, session: EngineSession, report: inout SyncReport) async throws {
        let names = coversInSyncOrder(session.memory.coverUploads)
        guard !names.isEmpty else { return }
        let folder = store.coversFolder
        let knownHashes = session.hashes
        let blobs = BlobStore(backend: backend, me: await session.replica.me)

        struct PreparedCover: Sendable {
            var name: String
            var data: Data?
            var sha: String?
        }

        let prepared = try await Self.concurrently(names, limit: 6) { name -> PreparedCover in
            // The canonical 600 px bytes where this device made them: every device gets exactly these.
            guard let data = LibraryStore.syncedCoverData(named: name, in: folder) else {
                return PreparedCover(name: name, data: nil, sha: nil)
            }
            let sha = BlobHash.of(data)
            // A sharper cover kept here under the hash of its re-encode is not those bytes: never sent as them.
            if let known = knownHashes.cover(name), known != sha { return PreparedCover(name: name, data: nil, sha: nil) }
            return PreparedCover(name: name, data: data, sha: sha)
        }

        var uniqueBySHA: [String: Data] = [:]
        for item in prepared {
            guard let data = item.data, let sha = item.sha else {
                session.memory.coverUploads.remove(item.name)
                continue
            }
            session.memory.coverHashes[item.name] = sha
            if uniqueBySHA[sha] == nil { uniqueBySHA[sha] = data }
        }

        let uploads = uniqueBySHA.sorted { $0.key < $1.key }
        let outcomes = try await Self.concurrently(uploads, limit: 6) { sha, data -> (String, BlobStore.PutOutcome) in
            do {
                return (sha, try await blobs.putWithOutcome(.data(data), at: BlobName.cover(sha), size: Int64(data.count)))
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                // One cover that cannot go up now holds back nothing else: it stays queued for the next sync.
                return (sha, BlobStore.PutOutcome(stored: false, sent: false))
            }
        }

        // A cover the provider has not uploaded yet stays queued and is looked at again by the next sync.
        var storedSHAs: Set<String> = []
        for (sha, outcome) in outcomes {
            if outcome.stored { storedSHAs.insert(sha) }
            if outcome.stored && outcome.sent { report.coversUp += 1 }
        }
        report.noteWaiting(outcomes.map(\.1).filter(\.awaitingUpload))
        for item in prepared {
            if let sha = item.sha, storedSHAs.contains(sha) {
                session.memory.coverUploads.remove(item.name)
            }
        }
    }

    /// A book whose named cover has not been found in the store for `coverRetakeAfter`, while this device holds its
    /// file, takes the file's own cover again and sends it like a chosen one: no device has the
    /// named one to give. Each is noted in the report. The book changes on the shelf now and goes out with the next
    /// sync, as an edit made here.
    func retakeOwnCovers(session: EngineSession, report: inout SyncReport) async {
        guard !session.memory.coverMissingSince.isEmpty, !importOnly else { return }
        let now = clock()
        let folder = store.coversFolder
        func due() -> [Book.ID] {
            store.books.compactMap { book in
                guard let name = book.coverName, let since = session.memory.coverMissingSince[name],
                      now.timeIntervalSince(since) >= coverRetakeAfter,
                      !FileManager.default.fileExists(atPath: folder.appendingPathComponent(name).path) else { return nil }
                return book.id
            }
        }
        guard !due().isEmpty else { return }
        // The stand-ins come from the books' files here; a book whose file is not here has none and waits.
        await store.takeOwnCovers()
        for id in due() where store.standInCovers.contains(id) {
            if store.retakeOwnCover(for: id) { report.coversRetaken.append(id) }
        }
    }

    /// Whether a cover not fetched before is due to be looked for again: after the wait `coverRetries` gives for
    /// the number of misses so far, then every `coverRetryLimit`.
    func coverDue(_ name: String, memory: EngineMemory, now: Date) -> Bool {
        guard let last = memory.missingCovers[name] else { return true }
        let misses = max(1, memory.missingCoverTries[name] ?? 1)
        let wait = misses <= coverRetries.count ? min(coverRetryLimit, coverRetries[misses - 1]) : coverRetryLimit
        return now.timeIntervalSince(last) >= wait
    }

    /// Downloads the covers that are not here, by their hash (checked) or by their format 1 name. One that cannot
    /// be fetched, for whatever reason, is looked for again later (`coverDue`) and stops nothing else; a file is put
    /// in place only once it is whole and, by hash, checked.
    func downloadCovers(_ names: Set<String>, backend: any SyncBackend, session: EngineSession) async throws -> Int {
        let folder = store.coversFolder
        let now = clock()
        let memory = session.memory
        let shown = coversOnlyVisible ? coversOnScreen(memory) : nil
        let wanted = names.filter { name in
            shown.map { $0.contains(name) } ?? true
                && !FileManager.default.fileExists(atPath: folder.appendingPathComponent(name).path) && coverDue(name, memory: memory, now: now)
        }
        guard !wanted.isEmpty else { return 0 }
        let blobs = BlobStore(backend: backend, me: await session.replica.me)
        let got = try await Self.concurrently(coversInSyncOrder(wanted), limit: 6) { name -> (String, Bool?) in
            let part = folder.appendingPathComponent(".\(name).\(UUID().uuidString).part")
            let target = folder.appendingPathComponent(name)
            do {
                if let sha = BlobName.sha(ofCoverFile: name) {
                    try await blobs.fetchCover(sha, to: target, part: part)
                } else {
                    try await backend.download("covers/\(name)", to: part, progress: nil)
                    try? FileManager.default.removeItem(at: target)
                    try FileManager.default.moveItem(at: part, to: target)
                }
                return (name, true)
            } catch {
                try? FileManager.default.removeItem(at: part)
                // The backend out of reach, or the sync cancelled: looked for again after the shortest wait, as this
                // is no miss of the cover itself.
                if error is CancellationError || error as? SyncError == .unreachable { return (name, nil) }
                return (name, false)
            }
        }
        for (name, found) in got {
            session.memory.missingCovers[name] = found == true ? nil : now
            if found == true {
                session.memory.missingCoverTries[name] = nil
                session.memory.coverMissingSince[name] = nil
            }
            if found == false {
                session.memory.missingCoverTries[name, default: 0] += 1
                if session.memory.coverMissingSince[name] == nil { session.memory.coverMissingSince[name] = now }
            }
        }
        let landed = got.filter { $0.1 == true }.count
        // A cover whose book did not change (shown as its likeness or a stand-in meanwhile) is read again now.
        if landed > 0 { store.noteCoversLanded() }
        return landed
    }

    /// The covers of the books on screen and the open ones (with a cover each waits for), the only ones fetched in
    /// Low Data Mode. One left out is not counted as missing: once its book is shown, it is looked for at once.
    func coversOnScreen(_ memory: EngineMemory) -> Set<String> {
        let ids = visibleBooks.union(openBooks)
        var out: Set<String> = []
        for id in ids {
            if let name = store.book(id)?.coverName { out.insert(name) }
            if let waited = memory.coverWaits[id] { out.insert(waited) }
        }
        return out
    }

    /// Looks again for covers that could not be fetched before, and are due (`coverDue`), for books whose
    /// projection did not change: a book on the shelf whose cover file is not here, and a book that keeps its old
    /// cover until the new one arrives. Returns the covers fetched and the books whose waited-for cover is here now.
    func retryMissingCovers(backend: any SyncBackend, session: EngineSession) async throws -> (fetched: Int, arrived: Set<UUID>) {
        let folder = store.coversFolder
        // A cover the shelf names whose file is not here, though nothing recorded it missing (the app stopped
        // between putting the book on the shelf and saving what this sync knew): looked for like one recorded.
        let unrecorded = Set(store.books.compactMap(\.coverName)).filter { name in
            session.memory.missingCovers[name] == nil && !FileManager.default.fileExists(atPath: folder.appendingPathComponent(name).path)
        }
        guard !session.memory.missingCovers.isEmpty || !session.memory.coverWaits.isEmpty || !unrecorded.isEmpty else { return (0, []) }
        let shelfIDs = Set(store.books.map(\.id))
        // A wait for a book no longer here ends.
        session.memory.coverWaits = session.memory.coverWaits.filter { shelfIDs.contains($0.key) }
        let named = Set(store.books.compactMap(\.coverName)).union(session.memory.coverWaits.values)
        // A cover nothing names any more is no longer looked for.
        for name in session.memory.missingCovers.keys where !named.contains(name) {
            session.memory.missingCovers[name] = nil
            session.memory.missingCoverTries[name] = nil
        }
        for name in session.memory.coverMissingSince.keys where !named.contains(name) { session.memory.coverMissingSince[name] = nil }
        let fetched = try await downloadCovers(Set(session.memory.missingCovers.keys).union(unrecorded), backend: backend, session: session)
        let arrived = Set(session.memory.coverWaits.filter {
            FileManager.default.fileExists(atPath: folder.appendingPathComponent($0.value).path)
        }.keys)
        return (fetched, arrived)
    }

    // MARK: Migration

    /// Migrates a format 1 folder. Returns false when another device is migrating it now, so this sync
    /// does nothing more.
    private func migrate(_ backend: any SyncBackend, _ mode: FilesMode, current: Set<Book.ID>, _ options: SyncOptions,
                         header: LibraryHeader, library: UUID, report: inout SyncReport) async throws -> Bool {
        let session = try session(for: library, backend: backend)
        session.clock.set(clock())
        let replica = session.replica
        await replica.use(backend)
        try await replica.belong(to: library)
        switch try await replica.beginMigration() {
        case .wait:
            return false
        case .published:
            break
        case .go:
            // Everything pending under format 1 first.
            let old = try await run(backend, mode, current: current, options)
            report.booksDown = old.booksDown
            report.removed = old.removed
            report.coversDown = old.coversDown
            let me = await replica.me
            // The settings as merged here; a device with none to share carries the folder's on.
            var settings = options.settings ? options.settingsProvider?() : nil
            if settings == nil, options.settings, let data = try? await backend.read("settings.json") {
                settings = (try? SyncCoding.decode(SettingsRecord.self, from: data))?.settings.value
            }
            let input = LegacyLibrary(books: store.books, state: state, ownStats: stats.days, settings: settings, now: clock())
            try await replica.publishGenesis(MigrationV1.genesis(input, me: me))
        }
        // What the shelf holds now is in the genesis: nothing of it is an edit to send.
        for book in store.books { session.memory.books[book.id] = Self.memory(of: book, hashes: session.hashes) }
        if let settings = options.settingsProvider?() { session.memory.settings = Projection.digest(.string(settings.base64EncodedString())) }
        session.memory.legacyAbsorbed = true
        session.lastShelf = Dictionary(store.books.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        try session.save()
        let info = LibraryInfo(library: library, created: header.created, fromFormat1: true)
        try await backend.write(info.json.canonicalData, to: "library.json")
        return true
    }
}
