import Foundation
import ReaderCore

/// What the reader left in a file opened only to view: the place, bookmarks and notes. Chapters are counted in
/// the file's own chapters, as a book of that one file has them.
public struct ViewerMarks: Codable, Sendable, Equatable {
    public var position: ReadingPosition?
    public var bookmarks: [Bookmark]
    public var highlights: [Highlight]
    public var pageSettings: PageSettings?
    /// When the file was last read, so the oldest entries go first when the memory is full.
    public var saved: Date

    public init(position: ReadingPosition? = nil, bookmarks: [Bookmark] = [], highlights: [Highlight] = [],
                pageSettings: PageSettings? = nil, saved: Date = .now) {
        self.position = position
        self.bookmarks = bookmarks
        self.highlights = highlights
        self.pageSettings = pageSettings
        self.saved = saved
    }

    /// The marks of a book made of the one viewed file.
    public init(of book: Book, saved: Date = .now) {
        self.init(position: book.position, bookmarks: book.bookmarks, highlights: book.highlights,
                  pageSettings: book.pageSettings, saved: saved)
    }

    public var isEmpty: Bool { position == nil && bookmarks.isEmpty && highlights.isEmpty && pageSettings == nil }
}

/// Places in files opened only to view, remembered on this device by each file's content hash, so the same file
/// opened again continues where the reader stopped. One small JSON file; nothing of it is in the library or synced.
@MainActor
public final class ViewerPlaces {
    /// The memory the app keeps, in Application Support.
    public static let shared = ViewerPlaces(url: defaultURL())

    /// Entries past which the reader is warned (`isFull`); none is dropped without the reader's word.
    public let limit: Int
    public let url: URL
    private var entries: [String: ViewerMarks]

    public init(url: URL, limit: Int = 500) {
        self.url = url
        self.limit = limit
        entries = (try? Data(contentsOf: url)).flatMap { try? ISO8601JSON.decoder.decode([String: ViewerMarks].self, from: $0) } ?? [:]
    }

    public static func defaultURL() -> URL {
        StorageFolder.base.appendingPathComponent("Viewer", isDirectory: true).appendingPathComponent("places.json")
    }

    public var count: Int { entries.count }

    public func marks(for hash: String) -> ViewerMarks? { entries[hash] }

    /// Keeps the marks of a file; empty marks forget it. Past `limit` nothing is dropped: `isFull` turns true, the
    /// reader is told, and only the reader forgets the oldest (`forgetOldest`).
    public func remember(_ marks: ViewerMarks, for hash: String) {
        guard entries[hash] != marks else { return }
        if marks.isEmpty { entries[hash] = nil } else { entries[hash] = marks }
        save()
    }

    /// The memory holds `limit` files or more: the reader is warned, as their marks are never dropped by themselves.
    public var isFull: Bool { entries.count >= limit }

    /// The reader's choice: forgets the files read longest ago, so `keeping` are left. Returns how many went.
    @discardableResult
    public func forgetOldest(keeping: Int) -> Int {
        guard entries.count > keeping else { return 0 }
        let oldest = entries.sorted { ($0.value.saved, $0.key) < ($1.value.saved, $1.key) }.prefix(entries.count - max(0, keeping)).map(\.key)
        for key in oldest { entries[key] = nil }
        save()
        return oldest.count
    }

    public func forget(_ hash: String) {
        guard entries[hash] != nil else { return }
        entries[hash] = nil
        save()
    }

    private func save() {
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let data = try? ISO8601JSON.sortedEncoder.encode(entries) { try? data.write(to: url, options: .atomic) }
    }
}

extension LibraryStore {
    /// Puts remembered marks on a book made of one viewed file.
    public func apply(_ marks: ViewerMarks, to id: Book.ID) {
        guard let index = indexOfBook(id) else { return }
        var book = books[index]
        var changed = false
        var checkParts = false
        if let position = marks.position {
            book.position = position
            book.lastRead = clock()
            if book.status == .toRead || book.status == .paused {
                book.status = .reading
                implicitStatus.insert(id)
                checkParts = true
            }
            changed = true
        }
        if book.bookmarks != marks.bookmarks {
            book.bookmarks = marks.bookmarks
            book.edited[BookPart.bookmarks.rawValue] = clock()
            changed = true
        }
        if book.highlights != marks.highlights {
            book.highlights = marks.highlights
            book.edited[BookPart.highlights.rawValue] = clock()
            changed = true
        }
        if let rawSettings = marks.pageSettings {
            let normalized = rawSettings.isEmpty ? nil : rawSettings
            if book.pageSettings != normalized {
                book.pageSettings = normalized
                changed = true
                checkParts = true
            }
        }
        guard changed else { return }
        books[index] = book
        save(modified: [id], skipPartCheck: !checkParts)
    }

