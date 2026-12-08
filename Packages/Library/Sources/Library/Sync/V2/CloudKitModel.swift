import Foundation

// The CloudKit channel of sync format 2, in plain types; `CloudKitSyncEngine.swift` maps them onto CloudKit's.

/// One record, by zone and name.
public struct CloudRef: Sendable, Hashable, Codable, Comparable, CustomStringConvertible {
    public var zone: String
    public var name: String

    public init(zone: String, name: String) {
        self.zone = zone
        self.name = name
    }

    public static func < (a: CloudRef, b: CloudRef) -> Bool { (a.zone, a.name) < (b.zone, b.name) }
    public var description: String { "\(zone)/\(name)" }
}

/// A record as the channel sends and receives it.
public struct CloudRecord: Sendable, Hashable {
    public enum Payload: Sendable, Hashable {
        /// Bytes kept in the record itself (small files).
        case inline(Data)
        /// A file sent as an asset.
        case file(URL)
        /// No bytes: the record only tells that a file is stored, and its size and hash.
        case none
    }

    public var ref: CloudRef
    public var type: String
    /// The path of the file in the library ("heads/<dev>.jrh").
    public var path: String
    public var payload: Payload
    /// What tells one content from another: 16 hex characters of the SHA-256 of the bytes.
    public var hash: String
    public var size: Int64
    /// The server's own fields of the record as last seen, opaque; nil for a record not on the server yet.
    public var system: Data?

    public init(ref: CloudRef, type: String, path: String, payload: Payload, hash: String, size: Int64, system: Data?) {
        self.ref = ref
        self.type = type
        self.path = path
        self.payload = payload
        self.hash = hash
        self.size = size
        self.system = system
    }

    /// The bytes of the payload, read now; nil for a record without any.
    public func bytes() -> Data? {
        switch payload {
        case .inline(let data): data
        case .file(let url): try? Data(contentsOf: url)
        case .none: nil
        }
    }
}

/// Why the server refused to save or delete one record.
public enum CloudFailure: Sendable, Hashable {
    /// The server holds a newer version than the one the save was based on; its record when it sent it.
    case serverChanged(CloudRecord?)
    /// The record is not on the server.
    case unknownItem
    /// The zone is not on the server.
    case zoneMissing
    /// The user's iCloud storage is full.
    case quota
    case notSignedIn
    /// Worth trying again later: no network, the service busy or limiting requests.
    case transient
    /// The record is too large for the server.
    case tooLarge
    case permanent(String)
}

public enum CloudAccountChange: Sendable, Hashable {
    case signIn(user: String)
    case signOut(previous: String)
    case switched(previous: String, current: String)
}

public enum CloudZoneDeletion: Sendable, Hashable {
    /// The zone was deleted, by this app or by the user.
    case deleted
    /// The user removed the app's data in the iCloud settings.
    case purged
    /// The keys of encrypted data were reset: everything must be sent again.
    case reset
}

public struct ZoneDeletion: Sendable, Hashable {
    public var zone: String
    public var reason: CloudZoneDeletion

    public init(zone: String, reason: CloudZoneDeletion) {
        self.zone = zone
        self.reason = reason
    }
}

/// The outcome of one send.
public struct SentChanges: Sendable {
    public var saved: [CloudRecord]
    public var failed: [CloudRef: CloudFailure]
    public var deleted: [CloudRef]
    public var failedDeletes: [CloudRef: CloudFailure]

    public init(saved: [CloudRecord] = [], failed: [CloudRef: CloudFailure] = [:], deleted: [CloudRef] = [],
                failedDeletes: [CloudRef: CloudFailure] = [:]) {
        self.saved = saved
        self.failed = failed
        self.deleted = deleted
        self.failedDeletes = failedDeletes
    }
}

/// What the transport tells the channel.
public enum CloudEvent: Sendable {
    /// The transport's own state changed; the channel keeps it and hands it back at the next start.
    case state(Data)
    case account(CloudAccountChange)
    case zonesDeleted([ZoneDeletion])
    /// Zones the server holds, new or changed since the last fetch; the first fetch from no state lists them all.
    case zonesSeen([String])
    case fetched(modified: [CloudRecord], deleted: [CloudRef])
    case sent(SentChanges)
    case zonesSent(saved: [String], failed: [String: CloudFailure])
    /// A fetch of every change went through to the end.
    case fetchFinished
}

/// The iCloud account, as the transport finds it.
public enum CloudAccount: Sendable, Hashable {
    case available
    case noAccount
    case restricted
    case temporarilyUnavailable
    case unknown
}

