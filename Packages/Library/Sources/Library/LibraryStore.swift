import Formats
import Foundation
import ImageIO
import Observation
import ReaderCore
import UniformTypeIdentifiers

/// What an import did, so the shelf can tell the user.
public struct ImportReport: Sendable, Equatable {
    /// A file that joined a book already on the shelf, and the chapters of the book it now holds, counted from 1.
    public struct Attached: Sendable, Equatable {
        public var file: UUID
        public var book: Book.ID
        public var title: String
        public var first: Int
        public var last: Int

        public init(file: UUID, book: Book.ID, title: String, first: Int, last: Int) {
            self.file = file
            self.book = book
            self.title = title
            self.first = first
            self.last = last
        }
    }

    /// A file added as a book of its own although it looks like a book already on the shelf.
    public struct Separate: Sendable, Equatable {
        public var fileName: String
        public var file: UUID
        /// The new book the file made.
        public var book: Book.ID
        /// The book on the shelf it looks like.
        public var matchedBook: Book.ID
        public var matchedTitle: String
        public var reason: BookMatch.Reason

        public init(fileName: String, file: UUID, book: Book.ID, matchedBook: Book.ID, matchedTitle: String, reason: BookMatch.Reason) {
            self.fileName = fileName
            self.file = file
            self.book = book
            self.matchedBook = matchedBook
            self.matchedTitle = matchedTitle
            self.reason = reason
        }
    }

    /// A file that was not imported, and why.
    public struct Skip: Sendable, Equatable {
        public enum Reason: String, Sendable, Equatable {
            /// The file could not be read as a book.
            case unreadable
            /// The book is locked with DRM, or needs a password inside an archive.
            case protected
            /// An archive that gave no books: locked, damaged, in a method not decoded, or with no books inside.
            case archive
        }

        public var name: String
        public var reason: Reason
        /// What the reader said, for the user.
        public var message: String?

        public init(name: String, reason: Reason, message: String? = nil) {
            self.name = name
            self.reason = reason
            self.message = message
        }
    }

    public var added = 0
    public var attached = 0
    /// Names of the files that were not imported, whatever the reason.
    public var skipped: [String] = []
    /// The files that were not imported, with the reasons, in the same order as `skipped`.
    public var skips: [Skip] = []
    /// True when a new file looks like a book already on the shelf but grouping was not decided yet.
    public var foundSameBook = false
    /// Files that joined their books, in the order they were imported.
    public var attachedTo: [Attached] = []
    /// Grouping is on, but a file only might be part of a book, so it was added on its own: the shelf asks once.
    public var unsure: [Separate] = []
    /// Grouping is off or not decided, and a file looks like a book on the shelf: the shelf can offer to group it.
    public var separate: [Separate] = []
    /// Files not imported because a file with exactly the same bytes is already in the library (or came earlier
    /// in the same import): the book that holds it.
    public var alreadyThere: [Present] = []
    /// Files not imported because their bytes are a book in Recently Deleted (only when the import skips those):
    /// the book there.
    public var inRecentlyDeleted: [Present] = []
    /// Files read as books that could not be copied into the library (the disk full, the file gone meanwhile), as
    /// given; for a book in an archive, the archive given. A later import may take them. Also among the skipped.
    public var notCopied: [URL] = []

    /// A file whose bytes are already in the library, and the book that holds them.
    public struct Present: Sendable, Equatable {
        public var fileName: String
        public var book: Book.ID
        public var title: String

        public init(fileName: String, book: Book.ID, title: String) {
            self.fileName = fileName
            self.book = book
            self.title = title
        }
    }

    public init() {}

    /// Books refused because they are locked.
    public var protectedCount: Int { skips.count { $0.reason == .protected } }
    /// Archives that gave no books.
    public var archiveSkips: [Skip] { skips.filter { $0.reason == .archive } }

    mutating func skip(_ skip: Skip) {
        skipped.append(skip.name)
        skips.append(skip)
    }
}

/// A book on the shelf that a new file seems to belong to, and why.
public struct BookMatch: Sendable, Equatable {
    public enum Reason: String, Sendable, Equatable {
        /// Both carry the same ISBN, UUID or source address.
        case identifier
        /// The same title and author.
        case title
        /// The file names differ only in numbers, as "road-2101-2140" and "road-2141-2190".
        case pattern
        /// A cover that looks the same, by the same author.
        case cover
    }

    public var book: Book.ID
    public var reason: Reason
    /// Sure enough to join the file to the book without asking.
    public var sure: Bool

    public init(book: Book.ID, reason: Reason, sure: Bool) {
        self.book = book
        self.reason = reason
        self.sure = sure
    }
}

/// A file of a book and where its stored copy is, to open it off the main actor.
public struct FileSource: Sendable {
    public var url: URL
    public var file: BookFile

    public init(url: URL, file: BookFile) {
        self.url = url
        self.file = file
    }
}

extension BookFile {
    /// What a reader needs besides the stored copy: the name the file was added under, so a book or chapter
    /// named after its file never shows the stored copy's made-up name.
    public var openContext: OpenContext { OpenContext(displayName: originalName) }
}

extension Book {
    /// A chapter title saved with a place, as it is shown. Places saved by earlier builds may carry the stored
    /// copy's made-up name where the reader named a chapter after its file; that name shows as the reader names
    /// the chapter now, after the file as it was added. Only what is shown changes: the saved title stays as it was.
    public func shownChapterTitle(_ title: String) -> String {
        for file in files {
            let stored = String(file.storedName.prefix { $0 != "." })
            guard stored.count >= 32, title.contains(stored) else { continue }
            let added = file.openContext.fileName(of: URL(fileURLWithPath: file.storedName))
            return title.replacingOccurrences(of: stored, with: BookOpener.titleFromFileName(added, format: file.format))
        }
        return title
    }

    /// `shownChapterTitle(_:)` of a place's title.
    public func shownChapterTitle(of position: ReadingPosition) -> String {
        shownChapterTitle(position.chapterTitle)
    }
}

/// The shelf: book records in one JSON file, book files and covers next to it.
/// Everything lives in one folder so it can later be synced as plain files (iCloud Drive or WebDAV).
@MainActor
@Observable
public final class LibraryStore {
    public internal(set) var books: [Book] = []
    public let root: URL
    /// The status a book made by an import starts with.
    public var newBookStatus: ReadingStatus = .toRead
    /// How far the import running now has come; nil when none runs.
    public internal(set) var importProgress: ImportProgress?
    /// Books whose cover the library names but this device has not received, while their file is here: the file's
    /// own cover stands in for it, on this device only, until the named cover arrives (`StandInCovers`).
    public internal(set) var standInCovers: Set<Book.ID> = []
    /// Books whose files were already looked at for a stand-in cover since launch.
    @ObservationIgnored var standInTried: Set<Book.ID> = []
    @ObservationIgnored var standInPassRunning = false
    @ObservationIgnored var standInPassAgain = false
    /// Goes up each time covers a sync fetched land on this device, so a cover shown as its likeness or as a stand-in
    /// (its book unchanged, its name the same) is read again and the picture replaces it.
    public internal(set) var coverLandings = 0
    /// Counts imports, so progress from one that has ended does not show.
    @ObservationIgnored var importRun = 0
    /// The import running now, if any: the next one waits for it, so each checks for repeats against the books the
    /// one before added.
    @ObservationIgnored private var importTail: Task<Void, Never>?
    /// Puts a file from outside in place of a library file missing on this device when the bytes are that file's
    /// (checked by its hash); returns the book filled, or nil. Set by the app to the sync's fill, so an import of a
    /// book whose copy is not here fills that book instead of making a second one.
    @ObservationIgnored public var fillMissingFile: (@MainActor (URL) async -> Book.ID?)?
    /// Told of the books an import gave back a missing copy, by the library's hash of the file (`FileHashIndex`), so
    /// the app can show them as here and stop asking other devices for them.
    @ObservationIgnored public var filledMissingFiles: (@MainActor ([Book.ID]) async -> Void)?
    /// The hashes of the shelf's files, local copy or not, by file id (`FileHashIndex`); nil until first read.
    @ObservationIgnored var fileHashIndex: [UUID: String]?
    /// The parser generation set by a test in place of the release's own (`writesGeneration`).
    @ObservationIgnored var writtenGeneration: Int?
    /// An import names a new book and its file by the file's bytes (`ContentID`), so the same file added on several
    /// devices at once is one book. False only in tests that stand in for a build before it (random ids).
    @ObservationIgnored var idsFromContent = true

    /// Books removed on this device, and when, so a sync sends their removal. A book that is only missing
    /// (a record that could not be read, say) is not in it, and is never removed from other devices.
    public internal(set) var removedIDs: [Book.ID: Date] = [:]
    /// Goes up with every save of a change made here, not with those a sync puts on the shelf.
    @ObservationIgnored public private(set) var revision = 0
    /// The revision saved by the last explicit single action (one book's status, removal, cover or note), which a
    /// sync sends sooner than other changes (`SendDelay`); -1 when none was made.
    @ObservationIgnored public internal(set) var explicitRevision = -1
    /// The clock that dates edits, replaceable in tests.
    @ObservationIgnored var clock: () -> Date = { .now }
    /// Awaited by `setOptions` after each pass that read the file again, before the places are applied. Tests use it
    /// to save places at that exact moment rather than racing the background read; nil in the app.
    @ObservationIgnored var afterOptionsPass: ((_ pass: Int) async -> Void)?
    /// The synced parts of each book as last saved, to tell which parts an edit changed.
    @ObservationIgnored var savedParts: [Book.ID: [String: Int]] = [:]
    /// Books whose status changed automatically since the last save (`implicitStatusPart`).
    @ObservationIgnored var implicitStatus: Set<Book.ID> = []
    /// Fast `O(1)` lookup from book ID to index in `books`.
    @ObservationIgnored private var bookIndex: [Book.ID: Int] = [:]
    /// The library file was there but could not be read (an I/O error, or data protection before the first unlock).
    /// The shelf may then lack books the file holds, so the file is not written over until a read of it succeeds;
    /// the shelf is written beside it meanwhile (`library-pending.json`), and the stored books are added back then.
    public private(set) var libraryFileUnreadable = false
    /// The removals log was there but could not be read: it is not written over until a read of it succeeds.
    public private(set) var removalsFileUnreadable = false
    /// Either library file could not be read. Meanwhile no stored file or cover is deleted (a book the shelf lacks
    /// may list it), and a sync waits.
    public var storedLibraryUnreadable: Bool { libraryFileUnreadable || removalsFileUnreadable }
    /// Books removed here or on another device, newest first, kept with their files and cover until they expire
    /// (`RecentlyDeleted.swift`).
    public internal(set) var recentlyDeleted: [DeletedBook] = []
    /// How long a book removed now stays in Recently Deleted.
    public var trashRetention: TrashRetention = .standard
    /// Books put back from Recently Deleted that a sync has still to announce as back to the library.
    public internal(set) var restoredIDs: [Book.ID: Date] = [:]
    /// The places, bookmarks and notes kept for files opened only to view. Set on the app's library only: a file of
    /// those imported later takes them over (`takeOverViewerMarks`).
    @ObservationIgnored public var viewerPlaces: ViewerPlaces?
    /// The last Remove made on this device, until a shelf takes it to offer "Undo" (`takeRemoval()`).
    public internal(set) var lastRemoval: Removal?
    /// The files that first entered the library on this device (`ImportedJournal`).
    @ObservationIgnored public internal(set) var importedJournal = ImportedJournal(started: .distantPast)
    /// `library-pending.json` holds books that may not be in `library.json` yet.
    @ObservationIgnored private var pendingOnDisk = false
    @ObservationIgnored private var checkpoints: ReadingCheckpoints?

    var filesFolder: URL { root.appendingPathComponent("Files", isDirectory: true) }
    var coversFolder: URL { root.appendingPathComponent("Covers", isDirectory: true) }
    var indexURL: URL { root.appendingPathComponent("library.json") }
    private var removedURL: URL { root.appendingPathComponent("removed.json") }
    private var pendingURL: URL { root.appendingPathComponent("library-pending.json") }
    private var checkpointsURL: URL { ReadingCheckpoints.url(in: root) }

    public init(root: URL) {
        self.root = root
        try? FileManager.default.createDirectory(at: filesFolder, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: coversFolder, withIntermediateDirectories: true)
        let stored = Self.readStoredLibrary(index: indexURL, removed: removedURL, root: root)
        checkpoints = stored.checkpoints
        removedIDs = stored.removed ?? [:]
        removalsFileUnreadable = stored.removed == nil
        libraryFileUnreadable = stored.books == nil
        let pending = Self.readPending(pendingURL)
        pendingOnDisk = pending != nil
        books = Self.adding(pending ?? [], to: stored.books ?? [], removed: removedIDs, root: root)
        rebuildBookIndex()
        savedParts = Dictionary(books.map { ($0.id, Self.parts(of: $0)) }, uniquingKeysWith: { a, _ in a })
        recentlyDeleted = Self.readDeleted(in: deletedFolder)
        restoredIDs = Self.readRestored(restoredURL)
        importedJournal = readImportedJournal()
    }

