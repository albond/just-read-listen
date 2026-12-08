import Foundation
import Synchronization

// What a replica keeps on this device: the journal of unpublished ops, and one record of everything else (the
// state, what it last published, what it knows of the other devices). The journal is written before an edit
// counts as made; the record is written after each pull and push, so a crash loses at most work that is redone.

/// The journal of unpublished ops. `Outbox` is the one on disk.
public protocol OpJournal: Sendable {
    /// The unpublished ops, newest per key, in `seq` order.
    var pending: [Op] { get }
    /// The largest sequence number ever written, published or not.
    var lastSeq: UInt64 { get }
    func append(_ ops: [Op]) throws
    func acknowledge(through seq: UInt64) throws
    /// Starts over with only `ops`, for a device that takes a new id.
    func restart(with ops: [Op]) throws
}

extension Outbox: OpJournal {}

/// A journal in memory, with the outbox's rules, for tests and previews.
public final class MemoryJournal: OpJournal {
    private struct Contents {
        var pending: [String: Op] = [:]
        var lastSeq: UInt64 = 0
        var acknowledged: UInt64 = 0
    }
    private let contents = Mutex(Contents())

    public init() {}

    public var pending: [Op] { contents.withLock { $0.pending.values.sorted { $0.s < $1.s } } }
    public var lastSeq: UInt64 { contents.withLock { $0.lastSeq } }

    public func append(_ ops: [Op]) throws {
        contents.withLock { c in
            for op in ops {
                c.lastSeq = max(c.lastSeq, op.s)
                guard op.s > c.acknowledged else { continue }
                if let old = c.pending[op.k], old.s >= op.s { continue }
                c.pending[op.k] = op
            }
        }
    }

    public func acknowledge(through seq: UInt64) throws {
        contents.withLock { c in
            guard seq > c.acknowledged else { return }
            c.acknowledged = seq
            c.lastSeq = max(c.lastSeq, seq)
            c.pending = c.pending.filter { $0.value.s > seq }
        }
    }

    public func restart(with ops: [Op]) throws {
        contents.withLock { c in
            c = Contents()
            for op in ops {
                c.lastSeq = max(c.lastSeq, op.s)
                if let old = c.pending[op.k], old.s >= op.s { continue }
                c.pending[op.k] = op
            }
        }
    }

    /// A copy, as a backup of the device would hold it.
    public func copy() -> MemoryJournal {
        let out = MemoryJournal()
        let c = contents.withLock { $0 }
        out.contents.withLock { $0 = c }
        return out
    }
}

/// Where a replica keeps its record between launches.
public protocol ReplicaStore: Sendable {
    func load() throws -> Data?
    func save(_ data: Data) throws
    /// Keeps a record that could not be read, before a new one replaces it. Throws when it could not be kept.
    func keepUnreadable(_ data: Data) throws
}

extension ReplicaStore {
    public func keepUnreadable(_ data: Data) throws {}
}

/// The record in one file, replaced atomically.
public struct FileReplicaStore: ReplicaStore {
    public let url: URL
    public init(url: URL) { self.url = url }

    public func load() throws -> Data? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        return try Data(contentsOf: url)
    }

    public func save(_ data: Data) throws {
        try DurableFile.write(data, to: url)
    }

    /// Next to the record, as `replica-unreadable-<time>.jrr`; once only, when a copy of the same bytes is kept.
    public func keepUnreadable(_ data: Data) throws {
        let folder = url.deletingLastPathComponent()
        let kept = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        for name in kept where name.hasPrefix("replica-unreadable-") {
            if (try? Data(contentsOf: folder.appendingPathComponent(name))) == data { return }
        }
        let name = "replica-unreadable-\(Int(Date.now.timeIntervalSince1970)).\(url.pathExtension)"
        try data.write(to: folder.appendingPathComponent(name), options: .atomic)
    }
}

/// The record in memory, for tests and previews.
public final class MemoryReplicaStore: ReplicaStore {
    private let data = Mutex<Data?>(nil)
    public init(_ initial: Data? = nil) { data.withLock { $0 = initial } }
    public func load() throws -> Data? { data.withLock { $0 } }
    public func save(_ new: Data) throws { data.withLock { $0 = new } }
    public func copy() -> MemoryReplicaStore { MemoryReplicaStore(data.withLock { $0 }) }
}
