import Foundation

// Where the bytes of a book are: `x` records name verified copies in the stores, each device's presence list
// names the files it holds, and a device lets its own copy go only when a durable copy is confirmed.

/// What a replica keeps about blobs, presence and the janitor between launches.
struct BlobUpkeep: Sendable, Hashable {
    /// This device's presence file, the digest of what it lists, how many, and when it was written.
    var presencePath: String?
    var presenceDigest: UInt64?
    var presenceCount = 0
    var presenceWritten: Date?
    /// This device's presence files that its head no longer names, with when this device first saw them so.
    var presenceOrphans: [String: Date] = [:]
    var lastPresenceSweep: Date?
    /// When the janitor last ran here.
    var janitorLast: Date?
    /// Blobs and covers the janitor saw unreferenced, by store and path, with when it first saw them so.
    var unreferenced: [String: Date] = [:]
    /// Pinned copies in the library no current book or request named, with when the janitor first saw them so.
    var pinIdle: [String: Date] = [:]
    /// Staging files of other devices, with when the janitor first saw them.
    var tmpSeen: [String: Date] = [:]
    /// Since when the library has had no file of format 1 left to take in.
    var legacyClean: Date?
    /// When this device's last heads were written, by their `seq`.
    var headWrites: [HeadWrite] = []

    struct HeadWrite: Sendable, Hashable {
        var seq: UInt64
        var at: Date
    }

    static let keptHeadWrites = 32

    var json: JSONValue {
        var o: [String: JSONValue] = [
            "presCount": .int(Int64(presenceCount)),
            "presOrphans": .object(presenceOrphans.mapValues(JSONValue.date)),
            "unref": .object(unreferenced.mapValues(JSONValue.date)),
            "pinIdle": .object(pinIdle.mapValues(JSONValue.date)),
            "tmp": .object(tmpSeen.mapValues(JSONValue.date)),
            "heads": .array(headWrites.map { .array([.seq($0.seq), .date($0.at)]) }),
        ]
        if let presencePath { o["pres"] = .string(presencePath) }
        if let presenceDigest { o["presDigest"] = .string(String(presenceDigest, radix: 36)) }
        if let presenceWritten { o["presAt"] = .date(presenceWritten) }
        if let lastPresenceSweep { o["presSweep"] = .date(lastPresenceSweep) }
        if let janitorLast { o["janitor"] = .date(janitorLast) }
        if let legacyClean { o["legacyClean"] = .date(legacyClean) }
        return .object(o)
    }

    init() {}

    init(json: JSONValue) throws {
        let r = Reader(json, "blobs")
        func dates(_ key: String) throws -> [String: Date] {
            let d = Reader(r.optional(key) ?? .object([:]), "blobs.\(key)")
            var out: [String: Date] = [:]
            for k in d.fields.keys { out[k] = try d.date(k) }
            return out
        }
        func date(_ key: String) throws -> Date? { r.optional(key) == nil ? nil : try r.date(key) }
        presencePath = r.optional("pres")?.string
        presenceDigest = r.optional("presDigest")?.string.flatMap { UInt64($0, radix: 36) }
        presenceCount = Int(r.optional("presCount")?.int ?? 0)
        presenceWritten = try date("presAt")
        presenceOrphans = try dates("presOrphans")
        lastPresenceSweep = try date("presSweep")
        janitorLast = try date("janitor")
        unreferenced = try dates("unref")
        pinIdle = try dates("pinIdle")
        tmpSeen = try dates("tmp")
        legacyClean = try date("legacyClean")
        headWrites = try (r.optional("heads")?.array ?? []).map { item in
            guard let a = item.array, a.count == 2, let seq = a[0].seq, case .int(let ms) = a[1] else {
                throw RecordError.malformed("blobs.heads")
            }
            return HeadWrite(seq: seq, at: Date(timeIntervalSince1970: Double(ms) / 1000))
        }
    }

    mutating func noteHead(_ seq: UInt64, at: Date) {
        headWrites.append(HeadWrite(seq: seq, at: at))
        if headWrites.count > Self.keptHeadWrites { headWrites.removeFirst(headWrites.count - Self.keptHeadWrites) }
    }

    /// When this device first published op `seq`: the first head written that holds it. An op older than every
    /// head remembered was published no later than the oldest of them.
    func published(_ seq: UInt64) -> Date? { headWrites.first { $0.seq >= seq }?.at }
}

