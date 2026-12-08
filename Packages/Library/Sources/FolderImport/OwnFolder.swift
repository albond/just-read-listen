import Foundation
import Library
import ReaderCore

/// A sync folder of this app, or a copy of one, merged as one more device: a sync engine of its own runs against the
/// folder seen through a scratch folder (`OverlayBackend`), so every rule of the sync holds (newest clock wins per
/// value, places by device, removals by their date) and the folder itself is never written to.
@MainActor
enum OwnFolder {
    /// Whether `url` is a sync folder of this app: it holds a `library.json` of the sync format.
    nonisolated static func isOwn(_ url: URL) -> Bool {
        let file = url.appendingPathComponent("library.json")
        guard let data = try? Data(contentsOf: file),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return false }
        return json["format"] is NSNumber && (json["library"] is String || json["created"] != nil)
    }

    struct Summary {
        var books = 0
        var matched = 0
        var places = 0
        var bookmarks = 0
        var highlights = 0
        var notes = 0
        var statisticsDays = 0
        var settings = 0
        var missing: [String] = []
    }

    /// What the folder holds, read into an empty library of its own.
    static func peek(_ url: URL, library: LibraryStore) async throws -> Summary {
        let scratch = Self.scratch()
        defer { try? FileManager.default.removeItem(at: scratch) }
        let store = LibraryStore(root: scratch.appendingPathComponent("Library", isDirectory: true))
        let stats = ReadingStats(root: scratch.appendingPathComponent("Stats", isDirectory: true))
        let settings = Holder()
        let engine = SyncEngine(store: store, stats: stats, deviceID: "import-" + UUID().uuidString,
                                stateURL: scratch.appendingPathComponent("state.json"))
        let options = SyncOptions(files: false, settingsProvider: { nil }, settingsApplier: { settings.data = $0 })
        let backend = OverlayBackend(base: url, scratch: scratch.appendingPathComponent("Overlay", isDirectory: true))
        _ = try await engine.sync(with: backend, options: options)
        var out = Summary()
        let known = Set(library.books.map(\.id))
        out.books = store.books.count
        out.matched = store.books.count { known.contains($0.id) }
        out.places = store.books.count { $0.position != nil }
        out.bookmarks = store.books.reduce(0) { $0 + $1.bookmarks.count }
        out.highlights = store.books.reduce(0) { $0 + $1.highlights.count }
        out.notes = store.books.reduce(0) { $0 + $1.highlights.count { $0.hasNote } }
        out.statisticsDays = stats.others.count
        out.settings = settings.data.map(Self.settingCount) ?? 0
        out.missing = store.books.filter { !known.contains($0.id) }.map(\.title).sorted()
        return out
    }

    struct Merged {
        var added = 0
        var changed = 0
        var statisticsDays = 0
        var settings = false
        var filesFetched = 0
    }

    /// Merges the folder into `store`. Books the folder has and the library lacks are added, with their files
    /// copied from the folder when it keeps them. The merge only adds and changes: a book the folder holds as removed
    /// stays, with its stored files and cover, a stored file or cover the folder's newer version of a book no longer
    /// lists stays stored, and this device's removals not sent yet stay to be sent by its own sync.
    static func merge(_ url: URL, into store: LibraryStore, stats: ReadingStats?, settingsProvider: (@MainActor @Sendable () -> Data?)?,
                      settingsApplier: (@MainActor @Sendable (Data) -> Void)?, fetchFiles: Bool) async throws -> Merged {
        let scratch = Self.scratch()
        defer { try? FileManager.default.removeItem(at: scratch) }
        let before = Dictionary(store.books.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        // The folder's days arrive as other devices' days; they are taken in below, as far as they are new here.
        let theirStats = ReadingStats(root: scratch.appendingPathComponent("Stats", isDirectory: true), calendar: stats?.calendar)
        let engine = SyncEngine(store: store, stats: theirStats, deviceID: "import-" + UUID().uuidString,
                                stateURL: scratch.appendingPathComponent("state.json"))
        engine.importOnly = true
        let applied = Holder()
        var applier: (@MainActor @Sendable (Data) -> Void)?
        if let settingsApplier {
            applier = { @MainActor @Sendable data in
                applied.data = data
                settingsApplier(data)
            }
        }
        let options = SyncOptions(files: false, settings: settingsApplier != nil, stats: stats != nil,
                                  settingsProvider: settingsProvider, settingsApplier: applier)
        let backend = OverlayBackend(base: url, scratch: scratch.appendingPathComponent("Overlay", isDirectory: true))
        _ = try await engine.sync(with: backend, options: options)
        var out = Merged()
        out.settings = applied.data != nil
        for book in store.books {
            if let old = before[book.id] {
                if old != book { out.changed += 1 }
            } else {
                out.added += 1
            }
        }
        if let stats { out.statisticsDays = stats.absorb(theirStats.others) }
        if fetchFiles {
            for book in store.books where before[book.id] == nil && book.files.contains(where: { !store.hasLocalFile($0) }) {
                if (try? await engine.fetchFiles(of: book, library: backend, files: backend)) != nil { out.filesFetched += 1 }
            }
        }
        return out
    }

    /// What a closure of the engine hands back.
    final class Holder {
        var data: Data?
    }

    static func scratch() -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("folder-import-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// How many settings a settings object holds, counting its leaves.
    nonisolated static func settingCount(_ data: Data) -> Int {
        guard let json = try? JSONSerialization.jsonObject(with: data) else { return 0 }
        func count(_ value: Any) -> Int {
            if let object = value as? [String: Any], !object.isEmpty { return object.values.reduce(0) { $0 + count($1) } }
            return 1
        }
        return count(json)
    }
}
