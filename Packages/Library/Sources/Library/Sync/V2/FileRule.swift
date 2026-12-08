import Foundation

// The files rule: one synced place for book files, which books go there, and after how
// long without reading a book's copy may leave it; pins keep a book there for every device. A book's files are wanted
// in storage by `W = R ∧ (C ∨ ((A ∨ P ∨ S) ∧ ¬D)) ∨ T`. Wanted files go up; a copy no longer wanted is never deleted
// by the rule itself: it leaves only through the release protocol, after a grace, once a device holding the
// file confirms it now, and only when every device heard from lately reads the rule level.

/// `L.rule`: where the book files of the library are kept, and which.
public struct FileRule: Sendable, Hashable, Codable {
    /// The one synced place for book files.
    public enum Place: String, Sendable, Hashable, Codable, CaseIterable {
        /// Nowhere: the files stay on the devices they were added on.
        case none
        /// With the library: iCloud for an iCloud library, the same server for a server library.
        case library
        case smb
        case webdav
    }

    /// Which books go to storage.
    public enum Which: String, Sendable, Hashable, Codable, CaseIterable {
        /// Reading, To read, Paused and pinned books.
        case current
        case all
    }

    public var place: Place
    public var which: Which
    /// Days without reading after which a copy may leave storage; 0 is never. Reading and To read never leave.
    public var freeAfter: Int
    /// The id of the files store: the name its `x` records carry, "lib" for the library's own store and
    /// "files:<h8>" for a files server; nil for no store, or as a rule of an earlier build reads (without the field).
    public var store: String?

    /// The choices of "Free storage after not reading for".
    public static let freeAfterChoices = [0, 30, 90, 365]

    /// A new install's rule: the current books with the library, never freed.
    public static let standard = FileRule(place: .library, which: .current, freeAfter: 0)

    public init(place: Place, which: Which, freeAfter: Int, store: String? = nil) {
        self.place = place
        self.which = which
        self.freeAfter = Self.freeAfterChoices.contains(freeAfter) ? freeAfter : Self.nearestChoice(freeAfter)
        self.store = place == .none ? nil : store.flatMap { $0.isEmpty ? nil : $0 }
    }

    /// Whether two rules keep their files in the same place: by the store's id when both name one, by the kind of
    /// place otherwise (a rule an earlier build wrote names none).
    public func samePlace(as other: FileRule) -> Bool {
        if let store, let theirs = other.store { return store == theirs }
        return place == other.place
    }

    /// Whether two rules choose the same books and days, wherever they keep them.
    public func sameChoice(as other: FileRule) -> Bool { which == other.which && freeAfter == other.freeAfter }

    /// The nearest choice at least as long: a day count from elsewhere never frees sooner than it said.
    static func nearestChoice(_ days: Int) -> Int {
        guard days > 0 else { return 0 }
        return freeAfterChoices.first { $0 >= days } ?? 0
    }

    /// What the settings of earlier builds meant: files with the library or on a server kept every book
    /// for good; files on the devices with the books being read kept in storage kept the current books, freed after
    /// the chosen days, 7 becoming 30 (the shortest choice now) and 0 never; with nothing kept in storage, nothing
    /// is freed either.
    public static func earlier(filesOnDevices: Bool, keptCurrent: Bool, storedDays: Int) -> (which: Which, freeAfter: Int) {
        guard filesOnDevices else { return (.all, 0) }
        return (.current, keptCurrent ? nearestChoice(storedDays) : 0)
    }

    /// Whether a files store is chosen at all (R).
    public var hasStore: Bool { place != .none }

    /// Whether every book's files go to storage and none ever leaves: what a files store meant before the rule.
    public var keepsEverything: Bool { which == .all && freeAfter == 0 }

    public var json: JSONValue {
        var o: [String: JSONValue] = ["place": .string(place.rawValue), "which": .string(which.rawValue), "freeAfter": .int(Int64(freeAfter))]
        if let store { o["store"] = .string(store) }
        return .object(o)
    }

    /// Reads a rule; nil for a value that is not one (a value written by a test of an earlier stage, say). A rule
    /// without `store` (written before it) still reads; fields a later build adds are ignored.
    public init?(json: JSONValue?) {
        guard let o = json?.object, let place = o["place"]?.string.flatMap(Place.init(rawValue:)),
              let which = o["which"]?.string.flatMap(Which.init(rawValue:)), case .int(let days)? = o["freeAfter"], days >= 0
        else { return nil }
        self.init(place: place, which: which, freeAfter: Int(days), store: o["store"]?.string)
    }

