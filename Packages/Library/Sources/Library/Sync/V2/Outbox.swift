import Foundation
import Synchronization

// `Sync/outbox.jl`: the local ops not yet published, one JSON line each, appended with fsync before an edit counts
// as made. An op leaves only after a head that carries it (in its tail or a referenced segment) was written.

public final class Outbox: Sendable {
    public let url: URL

    struct Contents {
        /// The newest unpublished op per key.
        var pending: [String: Op] = [:]
        var lastSeq: UInt64 = 0
        var acknowledged: UInt64 = 0
        var bytes: Int = 0
        var damagedLines = 0
    }

    private let contents: Mutex<Contents>

    /// The journal is rewritten without published ops once it grows past this.
    public static let rewriteThreshold = 64 * 1024

    /// Opens the journal, creating it if needed. A last line cut short by a crash is dropped; that op was never
    /// confirmed to the caller.
    public init(url: URL) throws {
        self.url = url
        var c = Contents()
        let fm = FileManager.default
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if !fm.fileExists(atPath: url.path) { fm.createFile(atPath: url.path, contents: nil) }
        let data = try Data(contentsOf: url)
        let bytes = [UInt8](data)
        let complete = bytes.lastIndex(of: 0x0A).map { $0 + 1 } ?? 0
        var start = 0
        for i in 0..<complete where bytes[i] == 0x0A {
            Self.replay(Data(bytes[start..<i]), into: &c)
            start = i + 1
        }
        if complete < bytes.count {
            let handle = try FileHandle(forWritingTo: url)
            defer { try? handle.close() }
            try handle.truncate(atOffset: UInt64(complete))
            try handle.synchronize()
        }
        c.bytes = complete
        contents = Mutex(c)
    }

    static func replay(_ line: Data, into c: inout Contents) {
        guard !line.isEmpty else { return }
        guard let json = try? JSONValue(parsing: line) else { c.damagedLines += 1; return }
        if let ack = json["a"]?.seq {
            c.acknowledged = max(c.acknowledged, ack)
            c.lastSeq = max(c.lastSeq, ack)
            c.pending = c.pending.filter { $0.value.s > ack }
        } else if let op = try? Op(json: json) {
            c.lastSeq = max(c.lastSeq, op.s)
            guard op.s > c.acknowledged else { return }
            if let old = c.pending[op.k], old.s >= op.s { return }
            c.pending[op.k] = op
        } else {
            c.damagedLines += 1
        }
    }

    /// The unpublished ops, newest per key, in `seq` order.
    public var pending: [Op] { contents.withLock { $0.pending.values.sorted { $0.s < $1.s } } }

    public var isEmpty: Bool { contents.withLock { $0.pending.isEmpty } }

    /// The largest sequence number ever written here, published or not.
    public var lastSeq: UInt64 { contents.withLock { $0.lastSeq } }

    /// Lines that could not be read (not counting a cut-off last line).
    public var damagedLines: Int { contents.withLock { $0.damagedLines } }

    /// Appends ops and syncs them to disk before returning. An op replaces an unpublished one on the same key.
    public func append(_ ops: [Op]) throws {
        guard !ops.isEmpty else { return }
        var text = Data()
        for op in ops {
            text.append(op.json.canonicalData)
            text.append(0x0A)
        }
        try contents.withLock { c in
            try Self.write(text, to: url)
            c.bytes += text.count
            for op in ops {
                c.lastSeq = max(c.lastSeq, op.s)
                if let old = c.pending[op.k], old.s >= op.s { continue }
                c.pending[op.k] = op
            }
        }
    }

    public func append(_ op: Op) throws { try append([op]) }

    /// Drops every op up to `seq`, once a head that carries them has been written.
    public func acknowledge(through seq: UInt64) throws {
        try contents.withLock { c in
            guard seq > c.acknowledged else { return }
            var line = JSONValue.object(["a": .seq(seq)]).canonicalData
            line.append(0x0A)
            try Self.write(line, to: url)
            c.bytes += line.count
            c.acknowledged = seq
            c.lastSeq = max(c.lastSeq, seq)
            c.pending = c.pending.filter { $0.value.s > seq }
            if c.bytes > Self.rewriteThreshold { try rewrite(&c) }
        }
    }

    /// Starts the journal over with only `ops`, as a device does when it takes a new id: nothing is acknowledged
    /// and the numbering is that of the ops.
    public func restart(with ops: [Op]) throws {
        try contents.withLock { c in
            var fresh = Contents()
            for op in ops {
                fresh.lastSeq = max(fresh.lastSeq, op.s)
                if let old = fresh.pending[op.k], old.s >= op.s { continue }
                fresh.pending[op.k] = op
            }
            try rewrite(&fresh)
            c = fresh
        }
    }

    /// Replaces the journal with one that holds only the acknowledgement mark and the pending ops.
    private func rewrite(_ c: inout Contents) throws {
        var text = c.acknowledged > 0 ? JSONValue.object(["a": .seq(c.acknowledged)]).canonicalData : Data()
        if !text.isEmpty { text.append(0x0A) }
        for op in c.pending.values.sorted(by: { $0.s < $1.s }) {
            text.append(op.json.canonicalData)
            text.append(0x0A)
        }
        try DurableFile.write(text, to: url)
        c.bytes = text.count
    }

    private static func write(_ data: Data, to url: URL) throws {
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: data)
        try handle.synchronize()
    }
}
