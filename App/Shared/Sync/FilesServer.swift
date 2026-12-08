import Foundation
import Library
import Synchronization

/// The server that keeps the book files apart from the library (an SMB share or a WebDAV server), as one sync
/// sees it. While the server isn't connected or can't be reached, it lists no files and takes none, so the
/// library itself still syncs and the files go up at the first sync that reaches it. Fetching a book's files from
/// it fails as usual, with the problem in plain words.
nonisolated final class FilesServer: SyncBackend {
    private let base: (any SyncBackend)?
    let address: String?
    let summary: String
    private let unreachable: String
    private let trouble: Mutex<String?>

    /// `problem` says why `base` is missing; `unreachable` is what to say when the server stops answering.
    init(_ base: (any SyncBackend)?, summary: String, problem: String?, unreachable: String) {
        self.base = base
        address = base?.address
        self.summary = summary
        self.unreachable = unreachable
        trouble = Mutex(base == nil ? problem ?? unreachable : nil)
    }

    /// Why the server couldn't be used during this sync; nil while it worked.
    var problem: String? { trouble.withLock { $0 } }

    /// A server, whose files the user does not browse as their own, as its connection says.
    var browseSafe: Bool { base?.browseSafe ?? false }

    private func note(_ error: Error) throws {
        guard let sync = error as? SyncError, sync == .unreachable else { throw error }
        trouble.withLock { $0 = unreachable }
    }

    private var usable: (any SyncBackend)? { problem == nil ? base : nil }

    func list(_ folder: String) async throws -> [RemoteItem] {
        guard let base = usable else { return [] }
        do { return try await base.list(folder) } catch {
            try note(error)
            return []
        }
    }

    func read(_ path: String) async throws -> Data {
        guard let base else { throw SyncError.other(problem ?? unreachable) }
        return try await base.read(path)
    }

    func download(_ path: String, to local: URL, progress: (@Sendable (Double) -> Void)?) async throws {
        guard let base else { throw SyncError.other(problem ?? unreachable) }
        do { try await base.download(path, to: local, progress: progress) } catch let error as SyncError where error == .unreachable {
            throw SyncError.other(unreachable)
        }
    }

    func write(_ data: Data, to path: String) async throws {
        guard let base = usable else { return }
        do { try await base.write(data, to: path) } catch { try note(error) }
    }

    func upload(_ local: URL, to path: String) async throws {
        guard let base = usable else { return }
        do { try await base.upload(local, to: path) } catch { try note(error) }
    }

    func remove(_ path: String) async throws {
        guard let base = usable else { return }
        do { try await base.remove(path) } catch { try note(error) }
    }

    func ensureFolder(_ path: String) async throws {
        guard let base = usable else { return }
        do { try await base.ensureFolder(path) } catch { try note(error) }
    }
}
