import CryptoKit
import Foundation
import ReaderCore

// Migration of a format 1 folder to format 2.

/// One register of the genesis: a value with the clock it takes from the old format's dates.
public struct GenesisEntry: Sendable, Hashable {
    public var key: String
    public var value: JSONValue
    public var t: HLC

    public init(key: String, value: JSONValue, t: HLC) {
        self.key = key
        self.value = value
        self.t = t
    }
}

public enum MigrationStep: Sendable, Hashable {
    /// This device migrates now; its marker is written.
    case go
    /// Another device is migrating, or was a moment ago.
    case wait
    /// The genesis is already published; only `library.json` is left to write.
    case published
}

extension SyncReplica {
    /// True once this device has published a head that builds on a snapshot and is not a marker.
    public var genesisPublished: Bool { lastHead.map { $0.base != nil && !$0.migrating } ?? false }

    /// Step 1: reads every head, waits while another device's marker is fresh (seen here for less than `window`),
    /// and otherwise writes this device's marker. Two devices that marked at once both go on, and the one with the
    /// larger id waits when it sees the other's marker first; two that migrate at once are harmless, as their
    /// genesis snapshots join.
    public func beginMigration(window: TimeInterval = 600) async throws -> MigrationStep {
        if genesisPublished { return .published }
        try await pull()
        guard firstPassDone else { return .wait }
        let now = env.now()
        let marked = lastHead?.migrating == true
        for (dev, head) in devices.sorted(by: { $0.key < $1.key }) where head.migrating {
            let key = "\(dev.text)|\(head.inst)|\(head.hlc.text)"
            let first = markersSeen[key] ?? now
            markersSeen[key] = first
            guard now.timeIntervalSince(first) < window else { continue }
            if marked, me < dev { continue }
            return .wait
        }
        if !marked {
            announcements.migrating = true
            defer { announcements.migrating = false }
            try await push()
        }
        return .go
    }

    /// Steps 3 and 4, but for `library.json`: takes the genesis in as this device's own ops and publishes it. The
    /// genesis ops are saved with a mark that holds every push back until a snapshot holding them is written and
    /// the head's base names it, so no head ever claims them without that snapshot, and a stop at any point
    /// resumes from what was saved: the ops of a genesis that was saved are never made again under other values.
    public func publishGenesis(_ entries: [GenesisEntry]) async throws {
        let wall = wallMs()
        for entry in entries.sorted(by: { $0.key < $1.key }) { replica.adopt(entry.key, entry.value, at: entry.t, wallMs: wall) }
        storedIndex = nil
        genesisPending = true
        announcements.migrating = false
        republish = true
        try save()
        try await push()
    }

    /// Writes the snapshot of everything held and builds the head on it; the first push after a genesis does this.
    func sealGenesis() async throws {
        let snapshot = Snapshot(library: libraryID ?? UUID(uuid: UUID_NULL), by: me, hlc: replica.clock.last, state: replica.state)
        let data = try snapshot.encoded()
        let path = Snapshot.path(hlc: snapshot.hlc, by: me, file: data)
        try await writeImmutable(data, to: path, folder: "snap")
        snaps[path] = SnapInfo(kind: .joined, vv: replica.state.vv, seen: env.now())
        base = Head.Base(snap: path, vvMe: replica.state.vv[me, default: 0])
        genesisPending = false
        try save()
    }
}

/// What a device held of a format 1 library after its last sync there.
struct LegacyLibrary {
    var books: [Book]
    var state: SyncState
    /// This device's own statistics days.
    var ownStats: [String: DayStats]
    /// The settings as they are here, merged with the folder's by that last sync.
    var settings: Data?
    var now: Date
}

