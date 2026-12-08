#if canImport(CloudKit)
import CloudKit
import Foundation
import Synchronization
#if os(macOS)
import Security
#endif

// The transport of the CloudKit channel over the system's `CKSyncEngine`: it keeps the zones of library records
// on the device, sends what the store queues, and wakes on the silent pushes the private database sends when
// another device saves. The zones of assets are left out of every fetch; their files are downloaded one by one.

public final class SystemCloudKitTransport: CloudKitTransport, CKSyncEngineDelegate, @unchecked Sendable {
    private struct Running {
        var engine: CKSyncEngine?
        weak var delegate: (any CloudKitTransportDelegate)?
        /// The zones of records, the only ones fetched.
        var kept: Set<CKRecordZone.ID> = []
    }

    private let container: CKContainer
    private let running = Mutex(Running())

    /// The container of the app's entitlements. Only made when `isEntitled` is true: CloudKit stops an app that
    /// asks for a container it is not entitled to.
    public init(container: CKContainer = .default()) {
        self.container = container
    }

    /// Whether this copy of the app may use CloudKit. A Mac build signed without the iCloud entitlements may not,
    /// nor a simulator build made without signing (it has no entitlements); "-noCloudKit" turns it off for a run.
    public static var isEntitled: Bool {
        if ProcessInfo.processInfo.arguments.contains("-noCloudKit") { return false }
        #if os(macOS)
        guard let task = SecTaskCreateFromSelf(nil),
              let value = SecTaskCopyValueForEntitlement(task, "com.apple.developer.icloud-services" as CFString, nil) else { return false }
        return (value as? [String])?.contains("CloudKit") ?? false
        #elseif targetEnvironment(simulator)
        return AppEntitlements.linked?.allowsCloudKit ?? false
        #else
        // A device build is always signed with the app's profile.
        return true
        #endif
    }

    private var engine: CKSyncEngine? { running.withLock { $0.engine } }
    private var database: CKDatabase { container.privateCloudDatabase }

    // MARK: CloudKitTransport

    public func start(state: Data?, delegate: any CloudKitTransportDelegate) async {
        let serialization = state.flatMap { try? JSONDecoder().decode(CKSyncEngine.State.Serialization.self, from: $0) }
        var configuration = CKSyncEngine.Configuration(database: database, stateSerialization: serialization, delegate: self)
        configuration.automaticallySync = true
        running.withLock { $0.delegate = delegate }
        let engine = CKSyncEngine(configuration)
        running.withLock { $0.engine = engine }
    }

    public func enqueue(saves: [CloudRef], deletes: [CloudRef]) async {
        guard let engine else { return }
        let changes = saves.map { CKSyncEngine.PendingRecordZoneChange.saveRecord(Self.id($0)) }
            + deletes.map { CKSyncEngine.PendingRecordZoneChange.deleteRecord(Self.id($0)) }
        engine.state.add(pendingRecordZoneChanges: changes)
    }

    public func enqueue(zones: [String]) async {
        guard let engine else { return }
        engine.state.add(pendingDatabaseChanges: zones.map { .saveZone(CKRecordZone(zoneName: $0)) })
    }

    public func keep(zones: Set<String>) async {
        running.withLock { $0.kept = Set(zones.map { CKRecordZone.ID(zoneName: $0) }) }
    }

    public func fetch() async throws {
        guard let engine else { return }
        do { try await engine.fetchChanges() } catch let error as CKError { throw CloudTransportError(Self.failure(error)) }
    }

    public func send() async throws {
        guard let engine else { return }
        do { try await engine.sendChanges() } catch let error as CKError { throw CloudTransportError(Self.failure(error)) }
    }

    public func download(_ ref: CloudRef, to url: URL) async throws {
        let id = Self.id(ref)
        do {
            let results = try await database.records(for: [id], desiredKeys: ["file", "data"])
            guard let result = results[id] else { throw CloudTransportError(.unknownItem) }
            let record = try result.get()
            let fm = FileManager.default
            try? fm.removeItem(at: url)
            if let asset = record["file"] as? CKAsset, let source = asset.fileURL {
                try fm.copyItem(at: source, to: url)
            } else if let data = record["data"] as? Data {
                try data.write(to: url, options: .atomic)
            } else {
                throw CloudTransportError(.unknownItem)
            }
        } catch let error as CKError {
            throw CloudTransportError(Self.failure(error))
        }
    }