    /// Whether a book unused since `lastUse` counts as unused for this rule at `now` (D). An unknown date counts as
    /// recent; with "never" nothing is unused.
    public func unused(lastUse: Date?, now: Date) -> Bool {
        guard freeAfter > 0, let lastUse else { return false }
        return now.timeIntervalSince(lastUse) > Double(freeAfter) * 24 * 3600
    }
}

/// `b.<id>.keep`: the book is pinned in storage for every device ("Keep in storage"), or no longer.
public struct BookPin: Sendable, Hashable {
    public var on: Bool
    /// When it was pinned or unpinned: pinning again restarts the "free after" clock.
    public var at: Date

    public init(on: Bool, at: Date) {
        self.on = on
        self.at = at
    }

    public var json: JSONValue { .object(["on": .bool(on), "at": .date(at)]) }

    public init?(json: JSONValue?) {
        guard let o = json?.object, case .bool(let on)? = o["on"], case .int(let ms)? = o["at"] else { return nil }
        self.init(on: on, at: Date(timeIntervalSince1970: Double(ms) / 1000))
    }
}

/// Whether a book's files are wanted in storage: `W = R ∧ (C ∨ ((A ∨ P ∨ S) ∧ ¬D)) ∨ T`.
public struct FileWant: Sendable, Hashable {
    /// R: a files store is chosen.
    public var store: Bool
    /// C: Reading or To read, never limited by days.
    public var current: Bool
    /// A: "All books".
    public var all: Bool
    /// P: pinned.
    public var pinned: Bool
    /// S: Paused.
    public var paused: Bool
    /// D: unused for longer than the rule's days.
    public var unused: Bool
    /// T: in Recently Deleted, not purged: its copy stays until the purge.
    public var trashed: Bool

    public init(store: Bool, current: Bool, all: Bool, pinned: Bool, paused: Bool, unused: Bool, trashed: Bool) {
        self.store = store
        self.current = current
        self.all = all
        self.pinned = pinned
        self.paused = paused
        self.unused = unused
        self.trashed = trashed
    }

    public var wanted: Bool {
        (store && (current || ((all || pinned || paused) && !unused))) || trashed
    }
}

/// What the rule does now, worked out on every sync without doing it (the dry run) and shown in
/// Settings: what goes up, what leaves storage after the grace, and what stays because it is the only copy. Real
/// releases let go exactly the copies counted in `free`.
public struct FilePlan: Sendable, Hashable {
    public struct Item: Sendable, Hashable {
        public var books: Int = 0
        public var bytes: Int64 = 0
        public init(books: Int = 0, bytes: Int64 = 0) {
            self.books = books
            self.bytes = bytes
        }
    }

    /// Books whose files this device holds and the rule wants in storage, not there yet.
    public var upload = Item()
    /// Copies in storage the rule no longer wants that a device holds: they leave after the grace once a device
    /// confirms its copy now.
    public var free = Item()
    /// Of those, the copies whose grace is over: they leave on a sync that confirms a holder.
    public var freeNow: Set<String> = []
    /// Copies the rule no longer wants that no device is known to hold: they stay ("Only copy — kept").
    public var onlyCopy = Item()
    /// Copies the rule no longer wants by hash, with the store place they are in.
    public var unwanted: [String: String] = [:]
    /// Releases are on: every device heard from lately reads the rule, and the engine is not held to a dry run.
    public var live = false
    /// Every device reads the rule, but this build only works out what it would free (`SyncEngine.ruleReleases`
    /// off): the plan is shown and logged, nothing leaves by the rule.
    public var dryRun = false
    /// Pinned books.
    public var pinned = 0

    public init() {}
}

/// The file-rule question, asked once: another device that keeps its files in the same store chose another rule
/// ("which" and days) than this device has of its own. Until the reader answers, this device goes on by its own rule
/// and writes neither.
public struct RuleQuestion: Sendable, Hashable {
    /// The rule the library holds, written by `device`.
    public var theirs: FileRule
    /// This device's own rule.
    public var mine: FileRule
    /// The name of the device that wrote the library's rule; nil when it is not known here.
    public var device: String?

    public init(theirs: FileRule, mine: FileRule, device: String?) {
        self.theirs = theirs
        self.mine = mine
        self.device = device
    }
}