    /// The books written beside the library file while it could not be read; nil when there are none.
    private static func readPending(_ url: URL) -> [Book]? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        let read = (try? ISO8601JSON.decoder.decode([Book].self, from: data)) ?? readBooks(data)
        if read == nil { keep(data, as: "library-pending-unreadable", in: root(of: url)) }
        return read.map(firstOfEachID)
    }

    private static func root(of url: URL) -> URL { url.deletingLastPathComponent() }

    /// `stored` with the books of `pending` it lacks, except those removed since. A pending book the stored ones
    /// also have keeps its stored record, and the pending file is kept aside as it was, so nothing is lost for good.
    private static func adding(_ pending: [Book], to stored: [Book], removed: [Book.ID: Date], root: URL) -> [Book] {
        guard !pending.isEmpty else { return stored }
        let known = Set(stored.map(\.id))
        if pending.contains(where: { known.contains($0.id) }), let data = try? ISO8601JSON.fastEncoder.encode(pending) {
            keep(data, as: "library-pending-overlap", in: root)
        }
        return stored + pending.filter { !known.contains($0.id) && removed[$0.id] == nil }
    }

    func rebuildBookIndex() {
        var map: [Book.ID: Int] = [:]
        map.reserveCapacity(books.count)
        // A duplicate ID keeps its first copy, as the rest of the store does.
        for index in books.indices where map[books[index].id] == nil {
            map[books[index].id] = index
        }
        bookIndex = map
    }

    func indexOfBook(_ id: Book.ID) -> Int? {
        if bookIndex.count == books.count, let idx = bookIndex[id], books.indices.contains(idx), books[idx].id == id {
            return idx
        }
        rebuildBookIndex()
        return bookIndex[id]
    }

    /// The book's place on the shelf, like `indexOfBook`, but an id that is not on the shelf costs no rebuild of the
    /// index while the index is whole: an import asks this for every new file.
    func shelfIndex(of id: Book.ID) -> Int? {
        guard bookIndex.count == books.count else { return indexOfBook(id) }
        guard let idx = bookIndex[id] else { return nil }
        return books.indices.contains(idx) && books[idx].id == id ? idx : indexOfBook(id)
    }

    /// A digest of each part of a book that sync dates by its edits.
    static func parts(of book: Book) -> [String: Int] {
        [BookPart.meta.rawValue: book.syncMeta.hashValue, BookPart.layout.rawValue: book.syncLayout.hashValue,
         BookPart.status.rawValue: book.syncStatus.hashValue, BookPart.replacements.rawValue: book.replacements.hashValue,
         coverPart: book.coverName.hashValue]
    }

    /// The part of `Book.edited` that tells the status was last set here automatically (To read or Paused turned
    /// Reading by reading), dated like the status: an explicit status set elsewhere beats it. Any other status change
    /// here takes it away.
    nonisolated public static let implicitStatusPart = "status.implicit"

    /// Whether the book's status was last set here automatically, by reading (`implicitStatusPart`).
    nonisolated public static func statusIsImplicit(_ book: Book) -> Bool {
        guard book.status == .reading, let implicit = book.edited[implicitStatusPart] else { return false }
        return implicit == book.edited[BookPart.status.rawValue]
    }

    /// The part of `Book.edited` that dates the cover picture alone: only a cover chosen here dates it, never one a
    /// sync put on the shelf or kept there while a new one is on its way.
    nonisolated public static let coverPart = "cover"

    /// The books and the removals of the library files, each nil when its file is there but its bytes cannot be
    /// read; a file that is not there is empty.
    private static func readStoredLibrary(index: URL, removed: URL, root: URL) -> (books: [Book]?, removed: [Book.ID: Date]?, checkpoints: ReadingCheckpoints?) {
        let fm = FileManager.default
        var checkpoints: ReadingCheckpoints?
        var books: [Book]? = []
        if fm.fileExists(atPath: index.path) {
            books = (try? Data(contentsOf: index)).flatMap { data in
                let strict = try? ISO8601JSON.decoder.decode([Book].self, from: data)
                let read = strict ?? readBooks(data) ?? []
                // A repeated ID (from a hand-merged file, say) keeps its first record, so lookups stay on the fast index.
                var first = firstOfEachID(read)
                // Some or all records could not be read, or later copies of an ID were dropped: the file as it was is
                // kept, so the next save loses nothing for good.
                if strict == nil { keep(data, as: "library-unreadable", in: root) }
                if first.count < read.count { keep(data, as: "library-duplicates", in: root) }
                // A protected checkpoint is part of the saved shelf; the existing pending-library recovery waits for both.
                do { checkpoints = try ReadingCheckpoints.read(in: root, for: data) } catch { return nil }
                checkpoints?.restore(into: &first)
                return first
            }
        }
        var removals: [Book.ID: Date]? = [:]
        if fm.fileExists(atPath: removed.path) {
            removals = (try? Data(contentsOf: removed)).map { data in
                var found: [Book.ID: Date] = [:]
                guard let read = try? ISO8601JSON.decoder.decode([String: Date].self, from: data) else { return found }
                let oldest = Date.now.addingTimeInterval(-SyncEngine.tombstoneLifetime)
                for (key, date) in read where date > oldest { if let id = UUID(uuidString: key) { found[id] = date } }
                return found
            }
        }
        return (books, removals, checkpoints)
    }

    /// After a library file could not be read, reads it again. Once the removals log reads, its removals are added
    /// to those made since; once the library file reads, the books the shelf lacks are added back as they were
    /// stored (not dated as edits made here), except those removed since.
    private func recoverStoredLibrary() {
        guard storedLibraryUnreadable else { return }
        let read = Self.readStoredLibrary(index: indexURL, removed: removedURL, root: root)
        if removalsFileUnreadable, let storedRemovals = read.removed {
            removalsFileUnreadable = false
            var log = removedIDs
            for (id, date) in storedRemovals where indexOfBook(id) == nil { log[id] = max(log[id] ?? date, date) }
            removedIDs = log
            saveRemovals()
        }
        if libraryFileUnreadable, let storedBooks = read.books {
            libraryFileUnreadable = false
            checkpoints = read.checkpoints
            // A book saved here and gone from the shelf since (removed, its removal not logged yet) stays gone.
            for book in storedBooks where indexOfBook(book.id) == nil && removedIDs[book.id] == nil && savedParts[book.id] == nil {
                books.append(book)
                savedParts[book.id] = Self.parts(of: book)
                rebuildBookIndex()
            }
        }
    }

    /// Reads the library files again after one could not be read, and writes the books kept beside them meanwhile
    /// into the library file once it reads. True once both read. A sync calls it first and waits while it is false.
    @discardableResult
    public func retryStoredLibrary() -> Bool {
        guard storedLibraryUnreadable else { return true }
        let libraryWasUnreadable = libraryFileUnreadable
        recoverStoredLibrary()
        if libraryWasUnreadable, !libraryFileUnreadable { writeLibrary() }
        // The imported-files journal starts from the whole shelf once it reads.
        if !storedLibraryUnreadable { loadImportedJournal() }
        return !storedLibraryUnreadable
    }

    /// Writes the shelf to the library file, or beside it while that cannot be read. Once the library file holds
    /// the shelf, the books kept beside it are in it, and that copy goes. False when the shelf could not be written.
    @discardableResult
    private func writeLibrary() -> Bool {
        shelfUnwritten = true
        guard let data = try? ISO8601JSON.fastEncoder.encode(books) else { return false }
        if libraryFileUnreadable {
            guard (try? data.write(to: pendingURL, options: .atomic)) != nil else { return false }
            pendingOnDisk = true
            shelfUnwritten = false
            return true
        }
        // If the requested shelf is already the checkpoint's base, dropping the checkpoint commits it.
        // Otherwise replace the shelf first: a crash before cleanup leaves a checkpoint with the wrong digest.
        if let checkpoints, SHA256Hex.of(data) == checkpoints.shelf,
           FileManager.default.fileExists(atPath: checkpointsURL.path) {
            guard (try? FileManager.default.removeItem(at: checkpointsURL)) != nil else { return false }
        }
        guard (try? data.write(to: indexURL, options: .atomic)) != nil else { return false }
        if checkpoints != nil {
            try? FileManager.default.removeItem(at: checkpointsURL)
            checkpoints = nil
        }
        if pendingOnDisk {
            try? FileManager.default.removeItem(at: pendingURL)
            pendingOnDisk = false
        }
        shelfUnwritten = false
        return true
    }

    /// The last write of the shelf failed: the books here differ from the library file until a write succeeds.
    private var shelfUnwritten = false

    /// A backup of the canonical index must include the latest places.
    func flushReadingCheckpoints() -> Bool { checkpoints == nil || writeLibrary() }

    /// Writes the shelf again when its last write failed. True once the library file holds the shelf. A sync calls
    /// it first and stops while it is false, so books it brought earlier are on disk before it counts as done.
    @discardableResult
    public func retryUnwrittenShelf() -> Bool {
        guard shelfUnwritten else { return true }
        return writeLibrary()
    }

    /// Writes a library file as it was read next to it, under a name that says why and when.
    private static func keep(_ data: Data, as name: String, in root: URL) {
        let kept = root.appendingPathComponent("\(name)-\(Int(Date.now.timeIntervalSince1970)).json")
        try? data.write(to: kept, options: .atomic)
    }

    /// The books with each ID kept once, at its first record.
    static func firstOfEachID(_ books: [Book]) -> [Book] {
        var seen: Set<Book.ID> = []
        return books.filter { seen.insert($0.id).inserted }
    }

    /// The books of a library file. A record that cannot be read is left out rather than losing them all.
    static func readBooks(_ data: Data) -> [Book]? {
        guard let items = try? ISO8601JSON.decoder.decode([Lossy].self, from: data) else { return nil }
        return items.compactMap(\.book)
    }

    private struct Lossy: Decodable {
        let book: Book?
        init(from decoder: Decoder) throws { book = try? Book(from: decoder) }
    }

    /// The default library folder inside the app's storage folder: Application Support, Caches on tvOS.
    public static func defaultRoot() -> URL {
        StorageFolder.base.appendingPathComponent("Library", isDirectory: true)
    }

    /// Writes the library. Parts of books changed since the last save are dated now, and books gone since
    /// then are logged as removed, except for the books in `remote`, which a sync changed or removed. False when the
    /// shelf could not be written.
    @discardableResult
    func save(modified: Set<Book.ID>? = nil, skipPartCheck: Bool = false, remote: Set<Book.ID> = []) -> Bool {
        // A library file that could not be read is never replaced by a shelf that may lack books: the shelf goes
        // beside it until a read succeeds, and the stored books are added back then.
        recoverStoredLibrary()
        if skipPartCheck, let modified, !modified.isEmpty, remote.isEmpty, savedParts.count == books.count {
            revision += 1
            return writeLibrary()
        }
        let now = clock()
        var local = false
        if let modified, savedParts.count == books.count, bookIndex.count == books.count {
            var removalsChanged = false
            for id in modified {
                guard let index = indexOfBook(id) else { continue }
                let parts = Self.parts(of: books[index])
                if !remote.contains(id) {
                    let before = savedParts[id]
                    for (part, hash) in parts where before?[part] != hash {
                        books[index].edited[part] = now
                        if part == BookPart.status.rawValue { books[index].edited[Self.implicitStatusPart] = implicitStatus.contains(id) ? now : nil }
                        local = true
                    }
                }
                savedParts[id] = parts
                if removedIDs[id] != nil {
                    removedIDs[id] = nil
                    removalsChanged = true
                }
            }
            if removalsChanged { saveRemovals() }
        } else {
            rebuildBookIndex()
            var current: [Book.ID: [String: Int]] = [:]
            current.reserveCapacity(books.count)
            for index in books.indices {
                let id = books[index].id
                if let modified, !modified.contains(id), let existing = savedParts[id] {
                    current[id] = existing
                    continue
                }
                let parts = Self.parts(of: books[index])
                current[id] = parts
                guard !remote.contains(id) else { continue }
                let before = savedParts[id]
                for (part, hash) in parts where before?[part] != hash {
                    books[index].edited[part] = now
                    if part == BookPart.status.rawValue { books[index].edited[Self.implicitStatusPart] = implicitStatus.contains(id) ? now : nil }
                    local = true
                }
            }
            var log = removedIDs
            for id in savedParts.keys where current[id] == nil && !remote.contains(id) { log[id] = now }
            for id in current.keys where log[id] != nil { log[id] = nil }
            savedParts = current
            if log != removedIDs {
                removedIDs = log
                saveRemovals()
            }
        }
        implicitStatus.removeAll()
        if local || remote.isEmpty { revision += 1 }
        return writeLibrary()
    }

    func saveRemovals() {
        guard !removalsFileUnreadable else { return }
        let entries = Dictionary(removedIDs.map { ($0.key.uuidString, $0.value) }, uniquingKeysWith: { a, _ in a })
        if let data = try? ISO8601JSON.sortedEncoder.encode(entries) { try? data.write(to: removedURL, options: .atomic) }
    }

    /// Drops removals the sync folder now holds.
    func forgetRemovals(_ ids: some Sequence<Book.ID>) {
        var log = removedIDs
        for id in ids { log[id] = nil }
        guard log != removedIDs else { return }
        removedIDs = log
        saveRemovals()
    }

    public func book(_ id: Book.ID) -> Book? {
        guard let index = indexOfBook(id) else { return nil }
        return books[index]
    }

    public func fileURL(_ file: BookFile) -> URL { filesFolder.appendingPathComponent(file.storedName) }

    /// The book's cover file: the large one.
    public func coverURL(for book: Book) -> URL? { coverURL(for: book, size: .large) }

    /// Where the book's cover of this size lives. A small or medium one of a cover made before there were
    /// three sizes may not exist yet: `preparedThumbnail` makes it.
    public func coverURL(for book: Book, size: CoverSize) -> URL? {
        book.coverName.map { Self.coverURL(size, ofCover: coversFolder.appendingPathComponent($0)) }
    }

    // MARK: Import

    struct Inspected: Sendable {
        var source: URL
        var name: String
        var format: BookFormat
        var metadata: BookMetadata
        var chapterCount: Int
        var automatic: Bool
        /// The cover in every size, made from the file's picture.
        var covers: [CoverSize: Data]
        var coverPrint: UInt64?
        /// The ThumbHash of the cover, worked out with the sizes.
        var coverThumb: String? = nil
    }

    /// What a picker handed over, ready to import: a folder gives the importable files inside it, a file stays as it
    /// is. A folder is told by the item itself, not by how it was picked.
    public nonisolated static func importItems(_ items: [URL]) -> (files: [URL], folders: [URL]) {
        var files: [URL] = []
        var folders: [URL] = []
        for item in items {
            let isFolder = SecurityScopedAccess.withAccess(to: item) {
                (try? item.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true
            }
            if isFolder {
                folders.append(item)
                files += bookFiles(inFolder: item)
            } else {
                files.append(item)
            }
        }
        return (files, folders)
    }

    /// Lists the importable files of a folder, books and archives of books, recursively, in natural name order.
    public nonisolated static func bookFiles(inFolder folder: URL) -> [URL] {
        SecurityScopedAccess.withAccess(to: folder) {
            guard let walker = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) else { return [] }
            var found: [URL] = []
            for case let url as URL in walker where isImportable(fileName: url.lastPathComponent) { found.append(url) }
            return found.sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
        }
    }

    private struct StagedImportItem: Sendable {
        enum Outcome: Sendable {
            case staged(item: Inspected, fileID: UUID, storedName: String, byteCount: Int, bookID: UUID, coverWritten: Bool)
            case skipped(ImportReport.Skip)
            /// Its bytes are a shelf file whose copy is here: not copied at all.
            case held(ImportReport.Present)
        }
        var outcome: Outcome
        /// A file given to the import that could not be copied into the library.
        var notCopied: URL?
    }

    /// Incremental in-memory index so importing `M` books into an `N`-book library runs in `O(N + M)`.
    private struct ShelfMatchIndex {
        struct PatternKey: Hashable {
            var stem: String
            var arity: Int
        }

        private var byIdentifier: [String: [Book.ID]] = [:]
        private var byMatchKey: [String: [Book.ID]] = [:]
        private var byPattern: [PatternKey: [Book.ID]] = [:]
        private var byTitleOnly: [String: [Book.ID]] = [:]
        private var byAuthorCover: [String: [Book.ID]] = [:]
        private var byCoverByte: [UInt16: [Book.ID]] = [:]
        private var authorKeys: [Book.ID: String] = [:]
        private var filePatterns: [Book.ID: [(stem: String, numbers: [Int])]] = [:]

        init(books: [Book]) {
            for book in books where !book.apart {
                insert(book)
            }
        }

        mutating func insert(_ book: Book) {
            guard !book.apart else { return }
            let id = book.id
            for ident in Set(book.identifiers) {
                byIdentifier[ident, default: []].append(id)
            }
            let matchKey = book.matchKey
            if !matchKey.hasPrefix("|") {
                byMatchKey[matchKey, default: []].append(id)
            }
            let writer = BookMatcher.key(title: "", author: book.author)
            authorKeys[id] = writer
            let patterns = book.files.compactMap { LibraryStore.namePattern($0.originalName) }
            filePatterns[id] = patterns
            var seenPatternKeys: Set<PatternKey> = []
            for p in patterns {
                let pk = PatternKey(stem: p.stem, arity: p.numbers.count)
                if seenPatternKeys.insert(pk).inserted {
                    byPattern[pk, default: []].append(id)
                }
            }
            let titleOnly = BookMatcher.key(title: book.title, author: "")
            if !titleOnly.hasPrefix("|") {
                byTitleOnly[titleOnly, default: []].append(id)
            }
            if let print = book.coverPrint, LibraryStore.isDistinct(print) {
                byAuthorCover[writer, default: []].append(id)
                for slot in 0..<8 {
                    let byte = UInt16((print >> (slot * 8)) & 0xFF)
                    let key = (UInt16(slot) << 8) | byte
                    byCoverByte[key, default: []].append(id)
                }
            }
        }

        mutating func updateAttached(_ book: Book) {
            guard !book.apart else { return }
            let id = book.id
            for ident in Set(book.identifiers) {
                if byIdentifier[ident]?.contains(id) != true {
                    byIdentifier[ident, default: []].append(id)
                }
            }
            let patterns = book.files.compactMap { LibraryStore.namePattern($0.originalName) }
            filePatterns[id] = patterns
            for p in patterns {
                let pk = PatternKey(stem: p.stem, arity: p.numbers.count)
                if byPattern[pk]?.contains(id) != true {
                    byPattern[pk, default: []].append(id)
                }
            }
        }

        func match(title: String, author: String, identifiers: [String], fileName: String,
                   coverPrint: UInt64?, kind: BookKind?, books: [Book], indexOf: (Book.ID) -> Int?) -> BookMatch? {
            func eligible(_ id: Book.ID) -> (index: Int, book: Book)? {
                guard let idx = indexOf(id), books.indices.contains(idx) else { return nil }
                let b = books[idx]
                guard !b.apart, kind.map(b.takes) ?? true else { return nil }
                return (idx, b)
            }

            if !identifiers.isEmpty {
                var bestIndex = Int.max
                var bestID: Book.ID?
                for ident in identifiers {
                    for id in byIdentifier[ident] ?? [] {
                        guard let (idx, _) = eligible(id), idx < bestIndex else { continue }
                        bestIndex = idx
                        bestID = id
                    }
                }
                if let bestID { return BookMatch(book: bestID, reason: .identifier, sure: true) }
            }

            let key = BookMatcher.key(title: title, author: author)
            if !key.hasPrefix("|") {
                var bestIndex = Int.max
                var bestID: Book.ID?
                for id in byMatchKey[key] ?? [] {
                    guard let (idx, _) = eligible(id), idx < bestIndex else { continue }
                    bestIndex = idx
                    bestID = id
                }
                if let bestID { return BookMatch(book: bestID, reason: .title, sure: true) }
            }

            let writer = BookMatcher.key(title: "", author: author)
            func sameAuthor(_ id: Book.ID, _ book: Book) -> Bool {
                if writer == "|" || book.author.isEmpty { return true }
                return (authorKeys[id] ?? BookMatcher.key(title: "", author: book.author)) == writer
            }

            if let name = LibraryStore.namePattern(fileName) {
                let pk = PatternKey(stem: name.stem, arity: name.numbers.count)
                if let candidates = byPattern[pk], !candidates.isEmpty {
                    let ordered = candidates.compactMap { eligible($0) }.sorted { $0.index < $1.index }
                    var unsure: Book.ID?
                    for (_, book) in ordered where sameAuthor(book.id, book) {
                        let patterns = filePatterns[book.id] ?? book.files.compactMap { LibraryStore.namePattern($0.originalName) }
                        let found = patterns.compactMap { LibraryStore.continues(name, after: $0) }
                        if found.contains(true) { return BookMatch(book: book.id, reason: .pattern, sure: true) }
                        if unsure == nil, !found.isEmpty { unsure = book.id }
                    }
                    if let unsure { return BookMatch(book: unsure, reason: .pattern, sure: false) }
                }
            }

            let titleOnly = BookMatcher.key(title: title, author: "")
            if !titleOnly.hasPrefix("|"), let candidates = byTitleOnly[titleOnly] {
                var bestIndex = Int.max
                var bestID: Book.ID?
                for id in candidates {
                    guard let (idx, book) = eligible(id), idx < bestIndex, book.author.isEmpty || author.isEmpty else { continue }
                    bestIndex = idx
                    bestID = id
                }
                if let bestID { return BookMatch(book: bestID, reason: .title, sure: false) }
            }

            if let coverPrint, LibraryStore.isDistinct(coverPrint) {
                var candidateIDs: Set<Book.ID> = []
                if writer != "|" {
                    if let same = byAuthorCover[writer] { candidateIDs.formUnion(same) }
                    if let empty = byAuthorCover["|"] { candidateIDs.formUnion(empty) }
                } else {
                    // Two 64-bit prints at Hamming distance <= 6 must share at least two exact 8-bit bytes.
                    for slot in 0..<8 {
                        let byte = UInt16((coverPrint >> (slot * 8)) & 0xFF)
                        let bKey = (UInt16(slot) << 8) | byte
                        if let ids = byCoverByte[bKey] { candidateIDs.formUnion(ids) }
                    }
                }
                var bestIndex = Int.max
                var bestID: Book.ID?
                for id in candidateIDs {
                    guard let (idx, book) = eligible(id), idx < bestIndex,
                          sameAuthor(id, book),
                          let bp = book.coverPrint, LibraryStore.isDistinct(bp),
                          (bp ^ coverPrint).nonzeroBitCount <= 6 else { continue }
                    bestIndex = idx
                    bestID = id
                }
                if let bestID { return BookMatch(book: bestID, reason: .cover, sure: false) }
            }

            return nil
        }
    }

    /// Copies files into the library, optionally grouping them with matching books; archives are unpacked.
    /// Progress is published in `importProgress`; imports run one after another.
    @discardableResult
    public func importFiles(_ urls: [URL], grouping: Bool?, skipDeleted: Bool = false) async -> ImportReport {
        // Taking a place in the queue and joining it is one step, with nothing awaited in between.
        let previous = importTail
        let (running, ended) = AsyncStream<Void>.makeStream()
        importTail = Task { for await _ in running {} }
        defer { ended.finish() }
        await previous?.value
        var report = ImportReport()
        importRun += 1
        let run = importRun
        let sink = ImportProgressSink { [weak self] progress in
            Task { @MainActor in
                guard let self, self.importRun == run else { return }
                self.importProgress = progress
            }
        }
        defer {
            // Progress still on its way from this import is dropped by the new count.
            if importRun == run {
                importRun += 1
                importProgress = nil
            }
        }
        removeUnfinishedCopies()
        let workspace = FileManager.default.temporaryDirectory.appendingPathComponent("Import-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: workspace) }
        let hasArchives = urls.contains { ArchiveKind(fileName: $0.lastPathComponent) != nil }
        let (candidates, archiveSkips, archivesNotCopied) = await Task.detached(priority: .userInitiated) {
            hasArchives ? Self.expand(urls, workspace: workspace, progress: sink)
                        : (urls.map { ImportCandidate(url: $0, name: $0.lastPathComponent, unpacked: false) }, [], [])
        }.value
        for skip in archiveSkips { report.skip(skip) }
        report.notCopied += archivesNotCopied
        let filesFolder = self.filesFolder
        let coversFolder = self.coversFolder
        let generation = writesGeneration
        // A new book and its file are named by the file's bytes (`ContentID`): each file is hashed before it is copied,
        // and the copy and its cover are written once under those names. A name the library uses already (a book here or
        // in Recently Deleted, or one of their files) is never written over: that copy is staged under names of its own,
        // as before content ids, and the import sorts it out by its hash.
        let fromContent = idsFromContent
        let takenBooks: Set<Book.ID> = fromContent ? Set(books.map(\.id)).union(recentlyDeleted.map(\.id)) : []
        let takenFiles: Set<String> = fromContent
            ? Set(books.flatMap { $0.files.map(\.storedName) }).union(recentlyDeleted.flatMap { $0.book.files.map(\.storedName) }) : []
        // The shelf as the import starts, to tell a file whose bytes a book holds here before it is copied (a full disk
        // then still answers "already there").
        let shelf = fromContent ? books : []
        let shelfByHash = fromContent ? shelfFilesByHash() : [:]
        let (staged, stagedHashes) = await Task.detached(priority: .userInitiated) { () -> ([StagedImportItem], [Int: String]) in
            let inspected = await Self.inspectAll(candidates, progress: sink, start: hasArchives ? 0.5 : 0, generation: generation)
            let fm = FileManager.default
            // Each file is hashed where it is, a few at once, its size and date read first: its copy is named by the hash
            // only when it has the same ones (a file still being written changes them).
            var books: [(Int, URL)] = []
            if fromContent {
                for (index, inspection) in inspected.enumerated() { if case .book = inspection { books.append((index, candidates[index].url)) } }
            }
            let sources = await Self.concurrently(books) { url -> (sha: String, stamp: FileStamp)? in
                guard let stamp = FileStamp.of(url), let sha = ContentHash.of(url) else { return nil }
                return (sha, stamp)
            }
            // The shelf's book and file a hash names, by the library's hash or the content id; only built when needed.
            var shelfFiles: [UUID: (book: Book.ID, title: String, file: BookFile)]?
            func heldHere(_ sha: String, name: String) -> ImportReport.Present? {
                if shelfFiles == nil {
                    var map: [UUID: (book: Book.ID, title: String, file: BookFile)] = [:]
                    for book in shelf { for file in book.files where map[file.id] == nil { map[file.id] = (book.id, book.title, file) } }
                    shelfFiles = map
                }
                let named: (book: Book.ID, file: UUID)
                if let known = shelfByHash[sha] {
                    named = known
                } else {
                    let book = ContentID.book(sha: sha)
                    named = (book, ContentID.file(sha: sha, book: book))
                }
                // A copy here of the size the library names for it; a book without its bytes here is filled later.
                guard let held = shelfFiles?[named.file], held.book == named.book,
                      let size = (try? fm.attributesOfItem(atPath: filesFolder.appendingPathComponent(held.file.storedName).path))?[.size] as? Int,
                      size == held.file.byteCount else { return nil }
                return ImportReport.Present(fileName: name, book: held.book, title: held.title)
            }
            var out: [StagedImportItem] = []
            var hashes: [Int: String] = [:]
            var claimed: Set<Book.ID> = []
            out.reserveCapacity(candidates.count)
            for (index, (candidate, inspection)) in zip(candidates, inspected).enumerated() {
                let item: Inspected
                switch inspection {
                case .book(let found): item = found
                case .refused(let skip):
                    out.append(StagedImportItem(outcome: .skipped(skip)))
                    continue
                }
                if let source = sources[index], let held = heldHere(source.sha, name: item.name) {
                    out.append(StagedImportItem(outcome: .held(held)))
                    continue
                }
                var fileID = UUID()
                var bookID = UUID()
                var named: (sha: String, stamp: FileStamp)?
                if let source = sources[index] {
                    // A cover left under this book's id was one of a book of these bytes: the same cover, written over.
                    let book = ContentID.book(sha: source.sha), file = ContentID.file(sha: source.sha, book: book)
                    if !takenBooks.contains(book), !claimed.contains(book),
                       !takenFiles.contains("\(file.uuidString).\(item.format.fileExtension)") {
                        (fileID, bookID, named) = (file, book, source)
                        claimed.insert(book)
                    }
                }
                var stored = "\(fileID.uuidString).\(item.format.fileExtension)"
                var destination = filesFolder.appendingPathComponent(stored)
                // The copy is written under a name of its own and only then given its name, so an import stopped halfway
                // (the app killed, a share gone) never leaves part of a file under a name a book may list.
                func copy() -> Bool {
                    guard !fm.fileExists(atPath: destination.path) else { return false }
                    let part = filesFolder.appendingPathComponent(".\(UUID().uuidString)\(Self.importingSuffix)")
                    return SecurityScopedAccess.withAccess(to: candidate.url) { () -> Bool in
                        do {
                            if candidate.unpacked {
                                try fm.moveItem(at: candidate.url, to: part)
                            } else {
                                try fm.copyItem(at: candidate.url, to: part)
                            }
                        } catch {
                            try? fm.removeItem(at: part)
                            return false
                        }
                        do {
                            try fm.moveItem(at: part, to: destination)
                            return true
                        } catch {
                            if candidate.unpacked { try? fm.moveItem(at: part, to: candidate.url) } else { try? fm.removeItem(at: part) }
                            return false
                        }
                    }
                }
                /// Staged under names of its own after all: its hash is taken later, as for any such copy.
                func unname() {
                    claimed.remove(bookID)
                    (fileID, bookID, named) = (UUID(), UUID(), nil)
                    stored = "\(fileID.uuidString).\(item.format.fileExtension)"
                    destination = filesFolder.appendingPathComponent(stored)
                }
                var copied = copy()
                // A file left under that name by no book stays as it is: this copy takes names of its own.
                if !copied, named != nil, fm.fileExists(atPath: destination.path) {
                    unname()
                    copied = copy()
                }
                guard copied else {
                    if named != nil { claimed.remove(bookID) }
                    out.append(StagedImportItem(outcome: .skipped(.init(name: item.name, reason: .unreadable, message: nil)),
                                                notCopied: candidate.unpacked ? candidate.archive : candidate.url))
                    continue
                }
                // A copy keeps the file's size and date: the same as before the file was hashed, nothing wrote to it in
                // between, and the copy holds the bytes hashed. Otherwise it is not named by them.
                let attributes = try? fm.attributesOfItem(atPath: destination.path)
                let size = attributes?[.size] as? Int ?? 0
                if let source = named {
                    let stamp = (attributes?[.modificationDate] as? Date).map { FileStamp(size: size, modified: $0) }
                    if candidate.unpacked || stamp == source.stamp {
                        hashes[out.count] = source.sha
                    } else {
                        let at = destination
                        unname()
                        guard (try? fm.moveItem(at: at, to: destination)) != nil else {
                            try? fm.removeItem(at: at)
                            out.append(StagedImportItem(outcome: .skipped(.init(name: item.name, reason: .unreadable, message: nil)),
                                                        notCopied: candidate.unpacked ? candidate.archive : candidate.url))
                            continue
                        }
                    }
                }
                let coverWritten = !item.covers.isEmpty && Self.writeCover(item.covers, named: "\(bookID.uuidString).jpg", in: coversFolder)
                out.append(StagedImportItem(outcome: .staged(
                    item: item,
                    fileID: fileID,
                    storedName: stored,
                    byteCount: size,
                    bookID: bookID,
                    coverWritten: coverWritten
                )))
            }
            return (out, hashes)
        }.value

        // Import only adds what is not there yet: a file whose bytes a library book already holds is skipped.
        // Every file is hashed, as its hash names the new book (`ContentID`); a build before that hashed only files
        // that share a size with a library file or with another file of this import.
        let hashes = await contentHashes(of: staged, withDeleted: skipDeleted, all: fromContent, known: stagedHashes)
        // One book per file content: a file the library holds already, by the hash it names for each of its files,
        // is never a second book, whether or not this device has that book's copy. A copy missing here is filled
        // from it; otherwise the file is already there.
        var present: [Int: Book.ID] = [:]
        var filled: [Book.ID] = []
        let byHash = shelfFilesByHash()
        for (offset, hash) in hashes.sorted(by: { $0.key < $1.key }) {
            guard case .staged(_, _, let stored, _, _, _) = staged[offset].outcome, let held = shelfFile(withHash: hash, in: byHash),
                  let file = book(held.book)?.files.first(where: { $0.id == held.file }) else { continue }
            if !hasLocalFile(file), placeHeldCopy(filesFolder.appendingPathComponent(stored), as: file, sha: hash) { filled.append(held.book) }
            present[offset] = held.book
        }
        // A file whose bytes may be a library file missing here, by a hash not known yet on this device: the sync
        // checks it (`fillMissingFile`), and the book gets its copy back, not a second card.
        if let fill = fillMissingFile {
            let missing = Set(books.flatMap(\.files).filter { !hasLocalFile($0) && knownFileHashes[$0.id] == nil }.map(\.byteCount))
            for (offset, entry) in staged.enumerated() where present[offset] == nil {
                guard !missing.isEmpty, case .staged(_, _, let stored, let size, _, _) = entry.outcome, missing.contains(size),
                      let id = await fill(filesFolder.appendingPathComponent(stored)) else { continue }
                present[offset] = id
            }
        }
        var deleted: [Int: Book.ID] = [:]
        var asked: [Int: (hash: String, size: Int, format: BookFormat)] = [:]
        for (offset, hash) in hashes where present[offset] == nil {
            guard case .staged(let item, _, _, let size, _, _) = staged[offset].outcome else { continue }
            asked[offset] = (hash, size, item.format)
        }
        present.merge(await books(withContentHashes: asked)) { old, _ in old }
        if skipDeleted {
            for (offset, item) in asked.sorted(by: { $0.key < $1.key }) where present[offset] == nil {
                if let id = await deletedBook(withContentHash: item.hash, size: item.size, format: item.format) { deleted[offset] = id }
            }
        }
        /// Added by hand: a book in Recently Deleted named before content ids (its ids are not the bytes'), found by
        /// the bytes of its file, and the file. It comes back as Restore puts it back, with its own ids.
        var restoringByHash: [Int: (book: Book.ID, file: UUID)] = [:]
        if !skipDeleted {
            for (offset, item) in asked.sorted(by: { $0.key < $1.key }) where present[offset] == nil {
                guard !recentlyDeleted.contains(where: { $0.id == ContentID.book(sha: item.hash) }),
                      let found = await deletedFile(withContentHash: item.hash, size: item.size, format: item.format),
                      shelfIndex(of: found.book) == nil else { continue }
                restoringByHash[offset] = found
            }
        }
        /// Files of this import that went in, by hash: a second copy in the same import is skipped too.
        var importedNow: [String: Book.ID] = [:]
        /// Books in Recently Deleted that a file added by hand brings back, by the file's hash.
        var restoring: [String: Book.ID] = [:]
        /// Their staged copies, by book: two files (two volumes of one book) may bring back the same book.
        var restoringStaged: [Book.ID: [(sha: String, stored: String, file: UUID)]] = [:]
        var restoredChanged = false

        var joined: [(file: UUID, book: Book.ID)] = []
        var importedFiles: [UUID] = []
        var takenIn: [(file: UUID, stored: String, hash: String?)] = []
        /// How many chapters each book that takes a file had before this import, for the status after it.
        var chaptersBefore: [Book.ID: Int] = [:]
        var modifiedIDs: Set<Book.ID> = []
        rebuildBookIndex()
        var matchIndex = ShelfMatchIndex(books: books)
        let now = clock()
        for (offset, entry) in staged.enumerated() {
            // One clock read, but each item a millisecond later, so a batch keeps its import order by date.
            let added = now.addingTimeInterval(Double(offset) * 0.001)
            let item: Inspected
            let fileID: UUID
            let stored: String
            let size: Int
            let bookID: UUID
            let coverWritten: Bool
            switch entry.outcome {
            case .skipped(let skip):
                report.skip(skip)
                if let url = entry.notCopied { report.notCopied.append(url) }
                continue
            case .held(let present):
                report.alreadyThere.append(present)
                continue
            case .staged(let i, let fID, let sName, let bCount, let bID, let cWritten):
                item = i
                fileID = fID
                stored = sName
                size = bCount
                bookID = bID
                coverWritten = cWritten
            }
            let hash = hashes[offset]
            // Staged under a book's own names (`ContentID`) that a sync put on the shelf since: its copy or cover there
            // is that book's, never removed as a leftover of this import.
            func stagedIsShelfs(_ name: String, cover: Bool) -> Bool {
                guard let index = shelfIndex(of: bookID) else { return false }
                return cover ? books[index].coverName == name : books[index].files.contains { $0.storedName == name }
            }
            func dropStagedFile() {
                if !stagedIsShelfs(stored, cover: false) { try? FileManager.default.removeItem(at: filesFolder.appendingPathComponent(stored)) }
            }
            func dropStagedCover() {
                let name = "\(bookID.uuidString).jpg"
                if coverWritten, !stagedIsShelfs(name, cover: true) { removeCover(named: name) }
            }
            if let holder = present[offset] ?? hash.flatMap({ importedNow[$0] }), let holding = self.book(holder) {
                dropStagedFile()
                dropStagedCover()
                report.alreadyThere.append(.init(fileName: item.name, book: holder, title: holding.title))
                continue
            }
            if let removed = deleted[offset] {
                dropStagedFile()
                dropStagedCover()
                let title = recentlyDeleted.first { $0.id == removed }?.book.title ?? item.name
                report.inRecentlyDeleted.append(.init(fileName: item.name, book: removed, title: title))
                continue
            }
            if let hash, let id = restoring[hash] {
                // A second copy of a book put back from Recently Deleted by this import.
                dropStagedFile()
                dropStagedCover()
                let title = recentlyDeleted.first { $0.id == id }?.book.title ?? item.metadata.title
                report.alreadyThere.append(.init(fileName: item.name, book: id, title: title))
                continue
            }
            if let hash, let old = restoringByHash[offset] {
                // Added by hand again: a book from before content ids comes back from Recently Deleted, as below.
                if restoringStaged[old.book] == nil { report.added += 1 }
                restoringStaged[old.book, default: []].append((hash, stored, old.file))
                dropStagedCover()
                restoring[hash] = old.book
                importedNow[hash] = old.book
                continue
            }
            let found = matchIndex.match(
                title: item.metadata.title,
                author: item.metadata.author,
                identifiers: item.metadata.identifiers,
                fileName: item.name,
                coverPrint: item.coverPrint,
                kind: item.format.kind,
                books: books,
                indexOf: { self.bookIndex[$0] }
            )
            /// The file as it goes in, under `id` stored as `name`.
            func bookFile(_ id: UUID, _ name: String) -> BookFile {
                BookFile(id: id, originalName: item.name, storedName: name, format: item.format, chapterCount: item.chapterCount,
                         byteCount: size, added: added, options: OpenOptions().with(model: item.format.isPaged ? 0 : writesGeneration),
                         automatic: item.automatic)
            }
            if let found, found.sure, grouping == true, let index = indexOfBook(found.book) {
                dropStagedCover()
                // Named by its bytes in this book, so the same file joined to it on two devices is one file.
                var ids = (book: bookID, file: fileID, stored: stored)
                if fromContent, let hash {
                    guard let named = contentIDs(sha: hash, stagedFile: fileID, stored: stored, format: item.format, stagedBook: bookID,
                                                 into: found.book) else {
                        report.alreadyThere.append(.init(fileName: item.name, book: found.book, title: books[index].title))
                        importedNow[hash] = found.book
                        continue
                    }
                    ids = named
                }
                let file = bookFile(ids.file, ids.stored)
                importedFiles.append(file.id)
                takenIn.append((file.id, file.storedName, hash))
                if chaptersBefore[found.book] == nil { chaptersBefore[found.book] = books[index].chapterCount }
                attach(file, toBookAt: index, identifiers: item.metadata.identifiers)
                if books[index].series == nil, let series = item.metadata.series {
                    books[index].series = series
                    books[index].seriesIndex = item.metadata.seriesIndex
                }
                matchIndex.updateAttached(books[index])
                modifiedIDs.insert(found.book)
                report.attached += 1
                joined.append((file.id, found.book))
                if let hash { importedNow[hash] = found.book }
                continue
            }
            // A book of its own, named by its bytes (`ContentID`): the same file added on another device before the two
            // synced is this same book there, and the sync keeps one.
            var ids = (book: bookID, file: fileID, stored: stored)
            if fromContent, let hash {
                let contentBook = ContentID.book(sha: hash)
                if shelfIndex(of: contentBook) == nil, let removed = recentlyDeleted.first(where: { $0.id == contentBook }), skipDeleted {
                    // An automatic import never brings back a removed book, whatever Recently Deleted kept of its bytes.
                    dropStagedFile()
                    dropStagedCover()
                    report.inRecentlyDeleted.append(.init(fileName: item.name, book: contentBook, title: removed.book.title))
                    continue
                }
                if shelfIndex(of: contentBook) == nil, recentlyDeleted.contains(where: { $0.id == contentBook }) {
                    // Added by hand again after it was removed: the book comes back from Recently Deleted, as Restore
                    // puts it back (an automatic import skipped it above). The staged copy waits: it is the book's
                    // file when Recently Deleted no longer has its bytes.
                    if restoringStaged[contentBook] == nil { report.added += 1 }
                    restoringStaged[contentBook, default: []].append((hash, stored, ContentID.file(sha: hash, book: contentBook)))
                    dropStagedCover()
                    restoring[hash] = contentBook
                    importedNow[hash] = contentBook
                    continue
                }
                guard let named = contentIDs(sha: hash, stagedFile: fileID, stored: stored, format: item.format, stagedBook: bookID,
                                             into: nil) else {
                    dropStagedCover()
                    let title = self.book(contentBook)?.title ?? item.metadata.title
                    report.alreadyThere.append(.init(fileName: item.name, book: contentBook, title: title))
                    importedNow[hash] = contentBook
                    continue
                }
                ids = named
            }
            let file = bookFile(ids.file, ids.stored)
            importedFiles.append(file.id)
            takenIn.append((file.id, file.storedName, hash))
            if found != nil, grouping == nil { report.foundSameBook = true }
            let key = BookMatcher.key(title: item.metadata.title, author: item.metadata.author)
            var book = Book(id: ids.book, title: BookMatcher.stripVolume(item.metadata.title).trimmingCharacters(in: .whitespaces),
                            author: item.metadata.author, files: [file], added: added, coverSeed: Self.stableSeed(key),
                            identifiers: item.metadata.identifiers, coverPrint: item.coverPrint,
                            series: item.metadata.series, seriesIndex: item.metadata.seriesIndex,
                            untitled: item.metadata.titleFromFile)
            book.status = newBookStatus
            if newBookStatus == .finished { book.finished = now }
            if coverWritten, ids.book == bookID || !stagedIsShelfs("\(bookID.uuidString).jpg", cover: true) {
                var name = "\(bookID.uuidString).jpg"
                if ids.book != bookID, Self.renameCover(name, to: "\(ids.book.uuidString).jpg", in: coversFolder) {
                    name = "\(ids.book.uuidString).jpg"
                }
                book.coverName = name
                book.coverThumb = item.coverThumb
                book.coverSource = .file
            }
            // Nothing of a new book is edited by hand yet: each part is dated when it was added, so a sync that finds
            // the same book in the library already (added on another device too) takes the library's, and the
            // reading, status and details made there stay (`SyncEngine.localWins`).
            let digests = Self.parts(of: book)
            for part in digests.keys { book.edited[part] = added }
            savedParts[book.id] = digests
            if !skipDeleted, fromContent, let hash, ids.book == ContentID.book(sha: hash) {
                // Added by hand: a removal of this book the library holds from before does not take it away again.
                restoredIDs[ids.book] = added
                restoredChanged = true
            }
            bookIndex[book.id] = books.count
            books.append(book)
            matchIndex.insert(book)
            modifiedIDs.insert(book.id)
            report.added += 1
            if let hash { importedNow[hash] = book.id }
            if let found, let matched = self.book(found.book) {
                let entry = ImportReport.Separate(fileName: item.name, file: file.id, book: book.id, matchedBook: matched.id,
                                                  matchedTitle: matched.title, reason: found.reason)
                if grouping == true { report.unsure.append(entry) } else { report.separate.append(entry) }
            }
        }
        if restoredChanged { saveRestored() }
        save(modified: modifiedIDs)
        // Put back as Restore does, with its marks, place and files; it is a book added by hand now.
        for (id, copies) in restoringStaged.sorted(by: { $0.key.uuidString < $1.key.uuidString }) {
            guard restore(id) else {
                for staged in copies { try? FileManager.default.removeItem(at: filesFolder.appendingPathComponent(staged.stored)) }
                report.added -= 1
                report.skip(.init(name: recentlyDeleted.first { $0.id == id }?.book.title ?? "", reason: .unreadable, message: nil))
                continue
            }
            noteFileHashes(Dictionary(copies.map { ($0.file, $0.sha) }, uniquingKeysWith: { a, _ in a }))
            for staged in copies {
                let copy = filesFolder.appendingPathComponent(staged.stored)
                if let file = book(id)?.files.first(where: { $0.id == staged.file }), !hasLocalFile(file),
                   (try? FileManager.default.moveItem(at: copy, to: fileURL(file))) != nil {
                    Self.storedHashes.withLock { $0[fileURL(file).path] = staged.sha }
                } else {
                    try? FileManager.default.removeItem(at: copy)
                }
            }
        }
        noteImported(importedFiles)
        noteFileHashes(Dictionary(takenIn.compactMap { taken in taken.hash.map { (taken.file, $0) } }, uniquingKeysWith: { a, _ in a }))
        if !filled.isEmpty { await filledMissingFiles?(filled) }
        await takeOverViewerMarks(takenIn)
        var updated: Set<Book.ID> = []
        for (_, id) in joined where updated.insert(id).inserted { await updateOverlaps(of: id) }
        // A book finished or dropped that got new chapters is read again: the reader brought it back on purpose.
        // Its place stays where reading stopped; chapters the new file only repeats leave the status alone.
        var readAgain: Set<Book.ID> = []
        for id in updated {
            guard let index = indexOfBook(id), let before = chaptersBefore[id], books[index].chapterCount > before,
                  books[index].status == .finished || books[index].status == .dropped else { continue }
            books[index].status = .reading
            books[index].finished = nil
            readAgain.insert(id)
        }
        if !readAgain.isEmpty { save(modified: readAgain) }
        for (fileID, id) in joined {
            guard let book = book(id), let range = book.chapterRange(ofFile: fileID) else { continue }
            report.attachedTo.append(.init(file: fileID, book: id, title: book.title, first: range.lowerBound + 1, last: range.upperBound))
        }
        return report
    }

    /// Content hashes of the staged files that could repeat a file: one whose size a library file or another
    /// staged file also has, or, `withDeleted`, a file of a book in Recently Deleted; `all`, every one. Keyed by the
    /// item's place in `staged`; `known` are taken as they are, not read again. Each hash is remembered by the copy's
    /// path, so a later check against the new file does not read it again.
    private func contentHashes(of staged: [StagedImportItem], withDeleted: Bool, all: Bool, known: [Int: String] = [:]) async
        -> [Int: String] {
        var sizes: [Int: Int] = [:]
        if !all {
            for book in books { for file in book.files { sizes[file.byteCount, default: 0] += 1 } }
            if withDeleted { for entry in recentlyDeleted { for file in entry.book.files { sizes[file.byteCount, default: 0] += 1 } } }
        }
        var items: [(offset: Int, size: Int, url: URL)] = []
        for (offset, entry) in staged.enumerated() {
            guard case .staged(_, _, let stored, let size, _, _) = entry.outcome else { continue }
            sizes[size, default: 0] += 1
            items.append((offset, size, filesFolder.appendingPathComponent(stored)))
        }
        var out: [Int: String] = [:]
        Self.storedHashes.withLock { cache in
            for item in items { if let hash = known[item.offset] { cache[item.url.path] = hash; out[item.offset] = hash } }
        }
        let wanted = (all ? items : items.filter { sizes[$0.size, default: 0] > 1 }).filter { out[$0.offset] == nil }
        guard !wanted.isEmpty else { return out }
        let read = await Task.detached(priority: .userInitiated) {
            await Self.concurrently(wanted.map { ($0.offset, $0.url) }) { url -> String? in
                guard let hash = ContentHash.of(url) else { return nil }
                Self.storedHashes.withLock { $0[url.path] = hash }
                return hash
            }
        }.value
        return out.merging(read) { old, _ in old }
    }

    /// `work` on each file, a few at once: hashing reads each file whole, and the disk keeps up with more than one
    /// reader. Keyed as given; a file `work` gives nothing for is left out.
    nonisolated static func concurrently<T: Sendable>(_ files: [(Int, URL)], _ work: @escaping @Sendable (URL) -> T?) async
        -> [Int: T] {
        guard !files.isEmpty else { return [:] }
        return await withTaskGroup(of: (Int, T?).self) { group in
            var out: [Int: T] = [:]
            var next = 0
            func add() {
                let (key, url) = files[next]
                next += 1
                group.addTask { (key, work(url)) }
            }
            while next < min(4, files.count) { add() }
            for await (key, value) in group {
                if let value { out[key] = value }
                if next < files.count { add() }
            }
            return out
        }
    }

    /// The ids a new file takes (`ContentID`): its book's, when it makes a book of its own, and its own in `book`.
    /// The staged copy is renamed to the file's name; when that name, or the book's id, is taken here already by
    /// something else, the staged ids stay (as a build before content ids would have them), so nothing is written
    /// over. Nil when the file goes into `book` as a copy of a file the book lists but has no copy of here: the bytes
    /// are put there, and the file is already in the library.
    private func contentIDs(sha: String, stagedFile: UUID, stored: String, format: BookFormat, stagedBook: UUID,
                            into book: Book.ID?) -> (book: UUID, file: UUID, stored: String)? {
        let fm = FileManager.default
        let bookID = book ?? ContentID.book(sha: sha)
        let fileID = ContentID.file(sha: sha, book: bookID)
        if let index = shelfIndex(of: bookID) {
            // The book is on the shelf already. Its file of these bytes (named by them) has no copy here: this is it.
            if let listed = books[index].files.first(where: { $0.id == fileID }) {
                // Staged under the file's own name while the book came by a sync: the copy is the book's file now.
                if listed.storedName == stored { return nil }
                guard !hasLocalFile(listed) else { return (stagedBook, stagedFile, stored) }
                let target = fileURL(listed)
                guard (try? fm.moveItem(at: filesFolder.appendingPathComponent(stored), to: target)) != nil else {
                    return (stagedBook, stagedFile, stored)
                }
                Self.storedHashes.withLock { $0[target.path] = sha }
                return nil
            }
            // A book of its own whose id is taken by a book of other files: it keeps a staged id, one of its own when
            // the staged ids are these.
            if book == nil {
                guard stagedBook == bookID else { return (stagedBook, stagedFile, stored) }
                let own = UUID()
                let name = "\(own.uuidString).\(format.fileExtension)"
                guard (try? fm.moveItem(at: filesFolder.appendingPathComponent(stored), to: filesFolder.appendingPathComponent(name))) != nil
                else {
                    try? fm.removeItem(at: filesFolder.appendingPathComponent(stored))
                    return nil
                }
                Self.storedHashes.withLock { $0[filesFolder.appendingPathComponent(name).path] = sha }
                return (UUID(), own, name)
            }
        } else if book != nil {
            return (stagedBook, stagedFile, stored)
        }
        // Staged under these names already: nothing to rename.
        if stagedFile == fileID { return (bookID, fileID, stored) }
        let name = "\(fileID.uuidString).\(format.fileExtension)"
        let target = filesFolder.appendingPathComponent(name)
        guard !fm.fileExists(atPath: target.path),
              (try? fm.moveItem(at: filesFolder.appendingPathComponent(stored), to: target)) != nil
        else { return (stagedBook, stagedFile, stored) }
        Self.storedHashes.withLock { $0[target.path] = sha }
        return (bookID, fileID, name)
    }

    /// The book on the shelf a new file most likely belongs to. Checked in this order: the same identifier
    /// (sure); the same title and author (sure); a file name that differs from one of the book's only in its
    /// numbers (sure when the numbers go on from that file's, else unsure); a cover that looks the same (unsure).
    /// A file by another author never matches by name or cover. With `kind`, only books of that kind match: a PDF
    /// of a novel is not joined to its EPUB, since the two are read in different ways.
    public func match(title: String, author: String, identifiers: [String] = [], fileName: String = "",
                      coverPrint: UInt64? = nil, kind: BookKind? = nil) -> BookMatch? {
        // A book the reader keeps apart takes no more files by itself.
        let books = self.books.filter { !$0.apart && (kind.map($0.takes) ?? true) }
        if !identifiers.isEmpty, let book = books.first(where: { !Set($0.identifiers).isDisjoint(with: identifiers) }) {
            return BookMatch(book: book.id, reason: .identifier, sure: true)
        }
        let key = BookMatcher.key(title: title, author: author)
        if !key.hasPrefix("|"), let book = books.first(where: { $0.matchKey == key }) {
            return BookMatch(book: book.id, reason: .title, sure: true)
        }
        let writer = BookMatcher.key(title: "", author: author)
        func sameAuthor(_ book: Book) -> Bool {
            writer == "|" || book.author.isEmpty || BookMatcher.key(title: "", author: book.author) == writer
        }
        if let name = Self.namePattern(fileName) {
            var unsure: Book?
            for book in books where sameAuthor(book) {
                let found = book.files.compactMap { Self.namePattern($0.originalName) }.compactMap { Self.continues(name, after: $0) }
                if found.contains(true) { return BookMatch(book: book.id, reason: .pattern, sure: true) }
                if unsure == nil, !found.isEmpty { unsure = book }
            }
            if let unsure { return BookMatch(book: unsure.id, reason: .pattern, sure: false) }
        }
        // The same title where one of the two files does not name the author: likely the same book, asked once.
        let titleOnly = BookMatcher.key(title: title, author: "")
        if !titleOnly.hasPrefix("|"),
           let book = books.first(where: { BookMatcher.key(title: $0.title, author: "") == titleOnly && ($0.author.isEmpty || author.isEmpty) }) {
            return BookMatch(book: book.id, reason: .title, sure: false)
        }
        if let coverPrint, Self.isDistinct(coverPrint),
           let book = books.first(where: { book in
               sameAuthor(book) && book.coverPrint.map { Self.isDistinct($0) && ($0 ^ coverPrint).nonzeroBitCount <= 6 } == true
           }) {
            return BookMatch(book: book.id, reason: .cover, sure: false)
        }
        return nil
    }

    /// A file name with its numbers taken out, and the numbers. "Lantern Road 2141-2190.epub" is
    /// "lanternroad##" with 2141 and 2190. Nil for a name with no numbers or no letters.
    nonisolated static func namePattern(_ fileName: String) -> (stem: String, numbers: [Int])? {
        var name = fileName.lowercased()
        name = BookFormat.stem(of: name)
        var stem = ""
        var numbers: [Int] = []
        var digits = ""
        func flush() {
            guard !digits.isEmpty else { return }
            numbers.append(Int(digits.prefix(9)) ?? 0)
            stem.append("#")
            digits = ""
        }
        for character in name {
            if character.isASCII, character.isNumber { digits.append(character); continue }
            flush()
            if character.isLetter { stem.append(character) }
        }
        flush()
        guard !numbers.isEmpty, stem.contains(where: \.isLetter) else { return nil }
        return (stem, numbers)
    }

    /// Whether a file name is a neighbour of another of the same book: nil when the names are not alike, true
    /// when the numbers that differ go on from the other's ("2141-2190" after "2101-2140", "Vol 3" after
    /// "Vol 2", or the other way round), false when they are alike but the numbers do not follow.
    nonisolated static func continues(_ name: (stem: String, numbers: [Int]), after other: (stem: String, numbers: [Int])) -> Bool? {
        guard name.stem == other.stem, name.numbers.count == other.numbers.count else { return nil }
        // Numbers both names share, such as a year, say nothing about the order.
        let differing = name.numbers.indices.filter { name.numbers[$0] != other.numbers[$0] }
        guard let first = differing.first, let last = differing.last else { return nil }
        return name.numbers[first] == other.numbers[last] + 1 || name.numbers[last] + 1 == other.numbers[first]
    }

    /// A cover print with too few or too many light parts comes from a plain cover and tells books apart badly.
    nonisolated static func isDistinct(_ print: UInt64) -> Bool {
        (8...56).contains(print.nonzeroBitCount)
    }

    /// A 64-bit fingerprint of a picture: it is shrunk to 8 × 8 grey squares, and each bit says whether a
    /// square is lighter than the average. Pictures that look the same differ in only a few bits.
    nonisolated static func coverPrint(_ data: Data) -> UInt64? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return nil }
        let side = 32
        var pixels = [UInt8](repeating: 0, count: side * side)
        let drawn = pixels.withUnsafeMutableBytes { raw -> Bool in
            guard let context = CGContext(data: raw.baseAddress, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side,
                                          space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)
            else { return false }
            context.interpolationQuality = .medium
            context.draw(image, in: CGRect(x: 0, y: 0, width: side, height: side))
            return true
        }
        guard drawn else { return nil }
        var squares = [Int](repeating: 0, count: 64)
        for y in 0..<side {
            for x in 0..<side { squares[(y / 4) * 8 + x / 4] += Int(pixels[y * side + x]) }
        }
        let average = squares.reduce(0, +) / 64
        var print: UInt64 = 0
        for (index, value) in squares.enumerated() where value > average { print |= 1 << UInt64(index) }
        return print
    }

    /// A seed that does not change between launches, unlike `hashValue`.
    nonisolated static func stableSeed(_ text: String) -> UInt64 {
        FNV1a.hash(text)
    }

    /// A JPEG of the picture whose longest side is at most `size`'s; a smaller picture is not enlarged.
    nonisolated static func thumbnail(_ data: Data, size: CoverSize = .large) -> Data? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        var longest = size.pixels
        if let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
           let width = properties[kCGImagePropertyPixelWidth] as? Int, let height = properties[kCGImagePropertyPixelHeight] as? Int,
           max(width, height) > 0 {
            longest = min(longest, max(width, height))
        }
        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                        kCGImageSourceThumbnailMaxPixelSize: longest,
                                        kCGImageSourceCreateThumbnailWithTransform: true]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(output, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: size.quality] as CFDictionary)
        return CGImageDestinationFinalize(destination) ? output as Data : nil
    }

    // MARK: Chapters of the files

    /// Adds a file to a book and keeps the files in natural name order, without moving the reading position.
    /// A book arranged by hand takes it at the end, fully shown, and keeps the rest as it is.
    private func attach(_ file: BookFile, toBookAt index: Int, identifiers: [String]) {
        var book = books[index]
        let before = book.files
        book.files.append(file)
        if !book.manualLayout {
            Self.sortByName(&book.files)
            Self.forgetStaleOverlaps(in: &book.files, neighbours: Self.neighbours(before))
        }
        Self.relayout(&book, from: before)
        book.identifiers = BookIdentifier.normalised(book.identifiers + identifiers)
        books[index] = book
    }

    /// Natural name order, as files of a book stand unless the reader arranged them.
    static func sortByName(_ files: inout [BookFile]) {
        files.sort { $0.originalName.localizedStandardCompare($1.originalName) == .orderedAscending }
    }

    /// The file a chapter of the whole book belongs to, and the chapter's index in that file's own numbering,
    /// hidden chapters included.
    nonisolated static func owner(of chapter: Int, in files: [BookFile]) -> (file: UUID, local: Int)? {
        var start = 0
        for file in files {
            if chapter < start + file.visibleCount { return (file.id, chapter - start + file.visibleRange.lowerBound) }
            start += file.visibleCount
        }
        return nil
    }

    /// The chapter of the whole book that a chapter of one of its files has become. A chapter the file does
    /// not show is found in the neighbouring file that has the same chapter.
    nonisolated static func chapter(of owner: (file: UUID, local: Int), in files: [BookFile]) -> Int? {
        guard let index = files.firstIndex(where: { $0.id == owner.file }) else { return nil }
        return chapter(file: index, local: owner.local, in: files, depth: 0)
    }

    private nonisolated static func chapter(file index: Int, local: Int, in files: [BookFile], depth: Int) -> Int? {
        let file = files[index]
        let start = files[..<index].reduce(0) { $0 + $1.visibleCount }
        let shown = file.visibleRange
        if depth < files.count {
            if local < shown.lowerBound, local >= 0, file.hiddenLeading > 0, index > 0 {
                let previous = files[index - 1]
                return chapter(file: index - 1, local: previous.chapterCount - file.hiddenLeading + local, in: files, depth: depth + 1)
            }
            if local >= shown.upperBound, local < file.chapterCount, file.hiddenTrailing > 0, index + 1 < files.count {
                // The last `hiddenTrailing` chapters of this file are the first ones of the next.
                let next = max(local - (file.chapterCount - file.hiddenTrailing), 0)
                return chapter(file: index + 1, local: next, in: files, depth: depth + 1)
            }
        }
        return max(start + local - shown.lowerBound, start)
    }

    /// The chapter of the whole book that a chapter of one file has become, without looking in the neighbours:
    /// a chapter the file hides goes to the nearest one it shows, and a file hidden whole to where it stands.
    static func shownChapter(of owner: (file: UUID, local: Int), in files: [BookFile]) -> Int? {
        guard let index = files.firstIndex(where: { $0.id == owner.file }) else { return nil }
        let start = files[..<index].reduce(0) { $0 + $1.visibleCount }
        let shown = files[index].visibleRange
        guard !shown.isEmpty else { return min(start, max(files.reduce(0) { $0 + $1.visibleCount } - 1, 0)) }
        return start + min(max(owner.local, shown.lowerBound), shown.upperBound - 1) - shown.lowerBound
    }

    /// A place laid out over `old` files, moved to where the same chapter stands among `new` ones.
    nonisolated static func moved(_ position: ReadingPosition, from old: [BookFile], to new: [BookFile]) -> ReadingPosition {
        guard let owner = owner(of: position.chapter, in: old), let chapter = chapter(of: owner, in: new) else { return position }
        var position = position
        position.chapter = chapter
        // The share of the book was counted over the old files.
        if old != new { position.bookFraction = nil }
        return position
    }

    /// The reading position, bookmarks and highlights follow their chapters when the files of a book change:
    /// a new order, a file added or taken away, or chapters hidden or shown again.
    nonisolated static func relayout(_ book: inout Book, from old: [BookFile]) {
        let new = book.files
        guard new != old else { return }
        if let position = book.position { book.position = moved(position, from: old, to: new) }
        for index in book.bookmarks.indices { book.bookmarks[index].position = moved(book.bookmarks[index].position, from: old, to: new) }
        for index in book.highlights.indices { book.highlights[index].position = moved(book.highlights[index].position, from: old, to: new) }
    }

    /// The files before and after each file.
    static func neighbours(_ files: [BookFile]) -> [UUID: (before: UUID?, after: UUID?)] {
        var found: [UUID: (before: UUID?, after: UUID?)] = [:]
        for (index, file) in files.enumerated() {
            found[file.id] = (index > 0 ? files[index - 1].id : nil, index + 1 < files.count ? files[index + 1].id : nil)
        }
        return found
    }

    /// Chapters were hidden because the neighbouring file had them; with another neighbour they are shown
    /// again until the overlaps are worked out anew.
    static func forgetStaleOverlaps(in files: inout [BookFile], neighbours: [UUID: (before: UUID?, after: UUID?)]) {
        let now = Self.neighbours(files)
        for index in files.indices {
            let id = files[index].id
            if now[id]?.before != neighbours[id]?.before { files[index].hiddenLeading = 0 }
            if now[id]?.after != neighbours[id]?.after { files[index].hiddenTrailing = 0 }
        }
    }

    /// Finds the chapters that neighbouring files of a book both have, by their titles, and hides them in the
    /// older file, so the book reads them once, from the newer file. Places stay on the same text. A book
    /// arranged by hand is left as the reader arranged it.
    public func updateOverlaps(of id: Book.ID) async {
        guard let book = book(id), !book.manualLayout else { return }
        let files = book.files
        var contents: [[ChapterInfo]?] = Array(repeating: nil, count: files.count)
        if files.count > 1 {
            let sources = files.map { (url: fileURL($0), format: $0.format, options: $0.options, context: $0.openContext) }
            contents = await Task.detached(priority: .utility) {
                sources.map { try? BookOpener.open(url: $0.url, format: $0.format, options: $0.options, context: $0.context).chapters }
            }.value
        }
        guard let index = indexOfBook(id), books[index].files == files, !books[index].manualLayout else { return }
        var updated = books[index]
        // Each file's contents, when they are as the library knows them. A file that cannot be read here (one
        // synced from another device and not downloaded, say) is unknown, not empty: what it hides, and what
        // its neighbours hide next to it, stays as it was.
        let known = files.indices.map { file in contents[file].flatMap { $0.count == files[file].chapterCount ? $0 : nil } }
        let unknown = files.count > 1 ? Set(files.indices.filter { known[$0] == nil }) : []
        func wasWhole(_ file: Int) -> Bool { files[file].chapterCount > 0 && files[file].visibleCount == 0 }
        for file in updated.files.indices where !unknown.contains(file) {
            if file == 0 || !unknown.contains(file - 1) { updated.files[file].hiddenLeading = 0 }
            if file + 1 == files.count || !unknown.contains(file + 1) { updated.files[file].hiddenTrailing = 0 }
        }
        // A file whose chapters another file of the book all has, as when the whole book was downloaded again
        // with more chapters, is hidden whole; the newer file, or the fuller one, is read. With a file unknown,
        // one hidden whole before stays so, as the unknown file may be what covers it.
        var whole = Self.covered(known.map { $0 ?? [] }, added: files.map(\.added))
        whole.formUnion(files.indices.filter { wasWhole($0) && (unknown.contains($0) || !unknown.isEmpty) })
        for file in whole { updated.files[file].hiddenLeading = updated.files[file].chapterCount }
        // Places in a file hidden whole go to the same chapter in a file that is read, found by its title.
        let shown = updated.files.indices.compactMap { file -> Candidate? in
            guard !whole.contains(file), let chapters = known[file] else { return nil }
            return Candidate(file: files[file].id, added: files[file].added, chapters: chapters, shown: chapters.indices)
        }
        func target(_ position: ReadingPosition) -> (file: UUID, local: Int)? {
            guard let owner = Self.owner(of: position.chapter, in: files),
                  let index = files.firstIndex(where: { $0.id == owner.file }), whole.contains(index),
                  let chapters = known[index], chapters.indices.contains(owner.local) else { return nil }
            return Self.sameChapter(as: chapters[owner.local], among: shown)
        }
        // The places as they are now: the reader may have saved one while the files were read.
        let current = books[index]
        let carried = (position: current.position.flatMap(target),
                       bookmarks: current.bookmarks.map { target($0.position) },
                       highlights: current.highlights.map { target($0.position) })
        // Only files that stand next to each other share chapters at their edges; one hidden whole between
        // two keeps them apart.
        for (earlier, later) in zip(updated.files.indices, updated.files.indices.dropFirst())
        where !whole.contains(earlier) && !whole.contains(later) {
            guard let a = known[earlier], let b = known[later] else { continue }
            // The file that hides takes its own count: with front matter in the newer file or back matter in the
            // older one, the two files hide different numbers of entries for the same shared chapters.
            guard let shared = ChapterMatch.shared(older: a, newer: b), shared.length > 0 else { continue }
            if updated.files[later].added >= updated.files[earlier].added {
                updated.files[earlier].hiddenTrailing = min(shared.olderTrailing, updated.files[earlier].chapterCount - updated.files[earlier].hiddenLeading)
            } else {
                updated.files[later].hiddenLeading = min(shared.newerLeading, updated.files[later].chapterCount)
            }
        }
        guard updated.files != files else { return }
        Self.relayout(&updated, from: files)
        let laidOut = updated.files
        func placed(_ position: ReadingPosition, at target: (file: UUID, local: Int)?) -> ReadingPosition {
            guard let target, let chapter = Self.chapter(of: target, in: laidOut) else { return position }
            var position = position
            position.chapter = chapter
            position.bookFraction = nil
            return position
        }
        if let position = updated.position { updated.position = placed(position, at: carried.position) }
        for mark in updated.bookmarks.indices where mark < carried.bookmarks.count {
            updated.bookmarks[mark].position = placed(updated.bookmarks[mark].position, at: carried.bookmarks[mark])
        }
        for mark in updated.highlights.indices where mark < carried.highlights.count {
            updated.highlights[mark].position = placed(updated.highlights[mark].position, at: carried.highlights[mark])
        }
        books[index] = updated
        save(modified: [id])
    }

    /// The files nothing would be lost without: every chapter of theirs is in the other files that win over
    /// them, a file added later or, added together, one with more chapters. Numbered chapters are matched by
    /// their number, since a new version may word a title a little differently, and nine in ten of their whole
    /// titles must match too, so it is the same book; any other chapter (a prologue, an afterword) must be
    /// there by its title. Of two files with the same chapters one is kept.
    nonisolated static func covered(_ contents: [[ChapterInfo]], added: [Date]) -> Set<Int> {
        let keys = contents.map { chapters in chapters.filter { !$0.madeUpTitle }.compactMap { ChapterMatch.key($0.title) } }
        // Only titles with words besides the number: volumes that each start again at "Chapter 1" share such
        // bare numbers without sharing chapters.
        let titled = keys.map { Set($0.filter { $0.contains(where: \.isNumber) && $0.split(separator: " ").count >= 3 }) }
        let numbers = keys.map { Set($0.compactMap(chapterNumber)) }
        let plain = keys.map { Set($0.filter { chapterNumber($0) == nil }) }
        func wins(_ other: Int, over file: Int) -> Bool {
            if added[other] != added[file] { return added[other] > added[file] }
            if keys[other].count != keys[file].count { return keys[other].count > keys[file].count }
            return other > file
        }
        var hidden = Set<Int>()
        for file in keys.indices where titled[file].count >= 3 {
            let others = keys.indices.filter { $0 != file && !hidden.contains($0) && wins($0, over: file) }
            guard !others.isEmpty else { continue }
            let union = others.reduce(into: (titled: Set<String>(), numbers: Set<Int>(), all: Set<String>())) { found, other in
                found.titled.formUnion(titled[other])
                found.numbers.formUnion(numbers[other])
                found.all.formUnion(keys[other])
            }
            guard numbers[file].isSubset(of: union.numbers), plain[file].isSubset(of: union.all),
                  titled[file].intersection(union.titled).count * 10 >= titled[file].count * 9 else { continue }
            hidden.insert(file)
        }
        return hidden
    }

    /// A file a place may move to, with its chapters and the ones it shows.
    struct Candidate {
        var file: UUID
        var added: Date
        var chapters: [ChapterInfo]
        var shown: Range<Int>
    }

    /// The same chapter as `chapter` among the shown chapters of other files, newer files first: by its title,
    /// else by its number. Nil for a title the app made up, or when no file has it.
    nonisolated static func sameChapter(as chapter: ChapterInfo, among candidates: [Candidate]) -> (file: UUID, local: Int)? {
        let ordered = candidates.sorted { $0.added > $1.added }
        func find(_ matches: (ChapterInfo) -> Bool) -> (file: UUID, local: Int)? {
            for candidate in ordered {
                let shown = candidate.shown.clamped(to: candidate.chapters.indices)
                if let found = shown.first(where: { matches(candidate.chapters[$0]) }) { return (candidate.file, found) }
            }
            return nil
        }
        if let key = BookLayout.key(chapter), let found = find({ BookLayout.key($0) == key }) { return found }
        if let number = BookLayout.number(chapter), let found = find({ BookLayout.number($0) == number }) { return found }
        return nil
    }

    /// The number of a chapter title made comparable ("chapter 12 the road" is 12), nil when it has none.
    nonisolated static func chapterNumber(_ key: String) -> Int? {
        key.split(separator: " ").lazy.compactMap { Int($0) }.first
    }

    /// Starts working out the overlaps of books whose files changed.
    private func refreshOverlaps(_ ids: [Book.ID]) {
        Task { for id in ids { await updateOverlaps(of: id) } }
    }

    // MARK: Grouping

    /// Merges every set of books that are the same book into one. Returns how many books were folded away.
    @discardableResult
    public func groupSameBooks() -> Int {
        var folded = 0
        var seen: [String: Int] = [:]
        var result: [Book] = []
        var changed: [Book.ID] = []
        var spareCovers: [String] = []
        for book in books {
            // Books the reader keeps apart are neither joined nor joined to.
            if book.apart {
                result.append(book)
                continue
            }
            if let index = seen[book.matchKey] {
                if let cover = merge(book, into: &result[index]) { spareCovers.append(cover) }
                folded += 1
                if !changed.contains(result[index].id) { changed.append(result[index].id) }
            } else {
                seen[book.matchKey] = result.count
                result.append(book)
            }
        }
        books = result
        rebuildBookIndex()
        forgetUnused(files: [], covers: spareCovers)
        save()
        refreshOverlaps(changed)
        return folded
    }

    /// The chosen books can be joined into one: their files are all of one kind.
    public func canJoin(_ ids: Set<Book.ID>) -> Bool {
        let kinds = books.filter { ids.contains($0.id) }.reduce(into: Set<BookKind>()) { $0.formUnion($1.kinds) }
        return ids.count > 1 && kinds.count <= 1
    }

    /// Merges the chosen books into the first of them. Books of different kinds (text, pages, pictures) are not
    /// joined.
    public func merge(_ ids: Set<Book.ID>) {
        guard canJoin(ids) else { return }
        let chosen = books.filter { ids.contains($0.id) }
        guard var target = chosen.first, chosen.count > 1 else { return }
        let spareCovers = chosen.dropFirst().compactMap { merge($0, into: &target) }
        books.removeAll { ids.contains($0.id) && $0.id != target.id }
        rebuildBookIndex()
        if let index = indexOfBook(target.id) { books[index] = target }
        forgetUnused(files: [], covers: spareCovers)
        save()
        refreshOverlaps([target.id])
    }

    /// Folds `other` into `target`. Returns the other book's cover when the target keeps its own: the caller deletes
    /// it once the shelf is settled, and only when no book still uses that name (two books can share a cover file).
    @discardableResult
    private func merge(_ other: Book, into target: inout Book) -> String? {
        // The book that was actually being read keeps its place.
        let keepOther = target.position == nil && other.position != nil
        let before = target.files
        var known = Self.neighbours(before)
        known.merge(Self.neighbours(other.files)) { mine, _ in mine }
        // When either book is arranged by hand, so is the result: the other's files follow the target's in the
        // order they stood. Those of a book arranged automatically come fully shown, since nothing works out
        // their overlaps again; a book arranged by hand keeps what the reader hid.
        let manual = target.manualLayout || other.manualLayout
        target.files.append(contentsOf: other.files.map { file in
            var file = file
            if manual, !other.manualLayout {
                file.hiddenLeading = 0
                file.hiddenTrailing = 0
            }
            return file
        })
        if manual {
            target.manualLayout = true
        } else {
            Self.sortByName(&target.files)
            Self.forgetStaleOverlaps(in: &target.files, neighbours: known)
        }
        Self.relayout(&target, from: before)
        if keepOther, let position = other.position {
            target.position = Self.moved(position, from: other.files, to: target.files)
            target.status = other.status
            target.finished = other.finished
        }
        // The other book's marks come along, moved to where its chapters now stand.
        for var mark in other.bookmarks {
            mark.position = Self.moved(mark.position, from: other.files, to: target.files)
            target.bookmarks.append(mark)
        }
        for var mark in other.highlights {
            mark.position = Self.moved(mark.position, from: other.files, to: target.files)
            target.highlights.append(mark)
        }
        // Replacement rules do not depend on chapters; the other book's new ones are added after these.
        target.replacements += other.replacements.filter { rule in
            !target.replacements.contains { $0.find == rule.find && $0.scope == rule.scope }
        }
        target.identifiers = BookIdentifier.normalised(target.identifiers + other.identifiers)
        if target.coverPrint == nil { target.coverPrint = other.coverPrint }
        target.lastRead = [target.lastRead, other.lastRead].compactMap { $0 }.max()
        target.added = min(target.added, other.added)
        if target.series == nil, other.series != nil {
            target.series = other.series
            target.seriesIndex = other.seriesIndex
        }
        // How the pages are shown: the target's own choices, the other book's where the target has none.
        if let theirs = other.pageSettings { target.pageSettings = (target.pageSettings ?? PageSettings()).over(theirs) }
        if target.coverName == nil {
            target.coverName = other.coverName
            target.coverThumb = other.coverThumb
            target.coverSource = other.coverSource
            return nil
        }
        return other.coverName
    }

    // MARK: The same file in two books

    /// Merges the book `id` into `keeperID`, two books of the same files (`files` maps files of the first to the keeper's).
    /// Returns false when either book is missing or a file has no counterpart.
    @discardableResult
    public func mergeSameFiles(_ id: Book.ID, into keeperID: Book.ID, files: [UUID: UUID], link: Set<UUID>,
                               keeperChecked: Set<UUID>, statusFromOther: Bool = false) -> Bool {
        guard id != keeperID, let oi = indexOfBook(id), let ki = indexOfBook(keeperID) else { return false }
        let other = books[oi]
        var keeper = books[ki]
        guard !other.files.isEmpty, other.files.allSatisfy({ f in files[f.id].map { k in keeper.files.contains { $0.id == k } } ?? false })
        else { return false }
        linkSameFiles(of: other, to: keeper, files: files, link: link)
        Self.fold(other, into: &keeper, files: files, statusFromOther: statusFromOther)
        books[ki] = keeper
        books.remove(at: oi)
        rebuildBookIndex()
        // Copies of `other` go only where the keeper holds the same bytes here, checked; any other stays where it is.
        let fm = FileManager.default
        for file in other.files {
            guard let k = files[file.id], keeperChecked.contains(k), let target = keeper.files.first(where: { $0.id == k }),
                  target.storedName != file.storedName, fm.fileExists(atPath: fileURL(target).path),
                  !books.contains(where: { $0.files.contains { $0.storedName == file.storedName } })
            else { continue }
            try? fm.removeItem(at: fileURL(file))
        }
        if let cover = other.coverName, cover != keeper.coverName { forgetUnused(files: [], covers: [cover]) }
        save()
        refreshOverlaps([keeperID])
        return true
    }

    /// A book another device merged into a book of the same files (`life = into`) leaves this shelf the same way: its
    /// bytes in `link` go to the keeper's file where the keeper's copy is not here, and it leaves without going to
    /// Recently Deleted when every copy of it here has beside it the keeper's copy, checked to hold the same bytes
    /// (`keeperChecked`). False when that does not hold: then the caller removes it the usual way, which keeps its
    /// copies.
    func removeMergedSameFiles(_ id: Book.ID, into keeperID: Book.ID, files: [UUID: UUID], link: Set<UUID>,
                               keeperChecked: Set<UUID>) -> Bool {
        guard let oi = indexOfBook(id), let keeper = book(keeperID) else { return false }
        let other = books[oi]
        linkSameFiles(of: other, to: keeper, files: files, link: link)
        let fm = FileManager.default
        for file in other.files where fm.fileExists(atPath: fileURL(file).path) {
            guard let k = files[file.id], keeperChecked.contains(k), let target = keeper.files.first(where: { $0.id == k }),
                  fm.fileExists(atPath: fileURL(target).path)
            else { return false }
        }
        books.remove(at: oi)
        rebuildBookIndex()
        for file in other.files {
            guard let k = files[file.id], keeperChecked.contains(k), let target = keeper.files.first(where: { $0.id == k }),
                  target.storedName != file.storedName,
                  !books.contains(where: { $0.files.contains { $0.storedName == file.storedName } }) else { continue }
            try? fm.removeItem(at: fileURL(file))
        }
        if let cover = other.coverName, cover != keeper.coverName { forgetUnused(files: [], covers: [cover]) }
        save(remote: [id])
        return true
    }

    /// Moves the checked bytes of `other`'s files to the keeper's files that are not here.
    private func linkSameFiles(of other: Book, to keeper: Book, files: [UUID: UUID], link: Set<UUID>) {
        guard !storedLibraryUnreadable else { return }
        let fm = FileManager.default
        for file in other.files where link.contains(file.id) {
            guard let k = files[file.id], let target = keeper.files.first(where: { $0.id == k }), target.storedName != file.storedName else { continue }
            let from = fileURL(file), to = fileURL(target)
            guard fm.fileExists(atPath: from.path), !fm.fileExists(atPath: to.path) else { continue }
            try? fm.moveItem(at: from, to: to)
        }
    }

    /// A place in a book merged into another of the same files (`files` maps each of its files to the keeper's file of
    /// the same bytes) as the same place in the keeper; nil when its file has no keeper file.
    nonisolated static func moved(_ position: ReadingPosition, from otherFiles: [BookFile], to keeperFiles: [BookFile],
                                  files: [UUID: UUID]) -> ReadingPosition? {
        guard let owner = owner(of: position.chapter, in: otherFiles), let k = files[owner.file],
              let chapter = chapter(of: (k, owner.local), in: keeperFiles) else { return nil }
        var out = position
        out.chapter = chapter
        // The share of the merged book is not the share of the keeper: it is worked out again from the chapter.
        out.bookFraction = nil
        return out
    }

    /// The fold of `mergeSameFiles`, on values. `statusFromOther`: the other book's status was set later, which
    /// decides when neither book was read.
    nonisolated static func fold(_ other: Book, into keeper: inout Book, files: [UUID: UUID], statusFromOther: Bool = false) {
        let keeperFiles = keeper.files
        func moved(_ position: ReadingPosition) -> ReadingPosition {
            Self.moved(position, from: other.files, to: keeperFiles, files: files) ?? position
        }
        // The more recently read copy supplies the position, status and finish date.
        let otherNewer = (other.lastRead ?? .distantPast) > (keeper.lastRead ?? .distantPast)
            || (keeper.position == nil && other.position != nil)
        if otherNewer {
            if let position = other.position { keeper.position = moved(position) }
            keeper.status = other.status
            keeper.finished = other.finished
        } else if statusFromOther, keeper.lastRead == nil, other.lastRead == nil, keeper.position == nil {
            // Neither was read: the status set later (Finished or Dropped chosen on the shelf) is the one kept.
            keeper.status = other.status
            keeper.finished = other.finished
        }
        // The same spot whatever share of the book each copy counted: a moved place has its share worked out again.
        func same(_ a: ReadingPosition, _ b: ReadingPosition) -> Bool {
            var a = a, b = b
            a.bookFraction = nil
            b.bookFraction = nil
            return a == b
        }
        for var mark in other.bookmarks {
            mark.position = moved(mark.position)
            guard !keeper.bookmarks.contains(where: { $0.id == mark.id || (same($0.position, mark.position) && $0.text == mark.text) })
            else { continue }
            keeper.bookmarks.append(mark)
        }
        for var mark in other.highlights {
            mark.position = moved(mark.position)
            guard !keeper.highlights.contains(where: {
                $0.id == mark.id || (same($0.position, mark.position) && $0.text == mark.text && $0.note == mark.note)
            })
            else { continue }
            keeper.highlights.append(mark)
        }
        keeper.bookmarks.sort { $0.created > $1.created }
        keeper.highlights.sort { $0.created > $1.created }
        keeper.replacements += other.replacements.filter { rule in
            !keeper.replacements.contains { $0.find == rule.find && $0.scope == rule.scope }
        }
        keeper.identifiers = BookIdentifier.normalised(keeper.identifiers + other.identifiers)
        if keeper.coverPrint == nil { keeper.coverPrint = other.coverPrint }
        keeper.lastRead = [keeper.lastRead, other.lastRead].compactMap { $0 }.max()
        keeper.added = min(keeper.added, other.added)
        if keeper.series == nil, other.series != nil {
            keeper.series = other.series
            keeper.seriesIndex = other.seriesIndex
        }
        if let theirs = other.pageSettings { keeper.pageSettings = (keeper.pageSettings ?? PageSettings()).over(theirs) }
        if keeper.coverName == nil, other.coverName != nil {
            keeper.coverName = other.coverName
            keeper.coverThumb = other.coverThumb
            keeper.coverSource = other.coverSource
        }
    }

    /// Splits a book back into one book per file.
    public func split(_ id: Book.ID) {
        guard let index = indexOfBook(id), books[index].files.count > 1 else { return }
        let book = books[index]
        // The part that holds the reading position takes the book's status and when it was last read; with no
        // position the first part does.
        let reader = book.position.flatMap { Self.owner(of: $0.chapter, in: book.files)?.file } ?? book.files[0].id
        var parts: [Book] = []
        for (offset, original) in book.files.enumerated() {
            // On its own a file shows all its chapters.
            var file = original
            file.hiddenLeading = 0
            file.hiddenTrailing = 0
            var part = Book(title: offset == 0 ? book.title : (file.originalName as NSString).deletingPathExtension,
                            author: book.author, status: file.id == reader ? book.status : .toRead, files: [file],
                            added: book.added, coverSeed: book.coverSeed &+ UInt64(offset), identifiers: book.identifiers,
                            series: book.series, seriesIndex: book.seriesIndex, untitled: offset == 0 ? book.untitled : true)
            if offset == 0 {
                part.id = book.id
                part.coverName = book.coverName
                part.coverPrint = book.coverPrint
                part.coverThumb = book.coverThumb
                part.coverSource = book.coverSource
            }
            if file.id == reader {
                part.lastRead = book.lastRead
                part.position = book.position.flatMap { Self.local($0, of: file.id, in: book.files) }
            }
            // Each part keeps the bookmarks and highlights of its own chapters.
            part.bookmarks = book.bookmarks.compactMap { mark in Self.local(mark.position, of: file.id, in: book.files).map { var m = mark; m.position = $0; return m } }
            part.replacements = book.replacements
            part.pageSettings = book.pageSettings
            part.apart = true
            part.highlights = book.highlights.compactMap { mark in Self.local(mark.position, of: file.id, in: book.files).map { var m = mark; m.position = $0; return m } }
            parts.append(part)
        }
        books.replaceSubrange(index...index, with: parts)
        rebuildBookIndex()
        save()
    }

    /// A place of the whole book, as a place in one of its files with all the file's chapters shown;
    /// nil when another file holds it.
    static func local(_ position: ReadingPosition, of file: UUID, in files: [BookFile]) -> ReadingPosition? {
        guard let owner = owner(of: position.chapter, in: files), owner.file == file else { return nil }
        var position = position
        position.chapter = owner.local
        position.bookFraction = nil
        return position
    }

    /// The neighbouring file that also has a chapter of the file at `index`, hidden there because this file
    /// shows it, and the chapter's number in that file. Nil when no neighbour has it.
    static func neighbourHolding(_ local: Int, of index: Int, in files: [BookFile]) -> (file: UUID, local: Int)? {
        let file = files[index]
        if index > 0 {
            let previous = files[index - 1]
            // The last `hiddenTrailing` chapters of the file before are the first ones of this file.
            if previous.hiddenTrailing > 0, local >= 0, local < previous.hiddenTrailing {
                return (previous.id, previous.chapterCount - previous.hiddenTrailing + local)
            }
        }
        if index + 1 < files.count {
            let next = files[index + 1]
            // The first `hiddenLeading` chapters of the file after are the last ones of this file.
            let first = file.chapterCount - next.hiddenLeading
            if next.hiddenLeading > 0, local >= first, local < file.chapterCount {
                return (next.id, local - first)
            }
        }
        return nil
    }

    /// Makes one file of a book a book of its own; the other files stay. The bookmarks and highlights in its
    /// chapters go with it, and so does the reading position when it is in them. Places in chapters a
    /// neighbouring file also has stay with the book, in that file. Returns the new book.
    @discardableResult
    public func splitOff(fileID: UUID) async -> Book.ID? {
        guard let index = books.firstIndex(where: { $0.files.contains { $0.id == fileID } }), books[index].files.count > 1,
              let place = books[index].files.firstIndex(where: { $0.id == fileID }) else { return nil }
        var book = books[index]
        let before = book.files
        var file = before[place]
        file.hiddenLeading = 0
        file.hiddenTrailing = 0
        var remaining = before
        remaining.remove(at: place)
        // In a book arranged by hand the hidden chapters are the reader's choice, not the neighbours' overlaps:
        // they stay hidden, and no neighbour holds a chapter of the leaving file.
        let manual = book.manualLayout
        if !manual { Self.forgetStaleOverlaps(in: &remaining, neighbours: Self.neighbours(before)) }
        func holding(_ local: Int) -> (file: UUID, local: Int)? {
            manual ? nil : Self.neighbourHolding(local, of: place, in: before)
        }
        // Where a place of the book stands after the split: in the leaving file, or still in the book.
        func leaves(_ position: ReadingPosition) -> ReadingPosition? {
            guard let mine = Self.local(position, of: fileID, in: before) else { return nil }
            return holding(mine.chapter) == nil ? mine : nil
        }
        func stays(_ position: ReadingPosition) -> ReadingPosition {
            guard let mine = Self.local(position, of: fileID, in: before) else { return Self.moved(position, from: before, to: remaining) }
            guard let held = holding(mine.chapter),
                  let chapter = Self.chapter(of: held, in: remaining) else { return position }
            var position = position
            position.chapter = chapter
            return position
        }
        var part = Book(title: book.title, author: book.author, files: [file], added: file.added,
                        coverSeed: book.coverSeed &+ UInt64(place), identifiers: book.identifiers, coverPrint: book.coverPrint,
                        series: book.series, seriesIndex: book.seriesIndex, untitled: book.untitled)
        part.apart = true
        part.replacements = book.replacements
        part.pageSettings = book.pageSettings
        part.bookmarks = book.bookmarks.compactMap { mark in leaves(mark.position).map { var m = mark; m.position = $0; return m } }
        part.highlights = book.highlights.compactMap { mark in leaves(mark.position).map { var m = mark; m.position = $0; return m } }
        book.bookmarks.removeAll { leaves($0.position) != nil }
        book.highlights.removeAll { leaves($0.position) != nil }
        if let position = book.position, let mine = leaves(position) {
            part.position = mine
            part.status = book.status
            part.finished = book.finished
            part.lastRead = book.lastRead
            book.position = nil
        }
        if let cover = coverURL(for: book) {
            let name = "\(part.id.uuidString).jpg"
            if copyCover(cover, named: name) {
                part.coverName = name
                part.coverThumb = book.coverThumb
                part.coverSource = book.coverSource
            }
        }
        if let position = book.position { book.position = stays(position) }
        for mark in book.bookmarks.indices { book.bookmarks[mark].position = stays(book.bookmarks[mark].position) }
        for mark in book.highlights.indices { book.highlights[mark].position = stays(book.highlights[mark].position) }
        book.files = remaining
        books[index] = book
        books.insert(part, at: index + 1)
        rebuildBookIndex()
        save()
        await updateOverlaps(of: book.id)
        return part.id
    }

    /// Joins the file of a book added on its own to another book, as "Group" does after an import. When the
    /// file shares its book with other files, only it moves.
    @discardableResult
    public func attachSeparate(fileID: UUID, to target: Book.ID) async -> Bool {
        guard let source = books.first(where: { $0.files.contains { $0.id == fileID } }), source.id != target,
              let into = book(target), let file = source.files.first(where: { $0.id == fileID }), into.takes(file.format.kind)
        else { return false }
        var sourceID = source.id
        if source.files.count > 1 {
            guard let alone = await splitOff(fileID: fileID) else { return false }
            sourceID = alone
        }
        guard let from = indexOfBook(sourceID), let to = indexOfBook(target) else { return false }
        let other = books[from]
        var merged = books[to]
        let spareCover = merge(other, into: &merged)
        books[to] = merged
        books.remove(at: from)
        rebuildBookIndex()
        forgetUnused(files: [], covers: spareCover.map { [$0] } ?? [])
        save()
        await updateOverlaps(of: target)
        return true
    }

    // MARK: Book editor

    /// The chapters of every file of these books, by file, each file read with its own options. A file that
    /// cannot be read is left out.
    public func contents(of ids: [Book.ID]) async -> [UUID: [ChapterInfo]] {
        let sources = ids.compactMap(book).flatMap(fileSources)
        return await Task.detached(priority: .userInitiated) {
            var found: [UUID: [ChapterInfo]] = [:]
            for source in sources {
                if let content = try? BookOpener.open(url: source.url, format: source.file.format, options: source.file.options,
                                                      context: source.file.openContext) {
                    found[source.file.id] = content.chapters
                }
            }
            return found
        }.value
    }

    /// Arranges a book by hand: joins `others` to it as a merge does, then puts the files in the order of
    /// `layout`, each hiding the chapters it says, and keeps them so. The reading position, bookmarks and
    /// highlights stay on their chapters; one in a chapter now hidden goes to the same chapter in a file that
    /// shows it, newer files first, else to the nearest chapter shown. Returns false when `layout` does not
    /// list each file of these books once.
    @discardableResult
    public func applyLayout(_ layout: [FileLayout], joining others: [Book.ID] = [], to id: Book.ID) async -> Bool {
        var seen: Set<Book.ID> = [id]
        let ids = [id] + others.filter { seen.insert($0).inserted }
        func chosen() -> [Book]? {
            let found = ids.compactMap { self.book($0) }
            guard found.count == ids.count else { return nil }
            let files = found.flatMap(\.files).map(\.id)
            guard layout.count == files.count, Set(layout.map(\.file)) == Set(files) else { return nil }
            return found
        }
        guard let before = chosen(), canJoin(Set(ids)) || ids.count == 1 else { return false }
        let chapters = await contents(of: ids)
        // The books may have changed while the files were read.
        guard let found = chosen(), found.map(\.files) == before.map(\.files),
              let index = indexOfBook(id) else { return false }

        var book = found[0]
        let spareCovers = found.dropFirst().compactMap { merge($0, into: &book) }
        let old = book.files
        let byID = Dictionary(uniqueKeysWithValues: old.map { ($0.id, $0) })
        let new = layout.compactMap { entry -> BookFile? in
            guard var file = byID[entry.file] else { return nil }
            file.hiddenLeading = min(max(entry.hiddenLeading, 0), file.chapterCount)
            file.hiddenTrailing = min(max(entry.hiddenTrailing, 0), file.chapterCount - file.hiddenLeading)
            return file
        }
        book.files = new
        book.manualLayout = true
        if let position = book.position { book.position = Self.carried(position, from: old, to: new, contents: chapters) }
        for mark in book.bookmarks.indices {
            book.bookmarks[mark].position = Self.carried(book.bookmarks[mark].position, from: old, to: new, contents: chapters)
        }
        for mark in book.highlights.indices {
            book.highlights[mark].position = Self.carried(book.highlights[mark].position, from: old, to: new, contents: chapters)
        }
        books[index] = book
        let joined = Set(ids.dropFirst())
        books.removeAll { joined.contains($0.id) }
        rebuildBookIndex()
        forgetUnused(files: [], covers: spareCovers)
        save()
        return true
    }

    /// Lets the library arrange a book again: files in name order, chapters two files share hidden in the older.
    public func arrangeAutomatically(_ id: Book.ID) async {
        guard let index = indexOfBook(id) else { return }
        var book = books[index]
        let before = book.files
        book.manualLayout = false
        Self.sortByName(&book.files)
        // A file not on this device cannot be read to work its overlaps out again: it keeps what it hides,
        // except next to a file that is no longer its neighbour.
        let absent = book.files.filter { !hasLocalFile($0) }.map(\.id)
        let kept = book.files
        for file in book.files.indices where !absent.contains(book.files[file].id) {
            book.files[file].hiddenLeading = 0
            book.files[file].hiddenTrailing = 0
        }
        if !absent.isEmpty {
            var stale = kept
            Self.forgetStaleOverlaps(in: &stale, neighbours: Self.neighbours(before))
            for file in book.files.indices where absent.contains(book.files[file].id) {
                let whole = kept[file].chapterCount > 0 && kept[file].visibleCount == 0
                if !whole { book.files[file] = stale[file] }
            }
        }
        Self.relayout(&book, from: before)
        books[index] = book
        save(modified: [id])
        await updateOverlaps(of: id)
    }

    /// A place laid out over `old` files, moved to the same files arranged anew as `new`. A chapter still shown
    /// keeps the place. One now hidden sends it to the same chapter in another file that shows it, found in
    /// `contents`; failing that, to the nearest shown chapter of its own file, then of the nearest file, at
    /// the chapter's start.
    static func carried(_ position: ReadingPosition, from old: [BookFile], to new: [BookFile],
                        contents: [UUID: [ChapterInfo]]) -> ReadingPosition {
        guard let owner = owner(of: position.chapter, in: old), let place = new.firstIndex(where: { $0.id == owner.file }) else {
            return position
        }
        var starts: [Int] = []
        var start = 0
        for file in new {
            starts.append(start)
            start += file.visibleCount
        }
        func global(_ file: Int, _ local: Int) -> Int { starts[file] + local - new[file].visibleRange.lowerBound }
        var position = position
        position.bookFraction = nil
        let shown = new[place].visibleRange
        if shown.contains(owner.local) {
            position.chapter = global(place, owner.local)
            return position
        }
        let candidates = new.indices.compactMap { file -> Candidate? in
            guard file != place, let chapters = contents[new[file].id], chapters.count == new[file].chapterCount else { return nil }
            return Candidate(file: new[file].id, added: new[file].added, chapters: chapters, shown: new[file].visibleRange)
        }
        if let chapters = contents[owner.file], chapters.indices.contains(owner.local),
           let found = sameChapter(as: chapters[owner.local], among: candidates),
           let file = new.firstIndex(where: { $0.id == found.file }) {
            position.chapter = global(file, found.local)
            return position
        }
        // The text is not there to be found: the place goes to the start of the nearest chapter shown.
        position.block = 0
        position.fractionInChapter = 0
        position.offset = position.offset.map { _ in 0 }
        position.char = nil
        if !shown.isEmpty {
            position.chapter = global(place, owner.local < shown.lowerBound ? shown.lowerBound : shown.upperBound - 1)
            return position
        }
        for distance in 1..<max(new.count, 1) {
            if place + distance < new.count, !new[place + distance].visibleRange.isEmpty {
                position.chapter = global(place + distance, new[place + distance].visibleRange.lowerBound)
                return position
            }
            if place - distance >= 0, !new[place - distance].visibleRange.isEmpty {
                position.chapter = global(place - distance, new[place - distance].visibleRange.upperBound - 1)
                return position
            }
        }
        position.chapter = 0
        return position
    }

    // MARK: Contents

    /// Reads one file of a book again with another text encoding or way of cutting chapters. The reading
    /// position, bookmarks and highlights in it stay on the same text. Titles the reader gave its chapters are
    /// dropped, since the chapters change. Returns false when the file cannot be read that way.
    @discardableResult
    public func setOptions(_ options: OpenOptions, forFile fileID: UUID, in id: Book.ID) async -> Bool {
        guard let book = book(id), let file = book.files.first(where: { $0.id == fileID }),
              let place = book.files.firstIndex(where: { $0.id == fileID }) else { return false }
        let files = book.files
        let url = fileURL(file), format = file.format, previous = file.options, context = file.openContext
        // Where each place of this file was found, by the place as it was saved. The reader may save places
        // while the file is read again; those are found in another pass, so none is left on the old chapters.
        var moved: [PlaceKey: (from: ReadingPosition, to: ReadingPosition)] = [:]
        var chapters: [ChapterInfo]?
        var passes = 0
        while true {
            guard let index = indexOfBook(id), books[index].files == files else { return false }
            // The places in this file not found yet, in its own chapter numbers.
            var keys: [PlaceKey] = []
            var saved: [ReadingPosition] = []
            var places: [ReadingPosition] = []
            func collect(_ key: PlaceKey, _ position: ReadingPosition) {
                guard moved[key]?.from != position, let mine = Self.local(position, of: fileID, in: files) else { return }
                keys.append(key)
                saved.append(position)
                places.append(mine)
            }
            let current = books[index]
            if let position = current.position { collect(.position, position) }
            for mark in current.bookmarks { collect(.bookmark(mark.id), mark.position) }
            for mark in current.highlights { collect(.highlight(mark.id), mark.position) }
            if chapters != nil, places.isEmpty || passes >= 8 { break }
            passes += 1
            let reading = places
            let result = await Task.detached(priority: .userInitiated) { () -> (chapters: [ChapterInfo], places: [ReadingPosition])? in
                guard let new = try? BookOpener.open(url: url, format: format, options: options, context: context) else { return nil }
                let old = reading.isEmpty ? nil : try? BookOpener.open(url: url, format: format, options: previous, context: context)
                return (new.chapters, Self.relocate(reading, from: old, to: new))
            }.value
            guard let result else { return false }
            chapters = result.chapters
            for (key, (from, to)) in zip(keys, zip(saved, result.places)) { moved[key] = (from, to) }
            if let afterOptionsPass { await afterOptionsPass(passes) }
        }
        guard let chapters, let index = indexOfBook(id) else { return false }

        var updated = books[index]
        // Taken before the files change, which drops the share of the book kept with the place.
        let reading = updated.position
        updated.files[place].options = options
        updated.files[place].chapterCount = chapters.count
        updated.files[place].automatic = chapters.contains { $0.automatic }
        updated.files[place].titles = [:]
        let manual = updated.manualLayout
        if manual {
            // The reader's choice stands, cut to the chapters the file has now; nothing works it out again.
            let leading = min(updated.files[place].hiddenLeading, chapters.count)
            updated.files[place].hiddenLeading = leading
            updated.files[place].hiddenTrailing = min(updated.files[place].hiddenTrailing, chapters.count - leading)
        } else {
            // The overlaps with the neighbours are worked out again below.
            updated.files[place].hiddenLeading = 0
            updated.files[place].hiddenTrailing = 0
            if place > 0 { updated.files[place - 1].hiddenTrailing = 0 }
            if place + 1 < updated.files.count { updated.files[place + 1].hiddenLeading = 0 }
        }
        let new = updated.files
        // In a book arranged by hand a hidden chapter is not known to be in a neighbour, so a place in one
        // goes to the nearest chapter the file shows.
        func chapter(_ local: Int) -> Int? {
            manual ? Self.shownChapter(of: (fileID, local), in: new) : Self.chapter(of: (fileID, local), in: new)
        }
        func follow(_ key: PlaceKey, _ position: ReadingPosition) -> ReadingPosition {
            guard let found = moved[key], found.from == position else {
                // Only when the reader kept saving through every pass: the chapter number is the only guide left.
                guard var mine = Self.local(position, of: fileID, in: files) else { return Self.moved(position, from: files, to: new) }
                // Its block may not be in the new chapter, so it goes to the chapter's start.
                mine.chapter = chapter(min(mine.chapter, max(chapters.count - 1, 0))) ?? 0
                mine.block = 0
                mine.fractionInChapter = 0
                mine.offset = mine.offset.map { _ in 0 }
                mine.char = nil
                return mine
            }
            var to = found.to
            if manual, new[place].visibleRange.contains(to.chapter) == false {
                // A hidden chapter: the place goes to the start of the nearest one shown.
                to.block = 0
                to.fractionInChapter = 0
                to.offset = to.offset.map { _ in 0 }
                to.char = nil
            }
            to.chapter = chapter(to.chapter) ?? 0
            return to
        }
        if let position = reading {
            var place = follow(.position, position)
            place.bookFraction = nil
            updated.position = place
        }
        for mark in updated.bookmarks.indices {
            updated.bookmarks[mark].position = follow(.bookmark(updated.bookmarks[mark].id), updated.bookmarks[mark].position)
        }
        for mark in updated.highlights.indices {
            updated.highlights[mark].position = follow(.highlight(updated.highlights[mark].id), updated.highlights[mark].position)
        }
        books[index] = updated
        save(modified: [id])
        await updateOverlaps(of: id)
        return true
    }

    private enum PlaceKey: Hashable {
        case position
        case bookmark(UUID)
        case highlight(UUID)
    }

    /// Where places of one file stand after it is cut into chapters another way. Each place is turned into a
    /// count of characters from the start of the file and found at that count again, then on the block that
    /// starts with the same words when there is one nearby. When the text itself changed, as with another
    /// encoding, the place keeps its share of the file. Places come and go in the file's own chapter numbers.
    public nonisolated static func relocate(_ places: [ReadingPosition], from old: (any BookContent)?, to new: any BookContent) -> [ReadingPosition] {
        guard !places.isEmpty else { return [] }
        guard !new.chapters.isEmpty else {
            return places.map { place in
                var place = place
                place.chapter = 0
                place.block = 0
                place.fractionInChapter = 0
                place.offset = place.offset.map { _ in 0 }
                place.char = nil
                return place
            }
        }
        let after = TextMap(new)
        let before = old.map(TextMap.init)
        return places.map { place in
            var target = 0
            var same = false
            if let before, !before.lengths.isEmpty {
                let at = before.characters(upTo: place)
                same = before.total == after.total
                target = same || before.total == 0 ? at : Int(Double(at) / Double(before.total) * Double(after.total))
            } else {
                // Without the old chapters, the chapter number is the only guide.
                target = after.starts[min(max(place.chapter, 0), after.starts.count - 1)]
            }
            var (chapter, block, inner) = after.place(of: target)
            var offset: Int? = same ? inner : place.offset.map { _ in 0 }
            if !place.snippet.isEmpty, let found = Self.find(place.snippet, near: (chapter, block), in: new),
               found.chapter != chapter || found.block != block || !same {
                chapter = found.chapter
                block = found.block
                offset = place.offset
            }
            var result = place
            result.chapter = chapter
            result.block = block
            result.offset = offset
            // The old character counted in the old chapter; it is worked out again in the new one below, or
            // left out so the block and offset decide.
            result.char = nil
            // When the words changed, as with another encoding, the place keeps the words it now stands on,
            // so it is found there again and its line is kept.
            if !place.snippet.isEmpty, let blocks = try? new.blocks(inChapter: chapter), blocks.indices.contains(block) {
                let words = blocks[block].plainText
                if !words.hasPrefix(place.snippet) { result.snippet = String(words.prefix(place.snippet.count)) }
            }
            if let blocks = try? new.blocks(inChapter: chapter), blocks.indices.contains(block) {
                result.char = ChapterText.anchor(chapter: chapter, block: block, offset: offset ?? 0, in: blocks).char
            }
            let count = after.lengths[chapter].count
            result.fractionInChapter = count > 0 ? Double(block) / Double(count) : 0
            result.chapterTitle = new.chapters[chapter].title
            return result
        }
    }

    /// The block nearest to `start` that begins with `snippet`: in the same chapter first, then in the ones
    /// on either side.
    private nonisolated static func find(_ snippet: String, near start: (chapter: Int, block: Int), in content: any BookContent) -> (chapter: Int, block: Int)? {
        for chapter in [start.chapter, start.chapter - 1, start.chapter + 1] where content.chapters.indices.contains(chapter) {
            let blocks = (try? content.blocks(inChapter: chapter)) ?? []
            let found = blocks.indices.filter { blocks[$0].plainText.hasPrefix(snippet) }
            let goal = chapter == start.chapter ? start.block : (chapter < start.chapter ? Int.max : 0)
            if let best = found.min(by: { abs($0 - goal) < abs($1 - goal) }) { return (chapter, best) }
        }
        return nil
    }

    /// How many characters each block of a file holds, to find the same place when its chapters change.
    private struct TextMap {
        var lengths: [[Int]] = []
        var starts: [Int] = []
        var total = 0

        init(_ content: any BookContent) {
            for index in content.chapters.indices {
                let blocks = (try? content.blocks(inChapter: index)) ?? []
                starts.append(total)
                let sizes = blocks.map { $0.plainText.utf16.count }
                lengths.append(sizes)
                total += sizes.reduce(0, +)
            }
        }

        /// Characters from the start of the file to a place in it.
        func characters(upTo place: ReadingPosition) -> Int {
            let chapter = min(max(place.chapter, 0), lengths.count - 1)
            let sizes = lengths[chapter]
            if sizes.indices.contains(place.block) {
                return starts[chapter] + sizes[..<place.block].reduce(0, +) + min(max(place.offset ?? 0, 0), sizes[place.block])
            }
            return starts[chapter] + Int(min(max(place.fractionInChapter, 0), 1) * Double(sizes.reduce(0, +)))
        }

        /// The chapter, block and offset in the block that so many characters from the start of the file fall on.
        func place(of characters: Int) -> (chapter: Int, block: Int, offset: Int) {
            for chapter in lengths.indices {
                let size = lengths[chapter].reduce(0, +)
                guard characters < starts[chapter] + size else { continue }
                var start = starts[chapter]
                for (block, length) in lengths[chapter].enumerated() {
                    if characters < start + length { return (chapter, block, max(characters - start, 0)) }
                    start += length
                }
            }
            let last = lengths.indices.last ?? 0
            return (last, max((lengths.last?.count ?? 1) - 1, 0), 0)
        }
    }

    /// Gives a chapter of a book its own title, or with an empty title gives it back the one the file has.
    /// `chapter` counts through the whole book.
    public func renameChapter(book id: Book.ID, chapter: Int, title: String) {
        guard let index = indexOfBook(id), let owner = Self.owner(of: chapter, in: books[index].files),
              let file = books[index].files.firstIndex(where: { $0.id == owner.file }) else { return }
        let title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        var book = books[index]
        book.files[file].titles[owner.local] = title.isEmpty ? nil : title
        // Saved places keep the title of their chapter to find it again; with the new one they still do.
        // An empty title makes them trust the chapter number.
        if book.position?.chapter == chapter { book.position?.chapterTitle = title }
        for mark in book.bookmarks.indices where book.bookmarks[mark].position.chapter == chapter {
            book.bookmarks[mark].position.chapterTitle = title
        }
        for mark in book.highlights.indices where book.highlights[mark].position.chapter == chapter {
            book.highlights[mark].position.chapterTitle = title
        }
        books[index] = book
        save(modified: [id])
    }

    // MARK: Changes

    /// Gives a book a cover picture (for example one the reader made), or takes it away so the drawn cover returns.
    /// The new picture is written before the old one goes: when it cannot be written the book keeps the cover it
    /// has. The old cover is deleted only when no other book uses the same name.
    /// `source` tells where the picture came from, which travels with it.
    public func setCover(_ image: Data?, for id: Book.ID, source: CoverSource = .user) {
        guard let index = indexOfBook(id) else { return }
        let old = books[index].coverName
        if let image {
            // A new name each time, so views that cache by location pick up the new picture.
            let name = "\(id.uuidString)-\(UUID().uuidString.prefix(8)).jpg"
            let images = Self.coverImages(image)
            guard writeCover(images, named: name) else { return }
            books[index].coverName = name
            books[index].coverThumb = Self.coverThumb(images)
            books[index].coverSource = source
        } else {
            books[index].coverName = nil
            books[index].coverThumb = nil
            books[index].coverSource = nil
        }
        save(modified: [id])
        explicitRevision = revision
        if let old { forgetUnused(files: [], covers: [old]) }
    }

    /// Sets what the shelf shows about a book. An empty title keeps the old one; a title the reader typed is the
    /// book's own, no longer a file name. An empty series takes the book out of its series.
    public func setDetails(title: String, author: String, series: String?, seriesIndex: Double?, for id: Book.ID) {
        guard let index = indexOfBook(id) else { return }
        let title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        // A title the reader saved is theirs, even when it is the file's name kept as it was.
        if !title.isEmpty {
            books[index].title = title
            books[index].untitled = false
        }
        books[index].author = author.trimmingCharacters(in: .whitespacesAndNewlines)
        let series = series?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        books[index].series = series.isEmpty ? nil : series
        books[index].seriesIndex = series.isEmpty ? nil : seriesIndex
        save(modified: [id])
    }

    /// Sets the status. A book that becomes finished is dated now; any other status clears it.
    public func setStatus(_ status: ReadingStatus, for ids: Set<Book.ID>, at date: Date = .now) {
        guard !ids.isEmpty else { return }
        for id in ids {
            guard let index = indexOfBook(id) else { continue }
            if status == .finished {
                // A book already finished keeps its date, or its lack of one.
                if books[index].status != .finished { books[index].finished = date }
            } else {
                books[index].finished = nil
            }
            books[index].status = status
            // Chosen by the reader: not the automatic status any more, even where it stays Reading.
            books[index].edited[Self.implicitStatusPart] = nil
        }
        save(modified: ids)
        if ids.count == 1 { explicitRevision = revision }
    }

    /// Takes books off the shelf at the reader's request into Recently Deleted, with their stored files and covers,
    /// except those another book still lists: two books can share a cover file (one named by its bytes) or a stored
    /// file. Nothing is deleted. A book whose Recently Deleted record cannot be written stays on the shelf.
    public func remove(_ ids: Set<Book.ID>, offersUndo: Bool = true) {
        let shelf = books
        let removed = books.filter { ids.contains($0.id) }
        books.removeAll { ids.contains($0.id) }
        let kept = keepDeleted(removed, elsewhere: false)
        if kept.count < removed.count { books = shelf.filter { !kept.contains($0.id) } }
        rebuildBookIndex()
        guard !kept.isEmpty else { return }
        save()
        // Removed again: a return not sent yet (put back, or added by hand) is no longer one.
        forgetRestored(kept)
        if ids.count == 1 { explicitRevision = revision }
        noteRemoval(removed.filter { kept.contains($0.id) }, offersUndo: offersUndo)
    }

    /// A checkpoint saves only the moving place. A stop or a status change writes the ordinary shelf.
    public func savePosition(_ position: ReadingPosition, for id: Book.ID, checkpoint: Bool = false) {
        guard let index = indexOfBook(id) else { return }
        let now = clock()
        let startsReading = books[index].status == .toRead || books[index].status == .paused
        // The index stores dates to the second. Repeated stops in that second have identical stored values.
        if !startsReading, !checkpoint, checkpoints == nil, !shelfUnwritten, !storedLibraryUnreadable, !pendingOnDisk,
           books[index].position == position, let previous = books[index].lastRead,
           floor(previous.timeIntervalSince1970) == floor(now.timeIntervalSince1970) { return }
        books[index].position = position
        books[index].lastRead = now
        if libraryFileUnreadable {
            try? ReadingCheckpoints.recordWhileProtected(.init(position: position, lastRead: now), for: id, in: root, index: indexURL)
        }
        if startsReading {
            books[index].status = .reading
            implicitStatus.insert(id)
        } else if checkpoint, !shelfUnwritten, !storedLibraryUnreadable, !pendingOnDisk, savedParts.count == books.count {
            do {
                var next = try checkpoints ?? ReadingCheckpoints(shelf: SHA256Hex.of(fileAt: indexURL).sha)
                next.places[id] = .init(position: position, lastRead: now)
                try next.write(to: checkpointsURL)
                checkpoints = next
                revision += 1
                return
            } catch {
                // The regular write also records a failure for retry if neither file can be written.
            }
        }
        save(modified: [id], skipPartCheck: !startsReading)
    }

    /// Replaces the bookmarks of a book.
    public func setBookmarks(_ bookmarks: [Bookmark], for id: Book.ID) {
        guard let index = indexOfBook(id), books[index].bookmarks != bookmarks else { return }
        books[index].bookmarks = bookmarks
        // Marks are dated where they change, as their saves skip the part check.
        books[index].edited[BookPart.bookmarks.rawValue] = clock()
        save(modified: [id], skipPartCheck: true)
    }

    public func setHighlights(_ highlights: [Highlight], for id: Book.ID) {
        guard let index = indexOfBook(id), books[index].highlights != highlights else { return }
        books[index].highlights = highlights
        books[index].edited[BookPart.highlights.rawValue] = clock()
        save(modified: [id], skipPartCheck: true)
        explicitRevision = revision
    }

    /// Stores how the pages of a book of fixed pages are shown; nil gives the book back to its series' and the
    /// app's settings.
    public func setPageSettings(_ settings: PageSettings?, for id: Book.ID) {
        let settings = settings?.isEmpty == true ? nil : settings
        guard let index = indexOfBook(id), books[index].pageSettings != settings else { return }
        books[index].pageSettings = settings
        save(modified: [id])
    }

    public func setReplacements(_ replacements: [TextReplacement], for id: Book.ID) {
        guard let index = indexOfBook(id), books[index].replacements != replacements else { return }
        books[index].replacements = replacements
        save(modified: [id])
    }

    // MARK: Sync

    /// Whether the stored copy of a file is on this device. A book synced from another device has its files
    /// fetched only when it is opened.
    public func hasLocalFile(_ file: BookFile) -> Bool {
        FileManager.default.fileExists(atPath: fileURL(file).path)
    }

    /// Puts a book as another device has it on the shelf: a new one is added, one already here is replaced.
    /// Its places must already be laid out over its files. Stored copies of files are kept, also those the book no
    /// longer lists: such a file moved to another book that may not be on this shelf yet, and its copy here may be
    /// the only one. A cover no book uses any more is deleted.
    public func applyRemote(_ book: Book) {
        applyRemote([book])
    }

    /// `keepingOldCovers` keeps the covers the incoming versions replaced too, for an import, which only adds.
    /// False when the shelf could not be written.
    @discardableResult
    func applyRemote(_ incoming: [Book], keepingOldCovers: Bool = false) -> Bool {
        guard !incoming.isEmpty else { return true }
        var oldCovers: [String] = []
        var incomingIDs: Set<Book.ID> = []
        for book in incoming {
            incomingIDs.insert(book.id)
            // A book put back on another device returns here from Recently Deleted, with its files and cover.
            if indexOfBook(book.id) == nil { takeBack(book.id) }
            if let index = indexOfBook(book.id) {
                let old = books[index]
                if let cover = old.coverName, cover != book.coverName { oldCovers.append(cover) }
                books[index] = book
            } else {
                bookIndex[book.id] = books.count
                books.append(book)
            }
        }
        // Files the incoming versions dropped stay in Files/ until a verified sweep may delete them.
        if !keepingOldCovers { forgetUnused(files: [], covers: oldCovers) }
        return save(modified: incomingIDs, remote: incomingIDs)
    }

    /// Takes a book off the shelf because it was removed on another device, into Recently Deleted. Its stored files
    /// and cover go with it, unless another book still lists them, or they are kept where they are: the stored files
    /// named in `keepingFiles` (handed to a book that does not list them here yet), and the cover with `keepingCover`.
    public func removeRemote(_ id: Book.ID) {
        removeRemote(id, keepingFiles: [], keepingCover: false)
    }

    /// `removedAt` is when it was removed there (the library's stamp). False when its Recently Deleted record could not
    /// be written: it then stays on the shelf, for a later sync to try again.
    @discardableResult
    func removeRemote(_ id: Book.ID, keepingFiles: Set<String>, keepingCover: Bool, removedAt: Date? = nil) -> Bool {
        guard let index = indexOfBook(id) else { return true }
        let book = books.remove(at: index)
        guard keepDeleted([book], elsewhere: true, removedAt: removedAt, keepingFiles: keepingFiles,
                          keepingCover: keepingCover).contains(id) else {
            books.insert(book, at: index)
            rebuildBookIndex()
            return false
        }
        rebuildBookIndex()
        save(remote: [id])
        return true
    }

    /// Deletes the stored copies of a book's files here, leaving the book on the shelf. Nothing else is touched;
    /// nothing at all while a library file cannot be read.
    func removeLocalCopies(of files: [BookFile]) {
        guard !storedLibraryUnreadable else { return }
        for file in files { try? FileManager.default.removeItem(at: fileURL(file)) }
    }

    /// Deletes the stored files and covers among these that no book on the shelf lists. While a library file cannot
    /// be read, nothing: a book the shelf lacks may list them.
    private func forgetUnused(files: [BookFile], covers: [String]) {
        guard !storedLibraryUnreadable else { return }
        let usedFiles = Set(books.flatMap { $0.files.map(\.storedName) })
        for file in files where !usedFiles.contains(file.storedName) { try? FileManager.default.removeItem(at: fileURL(file)) }
        let usedCovers = Set(books.compactMap(\.coverName))
        for cover in Set(covers) where !usedCovers.contains(cover) { removeCover(named: cover) }
    }

    /// File locations of a book, to open its content off the main actor. Every chapter of every file is read
    /// the usual way; `fileSources(for:)` reads the book as the shelf shows it.
    public func sources(for book: Book) -> [(url: URL, format: BookFormat)] {
        book.files.map { (fileURL($0), $0.format) }
    }

    /// Opens all files of a book as one text, every chapter of every file read the usual way.
    public nonisolated static func open(_ sources: [(url: URL, format: BookFormat)]) throws -> CombinedContent {
        CombinedContent(parts: try sources.map { try BookOpener.open(url: $0.url, format: $0.format) })
    }

    /// The files of a book and where they are stored, to open it off the main actor.
    public func fileSources(for book: Book) -> [FileSource] {
        book.files.map { FileSource(url: fileURL($0), file: $0) }
    }

    /// Opens all files of a book as one text, as the shelf shows it: each file read with its own options,
    /// chapters a newer file also has left out, and the titles the reader gave chapters in place.
    public nonisolated static func open(_ sources: [FileSource]) throws -> CombinedContent {
        CombinedContent(parts: try sources.map {
                            try BookOpener.open(url: $0.url, format: $0.file.format, options: $0.file.options, context: $0.file.openContext)
                        },
                        files: sources.map(\.file))
    }
}