/// What the replica tells about one blob: the stores that hold a verified copy, and the devices whose presence
/// lists it.
public struct BlobCopies: Sendable, Hashable {
    /// `x` records by place ("lib", "files:<addr>").
    public var stores: [String: StoredCopy] = [:]
    /// Devices whose presence list holds the blob.
    public var devices: Set<Dev> = []
}

extension SyncReplica {
    // MARK: x records

    private static func parseStoredKey(_ key: String) -> (sha: String, place: String)? {
        guard key.hasPrefix("x.") else { return nil }
        let rest = key.dropFirst(2)
        guard let dot = rest.firstIndex(of: "."), dot > rest.startIndex else { return nil }
        let afterDot = rest.index(after: dot)
        guard afterDot < rest.endIndex else { return nil }
        return (String(rest[..<dot]), String(rest[afterDot...]))
    }

    func noteStoredKeyChanged(_ key: String) {
        guard storedIndex != nil, let (sha, place) = Self.parseStoredKey(key) else { return }
        if let r = replica.state.regs[key], let copy = StoredCopy(json: r.v) {
            storedIndex?[sha, default: [:]][place] = copy
        } else {
            storedIndex?[sha]?[place] = nil
            if storedIndex?[sha]?.isEmpty == true { storedIndex?[sha] = nil }
        }
    }

    /// The verified copies of a blob the state records.
    public func storedCopies(_ sha: String) -> [String: StoredCopy] {
        if let index = storedIndex {
            return index[sha] ?? [:]
        }
        var built: [String: [String: StoredCopy]] = [:]
        for (k, r) in replica.state.regs where k.hasPrefix("x.") {
            guard let (s, place) = Self.parseStoredKey(k), let copy = StoredCopy(json: r.v) else { continue }
            built[s, default: [:]][place] = copy
        }
        storedIndex = built
        return built[sha] ?? [:]
    }

    /// Whether a register is in a head every device can read: another device's, or one of this device's ops that a
    /// written head holds.
    func isPublished(_ r: Reg) -> Bool { r.d != me || r.s <= (lastHead?.seq ?? 0) }

    /// How long ago a register reached the other devices: forever for another device's (it came in a head), and
    /// for this device's own, since the head that first held it.
    func publishedAge(_ r: Reg, now: Date) -> TimeInterval {
        guard r.d == me else { return .infinity }
        guard isPublished(r) else { return -.infinity }
        let at = upkeep.published(r.s) ?? lastHead?.at ?? now
        return now.timeIntervalSince(at)
    }

    /// Whether this device may delete its own copy of a file's bytes: the file names the blob in a published
    /// register (for at least `settle`, so a janitor that read the heads a moment ago sees it), a verified copy at
    /// `place` is recorded, and `store` confirms that copy by its size, asked now (no
    /// session cache). A pin never counts: the caller passes only a durable place.
    public func mayEvict(_ sha: String, ext: String, file: UUID, place: String, store: any SyncBackend,
                         settle: TimeInterval = 3600) async throws -> Bool {
        let state = replica.state
        guard BlobName.isSHA(sha), let blob = state.regs[SyncKey.blob(file)], blob.v["h"]?.string == sha,
              publishedAge(blob, now: env.now()) >= settle,
              let copy = StoredCopy(json: state.value(SyncKey.stored(sha, place))) else { return false }
        guard let item = try await store.stat(BlobName.blob(sha, ext: ext)), BlobStore.whole(item, size: copy.b) else { return false }
        verified.insert("\(place)|\(sha)")
        return true
    }

    /// Notes that a copy was seen whole this session, after an upload or a check.
    public func noteVerified(_ sha: String, place: String) { verified.insert("\(place)|\(sha)") }

    // MARK: Presence