enum MigrationV1 {
    /// The library id a format 1 folder gets: the same on every device that migrates it, so two devices migrating at
    /// once write the same `library.json`.
    static func libraryID(created: Date) -> UUID {
        let ms = Int64((created.timeIntervalSince1970 * 1000).rounded())
        var bytes = Array(SHA256.hash(data: Data("jrl-v1-library-\(ms)".utf8)).prefix(16))
        bytes[6] = (bytes[6] & 0x0F) | 0x50
        bytes[8] = (bytes[8] & 0x3F) | 0x80
        return UUID(uuid: (bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
                           bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]))
    }

    /// The device id of format 2 for a device id of format 1, so statistics in `stats/<name>.json` stay with the
    /// device that counted them, and that device takes the same id when it starts format 2.
    static func dev(ofLegacy name: String) -> Dev {
        let digest = Array(SHA256.hash(data: Data("jrl-v1-device-\(name)".utf8)))
        let value = digest.prefix(8).reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
        return Dev(value: value)
    }

    static func hlc(_ date: Date) -> HLC { HLC(ms: HybridClock.wallMs(date), counter: 0) }

    /// The registers of a format 1 library as held on this device, dated by the old format: a section's change date
    /// when the last sync recorded one, the book's own edit date otherwise.
    static func genesis(_ legacy: LegacyLibrary, me: Dev) -> [GenesisEntry] {
        var out: [String: GenesisEntry] = [:]
        func put(_ key: String, _ value: JSONValue, _ date: Date) {
            let entry = GenesisEntry(key: key, value: value, t: hlc(date))
            if let old = out[key], old.t >= entry.t { return }
            out[key] = entry
        }
        for book in legacy.books {
            let sections = legacy.state.books[book.id]?.sections ?? [:]
            func when(_ part: BookPart) -> Date { sections[part]?.changed ?? book.edited[part.rawValue] ?? book.added }
            put(SyncKey.life(book.id), BookLife(.live, at: book.added).json, book.added)
            for (key, value) in Projection.registers(of: book) {
                let date: Date
                switch SyncKey.parse(key) {
                case .book(_, "st"): date = when(.status)
                case .book(_, "opt"): date = max(when(.meta), when(.layout))
                case .book(_, "pl"), .book(_, "pgs"): date = when(.layout)
                case .book: date = when(.meta)
                case .replacement: date = when(.replacements)
                case .mark(_, let id):
                    let isHighlight = value["k"]?.string == "hl"
                    let created = (isHighlight ? book.highlights.first { $0.id == id }?.created : book.bookmarks.first { $0.id == id }?.created)
                    date = sections[isHighlight ? .highlights : .bookmarks]?.changed ?? created ?? book.added
                case .file: date = when(.layout)
                default: date = book.added
                }
                put(key, value, date)
            }
            if let position = book.position {
                let read = book.lastRead ?? sections[.position]?.changed ?? book.added
                if let pos = Projection.filePos(position, lastRead: read, in: book.files), let value = pos.jsonOrNil {
                    let date = sections[.position]?.changed ?? read
                    put(SyncKey.position(book.id, me), value, date)
                    put(SyncKey.furthest(book.id, me), value, date)
                }
            }
        }
        // Books removed for good stay removed.
        let shelf = Set(legacy.books.map(\.id))
        for id in legacy.state.gone.keys where !shelf.contains(id) {
            let at = legacy.state.removedAt?[id] ?? legacy.now
            put(SyncKey.life(id), BookLife(.gone, at: at).json, at)
        }
        // Statistics, each device's under its own id.
        for (day, stats) in legacy.ownStats {
            if let key = statsKey(me, day) { put(key, statsValue(stats), legacy.now) }
        }
        for (name, others) in legacy.state.others {
            let dev = dev(ofLegacy: name.hasSuffix(".json") ? String(name.dropLast(5)) : name)
            guard dev != me else { continue }
            for (day, stats) in others.days {
                if let key = statsKey(dev, day) { put(key, statsValue(stats), legacy.now) }
            }
        }
        if let settings = legacy.settings {
            put(SyncKey.setting(SyncEngine.settingsBlob), .string(settings.base64EncodedString()), legacy.state.settings?.changed ?? legacy.now)
        }
        if let files = legacy.state.filesLocation, let value = try? JSONValue(encoding: files) {
            put(SyncKey.filesLocation, value, files.changed)
        }
        return out.values.sorted { $0.key < $1.key }
    }

    // MARK: Statistics

    /// `t.<dev>.<yyyymmdd>` for a day kept as "yyyy-MM-dd".
    static func statsKey(_ dev: Dev, _ day: String) -> String? {
        let digits = day.filter(\.isNumber)
        guard digits.count == 8, day.count == 10 else { return nil }
        return SyncKey.stats(dev, digits)
    }

    /// "yyyy-MM-dd" for a stats period: a day, or a month folded by the compactor (its first day).
    static func statsDay(_ period: String) -> String? {
        let p = Array(period)
        switch p.count {
        case 8: return "\(String(p[0..<4]))-\(String(p[4..<6]))-\(String(p[6..<8]))"
        case 6: return "\(String(p[0..<4]))-\(String(p[4..<6]))-01"
        default: return nil
        }
    }

    static func statsValue(_ day: DayStats) -> JSONValue {
        .object(["s": .int(Int64(day.seconds)), "l": .int(Int64(day.listened)),
                 "b": .object(Dictionary(uniqueKeysWithValues: day.books.map { ($0.key.uuidString, JSONValue.int(Int64($0.value))) }))])
    }

    static func dayStats(_ value: JSONValue) -> DayStats? {
        guard let o = value.object else { return nil }
        var books: [UUID: Int] = [:]
        for (key, seconds) in o["b"]?.object ?? [:] {
            if let id = UUID(uuidString: key), let n = seconds.int { books[id] = Int(n) }
        }
        return DayStats(seconds: Int(o["s"]?.int ?? 0), listened: Int(o["l"]?.int ?? 0), books: books)
    }
}
