import Foundation
import Synchronization

/// Reports which files of some iCloud folders changed, using the metadata iCloud keeps on this device.
/// Files not yet on the device have their download started and are reported again once they arrive.
public final class UbiquitousChangeWatch: Sendable {
    public let root: URL
    /// The first of `folders`.
    public var folder: String { folders.first ?? "" }
    /// The folders watched, inside `root`.
    public let folders: [String]
    /// Paths relative to the library's folder ("heads/<dev>.jrh", "covers/ab/<sha>.jpg"), one set per update.
    public let changes: AsyncStream<Set<String>>
    private let continuation: AsyncStream<Set<String>>.Continuation
    private let known = Mutex<[String: String]>([:])
    /// Single files at the root watched too ("library.json").
    public let files: [String]
    private let gathered = Mutex(false)

    /// Whether the first full look since `start()` has finished: from then on, a file it does not list is not in
    /// iCloud as this device knows it.
    public var gatherFinished: Bool { gathered.withLock { $0 } }

    /// Whether the last look listed `path` (relative to `root`), downloaded or not.
    public func lists(_ path: String) -> Bool { known.withLock { $0[path] != nil } }

    #if os(iOS) || os(macOS) || os(visionOS)
    private struct Running: @unchecked Sendable {
        var query: NSMetadataQuery
        var queue: OperationQueue
        var observers: [any NSObjectProtocol]
    }
    private let running = Mutex<Running?>(nil)
    #endif

    public convenience init(root: URL, folder: String = "heads") {
        self.init(root: root, folders: [folder])
    }

    public init(root: URL, folders: [String], files: [String] = []) {
        self.root = root
        self.folders = folders
        self.files = files
        (changes, continuation) = AsyncStream.makeStream(of: Set<String>.self, bufferingPolicy: .unbounded)
    }

    deinit { continuation.finish() }

    /// The paths whose signature differs between two looks at the folder, removed ones included.
    public static func changed(from old: [String: String], to new: [String: String]) -> Set<String> {
        var out = Set(new.filter { old[$0.key] != $0.value }.keys)
        out.formUnion(old.keys.filter { new[$0] == nil })
        return out
    }

    /// The path of a file relative to `root`, with every folder on the way ("covers/ab/<sha>.jpg"); nil for a file
    /// outside it.
    public static func relativePath(_ path: String, root: String) -> String? {
        let base = root.hasSuffix("/") ? root : root + "/"
        guard path.hasPrefix(base), path.count > base.count else { return nil }
        return String(path.dropFirst(base.count))
    }

    /// Takes in one look at the folder (path to signature) and reports what changed since the last one. `finished`
    /// marks the end of the first full look; that end is reported even with nothing changed, as a sync waiting for a
    /// definite answer about `library.json` can go on now.
    func note(_ current: [String: String], finished: Bool) {
        let changed = note(current)
        guard finished else { return }
        let first = !gathered.withLock { was in
            defer { was = true }
            return was
        }
        if first, !changed { continuation.yield([]) }
    }

    /// Takes in one look at the folder (path to signature) and reports what changed since the last one. Returns
    /// whether something did.
    @discardableResult
    func note(_ current: [String: String]) -> Bool {
        let changed = known.withLock { known in
            defer { known = current }
            return Self.changed(from: known, to: current)
        }
        if !changed.isEmpty { continuation.yield(changed) }
        return !changed.isEmpty
    }

    #if os(iOS) || os(macOS) || os(visionOS)
    /// Starts watching; the first report lists every file.
    public func start() {
        running.withLock { running in
            guard running == nil else { return }
            let query = NSMetadataQuery()
            query.searchScopes = [NSMetadataQueryUbiquitousDataScope, NSMetadataQueryUbiquitousDocumentsScope]
            query.predicate = NSCompoundPredicate(orPredicateWithSubpredicates: folders.map { folder in
                let prefix = root.appendingPathComponent(folder, isDirectory: true).standardizedFileURL.path
                return NSPredicate(format: "%K BEGINSWITH %@", NSMetadataItemPathKey, prefix.hasSuffix("/") ? prefix : prefix + "/")
            } + files.map { file in
                NSPredicate(format: "%K == %@", NSMetadataItemPathKey, root.appendingPathComponent(file).standardizedFileURL.path)
            })
            let queue = OperationQueue()
            queue.maxConcurrentOperationCount = 1
            query.operationQueue = queue
            let center = NotificationCenter.default
            let handler: @Sendable (Notification) -> Void = { [weak self] note in self?.handle(note) }
            let observers = [
                center.addObserver(forName: .NSMetadataQueryDidFinishGathering, object: query, queue: queue, using: handler),
                center.addObserver(forName: .NSMetadataQueryDidUpdate, object: query, queue: queue, using: handler),
            ]
            nonisolated(unsafe) let started = query
            queue.addOperation { started.start() }
            running = Running(query: query, queue: queue, observers: observers)
        }
    }

    public func stop() {
        running.withLock { running in
            guard let current = running else { return }
            for observer in current.observers { NotificationCenter.default.removeObserver(observer) }
            nonisolated(unsafe) let query = current.query
            current.queue.addOperation { query.stop() }
            running = nil
        }
        known.withLock { $0 = [:] }
        gathered.withLock { $0 = false }
    }

    private func handle(_ notification: Notification) {
        guard let query = notification.object as? NSMetadataQuery else { return }
        query.disableUpdates()
        defer { query.enableUpdates() }
        var current: [String: String] = [:]
        let base = root.standardizedFileURL.path
        for case let item as NSMetadataItem in query.results {
            guard let path = item.value(forAttribute: NSMetadataItemPathKey) as? String else { continue }
            let url = URL(fileURLWithPath: path)
            let size = (item.value(forAttribute: NSMetadataItemFSSizeKey) as? NSNumber)?.int64Value ?? -1
            let date = (item.value(forAttribute: NSMetadataItemFSContentChangeDateKey) as? Date)?.timeIntervalSince1970 ?? 0
            let status = item.value(forAttribute: NSMetadataUbiquitousItemDownloadingStatusKey) as? String ?? ""
            if status != NSMetadataUbiquitousItemDownloadingStatusCurrent {
                try? FileManager.default.startDownloadingUbiquitousItem(at: url)
            }
            let key = Self.relativePath(url.standardizedFileURL.path, root: base) ?? "\(folder)/\(url.lastPathComponent)"
            current[key] = "\(size)|\(date)|\(status)"
        }
        note(current, finished: notification.name == .NSMetadataQueryDidFinishGathering)
    }
    #else
    public func start() {}
    public func stop() {}
    #endif
}
