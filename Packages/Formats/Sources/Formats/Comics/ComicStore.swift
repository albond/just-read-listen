import CoreGraphics
import Foundation
import Synchronization

/// A file inside a comic book: a picture, ComicInfo.xml or anything else the archive holds.
struct ComicEntry: Sendable, Hashable {
    /// The path inside the book, with `/` between folders.
    var path: String
    var size: Int
    var isEncrypted: Bool

    init(path: String, size: Int, isEncrypted: Bool = false) {
        // "./a/b", "a//b" and "a\\b" are all "a/b".
        self.path = path.replacingOccurrences(of: "\\", with: "/").split(separator: "/").filter { $0 != "." }.joined(separator: "/")
        self.size = size
        self.isEncrypted = isEncrypted
    }

    var name: String { path.split(separator: "/").last.map(String.init) ?? path }
}

/// Where a comic book's files are read from. `entries` is fixed at open; reads may come from several threads.
protocol ComicStore: Sendable {
    var entries: [ComicEntry] { get }
    /// The whole file at `index` of `entries`.
    func bytes(_ index: Int) throws -> ComicBytes
    /// Enough of the start of a file to read a picture's header, and whether it is the whole file.
    func header(_ index: Int) throws -> (bytes: ComicBytes, complete: Bool)
    /// The picture size, in pixels, already learned while reading the file for something else.
    func knownSize(_ index: Int) -> CGSize?
    /// Lets go of what the archive keeps in memory to read faster.
    func releaseMemory()
}

extension ComicStore {
    func header(_ index: Int) throws -> (bytes: ComicBytes, complete: Bool) { (try bytes(index), true) }
    func knownSize(_ index: Int) -> CGSize? { nil }
    func releaseMemory() {}
}

/// How much of a picture's start is read to find its size: room for JPEG EXIF with an embedded thumbnail.
let comicHeaderLength = 96 << 10

/// A CBZ: entries come straight from the mapped file.
struct ComicZipStore: ComicStore {
    let zip: ComicZip
    let entries: [ComicEntry]

    init(url: URL) throws {
        zip = try ComicZip(file: MappedBytes(url: url))
        entries = zip.entries.map { ComicEntry(path: $0.path, size: $0.size, isEncrypted: $0.isEncrypted) }
    }

    func bytes(_ index: Int) throws -> ComicBytes { try zip.bytes(zip.entries[index]) }

    func header(_ index: Int) throws -> (bytes: ComicBytes, complete: Bool) {
        try zip.prefix(zip.entries[index], length: comicHeaderLength)
    }
}

/// A folder of pictures, read as a book; subfolders are read too.
struct ComicFolderStore: ComicStore {
    let root: URL
    let entries: [ComicEntry]

    init(url: URL) throws {
        root = url.standardizedFileURL
        let keys: [URLResourceKey] = [.isRegularFileKey, .fileSizeKey]
        guard let walker = FileManager.default.enumerator(at: root, includingPropertiesForKeys: keys) else { throw PageBookError.damaged }
        let base = root.path.hasSuffix("/") ? root.path : root.path + "/"
        var entries: [ComicEntry] = []
        for case let file as URL in walker {
            guard let values = try? file.resourceValues(forKeys: Set(keys)), values.isRegularFile == true else { continue }
            let path = file.standardizedFileURL.path
            guard path.hasPrefix(base) else { continue }
            entries.append(ComicEntry(path: String(path.dropFirst(base.count)), size: values.fileSize ?? 0))
        }
        self.entries = entries
    }

    func bytes(_ index: Int) throws -> ComicBytes {
        let file = try MappedBytes(url: root.appendingPathComponent(entries[index].path))
        return .mapped(file, 0..<file.count)
    }
}

