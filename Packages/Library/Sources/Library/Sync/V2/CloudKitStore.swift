import Foundation
import Synchronization

// This device's side of the CloudKit channel: a copy of the library's records on disk and the queue of what is still to be sent.

/// The thrown form of a failure of a whole fetch or send.
public struct CloudTransportError: Error, Sendable, Hashable {
    public var failure: CloudFailure
    public init(_ failure: CloudFailure) { self.failure = failure }
}

public actor CloudKitStore: CloudKitTransportDelegate {
    struct Entry: Codable, Sendable, Hashable {
        enum Pending: String, Codable, Sendable { case save, delete }
        var path: String
        var hash: String
        var size: Int64
        /// The local copy, by name in `data/`; nil when the bytes are only on the server.
        var file: String?
        var system: Data?
        var pending: Pending?
        /// Counts local changes, so a save that went out before the last change does not clear it.
        var rev: UInt64 = 0
        /// Written by this device.
        var mine: Bool

        init(path: String, hash: String, size: Int64, file: String? = nil, system: Data? = nil, pending: Pending? = nil,
             rev: UInt64 = 0, mine: Bool) {
            self.path = path
            self.hash = hash
            self.size = size
            self.file = file
            self.system = system
            self.pending = pending
            self.rev = rev
            self.mine = mine
        }

        // Every field but the path may be missing, so a field added later does not make the index unreadable.
        init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            path = try c.decode(String.self, forKey: .path)
            hash = try c.decodeIfPresent(String.self, forKey: .hash) ?? ""
            size = try c.decodeIfPresent(Int64.self, forKey: .size) ?? 0
            file = try c.decodeIfPresent(String.self, forKey: .file)
            system = try c.decodeIfPresent(Data.self, forKey: .system)
            pending = try c.decodeIfPresent(Pending.self, forKey: .pending)
            rev = try c.decodeIfPresent(UInt64.self, forKey: .rev) ?? 0
            mine = try c.decodeIfPresent(Bool.self, forKey: .mine) ?? false
        }
    }

    private struct Meta: Codable {
        var library: UUID?
        var zones: Set<String> = []
        var user: String?
        var fetched = false
        var stalled: Set<CloudRef> = []
        /// The zones the server holds, as fetches told.
        var serverZones: Set<String> = []
        /// A fetch from no saved state went through: `serverZones` lists every zone of the account.
        var zonesComplete = false
        /// The library a fetch went through for while its records were asked for: until then a record of the bound
        /// library missing here may only not have been fetched yet.
        var libraryFetched: UUID?
        /// The library whose records not here were first taken as on their way, and when (see `libraryFetchWait`):
        /// kept so the wait is bounded across launches too.
        var awaitedLibrary: UUID?
        var awaitedSince: Date?

        init() {}

        init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            library = try c.decodeIfPresent(UUID.self, forKey: .library)
            zones = try c.decodeIfPresent(Set<String>.self, forKey: .zones) ?? []
            user = try c.decodeIfPresent(String.self, forKey: .user)
            fetched = try c.decodeIfPresent(Bool.self, forKey: .fetched) ?? false
            stalled = try c.decodeIfPresent(Set<CloudRef>.self, forKey: .stalled) ?? []
            serverZones = try c.decodeIfPresent(Set<String>.self, forKey: .serverZones) ?? []
            zonesComplete = try c.decodeIfPresent(Bool.self, forKey: .zonesComplete) ?? false
            libraryFetched = try c.decodeIfPresent(UUID.self, forKey: .libraryFetched)
            awaitedLibrary = try c.decodeIfPresent(UUID.self, forKey: .awaitedLibrary)
            awaitedSince = try c.decodeIfPresent(Date.self, forKey: .awaitedSince)
        }
    }

    private struct IndexRow: Codable {
        var ref: CloudRef
        var entry: Entry
    }

    /// Paths of the bound library ("heads/<dev>.jrh", "library.json") whose content changed through the server.
    public nonisolated let changes: AsyncStream<Set<String>>
    private nonisolated let continuation: AsyncStream<Set<String>>.Continuation

    private let transport: any CloudKitTransport
    /// Holds `current/`, this account's copy, and `previous/`, the copy of the account before.
    private let root: URL
    private var entries: [CloudRef: Entry] = [:]
    private var meta = Meta()
    /// The revision of each record sent and not answered yet.
    private var inflight: [CloudRef: UInt64] = [:]
    /// Payload files currently handed to the transport as `CKAsset`s, kept on disk until the send answers.
    private var inflightFiles: [CloudRef: Set<String>] = [:]
    private var zonesAsked: Set<String> = []
    /// Heads held back until the files they name are on the server.
    private var heldHeads: Set<CloudRef> = []
    private var dirty: Set<Bool> = []
    private var started = false
    /// The transport started without a saved state: its first complete fetch lists every zone.
    private var fetchesEverything = false
    public private(set) var status: CloudKitStatus = .starting

    public init(root: URL, transport: any CloudKitTransport, libraryFetchWait: TimeInterval = 10 * 60, libraryFetchRetry: TimeInterval = 30,
                libraryFetchBound: TimeInterval = CloudKitStore.libraryFetchBound) {
        self.root = root
        self.transport = transport
        self.libraryFetchWait = libraryFetchWait
        self.libraryFetchRetry = libraryFetchRetry
        self.readFetchBound = libraryFetchBound
        (changes, continuation) = AsyncStream.makeStream(of: Set<String>.self, bufferingPolicy: .unbounded)
    }

    deinit { continuation.finish() }

    private var current: URL { root.appendingPathComponent("current", isDirectory: true) }
    private var dataFolder: URL { current.appendingPathComponent("data", isDirectory: true) }

    // MARK: Start

    /// Loads the copy and starts the transport with its saved state. Calling it again does nothing.
    public func start() async {
        guard !started else { return }
        started = true
        load()
        let state = try? Data(contentsOf: current.appendingPathComponent("state.bin"))
        fetchesEverything = state == nil
        await transport.keep(zones: keptZones)
        await transport.start(state: state, delegate: self)
        await requeueAll()
    }

    /// The library whose zones this copy reads and writes; nil until `library.json` is known.
    public var library: UUID? { meta.library }
    /// Whether a fetch of every change went through at least once.
    public var hasFetched: Bool { meta.fetched }
    /// Whether a fetch went through since the bound library's records were asked for: a record of that library
    /// that is not here then is not on the server either, as far as that fetch could tell.
    public var hasFetchedLibrary: Bool { meta.library != nil && meta.libraryFetched == meta.library }
    /// How long a record of the bound library that is not here is taken as still on its way while no fetch of the
    /// library's records has gone through: past it, it is taken as missing, so a fetch that never succeeds (a
    /// service that keeps failing) never holds a sync back for good.
    public let libraryFetchWait: TimeInterval
    /// How long after a fetch of the library's records was tried another one is tried for a record not here.
    public let libraryFetchRetry: TimeInterval
    /// How long a read of a record not here waits for the fetch of the library's records by default.
    public static let libraryFetchBound: TimeInterval = 3
    /// How long reads wait, all together, for one fetch of the library's records: a fetch that takes longer (a slow
    /// or stalled service) goes on, and a later read finds what it brought.
    public let readFetchBound: TimeInterval
    private var lastLibraryFetch: Date?
    private var libraryFetchRunning: Task<Void, Never>?
    /// When reads stop waiting for the running fetch of the library's records.
    private var libraryFetchDeadline: Date?

    /// Whether a record of the bound library that is not here may still be on its way: no fetch of the library's
    /// records has gone through yet, the account can still answer one, and `libraryFetchWait` has not passed.
    public func awaitsLibraryFetch() -> Bool {
        guard let library = meta.library, !hasFetchedLibrary else {
            if meta.awaitedSince != nil || meta.awaitedLibrary != nil {
                meta.awaitedLibrary = nil
                meta.awaitedSince = nil
                save(meta: true)
                persist()
            }
            return false
        }
        switch status {
        case .signedOut, .failed: return false
        case .starting, .ready, .waiting, .full, .tooLarge: break
        }
        let now = Date()
        // None yet, another library's, or one ahead of now (the clock was set back): the wait starts now, and the
        // time kept says so.
        if meta.awaitedLibrary != library || (meta.awaitedSince ?? .distantFuture) > now {
            meta.awaitedLibrary = library
            meta.awaitedSince = now
            save(meta: true)
            persist()
        }
        return now.timeIntervalSince(meta.awaitedSince ?? now) < libraryFetchWait
    }

    /// Starts a fetch of the bound library's records, unless a fetch of them went through, runs, or was tried within
    /// `libraryFetchRetry`, and waits for it until it ends, `readFetchBound` after it started, or the caller is
    /// cancelled, whichever comes first. Callers at the same time wait for the same fetch, until the same time; a
    /// fetch that has not ended goes on, and what it brings is there for a later read.
    public func fetchLibrary() async {
        guard meta.library != nil, !hasFetchedLibrary else { return }
        let now = Date()
        let task: Task<Void, Never>
        if let running = libraryFetchRunning {
            task = running
        } else {
            if let last = lastLibraryFetch, now.timeIntervalSince(last) < libraryFetchRetry { return }
            lastLibraryFetch = now
            libraryFetchDeadline = now.addingTimeInterval(readFetchBound)
            task = Task {
                await self.fetch()
                self.libraryFetchRunning = nil
            }
            libraryFetchRunning = task
        }
        let left = (libraryFetchDeadline ?? now).timeIntervalSince(now)
        guard left > 0 else { return }
        await Self.wait(for: task, atMost: left)
    }

    /// Waits for `task` to end, for at most `seconds`, and not past the caller's cancellation. The task itself is
    /// never cancelled here: it goes on.
    nonisolated static func wait(for task: Task<Void, Never>, atMost seconds: TimeInterval) async {
        let gate = Mutex<(done: Bool, continuation: CheckedContinuation<Void, Never>?)>((false, nil))
        let finish: @Sendable () -> Void = {
            let continuation = gate.withLock { state -> CheckedContinuation<Void, Never>? in
                guard !state.done else { return nil }
                state.done = true
                defer { state.continuation = nil }
                return state.continuation
            }
            continuation?.resume()
        }
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                // Cancelled before the wait began: it ends at once.
                let late = gate.withLock { state -> Bool in
                    if state.done { return true }
                    state.continuation = continuation
                    return false
                }
                if late {
                    continuation.resume()
                    return
                }
                let timer = Task.detached {
                    try? await Task.sleep(for: .seconds(seconds))
                    finish()
                }
                Task.detached {
                    await task.value
                    timer.cancel()
                    finish()
                }
            }
        } onCancel: {
            finish()
        }
    }

    /// Whether the account's whole zone list is known (a fetch from no saved state went through).
    public var zoneListComplete: Bool { meta.zonesComplete }
    /// Whether the server holds a zone of a library's records (`L-<id>`), whether or not `library.json` names it.
    public var holdsLibraryZone: Bool { meta.serverZones.contains { $0.hasPrefix("L-") } }

    /// Reads and writes from now on go to the zones of `library`. The copies of other libraries stay. Returns
    /// whether the library changed, when a fetch brings its records.
    @discardableResult
    public func bind(_ library: UUID) async -> Bool {
        guard meta.library != library else { return false }
        meta.library = library
        save(meta: true)
        persist()
        await transport.keep(zones: keptZones)
        await ensureZone(CloudKitNaming.recordZone(library))
        return true
    }

    private var keptZones: Set<String> {
        var zones: Set<String> = [CloudKitNaming.pointerZone]
        if let library = meta.library { zones.insert(CloudKitNaming.recordZone(library)) }
        return zones
    }

    // MARK: Reading

    /// Whether `path` has a place in CloudKit now: `library.json` always, anything else once the library is known.
    public func canHold(_ path: String) -> Bool { path == CloudKitNaming.pointerPath || meta.library != nil }

    /// The entries of a folder ("" for the top), sub-folders included.
    public func items(in folder: String) -> [RemoteItem] {
        let prefix = folder.isEmpty ? "" : folder + "/"
        var files: [String: RemoteItem] = [:]
        var folders: Set<String> = []
        for path in visiblePaths() where path.hasPrefix(prefix) {
            let rest = path.dropFirst(prefix.count)
            if let slash = rest.firstIndex(of: "/") {
                folders.insert(String(rest[..<slash]))
            } else if let item = item(path) {
                files[item.name] = item
            }
        }
        var out = Array(files.values)
        for name in folders.subtracting(files.keys) { out.append(RemoteItem(name: name, size: 0, modified: nil, tag: nil, isFolder: true)) }
        return out.sorted { $0.name < $1.name }
    }

    /// The entry of one file, nil when there is none.
    public func item(_ path: String) -> RemoteItem? {
        guard let entry = visible(path) else { return nil }
        let name = path.split(separator: "/").last.map(String.init) ?? path
        return RemoteItem(name: name, size: Int(entry.size), modified: nil, tag: "c" + entry.hash)
    }

    /// The entry of a file only once it is on the server: a library record as `item` gives it, but a cover or book
    /// file not before its upload went through (or another device's record tells it is stored). A copy that is only
    /// queued here never counts as stored, so no `x` record is made for it and no device evicts on its strength.
    public func storedItem(_ path: String) -> RemoteItem? {
        guard CloudKitNaming.route(path) != .records else { return item(path) }
        let name = path.split(separator: "/").last.map(String.init) ?? path
        if let ref = ownRef(path), let entry = entries[ref], entry.pending == nil, entry.system != nil {
            return RemoteItem(name: name, size: Int(entry.size), modified: nil, tag: "c" + entry.hash)
        }
        // The record that tells it is stored is made only once the asset is on the server.
        if let stub = stubRef(path), let entry = entries[stub], entry.pending != .delete {
            return RemoteItem(name: name, size: Int(entry.size), modified: nil, tag: "c" + entry.hash)
        }
        return nil
    }

    /// The content hash of a file, nil when there is none.
    public func hash(_ path: String) -> String? { visible(path)?.hash }

    /// The bytes of a library record, or of an asset with a copy here; nil otherwise.
    public func data(_ path: String) -> Data? {
        guard let entry = local(path), let file = entry.file else { return nil }
        return try? Data(contentsOf: dataFolder.appendingPathComponent(file))
    }

    /// The local copy of a file, if this device holds one.
    public func localURL(_ path: String) -> URL? {
        guard let entry = local(path), let file = entry.file else { return nil }
        return dataFolder.appendingPathComponent(file)
    }

    /// Copies a file to `url`: from the copy here, or downloaded from the server.
    public func download(_ path: String, to url: URL) async throws {
        let fm = FileManager.default
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        // The copy here, unless the system purged it: then from the server.
        if let source = localURL(path), fm.fileExists(atPath: source.path) {
            try? fm.removeItem(at: url)
            try fm.copyItem(at: source, to: url)
            return
        }
        // An asset from its own zone; a library record (with no copy here) is the record itself.
        guard visible(path) != nil, let ref = assetRef(path) ?? ownRef(path) else { throw SyncError.notFound(path) }
        do {
            try await transport.download(ref, to: url)
        } catch let error as CloudTransportError {
            note(error.failure)
            if error.failure == .unknownItem { throw SyncError.notFound(path) }
            throw SyncError.unreachable
        }
    }

    // MARK: Writing

    /// Puts a file in the copy and queues it. With `.createOnly` an existing file is left as it is and the result
    /// is false.
    @discardableResult
    public func put(_ data: Data, at path: String, mode: WriteMode) async throws -> Bool {
        let hash = Self.contentHash(path, data: data)
        return try await put(path, mode: mode, hash: hash, size: Int64(data.count)) { try data.write(to: $0, options: .atomic) }
    }

    @discardableResult
    public func put(fileAt url: URL, at path: String, mode: WriteMode = .replace) async throws -> Bool {
        let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int64) ?? 0
        let hash = Self.contentHash(path, file: url, size: size)
        return try await put(path, mode: mode, hash: hash, size: size) { target in
            try? FileManager.default.removeItem(at: target)
            try FileManager.default.copyItem(at: url, to: target)
            // A copy keeps the source's date, which may be older than the index on disk; dated now, a start before
            // the next index write does not take it for a leftover and remove it.
            try? FileManager.default.setAttributes([.modificationDate: Date.now], ofItemAtPath: target.path)
        }
    }

    private func put(_ path: String, mode: WriteMode, hash: String, size: Int64, writing: (URL) throws -> Void) async throws -> Bool {
        guard let ref = ownRef(path) else { throw SyncError.other("The iCloud library is not known yet.") }
        if mode == .createOnly, visible(path) != nil { return false }
        if let entry = entries[ref], entry.pending != .delete, entry.hash == hash, visible(path) != nil { return true }
        try FileManager.default.createDirectory(at: dataFolder, withIntermediateDirectories: true)
        var entry = entries[ref] ?? Entry(path: path, hash: hash, size: size, mine: true)
        let oldFile = entry.file
        let nextRev = entry.rev &+ 1
        let file = Self.fileName(ref, rev: nextRev)
        try writing(dataFolder.appendingPathComponent(file))
        if oldFile != file { retireFile(oldFile, for: ref) }
        entry.hash = hash
        entry.size = size
        entry.file = file
        entry.pending = .save
        entry.rev = nextRev
        entry.mine = true
        entries[ref] = entry
        meta.stalled.remove(ref)
        mark(ref)
        persist()
        await ensureZone(ref.zone)
        await transport.enqueue(saves: [ref], deletes: [])
        await requeueStalled()
        return true
    }

    /// Removes a file; one not here is not an error.
    public func remove(_ path: String) async {
        var deletes: [CloudRef] = []
        let stub = stubRef(path)
        let stored = stub.flatMap { entries[$0] } != nil
        for ref in [ownRef(path), stub].compactMap({ $0 }) {
            guard var entry = entries[ref] else {
                // An asset known only from the record that tells it is stored (another device's upload): its
                // record goes as well.
                if CloudKitNaming.isAssetZone(ref.zone), stored {
                    entries[ref] = Entry(path: path, hash: "", size: 0, pending: .delete, mine: true)
                    mark(ref)
                    deletes.append(ref)
                }
                continue
            }
            let oldFile = entry.file
            entry.file = nil
            retireFile(oldFile, for: ref)
            if entry.system == nil && entry.pending == .save && inflight[ref] == nil {
                // Never reached the server and not on its way: nothing to delete there. A save already handed to
                // the transport is followed by its delete.
                entries[ref] = nil
            } else {
                entry.pending = .delete
                entry.rev &+= 1
                entries[ref] = entry
                deletes.append(ref)
            }
            inflight[ref] = nil
            mark(ref)
        }
        persist()
        if !deletes.isEmpty {
            for zone in Set(deletes.map(\.zone)) { await ensureZone(zone) }
            await transport.enqueue(saves: [], deletes: deletes)
        }
        await releaseHeads()
    }

    /// Moves a file within the copy. Returns false when there is nothing at `from`.
    @discardableResult
    public func move(_ from: String, to: String) async throws -> Bool {
        if let source = localURL(from) {
            try await put(fileAt: source, at: to)
        } else if visible(from) != nil {
            let temporary = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: temporary) }
            try await download(from, to: temporary)
            try await put(fileAt: temporary, at: to)
        } else {
            return false
        }
        await remove(from)
        return true
    }

    // MARK: Driving the transport

    /// Fetches what changed on the server. Failures only change the status.
    public func fetch() async {
        await start()
        // The zones a fetch asks for are those kept when it starts: the library's, once it is bound.
        let library = meta.library
        do {
            try await transport.fetch()
            if let library, meta.library == library, meta.libraryFetched != library {
                meta.libraryFetched = library
                save(meta: true)
                persist()
            }
        } catch let error as CloudTransportError {
            note(error.failure)
        } catch {
            status = .waiting
        }
    }

    /// Sends what waits, files held back by a full storage or a signed-out account included.
    public func send() async {
        await start()
        await requeueStalled(force: true)
        do {
            try await transport.send()
        } catch let error as CloudTransportError {
            note(error.failure)
        } catch {
            status = .waiting
        }
    }

    /// The account as the transport finds it now; the status follows it.
    public func checkAccount() async -> CloudAccount {
        let account = await transport.account()
        switch account {
        case .available: if status == .signedOut || status == .starting { status = .ready }
        case .noAccount, .restricted: status = .signedOut
        case .temporarilyUnavailable, .unknown: if status != .signedOut { status = .waiting }
        }
        return account
    }

    /// How many records wait to be sent.
    public var waiting: Int { entries.values.filter { $0.pending != nil }.count }

    // MARK: Transport delegate

    public func handle(_ event: CloudEvent) async {
        var changed: Set<String> = []
        switch event {
        case .state(let data):
            try? FileManager.default.createDirectory(at: current, withIntermediateDirectories: true)
            try? data.write(to: current.appendingPathComponent("state.bin"), options: .atomic)
            return
        case .account(let change):
            await account(change)
            return
        case .zonesDeleted(let deletions):
            for deletion in deletions { await zoneDeleted(deletion, changed: &changed) }
        case .zonesSeen(let zones):
            meta.serverZones.formUnion(zones)
            save(meta: true)
        case .fetched(let modified, let deleted):
            for record in modified { fetched(record, changed: &changed) }
            for ref in deleted { fetchedDeletion(ref, changed: &changed) }
        case .sent(let sent):
            await sentChanges(sent, changed: &changed)
        case .zonesSent(let saved, let failed):
            meta.zones.formUnion(saved)
            zonesAsked.subtract(saved)
            zonesAsked.subtract(failed.keys)
            for failure in failed.values { note(failure) }
            if !saved.isEmpty, failed.isEmpty, status == .starting { status = .ready }
            save(meta: true)
        case .fetchFinished:
            meta.fetched = true
            if fetchesEverything {
                meta.zonesComplete = true
                fetchesEverything = false
            }
            if status == .starting || status == .waiting { status = .ready }
            save(meta: true)
        }
        persist()
        let visible = changed.filter { canHold($0) }
        if !visible.isEmpty { continuation.yield(visible) }
    }

    public func record(for ref: CloudRef) async -> CloudRecord? {
        guard let entry = entries[ref], entry.pending == .save else { return nil }
        // A head is the commit point: it goes only once the segments, snapshots and presence lists this device
        // wrote before it are on the server, so no device reads a head whose files it cannot find.
        if entry.mine, CloudKitNaming.isHead(entry.path), blocksHeads(in: ref.zone) {
            heldHeads.insert(ref)
            return nil
        }
        let type: String
        let payload: CloudRecord.Payload
        if ref.zone.hasPrefix("L-"), CloudKitNaming.route(entry.path) != .records {
            type = CloudKitNaming.stubType
            payload = .none
        } else {
            guard let file = entry.file else { return nil }
            let url = dataFolder.appendingPathComponent(file)
            guard FileManager.default.fileExists(atPath: url.path) else { return nil }
            type = CloudKitNaming.recordType(entry.path)
            if CloudKitNaming.route(entry.path) == .records, entry.size <= CloudKitNaming.inlineLimit, let data = try? Data(contentsOf: url) {
                payload = .inline(data)
            } else {
                payload = .file(url)
                inflightFiles[ref, default: []].insert(file)
            }
        }
        inflight[ref] = entry.rev
        return CloudRecord(ref: ref, type: type, path: entry.path, payload: payload, hash: entry.hash, size: entry.size, system: entry.system)
    }

    private func blocksHeads(in zone: String) -> Bool {
        entries.contains { ref, entry in
            ref.zone == zone && entry.mine && entry.pending == .save && !CloudKitNaming.isHead(entry.path)
                && CloudKitNaming.route(entry.path) == .records
        }
    }

    /// Heads held back go once nothing holds them any more.
    private func releaseHeads() async {
        let free = heldHeads.filter { !blocksHeads(in: $0.zone) }
        guard !free.isEmpty else { return }
        heldHeads.subtract(free)
        await transport.enqueue(saves: free.sorted(), deletes: [])
    }

    // MARK: What the server says

    private func fetched(_ record: CloudRecord, changed: inout Set<String>) {
        // Assets come only on demand; a record of their zone is not kept.
        guard !CloudKitNaming.isAssetZone(record.ref.zone) else { return }
        let ref = record.ref
        let path = record.path.isEmpty ? CloudKitNaming.path(ofRecord: ref.name) : record.path
        if var entry = entries[ref] {
            switch entry.pending {
            case .save?:
                if keepsLocal(entry, against: record) {
                    // This device's newer head stays; the next send builds on the server's version.
                    entry.system = record.system
                    entries[ref] = entry
                    mark(ref)
                    return
                }
            case .delete?:
                entry.system = record.system
                entries[ref] = entry
                mark(ref)
                return
            case nil:
                if entry.hash == record.hash, entry.file != nil || record.type == CloudKitNaming.stubType {
                    entry.system = record.system
                    entries[ref] = entry
                    mark(ref)
                    return
                }
            }
        }
        adopt(record, path: path)
        changed.insert(path)
    }

    private func fetchedDeletion(_ ref: CloudRef, changed: inout Set<String>) {
        guard var entry = entries[ref] else { return }
        if entry.pending == .save, entry.mine {
            // Deleted on the server while a newer version waits here: it is made again.
            entry.system = nil
            entries[ref] = entry
            mark(ref)
            return
        }
        retireFile(entry.file, for: ref)
        entries[ref] = nil
        inflight[ref] = nil
        mark(ref)
        changed.insert(entry.path)
        // A stored file deleted elsewhere: what this device knew of its asset goes too.
        if let asset = assetRef(entry.path), ref.zone.hasPrefix("L-"), let own = entries[asset], own.pending == nil {
            retireFile(own.file, for: asset)
            entries[asset] = nil
            mark(asset)
        }
    }

    private func sentChanges(_ sent: SentChanges, changed: inout Set<String>) async {
        var again: [CloudRef] = []
        var stubs: [(CloudRef, Entry)] = []
        var deletesAgain: [CloudRef] = []
        for record in sent.saved {
            let ref = record.ref
            guard var entry = entries[ref] else {
                inflight[ref] = nil
                releaseInflightFiles(for: ref)
                continue
            }
            var dropped: String?
            entry.system = record.system
            if entry.pending == .save, inflight[ref] == entry.rev {
                entry.pending = nil
                if CloudKitNaming.isAssetZone(ref.zone) {
                    // The asset is on the server: other devices may now be told, and the copy here may go.
                    if let stub = stubRef(entry.path) { stubs.append((stub, entry)) }
                    dropped = entry.file
                    entry.file = nil
                }
            } else if entry.pending == .save {
                again.append(ref)
            }
            inflight[ref] = nil
            entries[ref] = entry
            releaseInflightFiles(for: ref, additionallyDropping: dropped)
            mark(ref)
        }
        for (stub, source) in stubs {
            var entry = entries[stub] ?? Entry(path: source.path, hash: source.hash, size: source.size, mine: true)
            entry.hash = source.hash
            entry.size = source.size
            entry.file = nil
            entry.pending = .save
            entry.rev &+= 1
            entry.mine = true
            entries[stub] = entry
            mark(stub)
            again.append(stub)
        }
        for (ref, failure) in sent.failed {
            inflight[ref] = nil
            guard var entry = entries[ref], entry.pending == .save else {
                releaseInflightFiles(for: ref)
                continue
            }
            var dropped: String?
            switch failure {
            case .serverChanged(let server) where CloudKitNaming.isAssetZone(ref.zone):
                // The same file, by its hash, stored by another device: as good as this upload.
                entry.system = server?.system
                entry.pending = nil
                dropped = entry.file
                entry.file = nil
                entries[ref] = entry
                if let stub = stubRef(entry.path), entries[stub] == nil {
                    entries[stub] = Entry(path: entry.path, hash: entry.hash, size: entry.size, pending: .save, rev: 1, mine: true)
                    mark(stub)
                    again.append(stub)
                }
            case .serverChanged(let server):
                if let server, !keepsLocal(entry, against: server) {
                    adopt(server, path: entry.path)
                    changed.insert(entry.path)
                } else if let server {
                    entry.system = server.system
                    entries[ref] = entry
                    again.append(ref)
                } else {
                    meta.stalled.insert(ref)
                }
            case .unknownItem:
                entry.system = nil
                entries[ref] = entry
                again.append(ref)
            case .zoneMissing:
                meta.zones.remove(ref.zone)
                zonesAsked.remove(ref.zone)
                await ensureZone(ref.zone)
                again.append(ref)
            case .transient:
                status = .waiting
                again.append(ref)
            case .quota, .notSignedIn, .tooLarge, .permanent:
                note(failure)
                meta.stalled.insert(ref)
            }
            releaseInflightFiles(for: ref, additionallyDropping: dropped)
            mark(ref)
        }
        for ref in sent.deleted {
            inflight[ref] = nil
            if entries[ref]?.pending == .delete {
                entries[ref] = nil
                mark(ref)
            }
            releaseInflightFiles(for: ref)
        }
        for (ref, failure) in sent.failedDeletes {
            releaseInflightFiles(for: ref)
            guard entries[ref]?.pending == .delete else { continue }
            switch failure {
            case .unknownItem, .zoneMissing:
                entries[ref] = nil
            case .transient, .serverChanged:
                deletesAgain.append(ref)
            default:
                note(failure)
                meta.stalled.insert(ref)
            }
            mark(ref)
        }
        if !sent.failed.isEmpty || !sent.failedDeletes.isEmpty { save(meta: true) }
        if sent.failed.isEmpty, sent.failedDeletes.isEmpty, status == .waiting || status == .full || status == .starting { status = .ready }
        persist()
        if !again.isEmpty || !deletesAgain.isEmpty { await transport.enqueue(saves: again, deletes: deletesAgain) }
        await releaseHeads()
    }

    private func zoneDeleted(_ deletion: ZoneDeletion, changed: inout Set<String>) async {
        let zone = deletion.zone
        meta.zones.remove(zone)
        meta.serverZones.remove(zone)
        zonesAsked.remove(zone)
        var again: [CloudRef] = []
        for (ref, entry) in entries where ref.zone == zone {
            if deletion.reason == .reset, entry.mine, entry.pending != .delete, entry.file != nil || ref.zone.hasPrefix("L-") {
                // The server lost what it held through no wish of the user: what this device wrote goes again.
                var kept = entry
                kept.system = nil
                kept.pending = .save
                kept.rev &+= 1
                entries[ref] = kept
                again.append(ref)
            } else {
                retireFile(entry.file, for: ref)
                entries[ref] = nil
                changed.insert(entry.path)
            }
            mark(ref)
        }
        save(meta: true)
        if !again.isEmpty {
            await ensureZone(zone)
            await transport.enqueue(saves: again, deletes: [])
        }
    }

    private func account(_ change: CloudAccountChange) async {
        switch change {
        case .signIn(let user):
            if let known = meta.user, known != user { switchAccount(to: user) } else { meta.user = user }
            status = .ready
        case .signOut:
            // Nothing goes; it all waits here for this account to come back.
            status = .signedOut
            inflight = [:]
            releaseAllInflightFiles()
            heldHeads = []
        case .switched(_, let user):
            if meta.user != user { switchAccount(to: user) }
            status = .ready
        }
        // The transport forgot what it was asked: the zones are made again (harmless where they exist) and
        // everything waiting is queued again.
        zonesAsked = []
        meta.zones = []
        save(meta: true)
        persist()
        await transport.keep(zones: keptZones)
        if let library = meta.library { await ensureZone(CloudKitNaming.recordZone(library)) }
        await requeueAll()
        continuation.yield([CloudKitNaming.pointerPath])
    }

    /// Sets this account's copy aside and takes up `user`'s, if it is the one set aside before.
    private func switchAccount(to user: String) {
        releaseAllInflightFiles()
        flush()
        let fm = FileManager.default
        let previous = root.appendingPathComponent("previous", isDirectory: true)
        let stash = root.appendingPathComponent("stash", isDirectory: true)
        try? fm.removeItem(at: stash)
        try? fm.moveItem(at: current, to: stash)
        let theirs = (try? Data(contentsOf: previous.appendingPathComponent("meta.json"))).flatMap { try? JSONDecoder().decode(Meta.self, from: $0) }
        if theirs?.user == user { try? fm.moveItem(at: previous, to: current) }
        try? fm.removeItem(at: previous)
        try? fm.moveItem(at: stash, to: previous)
        entries = [:]
        inflight = [:]
        inflightFiles = [:]
        zonesAsked = []
        heldHeads = []
        meta = Meta()
        load()
        // The transport starts afresh with the new account; its old state is not handed over.
        try? fm.removeItem(at: current.appendingPathComponent("state.bin"))
        meta.user = user
        meta.zones = []
        meta.fetched = false
        meta.libraryFetched = nil
        meta.awaitedLibrary = nil
        meta.awaitedSince = nil
        meta.serverZones = []
        meta.zonesComplete = false
        fetchesEverything = true
        for (ref, entry) in entries where entry.pending == nil && !entry.mine {
            // Another device's record, as the account had it then: fetched again.
            retireFile(entry.file, for: ref)
            entries[ref] = nil
        }
        dirty = [true, false]
    }

    // MARK: Rules

    /// Whether a local version waiting to be sent stays over the server's: only a head of this device that is
    /// at least as new, of the same installation.
    private func keepsLocal(_ entry: Entry, against server: CloudRecord) -> Bool {
        guard entry.mine, CloudKitNaming.isHead(entry.path), let file = entry.file,
              let local = try? Data(contentsOf: dataFolder.appendingPathComponent(file)), let mine = try? Head(file: local) else { return false }
        guard let data = server.bytes(), let theirs = try? Head(file: data) else { return true }
        return theirs.dev == mine.dev && theirs.inst == mine.inst && theirs.seq <= mine.seq
    }

    private func adopt(_ record: CloudRecord, path: String) {
        let ref = record.ref
        var entry = entries[ref] ?? Entry(path: path, hash: record.hash, size: record.size, mine: false)
        let oldFile = entry.file
        entry.path = path
        entry.hash = record.hash
        entry.size = record.size
        entry.system = record.system
        entry.pending = nil
        entry.mine = false
        entry.rev &+= 1
        if let data = record.bytes() {
            try? FileManager.default.createDirectory(at: dataFolder, withIntermediateDirectories: true)
            let file = Self.fileName(ref, rev: entry.rev)
            if (try? data.write(to: dataFolder.appendingPathComponent(file), options: .atomic)) != nil {
                if oldFile != file { retireFile(oldFile, for: ref) }
                entry.file = file
                entry.size = Int64(data.count)
                if entry.hash.isEmpty { entry.hash = Self.contentHash(path, data: data) }
            } else {
                // Not kept here: the old copy would be read under the new hash. Read from the server instead.
                retireFile(oldFile, for: ref)
                entry.file = nil
            }
        } else {
            retireFile(oldFile, for: ref)
            entry.file = nil
        }
        entries[ref] = entry
        inflight[ref] = nil
        meta.stalled.remove(ref)
        mark(ref)
    }

    private func note(_ failure: CloudFailure) {
        switch failure {
        case .quota: status = .full
        case .notSignedIn: status = .signedOut
        case .transient: if status != .signedOut, status != .full { status = .waiting }
        case .tooLarge: status = .tooLarge
        case .permanent(let message): status = .failed(message)
        case .serverChanged, .unknownItem, .zoneMissing: break
        }
    }

    private func ensureZone(_ zone: String) async {
        guard !meta.zones.contains(zone), zonesAsked.insert(zone).inserted else { return }
        await transport.enqueue(zones: [zone])
    }

    private func requeueAll() async {
        var saves: [CloudRef] = []
        var deletes: [CloudRef] = []
        for (ref, entry) in entries {
            switch entry.pending {
            case .save?: saves.append(ref)
            case .delete?: deletes.append(ref)
            case nil: break
            }
        }
        meta.stalled = []
        for zone in Set((saves + deletes).map(\.zone)) { await ensureZone(zone) }
        if !saves.isEmpty || !deletes.isEmpty { await transport.enqueue(saves: saves.sorted(), deletes: deletes.sorted()) }
    }

    /// Records held back by a full storage or an account problem are tried again with the next write, or always
    /// with `force`.
    private func requeueStalled(force: Bool = false) async {
        guard !meta.stalled.isEmpty, force || status != .full else { return }
        let stalled = meta.stalled
        meta.stalled = []
        save(meta: true)
        let saves = stalled.filter { entries[$0]?.pending == .save }.sorted()
        let deletes = stalled.filter { entries[$0]?.pending == .delete }.sorted()
        await transport.enqueue(saves: saves, deletes: deletes)
    }

    // MARK: Paths and records

    /// The record a write of this device makes for `path`: the record itself, or the asset of a file.
    private func ownRef(_ path: String) -> CloudRef? {
        if path == CloudKitNaming.pointerPath { return CloudRef(zone: CloudKitNaming.pointerZone, name: path) }
        guard let library = meta.library else { return nil }
        if CloudKitNaming.route(path) == .records { return CloudRef(zone: CloudKitNaming.recordZone(library), name: CloudKitNaming.recordName(path)) }
        return CloudRef(zone: CloudKitNaming.assetZone(library), name: CloudKitNaming.recordName(path))
    }

    private func assetRef(_ path: String) -> CloudRef? {
        guard CloudKitNaming.route(path) != .records, let library = meta.library else { return nil }
        return CloudRef(zone: CloudKitNaming.assetZone(library), name: CloudKitNaming.recordName(path))
    }

    /// The small record that tells an asset is stored.
    private func stubRef(_ path: String) -> CloudRef? {
        guard CloudKitNaming.route(path) != .records, let library = meta.library else { return nil }
        return CloudRef(zone: CloudKitNaming.recordZone(library), name: CloudKitNaming.recordName(path))
    }

    /// The entry with the bytes of `path` on this device, if any.
    private func local(_ path: String) -> Entry? {
        guard let ref = ownRef(path), let entry = entries[ref], entry.pending != .delete else { return nil }
        return entry
    }

    /// What is known of `path`: the record, or for an asset the record that tells it is stored, or this device's
    /// own upload still under way.
    private func visible(_ path: String) -> Entry? {
        if let entry = local(path) { return entry }
        if let stub = stubRef(path), let entry = entries[stub], entry.pending != .delete { return entry }
        return nil
    }

    private func visiblePaths() -> Set<String> {
        guard let library = meta.library else {
            return entries[CloudRef(zone: CloudKitNaming.pointerZone, name: CloudKitNaming.pointerPath)].map { _ in [CloudKitNaming.pointerPath] } ?? []
        }
        let zones: Set<String> = [CloudKitNaming.pointerZone, CloudKitNaming.recordZone(library), CloudKitNaming.assetZone(library)]
        var out: Set<String> = []
        for (ref, entry) in entries where zones.contains(ref.zone) && entry.pending != .delete { out.insert(entry.path) }
        return out
    }

    static func fileName(_ ref: CloudRef, rev: UInt64 = 0) -> String {
        let base = SHA256Hex.of(ref.description, prefixBytes: 16)
        return rev == 0 ? base : "\(base)-\(rev)"
    }

    /// The hash of a file named by its SHA-256 is in its name; anything else is hashed.
    static func contentHash(_ path: String, data: Data) -> String {
        if let named = namedHash(path) { return named }
        return String(BlobHash.of(data).prefix(16))
    }

    static func contentHash(_ path: String, file: URL, size: Int64) -> String {
        if let named = namedHash(path) { return named }
        if size <= 64 << 20, let (sha, _) = try? BlobHash.of(fileAt: file) { return String(sha.prefix(16)) }
        return "r" + String(UInt64.random(in: 1...UInt64.max), radix: 16)
    }

    private static func namedHash(_ path: String) -> String? {
        guard CloudKitNaming.route(path) == .assets, let name = path.split(separator: "/").last,
              let parsed = BlobName.parse(String(name)) else { return nil }
        return String(parsed.sha.prefix(16))
    }

    /// Removes a superseded payload file unless an in-flight `CKAsset` upload still references it.
    private func retireFile(_ file: String?, for ref: CloudRef) {
        guard let file, inflightFiles[ref]?.contains(file) != true else { return }
        try? FileManager.default.removeItem(at: dataFolder.appendingPathComponent(file))
    }

    /// Cleans up payload files held for an in-flight send once that send answers.
    private func releaseInflightFiles(for ref: CloudRef, additionallyDropping extra: String? = nil) {
        let active = entries[ref]?.file
        var released = inflightFiles.removeValue(forKey: ref) ?? []
        if let extra { released.insert(extra) }
        for file in released where file != active {
            try? FileManager.default.removeItem(at: dataFolder.appendingPathComponent(file))
        }
    }

    private func releaseAllInflightFiles() {
        for ref in Array(inflightFiles.keys) { releaseInflightFiles(for: ref) }
    }

    // MARK: Disk

    /// Records and assets are kept in two indexes, so writing a head does not rewrite the list of every cover.
    private func mark(_ ref: CloudRef) {
        if let entry = entries[ref] {
            dirty.insert(CloudKitNaming.route(entry.path) == .records)
        } else {
            dirty = [true, false]
        }
    }

    private var metaDirty = false
    /// The index of assets waits a moment before it is written, so a run of uploads rewrites it once.
    private var assetsDirty = false
    private var assetsFlush: Task<Void, Never>?
    static let assetsFlushDelay: Duration = .seconds(2)

    private func save(meta: Bool) { if meta { metaDirty = true } }

    /// Writes the index of library records at once (it holds the queued heads, the commit points) and the index of
    /// assets a moment later.
    private func persist() {
        let fm = FileManager.default
        try? fm.createDirectory(at: current, withIntermediateDirectories: true)
        if dirty.contains(true), let data = try? Self.encoder.encode(rows(records: true)) {
            Self.writeDurably(data, to: current.appendingPathComponent("records.json"))
        }
        if dirty.contains(false) {
            assetsDirty = true
            if assetsFlush == nil {
                assetsFlush = Task { [weak self] in
                    try? await Task.sleep(for: Self.assetsFlushDelay)
                    await self?.flush()
                }
            }
        }
        dirty = []
        if metaDirty, let data = try? Self.encoder.encode(meta) {
            try? data.write(to: current.appendingPathComponent("meta.json"), options: .atomic)
            metaDirty = false
        }
    }

    /// Writes what waits to be written. The app calls it when it leaves the front.
    public func flush() {
        assetsFlush?.cancel()
        assetsFlush = nil
        guard assetsDirty else { return }
        assetsDirty = false
        try? FileManager.default.createDirectory(at: current, withIntermediateDirectories: true)
        if let data = try? Self.encoder.encode(rows(records: false)) {
            try? data.write(to: current.appendingPathComponent("assets.json"), options: .atomic)
        }
    }

    private func rows(records: Bool) -> [IndexRow] {
        entries.filter { (CloudKitNaming.route($0.value.path) == .records) == records }
            .map { IndexRow(ref: $0.key, entry: $0.value) }.sorted { $0.ref < $1.ref }
    }

    private static var encoder: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }

    /// Written to a temporary file that reaches the disk before it takes the name, so a loss of power leaves the
    /// old index or the new one, never a torn one.
    static func writeDurably(_ data: Data, to url: URL) {
        try? DurableFile.write(data, to: url)
    }

    /// Loads the copy. An index that is there but cannot be read means the copy is lost: the transport's saved
    /// state is dropped and every record is fetched again, or this device would resume after changes it never took.
    private func load() {
        let decoder = JSONDecoder()
        let fm = FileManager.default
        var lost = false
        let metaURL = current.appendingPathComponent("meta.json")
        if let data = try? Data(contentsOf: metaURL) {
            if let kept = try? decoder.decode(Meta.self, from: data) { meta = kept } else { lost = true }
        }
        entries = [:]
        for name in ["records.json", "assets.json"] {
            guard let data = try? Data(contentsOf: current.appendingPathComponent(name)) else { continue }
            guard let rows = try? decoder.decode([IndexRow].self, from: data) else {
                lost = true
                continue
            }
            for row in rows { entries[row.ref] = row.entry }
        }
        if lost {
            meta.fetched = false
            meta.libraryFetched = nil
            meta.awaitedLibrary = nil
            meta.awaitedSince = nil
            meta.zones = []
            meta.serverZones = []
            meta.zonesComplete = false
            try? fm.removeItem(at: current.appendingPathComponent("state.bin"))
            metaDirty = true
            dirty = [true, false]
        }
        // A payload written after the last index write may belong to an entry not yet indexed (the asset index
        // is written a moment after a put, or another store on this folder has not flushed): it is kept, and a
        // later start, once an index newer than it is on disk, lets it go. Without both indexes read, nothing tells
        // which payloads are referenced, so none is removed.
        let referenced = Set(entries.values.compactMap(\.file))
        var indexed: Date?
        for name in ["records.json", "assets.json"] where !lost {
            guard let date = (try? fm.attributesOfItem(atPath: current.appendingPathComponent(name).path))?[.modificationDate] as? Date
            else {
                indexed = nil
                break
            }
            indexed = min(indexed ?? date, date)
        }
        if let indexed, let files = try? fm.contentsOfDirectory(atPath: dataFolder.path) {
            for name in files where !referenced.contains(name) {
                let url = dataFolder.appendingPathComponent(name)
                let written = (try? fm.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
                guard let written, written < indexed else { continue }
                try? fm.removeItem(at: url)
            }
        }
    }
}
