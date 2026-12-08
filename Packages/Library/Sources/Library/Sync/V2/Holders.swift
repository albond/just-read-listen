import Foundation

// Holders and requests: the rules as plain values, so each can be tested
// on every input. A release intent asks the devices that hold a file to say so before a store copy goes; a copy on
// a device counts only when that device confirms it now. A device lets its own copy go only by the inverse rule.
// A request is served first by a holder in the foreground. Opening a book whose file is elsewhere takes the first
// route that works.

/// `rel.<sha>.<place>`: the copy of a blob at a place is to go once a device holding the file confirms it now.
public struct ReleaseIntent: Sendable, Hashable {
    /// A random id; an acknowledgement names it, so an answer to an earlier intent never counts.
    public var id: String
    /// When the intent was made: an acknowledgement counts only from a hash made after it.
    public var t0: Date
    public var by: Dev

    public init(id: String = UUID().uuidString.lowercased(), t0: Date, by: Dev) {
        self.id = id
        self.t0 = t0
        self.by = by
    }

    public var json: JSONValue { .object(["id": .string(id), "t0": .date(t0), "by": .string(by.text)]) }

    public init?(json: JSONValue?) {
        guard let o = json?.object, let id = o["id"]?.string, !id.isEmpty, case .int(let ms)? = o["t0"],
              let by = o["by"]?.string.flatMap(Dev.init) else { return nil }
        self.init(id: id, t0: Date(timeIntervalSince1970: Double(ms) / 1000), by: by)
    }
}

/// Why a holder does not serve a request now (head `hr`).
public enum HoldReason: String, Sendable, Hashable, CaseIterable {
    /// On cellular: waits for Wi-Fi, unless the reader there says to send anyway.
    case wifi
    /// In Low Data Mode.
    case lowdata
    /// Not enough free space to stage the file.
    case space
    /// The library store is full (iCloud storage).
    case quota
}

/// Whether a device's copy of a file is confirmed now for a release intent: its presence,
/// read from the store in the same pass, is at most 10 minutes old, lists the file in `have` and in `keep`, and
/// answers this very intent with a hash made after the intent; and the device is not one that cannot answer (a
/// copy, a restored or forgotten device). An answer that is no longer fresh never counts.
public enum ReleaseCheck {
    /// How old a presence may be and still confirm a copy.
    public static let fresh: TimeInterval = 10 * 60
    /// How often a device with an open answer writes its presence again during a sync, so it stays fresh.
    public static let refresh: TimeInterval = 5 * 60

    public static func confirms(_ presence: Presence?, sha: String, intent: ReleaseIntent, now: Date, unableToAck: Bool) -> Bool {
        guard let presence, !unableToAck else { return false }
        // Fresh by this device's clock, either way: a date far in the future says nothing about now.
        guard abs(now.timeIntervalSince(presence.at)) <= fresh else { return false }
        guard presence.holds(sha), presence.keeps(sha), let v = presence.acked(intent.id) else { return false }
        return v >= intent.t0
    }

    /// What may still stop a release before a copy is confirmed: the file is wanted at that place
    /// again (a book read now, a pin, Recently Deleted), a device asks for it, or a device heard from lately does
    /// not read the holder level. Then the copy stays.
    public static func mayRelease(wanted: Bool, requested: Bool, everyHeardReads: Bool) -> Bool {
        !wanted && !requested && everyHeardReads
    }
}

/// Which holder serves a request first: holders whose app is in the foreground, by
/// smallest id; then other holders heard from within 10 minutes (a push may wake them). Another holder serves too
/// if the chosen one does not say it serves (`srv`) within 30 s (one in the foreground) or 3 min. Serving twice
/// does no harm: files are stored by their hash.
public enum ServerElection {
    public struct Holder: Sendable, Hashable {
        public var dev: Dev
        /// Its head says its app is in the foreground; nil for a build that does not say.
        public var fg: Bool?
        /// How long ago this device last heard from it.
        public var heardAgo: TimeInterval
        public init(dev: Dev, fg: Bool?, heardAgo: TimeInterval) {
            self.dev = dev
            self.fg = fg
            self.heardAgo = heardAgo
        }
    }

    public static let awake: TimeInterval = 10 * 60
    public static let takeOverForeground: TimeInterval = 30
    public static let takeOverAway: TimeInterval = 3 * 60

