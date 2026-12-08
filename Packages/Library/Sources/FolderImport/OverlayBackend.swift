import Foundation
import Library
import Synchronization

/// A sync folder seen through a scratch folder: reads come from the scratch folder when it has the file and from
/// the folder otherwise; writes and removals go to the scratch folder only. The sync engine can treat a folder the
/// user picked as one more device's library this way, with all its rules, and the folder is never changed.
final class OverlayBackend: SyncBackend {
    let base: FolderBackend
    let scratch: FolderBackend
    private let removed = Mutex<Set<String>>([])

    init(base: URL, scratch: URL) {
        self.base = FolderBackend(root: base)
        try? FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        self.scratch = FolderBackend(root: scratch)
    }

    private func isRemoved(_ path: String) -> Bool { removed.withLock { $0.contains(path) } }
    private func keep(_ path: String) { _ = removed.withLock { $0.remove(path) } }
    private func inScratch(_ path: String) -> Bool { FileManager.default.fileExists(atPath: scratch.root.appendingPathComponent(path).path) }

    var address: String? { "overlay:" + (base.address ?? base.root.path) }
    var summary: String { base.summary }

    func list(_ folder: String) async throws -> [RemoteItem] {
        var items: [String: RemoteItem] = [:]
        for item in try await base.list(folder) { items[item.name] = item }
        for item in try await scratch.list(folder) { items[item.name] = item }
        let prefix = folder.isEmpty ? "" : folder + "/"
        return items.values.filter { !isRemoved(prefix + $0.name) }.sorted { $0.name < $1.name }
    }

    func read(_ path: String) async throws -> Data {
        guard !isRemoved(path) else { throw SyncError.notFound(path) }
        return inScratch(path) ? try await scratch.read(path) : try await base.read(path)
    }

    func stat(_ path: String) async throws -> RemoteItem? {
        guard !isRemoved(path) else { return nil }
        return inScratch(path) ? try await scratch.stat(path) : try await base.stat(path)
    }

    func read(_ path: String, ifNot tag: String?) async throws -> ReadResult {
        guard !isRemoved(path) else { return .missing }
        return inScratch(path) ? try await scratch.read(path, ifNot: tag) : try await base.read(path, ifNot: tag)
    }

    func read(_ path: String, offset: Int64, length: Int) async throws -> Data {
        guard !isRemoved(path) else { throw SyncError.notFound(path) }
        return inScratch(path) ? try await scratch.read(path, offset: offset, length: length)
                               : try await base.read(path, offset: offset, length: length)
    }

    func write(_ data: Data, to path: String) async throws {
        keep(path)
        try await scratch.write(data, to: path)
    }

    @discardableResult
    func write(_ data: Data, to path: String, mode: WriteMode) async throws -> Bool {
        if mode == .createOnly, try await stat(path) != nil { return false }
        keep(path)
        return try await scratch.write(data, to: path, mode: mode)
    }

    func download(_ path: String, to local: URL, progress: (@Sendable (Double) -> Void)?) async throws {
        guard !isRemoved(path) else { throw SyncError.notFound(path) }
        if inScratch(path) { try await scratch.download(path, to: local, progress: progress) } else {
            try await base.download(path, to: local, progress: progress)
        }
    }

    func download(_ path: String, to local: URL, from offset: Int64, progress: (@Sendable (Double) -> Void)?) async throws {
        try await download(path, to: local, progress: progress)
    }

    func upload(_ local: URL, to path: String) async throws {
        keep(path)
        try await scratch.upload(local, to: path)
    }

    func remove(_ path: String) async throws {
        removed.withLock { _ = $0.insert(path) }
        try await scratch.remove(path)
    }

    func move(_ from: String, to: String) async throws {
        let data = try await read(from)
        try await write(data, to: to)
        try await remove(from)
    }

    func ensureFolder(_ path: String) async throws { try await scratch.ensureFolder(path) }
}
