import Foundation
import ReaderCore

/// Only the books that moved since the last full shelf write. The digest also survives a copied library.
struct ReadingCheckpoints: Codable {
    struct Place: Codable {
        var position: ReadingPosition
        var lastRead: Date
    }

    var shelf: String
    var places: [Book.ID: Place] = [:]

    private struct Partial: Decodable {
        struct Entry: Decodable {
            var place: Place?
            init(from decoder: Decoder) { place = try? Place(from: decoder) }
        }
        var shelf: String
        var places: [Book.ID: Entry]
    }

    static func url(in root: URL) -> URL { root.appendingPathComponent("reading-positions.json") }
    private static func pendingURL(in root: URL) -> URL { root.appendingPathComponent("reading-positions-pending.json") }

    static func read(in root: URL, for shelf: Data) throws -> Self? {
        let url = url(in: root)
        let pending = pendingURL(in: root)
        guard FileManager.default.fileExists(atPath: url.path) || FileManager.default.fileExists(atPath: pending.path) else { return nil }
        let digest = SHA256Hex.of(shelf)
        let original = try read(at: url, digest: digest)
        guard let later = try read(at: pending, digest: digest) else { return original }
        // These are explicit moves made while the original could not be read. A clock change cannot reorder them.
        var merged = original ?? Self(shelf: digest)
        merged.places.merge(later.places) { _, new in new }
        try merged.write(to: url)
        try FileManager.default.removeItem(at: pending)
        return merged
    }

    /// While the checkpoint is protected, never replace the other readers' unknown places.
    static func recordWhileProtected(_ place: Place, for id: Book.ID, in root: URL, index: URL) throws {
        let url = pendingURL(in: root)
        let digest = try SHA256Hex.of(fileAt: index).sha
        var later = try read(at: url, digest: digest) ?? Self(shelf: digest)
        later.places[id] = place
        try later.write(to: url)
    }

    func write(to url: URL) throws {
        try JSONEncoder().encode(self).write(to: url, options: .atomic)
    }

    private static func read(at url: URL, digest: String) throws -> Self? {
        var directory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &directory), !directory.boolValue else { return nil }
        let data = try Data(contentsOf: url)
        if let saved = try? JSONDecoder().decode(Self.self, from: data) {
            guard saved.shelf == digest else {
                try? FileManager.default.removeItem(at: url)
                return nil
            }
            return saved
        }
        // Keep the original before repairing the other readers' independently decodable entries.
        let archive = url.deletingLastPathComponent().appendingPathComponent("reading-positions-unreadable-\(UUID().uuidString).json")
        try data.write(to: archive, options: .atomic)
        guard let partial = try? JSONDecoder().decode(Partial.self, from: data), partial.shelf == digest else {
            try FileManager.default.removeItem(at: url)
            return nil
        }
        let saved = Self(shelf: digest, places: partial.places.compactMapValues(\.place))
        try saved.write(to: url)
        return saved
    }

    func restore(into books: inout [Book]) {
        for index in books.indices {
            guard let saved = places[books[index].id] else { continue }
            books[index].position = saved.position
            books[index].lastRead = saved.lastRead
        }
    }
}