    /// Publishes the files this device holds, by hash, when the list changed: at most every 60 s unless `force`.
    /// With them, the files it keeps and the release intents it answered; while it has an answer
    /// open, the list is written again every 5 minutes, so the device stays fresh for the releaser. The head names
    /// the new list from the next push on. Returns whether a list was written.
    @discardableResult
    public func publishPresence(_ shas: Set<String>, keep: Set<String> = [], ack: [Presence.Ack] = [], force: Bool = false,
                                every: TimeInterval = 60) async throws -> Bool {
        let keys = shas.compactMap(Presence.key(ofHex:))
        let kept = keep.intersection(shas).compactMap(Presence.key(ofHex:))
        // A device that holds nothing yet has nothing to say.
        if keys.isEmpty, upkeep.presencePath == nil { return false }
        var parts: [JSONValue] = [.array(keys.sorted().map { .string(String($0, radix: 16)) })]
        if !kept.isEmpty || !ack.isEmpty {
            parts.append(.array(kept.sorted().map { .string(String($0, radix: 16)) }))
            parts.append(.array(ack.sorted { $0.id < $1.id }.map { .array([.string($0.id), .date($0.v)]) }))
        }
        let digest = Projection.digest(parts.count == 1 ? parts[0] : .array(parts))
        let now = env.now()
        let stale = !ack.isEmpty && upkeep.presenceWritten.map { now.timeIntervalSince($0) >= ReleaseCheck.refresh } ?? true
        guard digest != upkeep.presenceDigest || upkeep.presencePath == nil || stale else { return false }
        if !force, !stale, let written = upkeep.presenceWritten, abs(now.timeIntervalSince(written)) < every { return false }
        let presence = Presence(dev: me, at: now, have: keys, keep: kept, ack: ack)
        let data = try presence.encoded()
        let path = "pres/\(me.text)-\(Envelope.h8(data)).jrp"
        if !presenceFolderReady {
            try await library.ensureFolder("pres")
            presenceFolderReady = true
        }
        try await writeImmutable(data, to: path, folder: "pres")
        if let old = upkeep.presencePath, old != path { upkeep.presenceOrphans[old] = now }
        upkeep.presencePath = path
        upkeep.presenceDigest = digest
        upkeep.presenceCount = presence.have.count
        upkeep.presenceWritten = now
        presenceCache[path] = presence
        announcements.pres = Head.PresenceRef(path: path, n: presence.have.count)
        try save()
        return true
    }

    /// The presence list another device's head names, read once and kept; nil when it has none or it cannot be
    /// read now.
    public func presence(of dev: Dev) async throws -> Presence? {
        if dev == me, let path = upkeep.presencePath, let kept = presenceCache[path] { return kept }
        guard let path = (dev == me ? upkeep.presencePath : devices[dev]?.pres?.path) else { return nil }
        if let kept = presenceCache[path] { return kept }
        guard case .data(let data, _) = try await library.read(path, ifNot: nil), let presence = try? Presence(file: data),
              presence.dev == dev else { return nil }
        presenceCache[path] = presence
        return presence
    }

    /// Another device's presence list (or this device's own) as the store holds it now, read again and not from what
    /// was kept. Nil when its
    /// head names none or the file cannot be read.
    public func freshPresence(of dev: Dev) async -> Presence? {
        guard let path = (dev == me ? upkeep.presencePath : devices[dev]?.pres?.path) else { return nil }
        guard let data = try? await library.read(path), let presence = try? Presence(file: data), presence.dev == dev else { return nil }
        presenceCache[path] = presence
        return presence
    }

    /// Where a blob is: the stores `x` names, and the devices active within `activeFor` whose presence holds it.
    public func copies(of sha: String, activeFor: TimeInterval = 180 * 24 * 3600) async -> BlobCopies {
        var out = BlobCopies(stores: storedCopies(sha))
        let now = env.now()
        for (dev, head) in devices where now.timeIntervalSince(lastHeard(dev) ?? head.at) <= activeFor {
            if let presence = try? await presence(of: dev), presence.holds(sha) { out.devices.insert(dev) }
        }
        if let mine = try? await presence(of: me), mine.holds(sha) { out.devices.insert(me) }
        return out
    }

    /// Deletes this device's presence lists its head no longer names, 72 hours after it stopped naming them, and
    /// once a day any left by a write the record never took in.
    func sweepPresence(_ now: Date, _ report: inout MaintenanceReport) async throws {
        var changed = false
        for (path, since) in upkeep.presenceOrphans.sorted(by: { $0.key < $1.key })
            where path != upkeep.presencePath && now.timeIntervalSince(since) >= env.snapshots.presenceGrace {
            try await library.remove(path)
            upkeep.presenceOrphans[path] = nil
            presenceCache[path] = nil
            report.removed.append(path)
            changed = true
        }
        if upkeep.lastPresenceSweep.map({ now.timeIntervalSince($0) >= env.snapshots.sweepEvery }) ?? true {
            upkeep.lastPresenceSweep = now
            let mine = "\(me.text)-"
            for item in try await library.list("pres") where !item.isFolder && item.name.hasPrefix(mine) && item.name.hasSuffix(".jrp") {
                let path = "pres/\(item.name)"
                if path != upkeep.presencePath, upkeep.presenceOrphans[path] == nil {
                    upkeep.presenceOrphans[path] = now
                    changed = true
                }
            }
        }
        if changed { try save() }
    }
}
