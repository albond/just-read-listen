import Foundation
#if os(macOS)
import Security
#endif

// The place accelerator: iCloud's key-value store carries the places each device published last, so another
// device can show them within seconds, often before the head arrives through the folder. Each device writes one key
// of its own, `p.<dev>`, with the newest place ops it published, at the same stops as the places themselves. The
// ops are the very ops of the log, with their dots, so taking one in is the same `apply` the log makes later: it
// never covers anything, and it never replaces a newer register, so it cannot take the state back.

/// The key-value store the accelerator writes to: iCloud's in the app, a dictionary in tests.
@MainActor
public protocol PlaceKeyValueStore: AnyObject {
    func data(forKey key: String) -> Data?
    /// Sets a key; nil removes it.
    func set(_ data: Data?, forKey key: String)
    var keys: [String] { get }
    /// Asks the store to send and fetch soon.
    func synchronize()
}

/// iCloud's key-value store. Only made where the app is entitled to it.
@MainActor
public final class UbiquitousPlaceStore: PlaceKeyValueStore {
    let store: NSUbiquitousKeyValueStore

    public init(_ store: NSUbiquitousKeyValueStore = .default) { self.store = store }

    /// Whether this copy of the app may use the store. A Mac build signed without the iCloud entitlements may not,
    /// nor a simulator build made without signing; "-noCloudKit" turns it off for a run, with the rest of iCloud's
    /// fast channels.
    nonisolated public static var isEntitled: Bool {
        if ProcessInfo.processInfo.arguments.contains("-noCloudKit") { return false }
        #if os(macOS)
        guard let task = SecTaskCreateFromSelf(nil),
              let value = SecTaskCopyValueForEntitlement(task, "com.apple.developer.ubiquity-kvstore-identifier" as CFString, nil)
        else { return false }
        return (value as? String).map { !$0.isEmpty } ?? false
        #elseif targetEnvironment(simulator)
        return AppEntitlements.linked?.allowsKeyValueStore ?? false
        #else
        // A device build is always signed with the app's profile.
        return true
        #endif
    }

    public func data(forKey key: String) -> Data? { store.data(forKey: key) }

    public func set(_ data: Data?, forKey key: String) {
        if let data { store.set(data, forKey: key) } else { store.removeObject(forKey: key) }
    }

    public var keys: [String] { Array(store.dictionaryRepresentation.keys) }

    public func synchronize() { store.synchronize() }

    /// The keys another device changed, from the store's notification; nil when it does not say.
    nonisolated public static func changedKeys(_ note: Notification) -> [String]? {
        note.userInfo?[NSUbiquitousKeyValueStoreChangedKeysKey] as? [String]
    }

    /// Whether the store was reset or another account took its place, so what it held is gone.
    nonisolated public static func accountChanged(_ note: Notification) -> Bool {
        (note.userInfo?[NSUbiquitousKeyValueStoreChangeReasonKey] as? Int) == NSUbiquitousKeyValueStoreAccountChange
    }
}

/// The places one device published last, as its key in the key-value store holds them.
public struct AcceleratedPlaces: Sendable, Hashable {
    public var library: UUID
    public var dev: Dev
    /// Newest first: at most one op per key, only this device's places and furthest places.
    public private(set) var ops: [Op]

    /// The key-value store takes 1 MB and 1024 keys in all; one small key per device keeps far below both.
    public static let maxOps = 16
    public static let maxBytes = 4 * 1024
    public static let prefix = "p."

    public static func key(_ dev: Dev) -> String { prefix + dev.text }

    /// The device a key belongs to, or nil for any other key.
    public static func device(ofKey key: String) -> Dev? {
        guard key.hasPrefix(prefix) else { return nil }
        let name = String(key.dropFirst(prefix.count))
        guard let dev = Dev(name), dev.text == name else { return nil }
        return dev
    }

    public init(library: UUID, dev: Dev, ops: [Op] = []) {
        self.library = library
        self.dev = dev
        self.ops = []
        merge(ops)
    }

    /// Whether an op may travel here: a place or furthest place of `dev`.
    public static func carries(_ op: Op, of dev: Dev) -> Bool {
        switch SyncKey.parse(op.k) {
        case .position(_, let d), .furthest(_, let d): d == dev && !op.v.isNull
        default: false
        }
    }