/// An archive that has to decode its entries: RAR or 7z. In a solid archive an entry depends on those before it.
protocol ComicPackedArchive: Sendable {
    var entries: [ComicEntry] { get }
    func read(_ index: Int) throws -> Data
    func read(_ index: Int, prefix length: Int) throws -> Data
    /// Reading the entry first decodes entries before it in the same stream.
    func dependsOnEarlier(_ index: Int) -> Bool
    /// The first entry of the stream the entry belongs to.
    func streamStart(_ index: Int) -> Int
    func releaseMemory()
}

/// A RAR or 7z comic book. Decoded pages are kept in a private temporary folder, bounded by bytes and evicted
/// least recently used first, so turning back in a solid archive never decodes the stream from its start again
/// and a huge archive never sits in memory. Decoding is serial: the archives keep their decoder between reads,
/// which makes reading in archive order decode each stream once.
final class ComicCachedStore: ComicStore {
    private struct Disk {
        var folder: URL?
        var files: [Int: (bytes: Int, used: Int)] = [:]
        var total = 0
        var clock = 0
    }

    let archive: any ComicPackedArchive
    let entries: [ComicEntry]
    /// The entries that are pages; only they are decoded ahead or kept.
    private let pages: Set<Int>
    private let limit: Int
    /// How many pages before a page in a solid stream are decoded with it, so turning back is instant.
    static let behind = 3

    private let disk = Mutex(Disk())
    private let sizes = Mutex([Int: CGSize]())
    private let decoding = Mutex(())

    init(archive: any ComicPackedArchive, pages: Set<Int>, limit: Int) {
        self.archive = archive
        self.entries = archive.entries
        self.pages = pages
        self.limit = limit
    }

    deinit {
        if let folder = disk.withLock({ $0.folder }) { try? FileManager.default.removeItem(at: folder) }
    }

    /// The bytes the cache folder holds now.
    var cachedBytes: Int { disk.withLock { $0.total } }
    var cachedCount: Int { disk.withLock { $0.files.count } }
    var cacheFolder: URL? { disk.withLock { $0.folder } }

    func knownSize(_ index: Int) -> CGSize? { sizes.withLock { $0[index] } }

    func bytes(_ index: Int) throws -> ComicBytes {
        if let cached = cached(index) { return cached }
        return try decoding.withLock { _ -> ComicBytes in
            if let cached = cached(index) { return cached }
            if archive.dependsOnEarlier(index) {
                // The decoder passes through them anyway: the few just before are kept, so the way back is free, and
                // the sizes of the others are learned on the way, so no later pass is needed for them.
                for earlier in archive.streamStart(index)..<index where pages.contains(earlier) && !isCached(earlier) {
                    let near = earlier >= index - Self.behind
                    guard near || knownSize(earlier) == nil else { continue }
                    try Task.checkCancellation()
                    guard let data = try? archive.read(earlier) else { continue }
                    if near { keep(data, at: earlier) } else { learnSize(data, at: earlier) }
                }
            }
            let data = try mapped { try archive.read(index) }
            keep(data, at: index)
            return .data(data)
        }
    }

    func header(_ index: Int) throws -> (bytes: ComicBytes, complete: Bool) {
        if let cached = cached(index) { return (cached, true) }
        guard archive.dependsOnEarlier(index) else {
            let size = entries[index].size
            if size > comicHeaderLength {
                let data = try decoding.withLock { _ in try mapped { try archive.read(index, prefix: comicHeaderLength) } }
                return (.data(data), data.count >= size)
            }
            return (try bytes(index), true)
        }
        // In a solid stream every page before this one is decoded to reach it: learn all their sizes on the way,
        // so asking for the sizes of every page costs one pass, not one pass a page. The lock is taken a page at a
        // time, so a page wanted on screen gets its turn between them.
        for earlier in archive.streamStart(index)..<index where pages.contains(earlier) {
            try Task.checkCancellation()
            decoding.withLock { _ in
                guard knownSize(earlier) == nil, !isCached(earlier), let data = try? archive.read(earlier) else { return }
                keep(data, at: earlier)
            }
        }
        return try decoding.withLock { _ -> (bytes: ComicBytes, complete: Bool) in
            if let cached = cached(index) { return (cached, true) }
            let data = try mapped { try archive.read(index) }
            keep(data, at: index)
            return (.data(data), true)
        }
    }