    /// The holder chosen to serve; nil when no holder is in the foreground or heard from within 10 minutes.
    public static func chosen(_ holders: [Holder]) -> Holder? {
        let sorted = holders.sorted { $0.dev < $1.dev }
        return sorted.first { $0.fg == true } ?? sorted.first { $0.heardAgo <= awake }
    }

    /// Whether `me` serves the request now: it is the one chosen; or the chosen one has not said it serves within
    /// its time (`waited` is how long this device has seen the request); or none can be chosen, and every holder
    /// serves as before.
    public static func servesNow(_ me: Dev, holders: [Holder], serving: Set<Dev>, waited: TimeInterval) -> Bool {
        guard holders.contains(where: { $0.dev == me }) else { return false }
        guard let chosen = chosen(holders) else { return true }
        if chosen.dev == me { return true }
        if serving.contains(chosen.dev) { return false }
        // Another holder already serves it: no third copy.
        if !serving.subtracting([me]).isEmpty { return false }
        return waited >= (chosen.fg == true ? takeOverForeground : takeOverAway)
    }
}

/// Whether this device may let its own copy of a book file go:
/// `OptOn ∧ ¬InUse ∧ ¬ImportedHere ∧ ¬OnlyHere ∧ ¬Recent ∧ RemoteConfirmedNow ∧ ¬ReleasePending ∧ ¬Hold ∧ ¬KeepHere ∧ BrowseSafe`.
/// Every evictor goes through it: freeing space by the setting, and "Remove Download" (asked: then the reader's own
/// choice stands for ImportedHere, Recent and KeepHere, never for the safety terms).
public struct LocalEvict: Sendable, Hashable {
    /// Freeing space is on (the setting, or the reader asked).
    public var optOn: Bool
    /// Open in a reader, read aloud, asked for, or in an import, export or transfer.
    public var inUse: Bool
    /// The file first entered the library on this device.
    public var importedHere: Bool
    /// No store copy is confirmed now.
    public var onlyHere: Bool
    /// Reading or To read, or opened here within the chosen days.
    public var recent: Bool
    /// The store copy at the files place was seen whole in this pass.
    public var remoteConfirmedNow: Bool
    /// A release intent for the file is open.
    public var releasePending: Bool
    /// This device holds the file for a release intent.
    public var hold: Bool
    /// The reader keeps this book on this device.
    public var keepHere: Bool
    /// The store copy is one the user cannot delete by browsing.
    public var browseSafe: Bool

    public init(optOn: Bool, inUse: Bool, importedHere: Bool, onlyHere: Bool, recent: Bool, remoteConfirmedNow: Bool,
                releasePending: Bool, hold: Bool, keepHere: Bool, browseSafe: Bool) {
        self.optOn = optOn
        self.inUse = inUse
        self.importedHere = importedHere
        self.onlyHere = onlyHere
        self.recent = recent
        self.remoteConfirmedNow = remoteConfirmedNow
        self.releasePending = releasePending
        self.hold = hold
        self.keepHere = keepHere
        self.browseSafe = browseSafe
    }

    public var allows: Bool {
        optOn && !inUse && !importedHere && !onlyHere && !recent && remoteConfirmedNow && !releasePending && !hold && !keepHere
            && browseSafe
    }
}

/// The route that opens a book whose file is not on this device. The first that applies wins;
/// a later source starts only once the one before stalls.
public enum OpenRoute {
    /// A device that holds the book's files, as the asker sees it.
    public struct Holder: Sendable, Hashable {
        public var device: String
        public var name: String
        public var kind: String
        /// It serves the request, or can now: in the foreground, heard from within 10 minutes, or saying it serves.
        public var answers: Bool
        /// Why it does not serve now, if it said.
        public var reason: HoldReason?
        public init(device: String, name: String, kind: String, answers: Bool, reason: HoldReason? = nil) {
            self.device = device
            self.name = name
            self.kind = kind
            self.answers = answers
            self.reason = reason
        }
    }

    public struct Inputs: Sendable, Hashable {
        /// Every file is here, checked.
        public var here: Bool
        /// A download of it is running.
        public var downloading: Bool
        /// A store this device reaches holds it (an `x` record, or the asker's look by hash found it).
        public var inReachableStore: Bool
        /// The files live in a store that is not set up on this device.
        public var storeNotSetUp: Bool
        /// The download got no bytes for 10 s.
        public var stalled: Bool
        public var holders: [Holder]
        /// The device the file was last known on, and when, for a book no device holds.
        public var lastSeen: (name: String, at: Date)?