    /// Moves marks made in a viewed file onto that file in a library book. A file that made a book of its own takes
    /// the place as it is; one joined to a book takes it only when the book has none, its chapters counted on from
    /// the file's first shown chapter. Marks on chapters the book does not show are left behind.
    public func carryOver(_ marks: ViewerMarks, toFile fileID: BookFile.ID, in id: Book.ID) {
        guard let index = indexOfBook(id) else { return }
        var book = books[index]
        guard let file = book.files.first(where: { $0.id == fileID }),
              let range = book.chapterRange(ofFile: fileID) else { return }
        let alone = book.files.count == 1
        func moved(_ position: ReadingPosition) -> ReadingPosition? {
            let chapter = range.lowerBound + position.chapter - file.hiddenLeading
            guard range.contains(chapter) else { return nil }
            var position = position
            position.chapter = chapter
            // A share of the whole book means nothing in a bigger book: the reader works it out again.
            if !alone { position.bookFraction = nil }
            return position
        }
        var changed = false
        var checkParts = false
        if let place = marks.position.flatMap(moved), alone || book.position == nil {
            book.position = place
            book.lastRead = clock()
            if book.status == .toRead || book.status == .paused {
                book.status = .reading
                implicitStatus.insert(id)
                checkParts = true
            }
            changed = true
        }
        let bookmarks = marks.bookmarks.compactMap { mark -> Bookmark? in
            guard let position = moved(mark.position) else { return nil }
            var mark = mark
            mark.position = position
            return mark
        }
        let highlights = marks.highlights.compactMap { mark -> Highlight? in
            guard let position = moved(mark.position) else { return nil }
            var mark = mark
            mark.position = position
            return mark
        }
        let knownMarks = Set(book.bookmarks.map(\.id))
        let newBookmarks = bookmarks.filter { !knownMarks.contains($0.id) }
        if !newBookmarks.isEmpty {
            book.bookmarks += newBookmarks
            changed = true
        }
        let knownHighlights = Set(book.highlights.map(\.id))
        let newHighlights = highlights.filter { !knownHighlights.contains($0.id) }
        if !newHighlights.isEmpty {
            book.highlights += newHighlights
            changed = true
        }
        if alone, book.pageSettings == nil, let rawSettings = marks.pageSettings {
            let normalized = rawSettings.isEmpty ? nil : rawSettings
            if book.pageSettings != normalized {
                book.pageSettings = normalized
                changed = true
                checkParts = true
            }
        }
        guard changed else { return }
        books[index] = book
        save(modified: [id], skipPartCheck: !checkParts)
    }

    /// A file opened only to view that comes into the library later, by any import, takes over what was done in it
    /// there: its place, bookmarks and notes go onto the file (`carryOver`), and the viewer forgets it. `files` are
    /// the files the import took in, with their hash when it was worked out already.
    func takeOverViewerMarks(_ files: [(file: UUID, stored: String, hash: String?)]) async {
        guard let places = viewerPlaces, places.count > 0, !files.isEmpty else { return }
        let folder = filesFolder
        let found = await Task.detached(priority: .utility) {
            files.compactMap { item in (item.hash ?? ContentHash.of(folder.appendingPathComponent(item.stored))).map { (item.file, $0) } }
        }.value
        for (fileID, hash) in found {
            guard let marks = places.marks(for: hash),
                  let book = books.first(where: { $0.files.contains { $0.id == fileID } }) else { continue }
            carryOver(marks, toFile: fileID, in: book.id)
            places.forget(hash)
        }
    }

    /// Imports several viewed files at once, under the names they came with, as any import would; each takes over
    /// what was done in it in the viewer (`takeOverViewerMarks`). Returns the first book a file went into.
    public func addViewed(_ items: [(url: URL, name: String)], grouping: Bool?) async -> (book: Book.ID?, report: ImportReport) {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Viewed-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        var named: [URL] = []
        var report = ImportReport()
        for (index, item) in items.enumerated() {
            // Each in a folder of its own: two files may have come with one name.
            let url = folder.appendingPathComponent("\(index)").appendingPathComponent(item.name)
            do {
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try FileManager.default.copyItem(at: item.url, to: url)
                named.append(url)
            } catch {
                report.skip(.init(name: item.name, reason: .unreadable, message: nil))
            }
        }
        guard !named.isEmpty else { return (nil, report) }
        let before = Set(books.flatMap { $0.files.map(\.id) })
        var imported = await importFiles(named, grouping: grouping)
        for skip in report.skips { imported.skip(skip) }
        let book = books.first { $0.files.contains { !before.contains($0.id) } }?.id ?? imported.alreadyThere.first?.book
        return (book, imported)
    }

    /// Imports a viewed file into the library as any import would, then carries the marks made while viewing
    /// onto it. `source` is the viewer's copy; `name` the name the file had, which the library keeps.
    /// Returns the book the file went into, if it went in.
    public func addViewed(_ source: URL, name: String, marks: ViewerMarks, grouping: Bool?) async -> (book: Book.ID?, report: ImportReport) {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Viewed-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let named = folder.appendingPathComponent(name)
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try FileManager.default.copyItem(at: source, to: named)
        } catch {
            var report = ImportReport()
            report.skip(.init(name: name, reason: .unreadable, message: nil))
            return (nil, report)
        }
        let before = Set(books.flatMap { $0.files.map(\.id) })
        let report = await importFiles([named], grouping: grouping)
        // The same file is already in the library: that book opens, and nothing is added or changed.
        if let present = report.alreadyThere.first { return (present.book, report) }
        guard let book = books.first(where: { $0.files.contains { !before.contains($0.id) } }),
              let file = book.files.first(where: { !before.contains($0.id) }) else { return (nil, report) }
        carryOver(marks, toFile: file.id, in: book.id)
        return (book.id, report)
    }
}
