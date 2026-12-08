import Foundation

// When the app looks for other devices' changes, and how it waits for a store it cannot reach. Changes are announced
// where they can be (iCloud's watch of the folder, CloudKit's silent push, the key-value store's nudge); polling is
// the slow fallback and slows further while nothing changes. A store out of reach is a normal state, not an error:
// the next try waits longer each time, with jitter, so devices never retry together and a server coming back is not
// hammered.

/// The numbers of the cadence. Every one is a setting with a default.
public struct SyncCadence: Sendable, Equatable {
    /// How this device hears of other devices' changes.
    public enum Channel: Sendable, Equatable {
        /// Every change is told (iCloud's watch of the app's folder, or CloudKit holding the library alone).
        case told
        /// Some are: CloudKit beside a folder, where a device without CloudKit writes only to the folder.
        case partlyTold
        /// Nothing tells: a server or a chosen folder.
        case polled
    }

    /// Where the app is as far as syncing goes.
    public enum Presence: Sendable, Equatable {
        /// A scene is active (iOS), or a window is on screen (Mac).
        case foreground
        /// A Mac app running with no window on screen.
        case windowless
        /// Suspended or about to be: no timer, only pushes and background refresh.
        case background
    }

    /// A told channel is still looked at now and then, for what a push did not bring.
    public var toldPoll: TimeInterval = 5 * 60
    public var partlyToldPoll: TimeInterval = 60
    /// A polled store: often right after a change is seen or the app comes to the front...
    public var burstPoll: TimeInterval = 5
    public var burstFor: TimeInterval = 2 * 60
    /// ...then steady...
    public var steadyPoll: TimeInterval = 20
    /// ...and slower once nothing has changed for a while.
    public var quietAfter: TimeInterval = 10 * 60
    public var quietPoll: TimeInterval = 60
    /// A Mac with no window on screen, whatever the channel (Mac pushes may not arrive).
    public var windowlessPoll: TimeInterval = 60
    /// The first retry after a store was out of reach, doubling up to `retryCap`.
    public var retryFirst: TimeInterval = 10
    public var retryCap: TimeInterval = 10 * 60
    /// Each wait is spread by up to this fraction either way.
    public var jitter: Double = 0.2
    /// The network came back: the first try waits up to this long, so devices on one network do not all go at once.
    public var reconnectSpread: TimeInterval = 3
    /// The earliest an iOS background refresh is asked for.
    public var backgroundRefresh: TimeInterval = 15 * 60

    public static let standard = SyncCadence()

    public init() {}

    /// Seconds between looks for other devices' changes; nil when nothing is polled (the app is in the background).
    /// `sinceStir` is how long ago a change was last seen or sent, or the app came to the front; nil for never.
    public func pollInterval(_ channel: Channel, presence: Presence, sinceStir: TimeInterval?) -> TimeInterval? {
        switch presence {
        case .background: return nil
        case .windowless: return windowlessPoll
        case .foreground: break
        }
        switch channel {
        case .told: return toldPoll
        case .partlyTold: return partlyToldPoll
        case .polled:
            guard let since = sinceStir else { return quietPoll }
            if since < burstFor { return burstPoll }
            return since < quietAfter ? steadyPoll : quietPoll
        }
    }

    /// Seconds to wait before the next try after `failures` tries in a row found the store out of reach. `unit` is
    /// a random number in 0..<1 that spreads the wait.
    public func retryDelay(failures: Int, unit: Double) -> TimeInterval {
        guard failures > 0 else { return 0 }
        let doublings = min(failures - 1, 30)
        let base = min(retryCap, retryFirst * pow(2, Double(doublings)))
        return spread(base, unit: unit)
    }

    /// The wait before the first try once the network is back.
    public func reconnectDelay(unit: Double) -> TimeInterval { reconnectSpread * min(max(unit, 0), 1) }

    /// `base` moved by up to `jitter` of it either way.
    public func spread(_ base: TimeInterval, unit: Double) -> TimeInterval {
        let u = min(max(unit, 0), 1)
        return base * (1 + jitter * (2 * u - 1))
    }
}

/// Whether the store can be reached, as the network and the last tries tell. Being out of reach is waited out
/// calmly: no error, tries spaced by `SyncCadence.retryDelay`, and a try at once when the network comes back.
public struct SyncReachability: Sendable, Equatable {
    /// The network path is up (any interface; a home server may be reached without the internet).
    public private(set) var networkUp = true
    /// Tries in a row that found the store out of reach.
    public private(set) var failures = 0
    /// No automatic try before this.
    public private(set) var retryAt: Date?

    public init() {}

