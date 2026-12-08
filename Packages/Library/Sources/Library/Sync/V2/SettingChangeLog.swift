import Foundation

/// What the app tells a sync of the synced settings (`SyncOptions.settingChanges`).
public struct SettingChanges: Sendable, Equatable {
    /// The settings the reader changed on this device since they last went out, by their path
    /// (`SyncEngine.settingLeaves`), and the groups switched on for the sync here since then
    /// (`SettingChangeLog.groupJoined`).
    public var paths: Set<String>
    /// The groups of settings this device syncs itself (the first names of their paths); nil: every group the provider
    /// gives. The provider may give other groups too, as this device last took them from the library: those are
    /// passed on, never remembered as this device's.
    public var groups: Set<String>?

    public init(paths: Set<String> = [], groups: Set<String>? = nil) {
        self.paths = paths
        self.groups = groups
    }
}

/// The synced settings the reader changed on this device since they last went out. The app shows it its settings
/// after the reader changed something (`note`), and after a change that is not the reader's (`take`: settings taken
/// from the sync, put back to their defaults, worked out or brought up to date by the app). Paths are those of
/// `SyncEngine.settingLeaves`.
public struct SettingChangeLog: Sendable, Equatable {
    /// The settings the reader changed, not sent yet, and the groups switched on for the sync since the last sync
    /// (`groupJoined`).
    public private(set) var paths: Set<String>
    /// What each setting was when last looked at; nil before the first look.
    private var seen: [String: UInt64]?
    /// Settings the app works out for this device's screen, never the reader's change (with what is under them).
    private let workedOut: [String]

    public init(paths: Set<String> = [], workedOut: [String] = []) {
        self.paths = paths
        self.workedOut = workedOut
    }

    /// Notes which settings changed since the last call, ignoring the groups in `quiet`. Returns the settings noted now.
    @discardableResult
    public mutating func note(_ settings: Data?, quiet: Set<String> = []) -> Set<String> {
        let now = Self.digests(settings)
        defer { seen = now }
        if !quiet.isEmpty {
            paths = paths.filter { !quiet.contains(SyncEngine.settingGroup($0)) }
            let groups = Set(now.keys.map(SyncEngine.settingGroup))
            for group in quiet where groups.contains(group) { paths.insert(Self.groupJoined(group)) }
        }
        guard let seen else { return [] }
        var noted: Set<String> = []
        for path in Set(seen.keys).union(now.keys) where seen[path] != now[path] {
            guard !quiet.contains(SyncEngine.settingGroup(path)), !isWorkedOut(path) else { continue }
            noted.insert(path)
        }
        paths.formUnion(noted)
        return noted
    }

    /// At launch: the settings as they are now are no change of the reader's. `groups` are the groups synced here now,
    /// `lastSeen` those a build that keeps this log last looked at (kept by the app; nil when none did). A group
    /// switched on or off in between, under a build that keeps no log (202612050225), is handled as `note` handles one
    /// switched meanwhile: one switched on is noted as switched on (`groupJoined`), so the next sync takes the
    /// library's settings for it even when that build's syncs left no trace of it in the engine's memory.
    public mutating func launch(_ settings: Data?, groups: Set<String>, lastSeen: Set<String>?) {
        seen = nil
        if let lastSeen { note(settings, quiet: groups.symmetricDifference(lastSeen)) } else { take(settings) }
    }

    /// The settings as they are now are no change of the reader's.
    public mutating func take(_ settings: Data?) {
        seen = Self.digests(settings)
    }

    /// Every setting, as it is now, was changed by the reader ("Delete all settings" on every device).
    public mutating func noteAll(_ settings: Data?) {
        let now = Self.digests(settings)
        paths.formUnion(now.keys.filter { !isWorkedOut($0) })
        seen = now
    }

    /// Nothing the reader changed before counts any more ("Delete all settings" on this device only).
    public mutating func forget() {
        paths = []
    }

    /// These settings went out.
    public mutating func sent(_ sent: Set<String>) {
        paths.subtract(sent)
    }

    /// The library's settings with `local`'s value of each of `paths` instead, for the app to take: the reader's
    /// changes made while a sync ran, which it did not send, stay here and go out with the next sync.
    public static func keeping(_ paths: Set<String>, of local: Data?, in library: Data) -> Data {
        guard !paths.isEmpty, let json = try? JSONValue(parsing: library), case .object = json else { return library }
        var leaves = SyncEngine.settingLeaves(json)
        let mine = local.flatMap { try? JSONValue(parsing: $0) }.map { SyncEngine.settingLeaves($0) } ?? [:]
        for path in paths { leaves[path] = mine[path] }
        return SyncEngine.assembleSettings(leaves).canonicalData
    }

    /// The entry of `paths` for a group switched on for the sync: the group's name and a dot, which no setting's
    /// path is (`SyncEngine.settingLeaves`).
    public static func groupJoined(_ group: String) -> String { group + "." }

    /// Whether an entry of `paths` is a group switched on (`groupJoined`) rather than a setting.
    public static func isGroupJoined(_ path: String) -> Bool { path.hasSuffix(".") }

    private func isWorkedOut(_ path: String) -> Bool {
        workedOut.contains { path == $0 || path.hasPrefix($0 + ".") }
    }

    private static func digests(_ settings: Data?) -> [String: UInt64] {
        guard let settings, let json = try? JSONValue(parsing: settings) else { return [:] }
        return SyncEngine.settingLeaves(json).mapValues(Projection.digest)
    }
}