    /// Notes the picture size of a page passed on the way to another, without keeping its bytes.
    private func learnSize(_ data: Data, at index: Int) {
        guard pages.contains(index), sizes.withLock({ $0[index] }) == nil,
              let size = ComicImage.pixelSize(.data(data), complete: true, hint: ComicImage.typeHint(for: entries[index].name)) else { return }
        sizes.withLock { $0[index] = size }
    }

    private func isCached(_ index: Int) -> Bool { disk.withLock { $0.files[index] != nil } }

    /// The page from the cache folder, marked as just used.
    private func cached(_ index: Int) -> ComicBytes? {
        let url = disk.withLock { state -> URL? in
            guard state.files[index] != nil, let folder = state.folder else { return nil }
            state.clock += 1
            state.files[index]?.used = state.clock
            return folder.appendingPathComponent(String(index))
        }
        guard let url, let file = try? MappedBytes(url: url), file.count > 0 else { return nil }
        return .mapped(file, 0..<file.count)
    }

    /// Writes a decoded page to the cache folder and drops the least recently used ones over the limit.
    private func keep(_ data: Data, at index: Int) {
        if pages.contains(index), sizes.withLock({ $0[index] }) == nil,
           let size = ComicImage.pixelSize(.data(data), complete: true, hint: ComicImage.typeHint(for: entries[index].name)) {
            sizes.withLock { $0[index] = size }
        }
        guard pages.contains(index), !data.isEmpty, data.count <= limit else { return }
        guard let folder = disk.withLock({ state -> URL? in
            if state.folder == nil { state.folder = Self.makeFolder() }
            return state.folder
        }) else { return }
        let url = folder.appendingPathComponent(String(index))
        guard (try? data.write(to: url)) != nil else { return }
        let evicted = disk.withLock { state -> [Int] in
            state.clock += 1
            if let old = state.files[index] { state.total -= old.bytes }
            state.files[index] = (data.count, state.clock)
            state.total += data.count
            var evicted: [Int] = []
            while state.total > limit, let oldest = state.files.filter({ $0.key != index }).min(by: { $0.value.used < $1.value.used }) {
                state.files[oldest.key] = nil
                state.total -= oldest.value.bytes
                evicted.append(oldest.key)
            }
            return evicted
        }
        for old in evicted { try? FileManager.default.removeItem(at: folder.appendingPathComponent(String(old))) }
    }

    /// Throws the page errors for what the archive readers throw.
    private func mapped<T>(_ body: () throws -> T) throws -> T {
        do {
            return try body()
        } catch let error as PageBookError {
            throw error
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as RARError {
            switch error {
            case .encrypted, .encryptedHeaders: throw PageBookError.protected
            case .unsupported(let what): throw PageBookError.unsupported(what)
            default: throw PageBookError.damaged
            }
        } catch let error as SevenZipError {
            switch error {
            case .encrypted: throw PageBookError.protected
            case .unsupported(let what): throw PageBookError.unsupported(what)
            default: throw PageBookError.damaged
            }
        } catch {
            throw PageBookError.damaged
        }
    }

    /// A new private folder under the temporary folder. Folders an earlier run left behind (after a crash) are
    /// cleared the first time one is made.
    private static func makeFolder() -> URL? {
        _ = sweep
        let folder = parent.appendingPathComponent(UUID().uuidString, isDirectory: true)
        return (try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)) != nil ? folder : nil
    }

    static let parent = FileManager.default.temporaryDirectory.appendingPathComponent("ComicPages", isDirectory: true)