    /// Waiting for a connection: the network is down, or the store was out of reach at the last try.
    public var waiting: Bool { !networkUp || failures > 0 }

    /// Whether an automatic try may go now. A try the user asks for always goes.
    public func mayTry(now: Date, needsNetwork: Bool) -> Bool {
        if needsNetwork, !networkUp { return false }
        guard let retryAt else { return true }
        return now >= retryAt
    }

    /// The network path changed. Returns true when it came back, so a try should follow (after `reconnectDelay`).
    public mutating func network(up: Bool) -> Bool {
        guard up != networkUp else { return false }
        networkUp = up
        guard up else { return false }
        failures = 0
        retryAt = nil
        return true
    }

    /// A try ended. `absent` when the store was out of reach (an expected absence, not an error).
    public mutating func tried(absent: Bool, now: Date, cadence: SyncCadence = .standard, unit: Double) {
        if absent {
            failures += 1
            retryAt = now.addingTimeInterval(cadence.retryDelay(failures: failures, unit: unit))
        } else {
            failures = 0
            retryAt = nil
        }
    }
}

extension SyncError {
    /// The store is simply not there now (away from the home server, no internet): waited out, never shown as an
    /// error.
    public var isExpectedAbsence: Bool { self == .unreachable }
}

/// Where the app is, from what the system tells: one owner of the sync's timers for the whole app, however many
/// scenes it has (iPad) and whether a Mac window is open.
public struct SyncPresence: Sendable, Equatable {
    public enum Platform: Sendable, Equatable { case mac, touch }

    public var platform: Platform
    /// iOS: any scene is active (the app-level scene phase). Mac: the app runs, which it does with no window.
    public var appActive = false
    /// Mac: some window of the app is on screen.
    public var onScreen = true

    public init(platform: Platform) { self.platform = platform }

    public var presence: SyncCadence.Presence {
        guard appActive else { return .background }
        if platform == .mac, !onScreen { return .windowless }
        return .foreground
    }

    /// Whether the timers run: in the front on iOS, all the time the Mac app runs.
    public var runsTimers: Bool { presence != .background }

    /// Whether a Mac holds an activity against App Nap (`.userInitiatedAllowingIdleSystemSleep`), so a windowless poll
    /// keeps its pace; it never keeps the Mac awake.
    public func holdsNapActivity(syncOn: Bool) -> Bool { syncOn && presence == .windowless }
}

/// The nudge through iCloud's key-value store: after a sync sends something, the device writes the time to its
/// own key, `n.<device>`, and the other devices with the same iCloud account hear of it within seconds and sync once.
/// It carries no data, so it works for a library on a server too. Builds without it ignore the key: their key-value
/// code reads only the place keys, `p.<dev>`.
public struct SyncNudge: Sendable, Equatable {
    public static let prefix = "n."
    public var library: UUID
    /// Seconds since 1970, whole.
    public var at: Int

    public init(library: UUID, at: Date) {
        self.library = library
        self.at = Int(at.timeIntervalSince1970.rounded(.down))
    }

    public static func key(device: String) -> String { prefix + device }

    /// The device a key belongs to, or nil for any other key.
    public static func device(ofKey key: String) -> String? {
        guard key.hasPrefix(prefix) else { return nil }
        let device = String(key.dropFirst(prefix.count))
        return device.isEmpty ? nil : device
    }

    public func data() -> Data {
        JSONValue.object(["v": 1, "lib": .string(library.uuidString), "at": .int(Int64(at))]).canonicalData
    }

    public init(data: Data) throws {
        let json = try JSONValue(parsing: data)
        guard json["v"]?.int == 1, let text = json["lib"]?.string, let library = UUID(uuidString: text),
              let at = json["at"]?.int else { throw RecordError.malformed("nudge") }
        self.library = library
        self.at = Int(at)
    }

    /// Whether a sync sent something the other devices should take in now.
    public static func worthTelling(_ report: SyncReport) -> Bool {
        report.booksUp > 0 || report.coversUp > 0 || report.filesUp > 0 || report.settingsUp || report.filesServed > 0
    }

    /// Whether the changed keys hold another device's nudge for `library`. `changed` nil means the store did not say
    /// which keys changed: every key is read.
    @MainActor
    public static func heard(changed: [String]?, all: [String], me: String, library: UUID?,
                             read: (String) -> Data?) -> Bool {
        guard let library else { return false }
        for key in changed ?? all {
            guard let device = device(ofKey: key), device != me, let data = read(key),
                  let nudge = try? SyncNudge(data: data), nudge.library == library else { continue }
            return true
        }
        return false
    }
}