    public func account() async -> CloudAccount {
        do {
            switch try await container.accountStatus() {
            case .available: return .available
            case .noAccount: return .noAccount
            case .restricted: return .restricted
            case .temporarilyUnavailable: return .temporarilyUnavailable
            case .couldNotDetermine: return .unknown
            @unknown default: return .unknown
            }
        } catch {
            return .unknown
        }
    }

    // MARK: CKSyncEngineDelegate

    public func handleEvent(_ event: CKSyncEngine.Event, syncEngine: CKSyncEngine) async {
        guard let delegate = running.withLock({ $0.delegate }) else { return }
        for mapped in Self.events(event) { await delegate.handle(mapped) }
    }

    public func nextRecordZoneChangeBatch(_ context: CKSyncEngine.SendChangesContext, syncEngine: CKSyncEngine) async -> CKSyncEngine.RecordZoneChangeBatch? {
        let scope = context.options.scope
        let pending = syncEngine.state.pendingRecordZoneChanges.filter { scope.contains($0) }
        guard !pending.isEmpty, let delegate = running.withLock({ $0.delegate }) else { return nil }
        return await CKSyncEngine.RecordZoneChangeBatch(pendingChanges: pending) { id in
            guard let record = await delegate.record(for: Self.ref(id)) else { return nil }
            return Self.ckRecord(record)
        }
    }

    public func nextFetchChangesOptions(_ context: CKSyncEngine.FetchChangesContext, syncEngine: CKSyncEngine) async -> CKSyncEngine.FetchChangesOptions {
        // Only the zones of records: a fetch of a zone of assets would bring every book file to every device.
        var options = context.options
        let kept = running.withLock { $0.kept }
        guard !kept.isEmpty else { return options }
        switch options.scope {
        case .all:
            options.scope = .zoneIDs(Array(kept))
        case .allExcluding(let zones):
            options.scope = .zoneIDs(Array(kept.subtracting(zones)))
        case .zoneIDs(let zones):
            options.scope = .zoneIDs(zones.filter { kept.contains($0) })
        @unknown default:
            break
        }
        return options
    }

    // MARK: Mapping

    static func id(_ ref: CloudRef) -> CKRecord.ID {
        CKRecord.ID(recordName: ref.name, zoneID: CKRecordZone.ID(zoneName: ref.zone))
    }

    static func ref(_ id: CKRecord.ID) -> CloudRef { CloudRef(zone: id.zoneID.zoneName, name: id.recordName) }

    /// The record to save: built on the server's fields as last seen, so the server can tell an outdated save.
    static func ckRecord(_ record: CloudRecord) -> CKRecord {
        var made: CKRecord?
        if let system = record.system, let coder = try? NSKeyedUnarchiver(forReadingFrom: system) {
            coder.requiresSecureCoding = true
            made = CKRecord(coder: coder)
            coder.finishDecoding()
        }
        let out = made.flatMap { $0.recordID == id(record.ref) ? $0 : nil } ?? CKRecord(recordType: record.type, recordID: id(record.ref))
        out["path"] = record.path
        out["hash"] = record.hash
        out["size"] = record.size
        switch record.payload {
        case .inline(let data):
            out["data"] = data
            out["file"] = nil
        case .file(let url):
            out["file"] = CKAsset(fileURL: url)
            out["data"] = nil
        case .none:
            out["data"] = nil
            out["file"] = nil
        }
        return out
    }