    private static let sweep: Void = {
        let manager = FileManager.default
        let old = Date().addingTimeInterval(-24 * 3600)
        let folders = (try? manager.contentsOfDirectory(at: parent, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        for folder in folders {
            let date = (try? folder.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
            if date < old { try? manager.removeItem(at: folder) }
        }
    }()
}

/// A RAR comic book (CBR), single or multi-volume.
struct ComicRARArchive: ComicPackedArchive {
    let archive: RARArchive
    let indices: [Int]
    let entries: [ComicEntry]

    init(url: URL) throws {
        let archive = try ComicRARArchive.opening { try RARArchive(url: url) }
        let all = archive.entries
        let indices = all.indices.filter { !all[$0].isDirectory && !all[$0].isSymbolicLink }
        self.archive = archive
        self.indices = indices
        entries = indices.map { ComicEntry(path: all[$0].name, size: max(all[$0].size, 0), isEncrypted: all[$0].isEncrypted) }
    }

    func read(_ index: Int) throws -> Data { try archive.read(archive.entries[indices[index]]) }
    func read(_ index: Int, prefix length: Int) throws -> Data { try archive.read(archive.entries[indices[index]], prefix: length) }

    func dependsOnEarlier(_ index: Int) -> Bool {
        let entry = archive.entries[indices[index]]
        return entry.isSolid && !entry.isStored
    }

    func streamStart(_ index: Int) -> Int {
        var start = index
        while start > 0, dependsOnEarlier(start) { start -= 1 }
        return start
    }

    func releaseMemory() { archive.releaseMemory() }

    static func opening<T>(_ body: () throws -> T) throws -> T {
        do {
            return try body()
        } catch let error as RARError {
            switch error {
            case .encrypted, .encryptedHeaders: throw PageBookError.protected
            case .unsupported(let what): throw PageBookError.unsupported(what)
            default: throw PageBookError.damaged
            }
        } catch {
            throw PageBookError.damaged
        }
    }
}

/// A 7z comic book (CB7).
struct ComicSevenZipArchive: ComicPackedArchive {
    let archive: SevenZipArchive
    let indices: [Int]
    let entries: [ComicEntry]

    init(url: URL) throws {
        let archive: SevenZipArchive
        do {
            archive = try SevenZipArchive(url: url)
        } catch SevenZipError.encrypted {
            throw PageBookError.protected
        } catch SevenZipError.unsupported(let what) {
            throw PageBookError.unsupported(what)
        } catch {
            throw PageBookError.damaged
        }
        let all = archive.entries
        let indices = all.indices.filter { !all[$0].isDirectory && !all[$0].isSymbolicLink }
        self.archive = archive
        self.indices = indices
        entries = indices.map { ComicEntry(path: all[$0].path, size: all[$0].size, isEncrypted: all[$0].isEncrypted) }
    }

    func read(_ index: Int) throws -> Data { try archive.read(archive.entries[indices[index]]) }

    func read(_ index: Int, prefix length: Int) throws -> Data {
        // A first entry of its folder starts a fresh decoder, so stopping early loses nothing.
        var data = Data()
        do {
            try archive.read(archive.entries[indices[index]], chunkSize: min(length, 64 << 10)) { chunk in
                data.append(contentsOf: chunk.prefix(length - data.count))
                if data.count >= length { throw StopReading() }
            }
        } catch is StopReading {}
        return data
    }

    func dependsOnEarlier(_ index: Int) -> Bool {
        let entry = archive.entries[indices[index]]
        return entry.folder >= 0 && entry.offset > 0
    }

    func streamStart(_ index: Int) -> Int {
        let folder = archive.entries[indices[index]].folder
        var start = index
        while start > 0, archive.entries[indices[start - 1]].folder == folder { start -= 1 }
        return start
    }

    func releaseMemory() { archive.releaseCachedDecoder() }

    private struct StopReading: Error {}
}
