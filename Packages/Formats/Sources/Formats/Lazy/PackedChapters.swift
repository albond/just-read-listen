import CryptoKit
import Foundation
import ReaderCore
import Synchronization

/// The chapters of a book kept out of memory: their blocks packed by `BlockCodec` one after another in a file that is
/// mapped, so reading a chapter unpacks only its own bytes and pages of the file that are only read are not held
/// against the app. A chapter is made again on every call; the reader keeps the few it shows.
struct PackedChapters: Sendable {
    /// The packed bytes: a mapped file, or memory when no file could be written.
    let storage: Data
    /// Where each chapter's bytes are in `storage`, from its start.
    let ranges: [Range<Int>]

    var count: Int { ranges.count }

    func blocks(_ index: Int) throws -> [Block] {
        guard ranges.indices.contains(index) else { return [] }
        let range = ranges[index]
        guard range.lowerBound >= 0, range.upperBound <= storage.count else { throw FormatError.unreadableText }
        return try storage.withUnsafeBytes { raw in
            try BlockCodec.decode(UnsafeRawBufferPointer(rebasing: raw[range]))
        }
    }

    /// Packs the chapters into a file of its own that is gone once nothing maps it any more.
    static func pack(_ chapters: [[Block]]) -> PackedChapters {
        var writer = PackWriter()
        let ranges = chapters.map { writer.add(blocks: $0) }
        return PackedChapters(storage: writer.finish(keepingAt: nil), ranges: ranges)
    }
}

/// Builds packed bytes a part at a time and maps them back from a file, so the bytes are never held twice.
struct PackWriter {
    private var buffer: [UInt8] = []
    private(set) var written = 0
    private var handle: FileHandle?
    private var url: URL?
    private var failed = false
    /// Everything written when no file could be made.
    private var memory = Data()

    init(header: Int = 0) {
        if header > 0 { buffer = [UInt8](repeating: 0, count: header) }
        let folder = ChapterIndexCache.folder ?? FileManager.default.temporaryDirectory
        let url = folder.appendingPathComponent("pack-" + UUID().uuidString)
        if FileManager.default.createFile(atPath: url.path, contents: nil), let handle = try? FileHandle(forWritingTo: url) {
            self.handle = handle
            self.url = url
        } else {
            failed = true
        }
    }

    mutating func add(blocks: [Block]) -> Range<Int> {
        let start = written + buffer.count
        BlockCodec.encode(blocks, into: &buffer)
        let range = start..<(written + buffer.count)
        flushIfFull()
        return range
    }

    mutating func add(bytes: some Collection<UInt8>) -> Range<Int> {
        let start = written + buffer.count
        buffer.append(contentsOf: bytes)
        let range = start..<(written + buffer.count)
        flushIfFull()
        return range
    }

    private mutating func flushIfFull() {
        if buffer.count >= 1 << 20 { flush() }
    }

    private mutating func flush() {
        guard !buffer.isEmpty else { return }
        if let handle, let url, !failed {
            do {
                try handle.write(contentsOf: buffer)
            } catch {
                // The disk is full: what the file got is read back and the rest is kept in memory.
                failed = true
                memory = (try? Data(contentsOf: url))?.prefix(written) ?? Data()
                if memory.count != written { memory = Data(count: written) }
                memory.append(contentsOf: buffer)
            }
        } else {
            memory.append(contentsOf: buffer)
        }
        written += buffer.count
        buffer.removeAll(keepingCapacity: true)
    }

    /// The bytes, mapped from their file. `keepingAt` moves the file there to stay; left out, the file is removed at
    /// once and lives only as long as the mapping. `header` replaces the first bytes, kept free by `init(header:)`.
    mutating func finish(keepingAt destination: URL?, header: [UInt8] = []) -> Data {
        flush()
        buffer = []
        defer { handle = nil }
        guard let handle, let url, !failed else {
            if let url { try? FileManager.default.removeItem(at: url) }
            if !header.isEmpty, memory.count >= header.count { memory.replaceSubrange(0..<header.count, with: header) }
            return memory
        }
        do {
            if !header.isEmpty {
                try handle.seek(toOffset: 0)
                try handle.write(contentsOf: header)
            }
            try handle.close()
            var place = url
            if let destination {
                try? FileManager.default.removeItem(at: destination)
                // Not kept when it cannot be moved: it is mapped where it is and removed all the same.
                if (try? FileManager.default.moveItem(at: url, to: destination)) != nil { place = destination }
            }
            let data = try Data(contentsOf: place, options: .alwaysMapped)
            if place == url { try? FileManager.default.removeItem(at: url) }
            return data
        } catch {
            try? FileManager.default.removeItem(at: url)
            return Data()
        }
    }
}

/// Indexes of books worked out once and kept between openings: where each chapter is in the file, or the chapters
/// packed. Kept in the app's caches, named by the file's contents and the options it was read with, so a changed file
/// or other options never find an old index. The system may clear the folder; then the book is read again.
enum ChapterIndexCache {
    /// Bump to drop every index made by an older build.
    /// 2: blocks packed by `BlockCodec` 2.
    static let version = 2
    /// Entries kept; the least recently used go first.
    static let keptEntries = 48

    private static let disabledStorage = Mutex(false)

    /// Turns the cache off, for tests that must read a book afresh.
    static var disabled: Bool {
        get { disabledStorage.withLock { $0 } }
        set { disabledStorage.withLock { $0 = newValue } }
    }

    static let folder: URL? = {
        guard let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first else { return nil }
        let folder = caches.appendingPathComponent("ChapterIndex", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }()

    /// The name of an index: the file's contents, the options and anything else that changes the result.
    static func key(_ data: Data, kind: String, options: OpenOptions, extra: String) -> String {
        var hash = SHA256()
        data.withUnsafeBytes { hash.update(bufferPointer: $0) }
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        hash.update(data: (try? encoder.encode(options)) ?? Data())
        hash.update(data: Data("\(kind)|\(version)|\(extra)".utf8))
        return kind + "-" + hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    static func url(_ key: String, suffix: String) -> URL? {
        guard !disabled else { return nil }
        return folder?.appendingPathComponent(key + suffix)
    }

    /// Marks an entry as just used, so pruning keeps it.
    static func touch(_ url: URL) {
        try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path)
    }

    /// Drops the least recently used entries past `keptEntries`.
    static func prune() {
        guard let folder, let names = try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.contentModificationDateKey])
        else { return }
        // A pack left behind by a run that ended before it was moved or removed.
        let stale = Date().addingTimeInterval(-3600)
        for url in names where url.lastPathComponent.hasPrefix("pack-") {
            let date = (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            if date < stale { try? FileManager.default.removeItem(at: url) }
        }
        let entries = names.filter { !$0.lastPathComponent.hasPrefix("pack-") }
        guard entries.count > keptEntries else { return }
        let dated = entries.map { url in
            (url, (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast)
        }.sorted { $0.1 < $1.1 }
        for (url, _) in dated.prefix(entries.count - keptEntries) { try? FileManager.default.removeItem(at: url) }
    }
}