        public init(here: Bool, downloading: Bool = false, inReachableStore: Bool = false, storeNotSetUp: Bool = false,
                    stalled: Bool = false, holders: [Holder] = [], lastSeen: (name: String, at: Date)? = nil) {
            self.here = here
            self.downloading = downloading
            self.inReachableStore = inReachableStore
            self.storeNotSetUp = storeNotSetUp
            self.stalled = stalled
            self.holders = holders
            self.lastSeen = lastSeen
        }

        public static func == (a: Inputs, b: Inputs) -> Bool {
            a.here == b.here && a.downloading == b.downloading && a.inReachableStore == b.inReachableStore
                && a.storeNotSetUp == b.storeNotSetUp && a.stalled == b.stalled && a.holders == b.holders
                && a.lastSeen?.name == b.lastSeen?.name && a.lastSeen?.at == b.lastSeen?.at
        }

        public func hash(into hasher: inout Hasher) {
            hasher.combine(here)
            hasher.combine(downloading)
            hasher.combine(holders)
        }
    }

    public enum Step: Sendable, Hashable {
        /// 1: the file is here; the book opens.
        case open
        /// 2: a download of it runs: joined, with its progress.
        case join
        /// 3: a reachable store holds it: downloaded, with its progress.
        case download
        /// 4–6: asked of a device that holds it (the request is written). `setUp`: the files store is not set up
        /// here, which may be offered too. `answers`: the holder serves now; else its reason, or "open it there".
        case ask(Holder, setUp: Bool)
        /// 4 with no holder: the files are in a store not set up here.
        case setUp
        /// 7: no device or store is known to hold it.
        case nowhere
    }

    public static func step(_ i: Inputs) -> Step {
        if i.here { return .open }
        let holder = i.holders.first { $0.answers } ?? i.holders.first
        if i.downloading, !(i.stalled && holder != nil) { return .join }
        if i.inReachableStore, !(i.stalled && holder != nil) { return .download }
        if let holder { return .ask(holder, setUp: i.storeNotSetUp) }
        if i.storeNotSetUp { return .setUp }
        return .nowhere
    }

    /// A route that asks another device writes the request.
    public static func asks(_ step: Step) -> Bool {
        if case .ask = step { true } else { false }
    }
}

/// What this device keeps on its own disk about holds (`holds.json` in its sync state): the release
/// intents it answered (hold first, so a crash before the answer only leaves a hold), and the copies it let go,
/// which each sync looks at again in the store.
struct CustodyHolds: Codable, Sendable, Hashable {
    struct Held: Codable, Sendable, Hashable {
        /// The file held.
        var sha: String
        /// When this device hashed its copy again for the intent; nil until it has.
        var v: Date?
    }

    /// By the id of the intent this device holds the file for.
    var held: [String: Held] = [:]
    /// The copies this device let go, by hash: the store place they rely on.
    var evicted: [String: String] = [:]
    /// Of those, the ones the store no longer has.
    var missing: Set<String> = []
    /// The releaser's own view: since when it has seen a copy in the library store no longer wanted there, by hash.
    var idle: [String: Date] = [:]
    /// The same for copies in the rule's files store the rule no longer wants, by "place|hash".
    /// Optional, so a file an earlier build of this stage wrote still reads.
    var ruleIdle: [String: Date]?

    /// The files held for an intent.
    var heldShas: Set<String> { Set(held.values.map(\.sha)) }

    static let name = "holds.json"

    static func read(_ folder: URL) -> CustodyHolds {
        guard let data = try? Data(contentsOf: folder.appendingPathComponent(name)) else { return CustodyHolds() }
        return (try? JSONDecoder().decode(CustodyHolds.self, from: data)) ?? CustodyHolds()
    }

    func write(_ folder: URL) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        try encoder.encode(self).write(to: folder.appendingPathComponent(Self.name), options: .atomic)
    }

    /// The answers to publish: every hold whose copy was hashed again.
    var acks: [Presence.Ack] {
        held.compactMap { id, h in h.v.map { Presence.Ack(id: id, v: $0) } }.sorted { $0.id < $1.id }
    }
}
