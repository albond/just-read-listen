import CryptoKit
import Foundation
import ReaderCore

/// A size-capped cache of the books' texts (`TextIndexFile`) used by the shelf's search, one file per book.
public actor TextIndexStore {
    public let root: URL
    public let cap: Int
    /// Bytes on disk by file name, read from the folder on first use.
    private var sizes: [String: Int]?

    public init(root: URL, cap: Int = 256 << 20) {
        self.root = root
        self.cap = cap
    }

    public static var defaultRoot: URL {
        URL.cachesDirectory.appending(path: "TextIndex", directoryHint: .isDirectory)
    }

    /// The file name for a book's content digest, the replacement rules its page applies and the parser generation
    /// its files are read with (the newest of them); generation 0 gives the name it always had.
    public static func key(content: Data, rules: Data, model: Int = 0) -> String {
        var hasher = SHA256()
        hasher.update(data: Data("jrti\(TextIndexFile.format(generation: model))".utf8))
        if model > 0 { hasher.update(data: Data("model\(model)".utf8)) }
        hasher.update(data: content)
        hasher.update(data: rules)
        return Data(hasher.finalize()).prefix(16).hex
    }

    private func url(_ key: String) -> URL { root.appending(path: key + ".jrti") }

    private func known() -> [String: Int] {
        if let sizes { return sizes }
        var found: [String: Int] = [:]
        let names = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: [.fileSizeKey])) ?? []
        for url in names where url.pathExtension == "jrti" {
            found[url.deletingPathExtension().lastPathComponent] = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        }
        sizes = found
        return found
    }

    /// Bytes stored now.
    public var total: Int { known().values.reduce(0, +) }

    public func has(_ key: String) -> Bool { known()[key] != nil }

    /// The stored file of a key, read mapped; a damaged one is removed.
    public func file(_ key: String) -> TextIndexFile? {
        guard known()[key] != nil else { return nil }
        do {
            return try TextIndexFile(contentsOf: url(key))
        } catch {
            remove(key)
            return nil
        }
    }

    /// Writes a book's file when it fits under the cap. False when it did not fit or could not be written.
    @discardableResult
    public func write(_ data: Data, key: String) -> Bool {
        var sizes = known()
        let others = sizes.filter { $0.key != key }.values.reduce(0, +)
        guard others + data.count <= cap else { return false }
        do {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            try data.write(to: url(key), options: .atomic)
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            var target = url(key)
            try? target.setResourceValues(values)
        } catch {
            return false
        }
        sizes[key] = data.count
        self.sizes = sizes
        return true
    }

    public func remove(_ key: String) {
        try? FileManager.default.removeItem(at: url(key))
        sizes?[key] = nil
    }

    /// Removes every file but those of these keys: books gone from the library, files made for an older text.
    public func keepOnly(_ keys: Set<String>) {
        for key in known().keys where !keys.contains(key) { remove(key) }
    }

    public func removeAll() {
        try? FileManager.default.removeItem(at: root)
        sizes = [:]
    }
}

/// The shelf's search through one book's kept text: how often the words occur and the first finds with the text
/// around them, as the search inside the book finds them (`BookSearch`, capitals and accents ignored).
public enum LibraryTextSearch {
    public struct BookFinds: Sendable, Equatable {
        /// How many times the words occur in the book, up to `countLimit`.
        public var count: Int
        /// The first finds, in reading order.
        public var hits: [SearchHit]
    }

    /// The words as the search compares them; empty when there is nothing to look for.
    public static func words(_ query: String) -> String {
        BookSearch.folded(query).trimmingCharacters(in: .whitespaces)
    }

    public static func search(_ file: TextIndexFile, query: String, hitLimit: Int = 3, countLimit: Int = 10_000) -> BookFinds? {
        let wanted = words(query)
        guard !wanted.isEmpty else { return nil }
        // A block the folded text names is checked by the search inside the book; a few more are asked for in case
        // one is not confirmed.
        let finds = file.finds(folded: wanted, blockLimit: hitLimit + 2, countLimit: countLimit)
        guard finds.count > 0 else { return nil }
        var hits: [SearchHit] = []
        for place in finds.blocks where hits.count < hitLimit {
            hits += BookSearch.hits(inText: file.text(of: place), chapter: place.chapter, block: place.block, query: query,
                                    options: SearchOptions(), limit: hitLimit - hits.count)
        }
        guard !hits.isEmpty else { return nil }
        return BookFinds(count: max(finds.count, hits.count), hits: hits)
    }
}
