import Foundation

// The library backend over CloudKit, with or without the iCloud Drive folder next to it.

public struct CloudKitLibraryBackend: SyncBackend {
    public let cloud: CloudKitStore
    public let folder: (any SyncBackend)?
    /// Covers are kept in CloudKit as well as in the folder.
    public let coverAssets: Bool
    /// Book files are kept in CloudKit as well as in the folder.
    public let fileAssets: Bool

    public init(cloud: CloudKitStore, folder: (any SyncBackend)?, coverAssets: Bool, fileAssets: Bool) {
        self.cloud = cloud
        self.folder = folder
        self.coverAssets = coverAssets
        self.fileAssets = fileAssets
    }

    /// Covers and book files alike kept in CloudKit as well, or neither.
    public init(cloud: CloudKitStore, folder: (any SyncBackend)?, assets: Bool) {
        self.init(cloud: cloud, folder: folder, coverAssets: assets, fileAssets: assets)
    }

    static func isCover(_ path: String) -> Bool { path.hasPrefix("covers/") }

    /// Whether an asset at this path is written to CloudKit beside the folder.
    private func assets(_ path: String) -> Bool { Self.isCover(path) ? coverAssets : fileAssets }

    // MARK: Where a path goes

    private struct Targets {
        var folder: Bool
        var cloud: Bool
    }

    private func targets(_ path: String) -> Targets {
        guard folder != nil else { return Targets(folder: false, cloud: true) }
        switch CloudKitNaming.route(path) {
        case .records: return Targets(folder: true, cloud: true)
        case .assets: return Targets(folder: true, cloud: assets(path))
        case .other: return Targets(folder: true, cloud: false)
        }
    }

    /// Whether reads look in CloudKit for a path. Covers and book files are written to the folder alone where there is
    /// one, but a device without the folder (iCloud Drive off, or not allowed on a managed Mac) writes them to CloudKit,
    /// so reads look there too, after the folder.
    private func readsCloud(_ path: String) -> Bool {
        targets(path).cloud || CloudKitNaming.route(path) == .assets
    }

    /// The tag of a file seen through both channels: the CloudKit content hash and the folder's own tag.
    struct DualTag: Hashable {
        var cloud: String?
        var folder: String?

        static let separator: Character = "\u{1F}"

        var text: String { "c=" + (cloud ?? "-") + String(Self.separator) + "f=" + (folder ?? "-") }

        init(cloud: String?, folder: String?) {
            self.cloud = cloud
            self.folder = folder
        }

        init?(_ text: String?) {
            guard let text, let cut = text.firstIndex(of: Self.separator) else { return nil }
            let left = text[..<cut], right = text[text.index(after: cut)...]
            guard left.hasPrefix("c="), right.hasPrefix("f=") else { return nil }
            let c = String(left.dropFirst(2)), f = String(right.dropFirst(2))
            cloud = c == "-" ? nil : c
            folder = f == "-" ? nil : f
        }
    }

    static func merged(_ f: RemoteItem?, _ c: RemoteItem?) -> RemoteItem? {
        guard let any = f ?? c else { return nil }
        var out = any
        if let f, f.isFolder { return f }
        out.size = f.map { $0.downloaded || c == nil ? $0.size : c!.size } ?? c!.size
        out.modified = f?.modified
        out.downloaded = (f?.downloaded ?? false) || c != nil
        // Stored on the server, or by the provider of the folder.
        out.uploaded = c != nil || (f?.uploaded ?? false)
        out.uploadError = out.uploaded ? nil : f?.uploadError
        out.tag = DualTag(cloud: c?.tag.map { String($0.dropFirst()) }, folder: f?.signature).text
        return out
    }

    // MARK: SyncBackend

    public var caps: BackendCaps {
        // Without a folder nothing is staged: a CloudKit upload is whole or not there, and staging would send the
        // whole file twice.
        var caps: BackendCaps = [.createOnly, .push]
        if let folder {
            caps.insert(.move)
            caps.formUnion(folder.caps.intersection([.atomicReplace, .range, .etags]))
            caps.insert(.versions)
        } else {
            caps.formUnion([.atomicReplace, .range])
        }
        return caps
    }

