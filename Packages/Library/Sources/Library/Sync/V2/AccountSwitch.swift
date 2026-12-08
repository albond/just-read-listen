import CryptoKit
import Foundation

// The iCloud account changed. Two people's libraries are never merged silently: sync pauses,
// this device's sync state of the account before is kept aside under that account (its unsent edits with it),
// and the reader chooses. Coming back to an account kept aside takes its state back, and this device's own edits go
// into that account's library again as a new publication.

/// What the reader chose when the iCloud account changed.
public enum AccountChoice: String, Sendable, CaseIterable, Identifiable {
    /// Join this account's library. Every book here stays; books the library does not have stay on this device only
    /// and are never uploaded unasked.
    case join
    /// Keep my books on this device only: the library stops syncing.
    case thisDeviceOnly
    /// Keep separate: nothing is joined; sync stays paused for this account, and the library goes on where it was
    /// when the account before comes back.
    case separate

    public var id: String { rawValue }
}

extension SyncEngine {
    /// A short stable key for an account, from its identity (never the identity itself, which names the person).
    public nonisolated static func accountKey(_ identity: Data) -> String {
        SHA256.hash(data: identity).prefix(12).map { String(format: "%02x", $0) }.joined()
    }

    /// Where this device's sync state of `account` is kept while another account is signed in.
    func accountArchive(_ account: String) -> URL {
        v2Folder.deletingLastPathComponent().appendingPathComponent("\(v2Folder.lastPathComponent)-account-\(account)")
    }

    /// Where the devices that cannot acknowledge copies any more are listed: this device under an account it left.
    var unableToAckURL: URL { stateURL.deletingPathExtension().appendingPathExtension("unable-to-ack.json") }

    /// The device ids this device used under accounts it left: none of them may count as holding a copy.
    public var unableToAck: Set<String> {
        guard let data = try? Data(contentsOf: unableToAckURL), let json = try? JSONValue(parsing: data) else { return [] }
        return Set((json.array ?? []).compactMap(\.string))
    }

    /// Keeps this device's sync state of the account that was signed in (`account`) aside, with every edit not sent
    /// yet: sync starts afresh for the next account, and the state comes back with `restoreAccount` when this one
    /// does. An archive of that account kept before is kept too, under the time it was set aside again.
    @discardableResult
    public func archiveAccount(_ account: String) async throws -> URL? {
        let me = await v2?.replica.me
        v2 = nil
        forgetSyncState()
        let fm = FileManager.default
        let folder = v2Folder
        guard let items = try? fm.contentsOfDirectory(atPath: folder.path), !items.isEmpty else { return nil }
        let target = accountArchive(account)
        if fm.fileExists(atPath: target.path) {
            let stamp = Date.ISO8601FormatStyle(dateSeparator: .omitted, timeSeparator: .omitted, timeZone: .gmt)
            try fm.moveItem(at: target, to: target.deletingLastPathComponent()
                .appendingPathComponent("\(target.lastPathComponent)-\(clock().formatted(stamp))"))
        }
        let dev = me ?? (try? Data(contentsOf: folder.appendingPathComponent("replica.jrr"))).flatMap { try? SyncReplica.Record(data: $0) }?.replica.me
        try fm.moveItem(at: folder, to: target)
        let manifest = JSONValue.object(["account": .string(account), "archived": .date(clock()),
                                         "device": dev.map { .string($0.text) } ?? .null])
        try manifest.canonicalData.write(to: target.appendingPathComponent("account.json"), options: .atomic)
        if let dev {
            let listed = unableToAck.union([dev.text])
            try JSONValue.array(listed.sorted().map(JSONValue.string)).canonicalData.write(to: unableToAckURL, options: .atomic)
        }
        return target
    }

    /// The account `account` signed in again, whose state this device kept aside: it comes back, and this device's
    /// own edits are sealed into that account's library again before any head of its own there is trusted. Returns
    /// whether there was one. Nothing is done while this device has a state of another account in place.
    @discardableResult
    public func restoreAccount(_ account: String) throws -> Bool {
        let fm = FileManager.default
        let archive = accountArchive(account)
        guard fm.fileExists(atPath: archive.path) else { return false }
        if let items = try? fm.contentsOfDirectory(atPath: v2Folder.path),
           items.contains(where: { $0 != PendingReadingStops.fileName }) { return false }
        try? fm.removeItem(at: v2Folder)
        v2 = nil
        try fm.moveItem(at: archive, to: v2Folder)
        try Data().write(to: v2Folder.appendingPathComponent(Self.resealFlag))
        // Books that came here meanwhile (from the other account's library, or added since) are not this library's:
        // they stay on this device only, never uploaded into it unasked.
        let known = (try? Data(contentsOf: v2Folder.appendingPathComponent("engine.jrm"))).flatMap { try? EngineMemory(data: $0) }?.books.keys
        localOnlyBooks = localOnlyBooks.union(store.books.map(\.id).filter { !(known?.contains($0) ?? false) })
        return true
    }

    /// Whether this device keeps a state of `account` aside.
    public func hasAccountArchive(_ account: String) -> Bool {
        FileManager.default.fileExists(atPath: accountArchive(account).path)
    }

    /// A flag in the state folder: the next sync starts this device's publication over (`SyncReplica.reseal`).
    nonisolated static let resealFlag = "reseal"

    /// Starts this device's publication over when its state came back from an account kept aside.
    func resealIfRestored(_ session: EngineSession) async throws {
        let flag = session.folder.appendingPathComponent(Self.resealFlag)
        guard FileManager.default.fileExists(atPath: flag.path) else { return }
        try await session.replica.reseal()
        try FileManager.default.removeItem(at: flag)
    }

    // MARK: Books kept on this device only

    var localOnlyURL: URL { stateURL.deletingPathExtension().appendingPathExtension("local-only.json") }

    /// Books kept on this device only: the books that were here when the reader joined another account's library.
    /// None of them is uploaded unasked; a book that library has itself syncs as usual.
    public var localOnlyBooks: Set<UUID> {
        get { localOnlyKept }
        set {
            guard newValue != localOnlyKept else { return }
            localOnlyKept = newValue
            if newValue.isEmpty {
                try? FileManager.default.removeItem(at: localOnlyURL)
            } else {
                let value = JSONValue.array(newValue.sorted { $0.uuidString < $1.uuidString }.map { .string($0.uuidString) })
                try? value.canonicalData.write(to: localOnlyURL, options: .atomic)
            }
        }
    }

    /// The books kept on this device only, as their file lists them.
    func readLocalOnlyBooks() -> Set<UUID> {
        guard let data = try? Data(contentsOf: localOnlyURL), let json = try? JSONValue(parsing: data) else { return [] }
        return Set((json.array ?? []).compactMap(\.uuid))
    }

    /// The reader joined the library of the account signed in now: every book on the shelf stays, on this device
    /// only, until the reader adds it to that library.
    public func joinAccountLibrary() {
        localOnlyBooks = localOnlyBooks.union(store.books.map(\.id))
    }

    /// Adds books kept on this device only to the library: they go up with the next sync.
    public func shareLocalOnly(_ ids: Set<UUID>) {
        localOnlyBooks = localOnlyBooks.subtracting(ids)
        // Looked at by the next sync as books new to the library, though they did not change.
        for id in ids { v2?.lastShelf?[id] = nil }
    }
}