    /// The record as the channel keeps it. An asset's file is valid only while the event is handled.
    static func cloudRecord(_ record: CKRecord) -> CloudRecord {
        let coder = NSKeyedArchiver(requiringSecureCoding: true)
        record.encodeSystemFields(with: coder)
        coder.finishEncoding()
        let payload: CloudRecord.Payload
        if let data = record["data"] as? Data {
            payload = .inline(data)
        } else if let asset = record["file"] as? CKAsset, let url = asset.fileURL {
            payload = .file(url)
        } else {
            payload = .none
        }
        let ref = ref(record.recordID)
        return CloudRecord(ref: ref, type: record.recordType, path: record["path"] as? String ?? CloudKitNaming.path(ofRecord: ref.name),
                           payload: payload, hash: record["hash"] as? String ?? "", size: (record["size"] as? Int64) ?? 0,
                           system: coder.encodedData)
    }

    static func failure(_ error: CKError) -> CloudFailure {
        switch error.code {
        case .serverRecordChanged: .serverChanged(error.serverRecord.map(cloudRecord))
        case .unknownItem: .unknownItem
        case .zoneNotFound, .userDeletedZone: .zoneMissing
        case .quotaExceeded: .quota
        case .notAuthenticated, .accountTemporarilyUnavailable: .notSignedIn
        case .networkFailure, .networkUnavailable, .serviceUnavailable, .requestRateLimited, .zoneBusy, .serverResponseLost,
             .operationCancelled, .batchRequestFailed, .assetFileNotFound, .assetFileModified: .transient
        case .limitExceeded: .tooLarge
        default: .permanent(error.localizedDescription)
        }
    }

    static func events(_ event: CKSyncEngine.Event) -> [CloudEvent] {
        guard case .fetchedDatabaseChanges(let changes) = event else { return Self.event(event).map { [$0] } ?? [] }
        var out: [CloudEvent] = []
        let seen = changes.modifications.map(\.zoneID.zoneName)
        if !seen.isEmpty { out.append(.zonesSeen(seen)) }
        if let deleted = Self.event(event) { out.append(deleted) }
        return out
    }

    static func event(_ event: CKSyncEngine.Event) -> CloudEvent? {
        switch event {
        case .stateUpdate(let update):
            return (try? JSONEncoder().encode(update.stateSerialization)).map(CloudEvent.state)
        case .accountChange(let change):
            switch change.changeType {
            case .signIn(let user): return .account(.signIn(user: user.recordName))
            case .signOut(let previous): return .account(.signOut(previous: previous.recordName))
            case .switchAccounts(let previous, let user): return .account(.switched(previous: previous.recordName, current: user.recordName))
            @unknown default: return nil
            }
        case .fetchedDatabaseChanges(let changes):
            let deletions = changes.deletions.map { deletion -> ZoneDeletion in
                let reason: CloudZoneDeletion = switch deletion.reason {
                case .deleted: .deleted
                case .purged: .purged
                case .encryptedDataReset: .reset
                @unknown default: .deleted
                }
                return ZoneDeletion(zone: deletion.zoneID.zoneName, reason: reason)
            }
            return deletions.isEmpty ? nil : .zonesDeleted(deletions)
        case .fetchedRecordZoneChanges(let changes):
            return .fetched(modified: changes.modifications.map { cloudRecord($0.record) },
                            deleted: changes.deletions.map { ref($0.recordID) })
        case .sentRecordZoneChanges(let sent):
            var out = SentChanges()
            out.saved = sent.savedRecords.map(cloudRecord)
            for failed in sent.failedRecordSaves { out.failed[ref(failed.record.recordID)] = failure(failed.error) }
            out.deleted = sent.deletedRecordIDs.map(ref)
            for (id, error) in sent.failedRecordDeletes { out.failedDeletes[ref(id)] = failure(error) }
            return .sent(out)
        case .sentDatabaseChanges(let sent):
            var failed: [String: CloudFailure] = [:]
            for save in sent.failedZoneSaves { failed[save.zone.zoneID.zoneName] = failure(save.error) }
            return .zonesSent(saved: sent.savedZones.map(\.zoneID.zoneName), failed: failed)
        case .didFetchChanges:
            return .fetchFinished
        case .willFetchChanges, .willFetchRecordZoneChanges, .didFetchRecordZoneChanges, .willSendChanges, .didSendChanges:
            return nil
        @unknown default:
            return nil
        }
    }
}
#endif