    /// Takes in newer ops: per key the newest by the order of edits stays, and the oldest go first when the key
    /// would hold too many or grow too large.
    public mutating func merge(_ new: [Op]) {
        var byKey: [String: Op] = [:]
        for op in ops + new where Self.carries(op, of: dev) {
            if let old = byKey[op.k], !Reg(v: op.v, t: op.t, d: dev, s: op.s).isNewer(than: Reg(v: old.v, t: old.t, d: dev, s: old.s)) {
                continue
            }
            byKey[op.k] = op
        }
        var sorted = byKey.values.sorted { ($0.t, $0.s) > ($1.t, $1.s) }
        if sorted.count > Self.maxOps { sorted.removeLast(sorted.count - Self.maxOps) }
        ops = sorted
        while ops.count > 1, data().count > Self.maxBytes { ops.removeLast() }
    }

    public var json: JSONValue {
        .object(["v": 1, "lib": .string(library.uuidString), "ops": .array(ops.map(\.json))])
    }

    public func data() -> Data { json.canonicalData }

    /// Reads a device's key. Ops that are not that device's places are left out; a value that cannot be read at
    /// all throws.
    public init(data: Data, dev: Dev) throws {
        let json = try JSONValue(parsing: data)
        guard json["v"]?.int == 1, let text = json["lib"]?.string, let library = UUID(uuidString: text),
              let items = json["ops"]?.array else { throw RecordError.malformed("places") }
        let ops = items.compactMap { try? Op(json: $0) }
        self.init(library: library, dev: dev, ops: ops)
    }
}

extension SyncReplica {
    /// Takes in another device's place ops from the accelerator, through the same rule as the log: an op this
    /// device covers already is left alone, and one older than what a key holds changes nothing. Nothing is
    /// covered. Returns the keys that changed.
    public func takeAdvisory(_ ops: [Op], from dev: Dev) throws -> Set<String> {
        guard dev != me else { return [] }
        // A forgotten device's ops count again only past what was forgotten of it.
        let floor = max(replica.state.vv[dev, default: 0], forgotten[dev]?.seq ?? 0)
        let wall = wallMs()
        var changed: Set<String> = []
        for op in ops where AcceleratedPlaces.carries(op, of: dev) && op.s > floor {
            if replica.receive(op, from: dev, wallMs: wall).changed { changed.insert(op.k) }
        }
        if !changed.isEmpty { try save() }
        return changed
    }
}

extension SyncEngine {
    /// After a push: the place ops this device's head now carries go to its key, so the other devices see them
    /// within seconds. Places are recorded only when reading stops, so this too happens only then.
    func publishAcceleratedPlaces(_ session: EngineSession) async {
        guard let cloud = placeStore, !session.acceleratedPending.isEmpty else { return }
        let replica = session.replica
        guard let published = await replica.publishedHead?.seq else { return }
        let me = await replica.me
        let ready = session.acceleratedPending.filter { $0.s <= published }
        guard !ready.isEmpty else { return }
        session.acceleratedPending.removeAll { $0.s <= published }
        let key = AcceleratedPlaces.key(me)
        var entry = cloud.data(forKey: key).flatMap { try? AcceleratedPlaces(data: $0, dev: me) }
        if entry?.library != session.library { entry = nil }
        var next = entry ?? AcceleratedPlaces(library: session.library, dev: me)
        next.merge(ready)
        guard next != entry else { return }
        cloud.set(next.data(), forKey: key)
        cloud.synchronize()
    }

    /// Takes in what the other devices' keys hold for this library. Returns the keys that changed.
    func takeAcceleratedPlaces(_ session: EngineSession) async throws -> Set<String> {
        guard let cloud = placeStore else { return [] }
        let replica = session.replica
        var changed: Set<String> = []
        for key in cloud.keys.sorted() {
            guard let dev = AcceleratedPlaces.device(ofKey: key), let data = cloud.data(forKey: key),
                  let entry = try? AcceleratedPlaces(data: data, dev: dev), entry.library == session.library else { continue }
            changed.formUnion(try await replica.takeAdvisory(entry.ops, from: dev))
        }
        return changed
    }
}