    public var changes: AsyncStream<Set<String>>? { cloud.changes }

    /// Book files kept as CloudKit assets cannot be deleted by browsing; those in the iCloud Drive folder can.
    public var browseSafe: Bool { folder == nil || fileAssets }

    public var reachesOnlyCloud: Bool { folder == nil }

    public func withFileAssets() -> (any SyncBackend)? {
        guard folder != nil, !fileAssets else { return nil }
        return CloudKitLibraryBackend(cloud: cloud, folder: folder, coverAssets: coverAssets, fileAssets: true)
    }

    /// CloudKit answered with the account's whole zone list and no library zone in it, and
    /// the folder, if there is one, has nothing on its way either. A zone list learnt only from changes (a device
    /// whose CloudKit state is from before this build) is taken as it was: the fetch went through.
    public func libraryAbsenceIsDefinite() async -> Bool {
        guard await cloud.hasFetched else { return false }
        if await cloud.zoneListComplete, await cloud.holdsLibraryZone { return false }
        return await folder?.libraryAbsenceIsDefinite() ?? true
    }

    /// Not the folder's own address: what a session cached from the folder alone (before CloudKit was there) is
    /// not taken for what this backend read, so `library.json` is read through it again and CloudKit is bound.
    public var address: String? { folder?.address.map { "cloudkit+" + $0 } ?? "cloudkit" }
    public var summary: String { folder.map { $0.summary.isEmpty ? "iCloud" : $0.summary } ?? "iCloud" }

    public func list(_ path: String) async throws -> [RemoteItem] {
        let fromFolder = try await folder?.list(path)
        if !path.isEmpty, !readsCloud(path + "/x") { return fromFolder ?? [] }
        let fromCloud = await cloud.canHold(path + "/x") ? await cloud.items(in: path) : []
        guard let fromFolder else { return fromCloud }
        var byName = Dictionary(fromFolder.map { ($0.name, $0) }, uniquingKeysWith: { a, _ in a })
        let cloudByName = Dictionary(fromCloud.map { ($0.name, $0) }, uniquingKeysWith: { a, _ in a })
        if path.isEmpty {
            // The top: the folder's entries, and those only CloudKit has.
            for (name, item) in cloudByName where byName[name] == nil { byName[name] = item }
            return byName.values.sorted { $0.name < $1.name }
        }
        for name in Set(byName.keys).union(cloudByName.keys) {
            byName[name] = Self.merged(byName[name], cloudByName[name])
        }
        return byName.values.sorted { $0.name < $1.name }
    }

    public func stat(_ path: String) async throws -> RemoteItem? {
        let f = try await folder?.stat(path)
        guard readsCloud(path) else { return f }
        // A cover or book file counts as there only once its upload went through.
        let c = await cloud.storedItem(path)
        if folder == nil { return c }
        return Self.merged(f, c)
    }