/// What the channel needs from the system's sync engine. The real one is `SystemCloudKitTransport`; tests drive a
/// fake one.
public protocol CloudKitTransport: Sendable {
    /// Starts delivering events to `delegate`, from the state the transport last reported.
    func start(state: Data?, delegate: any CloudKitTransportDelegate) async
    /// Records to save (built by the delegate when they are sent) and to delete.
    func enqueue(saves: [CloudRef], deletes: [CloudRef]) async
    /// Zones to make.
    func enqueue(zones: [String]) async
    /// The zones whose records are kept on the device and fetched; the zones of assets are never among them.
    func keep(zones: Set<String>) async
    /// Fetches every change the server holds of the zones kept on the device.
    func fetch() async throws
    /// Sends what is waiting now.
    func send() async throws
    /// Copies the payload of a record of a zone that is not kept on the device to `url`.
    func download(_ ref: CloudRef, to url: URL) async throws
    func account() async -> CloudAccount
}

/// The side of the channel the transport calls.
public protocol CloudKitTransportDelegate: AnyObject, Sendable {
    func handle(_ event: CloudEvent) async
    /// The record to send for `ref`, built now; nil when there is nothing to send any more.
    func record(for ref: CloudRef) async -> CloudRecord?
}

/// How the CloudKit channel is doing, for the settings to show.
public enum CloudKitStatus: Sendable, Hashable {
    case starting
    case ready
    /// Changes wait for the network or for the service.
    case waiting
    case signedOut
    /// The user's iCloud storage is full; changes wait until there is room.
    case full
    /// A file is over iCloud's size limit for one record.
    case tooLarge
    /// iCloud refused the changes for another reason; the message is CloudKit's own, for diagnostics only.
    case failed(String)

    /// The problem in plain words; nil when there is none.
    public var problem: String? {
        switch self {
        case .starting, .ready: nil
        case .waiting: "Waiting for iCloud. Changes go out when the connection is back."
        case .signedOut: "iCloud isn't signed in. Changes through iCloud wait on this device until you sign in again."
        case .full: "Your iCloud storage is full. Changes wait on this device until there is room."
        case .tooLarge: "A file is too large for iCloud. The rest of the library still syncs."
        case .failed: "iCloud didn't accept the latest changes. They stay on this device and go out with a later sync."
        }
    }
}

/// Where the files of the library go among the zones, and what their records are called.
public enum CloudKitNaming {
    /// The zone of `library.json`, the same for every library.
    public static let pointerZone = "Library"
    /// The record name of `library.json`.
    public static let pointerPath = "library.json"

    /// The zone of the records every device keeps.
    public static func recordZone(_ library: UUID) -> String { "L-" + library.uuidString.lowercased() }
    /// The zone of the covers and book files, fetched only file by file.
    public static func assetZone(_ library: UUID) -> String { "A-" + library.uuidString.lowercased() }
    public static func isAssetZone(_ zone: String) -> Bool { zone.hasPrefix("A-") }

    /// Record names are the paths, with "~" for "/".
    public static func recordName(_ path: String) -> String { path.replacingOccurrences(of: "/", with: "~") }
    public static func path(ofRecord name: String) -> String { name.replacingOccurrences(of: "~", with: "/") }

    /// How a path travels.
    public enum Route: Sendable, Hashable {
        /// Library records: `library.json`, heads, segments, snapshots, presence lists.
        case records
        /// Covers and book files: assets, fetched on demand.
        case assets
        /// Anything else (the data of format 1, staging names): never in CloudKit unless there is no folder.
        case other
    }

    public static func route(_ path: String) -> Route {
        if path == pointerPath { return .records }
        switch path.split(separator: "/", maxSplits: 1).first.map(String.init) ?? "" {
        case "heads", "log", "snap", "pres": return .records
        case "covers", "blobs": return .assets
        default: return .other
        }
    }

    public static func isHead(_ path: String) -> Bool { path.hasPrefix("heads/") && path.hasSuffix(".jrh") }

    public static func recordType(_ path: String) -> String {
        if path == pointerPath { return "LibraryInfo" }
        switch path.split(separator: "/", maxSplits: 1).first.map(String.init) ?? "" {
        case "heads": return "Head"
        case "log": return "Segment"
        case "snap": return "Snapshot"
        case "pres": return "Presence"
        case "covers": return "Cover"
        case "blobs": return "Blob"
        case "tmp": return "Staged"
        default: return "File"
        }
    }

    /// The type of the record that tells an asset is stored.
    public static let stubType = "Stored"

    /// Library records up to this size travel inside the record; larger ones (snapshots) as an asset.
    public static let inlineLimit: Int64 = 200 * 1024
}