    public func read(_ path: String) async throws -> Data {
        if path == CloudKitNaming.pointerPath {
            switch try await readLibrary(ifNot: nil) {
            case .data(let data, _): return data
            case .missing: throw SyncError.notFound(path)
            case .pending, .unchanged:
                guard let folder else { throw SyncError.notFound(path) }
                return try await folder.read(path)
            }
        }
        if let folder, !readsCloud(path) { return try await folder.read(path) }
        // Written to the folder alone here: the folder first, which iCloud Drive keeps on this device.
        if let folder, !targets(path).cloud, let data = try? await folder.read(path) { return data }
        if let folder, CloudKitNaming.isHead(path), let data = try? await folder.read(path) { return data }
        if let data = await cloud.data(path) { return data }
        if await cloud.item(path) != nil {
            let temporary = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: temporary) }
            try await cloud.download(path, to: temporary)
            return try Data(contentsOf: temporary)
        }
        if let folder { return try await folder.read(path) }
        throw SyncError.notFound(path)
    }

    public func read(_ path: String, ifNot tag: String?) async throws -> ReadResult {
        if path == CloudKitNaming.pointerPath { return try await readLibrary(ifNot: tag) }
        guard let folder else { return try await readCloud(path, ifNot: tag) }
        switch CloudKitNaming.route(path) {
        case .other:
            return try await folder.read(path, ifNot: tag)
        case .assets where !assets(path):
            // Written to the folder alone here, yet a device without the folder puts them in CloudKit.
            let given = DualTag(tag)
            let result = try await folder.read(path, ifNot: given == nil ? tag : given?.folder)
            guard case .missing = result, await cloud.item(path) != nil else { return result }
            let hash = await cloud.hash(path)
            if let hash, given?.cloud == hash { return .unchanged }
            return .data(try await self.read(path), tag: DualTag(cloud: hash, folder: nil).text)
        case .records where CloudKitNaming.isHead(path):
            return try await readHead(path, ifNot: tag, folder: folder)
        case .records, .assets:
            // Immutable: whichever channel has it.
            let given = DualTag(tag)
            if let hash = await cloud.hash(path), let data = await cloud.data(path) {
                if given?.cloud == hash { return .unchanged }
                return .data(data, tag: DualTag(cloud: hash, folder: nil).text)
            }
            let result = try await folder.read(path, ifNot: given?.folder ?? (given == nil ? tag : nil))
            if case .data(let data, let t) = result { return .data(data, tag: DualTag(cloud: nil, folder: t).text) }
            guard case .missing = result else { return result }
            if let found = try await fromCloud(path, given) { return found }
            // A library record in neither channel before CloudKit has fetched the library's records: on its way, not
            // missing (a new device's first sync can run while the first fetch still brings them). It is fetched now.
            guard CloudKitNaming.route(path) == .records, await cloud.awaitsLibraryFetch() else { return result }
            await cloud.fetchLibrary()
            if let found = try await fromCloud(path, given) { return found }
            return await cloud.awaitsLibraryFetch() ? .pending : .missing
        }
    }

    /// An immutable file as CloudKit holds it, its copy here or fetched from the server; nil when CloudKit does not
    /// know it.
    private func fromCloud(_ path: String, _ given: DualTag?) async throws -> ReadResult? {
        if let hash = await cloud.hash(path), let data = await cloud.data(path) {
            if given?.cloud == hash { return .unchanged }
            return .data(data, tag: DualTag(cloud: hash, folder: nil).text)
        }
        guard await cloud.item(path) != nil else { return nil }
        return .data(try await self.read(path), tag: DualTag(cloud: await cloud.hash(path), folder: nil).text)
    }

    /// A head through both channels. The folder's version is the one returned when it has one; CloudKit's is
    /// handed over as a conflict version, and the puller keeps the newer.
    private func readHead(_ path: String, ifNot tag: String?, folder: any SyncBackend) async throws -> ReadResult {
        let given = DualTag(tag)
        let hash = await cloud.hash(path)
        let fromFolder = try await folder.read(path, ifNot: given?.folder)
        switch fromFolder {
        case .unchanged:
            if hash == given?.cloud { return .unchanged }
            if let data = await cloud.data(path) { return .data(data, tag: DualTag(cloud: hash, folder: given?.folder).text) }
            return .unchanged
        case .data(let data, let t):
            return .data(data, tag: DualTag(cloud: hash, folder: t).text)
        case .missing, .pending:
            guard let data = await cloud.data(path) else { return fromFolder }
            // A folder tag no read returns, so the folder is read again next time.
            let folderTag = fromFolder == .pending ? "pending" : nil
            if given?.cloud == hash, given?.folder == folderTag { return .unchanged }
            return .data(data, tag: DualTag(cloud: hash, folder: folderTag).text)
        }
    }

    private func readCloud(_ path: String, ifNot tag: String?) async throws -> ReadResult {
        guard let hash = await cloud.hash(path) else {
            // As beside a folder: a library record not here before the library's records were fetched is on its way.
            guard path != CloudKitNaming.pointerPath, CloudKitNaming.route(path) == .records, await cloud.awaitsLibraryFetch() else {
                return .missing
            }
            await cloud.fetchLibrary()
            if await cloud.hash(path) != nil { return try await readCloud(path, ifNot: tag) }
            return await cloud.awaitsLibraryFetch() ? .pending : .missing
        }
        if let tag, tag == "c" + hash { return .unchanged }
        if let data = await cloud.data(path) { return .data(data, tag: "c" + hash) }
        // The record is known but has no copy here (a write that failed, a file the system purged): fetched from the
        // server. Never through `read(_:)`, which for library.json comes back here and would never end.
        let temporary = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: temporary) }
        do {
            try await cloud.download(path, to: temporary)
        } catch SyncError.notFound {
            // A library that exists never reads as missing, or a new one would be started beside it.
            if path == CloudKitNaming.pointerPath { throw SyncEngine.libraryNotHereYet }
            return .missing
        }
        return .data(try Data(contentsOf: temporary), tag: "c" + hash)
    }

    /// `library.json`: the folder's when there is a folder, else CloudKit's. Reading it tells CloudKit which
    /// library's zones to use, and CloudKit gets a copy of the folder's library of format 2.
    private func readLibrary(ifNot tag: String?) async throws -> ReadResult {
        let path = CloudKitNaming.pointerPath
        if let folder {
            let result = try await folder.read(path, ifNot: tag)
            switch result {
            case .data(let data, _):
                await take(library: data, mirror: true)
                return result
            case .missing:
                // The folder may be empty only because iCloud Drive has not brought it yet: CloudKit is asked first,
                // and while it cannot be, nothing tells that no library exists.
                if await !cloud.hasFetched { await cloud.fetch() }
                guard let data = await cloud.data(path), Self.libraryID(data)?.format ?? 0 >= 2 else {
                    if await !cloud.hasFetched { throw SyncEngine.libraryNotHereYet }
                    return .missing
                }
                _ = try await folder.write(data, to: path, mode: .createOnly)
                await take(library: data, mirror: false)
                return .data(data, tag: nil)
            case .unchanged:
                // The library is known, but CloudKit may not be bound to it yet (a new account's copy, or CloudKit
                // came up after the folder was read): it is bound from the folder's copy.
                if await cloud.library == nil, let data = try? await folder.read(path) { await take(library: data, mirror: true) }
                return result
            case .pending:
                return result
            }
        }
        if await !cloud.hasFetched { await cloud.fetch() }
        let result = try await readCloud(path, ifNot: tag)
        // Never fetched: a library on the server would not be known yet.
        if case .missing = result, await !cloud.hasFetched { throw SyncEngine.libraryNotHereYet }
        if case .data(let data, _) = result { await take(library: data, mirror: false) }
        return result
    }

    /// Binds the CloudKit store to the library `data` names, and gives CloudKit a copy of a library of format 2
    /// that it does not have.
    private func take(library data: Data, mirror: Bool) async {
        guard let (library, format) = Self.libraryID(data) else { return }
        // Newly known without a folder: its records are fetched before anything is read.
        if await cloud.bind(library), folder == nil { await cloud.fetch() }
        guard mirror, format >= 2, await cloud.data(CloudKitNaming.pointerPath) != data else { return }
        _ = try? await cloud.put(data, at: CloudKitNaming.pointerPath, mode: .replace)
    }

    /// The library a `library.json` names, of either format, and its format.
    static func libraryID(_ data: Data) -> (library: UUID, format: Int)? {
        guard let json = try? JSONValue(parsing: data), let value = json["format"]?.int else { return nil }
        let format = Int(value)
        if format >= 2 { return (try? LibraryInfo(json: json)).map { ($0.library, format) } }
        guard let header = try? SyncCoding.decode(LibraryHeader.self, from: data) else { return nil }
        return (MigrationV1.libraryID(created: header.created), format)
    }

    public func write(_ data: Data, to path: String) async throws {
        try await write(data, to: path, mode: .replace)
    }

    @discardableResult
    public func write(_ data: Data, to path: String, mode: WriteMode) async throws -> Bool {
        let t = targets(path)
        var created = true
        if t.folder, let folder {
            created = try await folder.write(data, to: path, mode: mode)
            // Another device's library, or an immutable file already there: CloudKit gets nothing of this write.
            if !created { return false }
        } else if path == CloudKitNaming.pointerPath, await !cloud.hasFetched {
            // Two devices making a library at once: the server's, if there is one, is seen first.
            await cloud.fetch()
        }
        if path == CloudKitNaming.pointerPath {
            if let (library, format) = Self.libraryID(data) {
                if folder != nil, format < 2 {
                    await cloud.bind(library)
                    return created
                }
                if folder == nil, mode == .createOnly, await cloud.data(path) != nil { return false }
                await cloud.bind(library)
            }
        }
        guard t.cloud else { return created }
        // Before the library is known only the folder can take a file; without a folder, the store refuses it.
        if folder != nil, await !cloud.canHold(path) { return created }
        let put = try await cloud.put(data, at: path, mode: folder == nil ? mode : .replace)
        return folder == nil ? put : created
    }

    public func upload(_ local: URL, to path: String) async throws {
        let t = targets(path)
        if t.folder, let folder { try await folder.upload(local, to: path) }
        guard t.cloud else { return }
        if folder != nil, await !cloud.canHold(path) { return }
        try await cloud.put(fileAt: local, at: path)
    }

    public func download(_ path: String, to local: URL, progress: (@Sendable (Double) -> Void)?) async throws {
        try await download(path, to: local, from: 0, progress: progress)
    }

    public func download(_ path: String, to local: URL, from offset: Int64, progress: (@Sendable (Double) -> Void)?) async throws {
        if let folder, !readsCloud(path) {
            try await folder.download(path, to: local, from: offset, progress: progress)
            return
        }
        // A copy here first; then the folder, which iCloud Drive keeps on this device anyway; then the server.
        if await cloud.localURL(path) != nil {
            try await cloud.download(path, to: local)
            progress?(1)
            return
        }
        if let folder, let item = try await folder.stat(path) {
            // A cover iCloud Drive has not brought here yet comes from CloudKit when CloudKit holds it: a changed
            // cover shows on every device without waiting for the folder.
            let fromCloud = Self.isCover(path) && !item.downloaded ? await cloud.item(path) != nil : false
            if !fromCloud {
                try await folder.download(path, to: local, from: offset, progress: progress)
                return
            }
        }
        guard await cloud.item(path) != nil else { throw SyncError.notFound(path) }
        try await cloud.download(path, to: local)
        progress?(1)
    }

    public func remove(_ path: String) async throws {
        try await folder?.remove(path)
        if await cloud.canHold(path) { await cloud.remove(path) }
    }

    public func ensureFolder(_ path: String) async throws {
        try await folder?.ensureFolder(path)
    }

    public func move(_ from: String, to: String) async throws {
        var moved = false
        if let folder, targets(from).folder, try await folder.stat(from) != nil {
            try await folder.move(from, to: to)
            moved = true
        }
        var cloudMoved = false
        if await cloud.canHold(to) { cloudMoved = try await cloud.move(from, to: to) }
        if moved, !cloudMoved, targets(to).cloud, await cloud.canHold(to), let folder {
            // Only the folder had it: CloudKit gets its copy from there.
            let temporary = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: temporary) }
            try await folder.download(to, to: temporary, progress: nil)
            try await cloud.put(fileAt: temporary, at: to)
        }
        if !moved, !cloudMoved { throw SyncError.notFound(from) }
    }

    public func conflictVersions(_ path: String) async throws -> [Data] {
        var out = try await folder?.conflictVersions(path) ?? []
        if folder != nil, CloudKitNaming.isHead(path), let data = await cloud.data(path) { out.append(data) }
        return out
    }

    public func resolveConflicts(_ path: String) async throws {
        try await folder?.resolveConflicts(path)
    }

    public func read(_ path: String, offset: Int64, length: Int) async throws -> Data {
        if let url = await cloud.localURL(path) {
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            try handle.seek(toOffset: UInt64(max(0, offset)))
            return try handle.read(upToCount: max(0, length)) ?? Data()
        }
        if let folder, try await folder.stat(path) != nil { return try await folder.read(path, offset: offset, length: length) }
        let data = try await read(path)
        let start = Int(min(max(0, offset), Int64(data.count)))
        return data.subdata(in: start..<min(data.count, start + max(0, length)))
    }

    public func evictCachedCopy(_ path: String) async {
        await folder?.evictCachedCopy(path)
    }
}
