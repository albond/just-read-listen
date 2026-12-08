import Foundation
import Library
import Observation
import ReaderCore

/// A file opened only to view: a library of its own in the caches folder, which the reader reads like any
/// library, with no sync, no watch link and no statistics. Nothing of it reaches the shelf. The place, bookmarks
/// and notes are remembered by the file's content hash (`ViewerPlaces`), and the folder is removed on closing
/// while the files it was made from are still there.
@MainActor
@Observable
final class ViewerSession: Identifiable {
    enum State: Equatable {
        case preparing
        case ready
        case failed(String)
    }

    let id = UUID()
    /// The files as they were handed over: books, or archives of books.
    let sources: [URL]
    let root: URL
    /// The viewer's own library, holding only the files being viewed.
    let store: LibraryStore
    private(set) var state: State = .preparing
    /// The book on screen; nil while the reader picks one of several.
    var bookID: Book.ID?
    /// Each viewed book's content hash, the key its place is remembered by.
    @ObservationIgnored private var hashes: [Book.ID: String] = [:]
    @ObservationIgnored private var ended = false

    init(sources: [URL]) {
        self.sources = sources
        root = Self.base.appendingPathComponent(id.uuidString, isDirectory: true)
        store = LibraryStore(root: root)
        Self.active.insert(id)
    }

    /// Where viewer libraries live: the caches folder, which the system may empty when space is short.
    static var base: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("Viewer", isDirectory: true)
    }

    /// Sessions open now, whose folders must stay.
    private static var active: Set<UUID> = []

    /// Copies the files into the viewer's library (archives unpacked), and puts back what was remembered of each.
    func prepare() async {
        Self.sweep()
        // What the copies are made from, so a viewer left open when the app ended is cleared only while those
        // files are still there. The received files stay: the viewer's copies are not kept.
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try? ReceivedFiles.viewerManifest(for: sources, bookmark: Self.bookmark).write(to: root.appendingPathComponent(Self.manifestName))
        let report = await store.importFiles(sources, grouping: false)
        guard !store.books.isEmpty else {
            state = .failed(Self.reason(report))
            return
        }
        let files = store.books.compactMap { book in book.files.first.map { (book.id, store.fileURL($0)) } }
        let found = await Task.detached(priority: .userInitiated) {
            files.compactMap { id, url in ContentHash.of(url).map { (id, $0) } }
        }.value
        for (id, hash) in found {
            hashes[id] = hash
            if let marks = ViewerPlaces.shared.marks(for: hash) { store.apply(marks, to: id) }
        }
        if store.books.count == 1 { bookID = store.books[0].id }
        state = .ready
    }

    /// The books to pick from, in the order they came.
    var books: [Book] { store.books }

    /// Several books came: closing one goes back to the list.
    var hasChoice: Bool { store.books.count > 1 }

    /// Keeps the marks of every viewed book on this device.
    func remember() {
        guard !ended else { return }
        for book in store.books {
            guard let hash = hashes[book.id] else { continue }
            let marks = ViewerMarks(of: book)
            // A book only looked at in the list leaves nothing, and forgets nothing it had.
            if marks.isEmpty, ViewerPlaces.shared.marks(for: hash) == nil { continue }
            ViewerPlaces.shared.remember(marks, for: hash)
        }
    }

    /// The viewer's copy of a book's file and the name it came with, for adding it to the library.
    func storedFile(of id: Book.ID) -> (url: URL, name: String)? {
        guard let book = store.book(id), let file = book.files.first else { return nil }
        return (store.fileURL(file), file.originalName)
    }

    func marks(of id: Book.ID) -> ViewerMarks? {
        store.book(id).map { ViewerMarks(of: $0) }
    }

    /// The book went into the library: its place there is the one to keep, so the viewer's memory of it goes.
    func added(_ id: Book.ID) {
        if let hash = hashes[id] { ViewerPlaces.shared.forget(hash) }
        hashes[id] = nil
    }

    /// Closes the viewer: the places are kept, the copies removed while the files they were made from are still
    /// there. A received file goes from the Inbox only if it went into the library.
    func end() {
        guard !ended else { return }
        remember()
        ended = true
        Self.active.remove(id)
        ViewerHub.shared.remove(id)
        if ReceivedFiles.viewerCopiesMayGo(sources: sources, exists: Self.exists) {
            try? FileManager.default.removeItem(at: root)
        }
        ExternalOpener.removeInboxCopies(sources)
    }

    /// The file the copies are made from, beside them.
    private static let manifestName = "viewer-sources.json"

    private static func exists(_ url: URL) -> Bool {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        return FileManager.default.fileExists(atPath: url.path)
    }

    /// A bookmark of a source, made while it can be reached, so a later launch can still find it (on the Mac the
    /// sandbox lets the app reach the user's own file again only through one).
    private static func bookmark(_ url: URL) -> Data? {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        return try? SecurityBookmark.data(for: url, readOnly: true)
    }

    private static func resolve(_ bookmark: Data) -> URL? {
        var stale = false
        return try? URL(resolvingBookmarkData: bookmark, options: SecurityBookmark.resolveOptions(), relativeTo: nil, bookmarkDataIsStale: &stale)
    }

    /// Removes the folders of viewers that were not closed, as when the app was ended while one was open, when
    /// the files they were made from are still there; a folder that can't tell is kept.
    private static func sweep() {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: base.path)) ?? []
        for name in names where !active.contains(where: { $0.uuidString == name }) {
            let folder = base.appendingPathComponent(name)
            let manifest = try? Data(contentsOf: folder.appendingPathComponent(manifestName))
            guard ReceivedFiles.viewerCopiesMayGo(manifest: manifest, resolve: resolve, exists: exists) else { continue }
            try? FileManager.default.removeItem(at: folder)
        }
    }

    private static func reason(_ report: ImportReport) -> String {
        if report.protectedCount > 0 { return String(localized: "This book is protected and can't be opened.") }
        if let archive = report.archiveSkips.first, let message = archive.message { return message }
        return String(localized: "This file could not be opened.")
    }
}

/// A file from the viewer went into the library, for the shelf to tell about and open.
struct AddedFromViewer: Identifiable {
    let id = UUID()
    let book: Book.ID?
    let report: ImportReport
    let grouping: Bool?
}

/// The viewers open now, by id, so a Mac window can find its own, and the word from a viewer to the shelf.
@MainActor
@Observable
final class ViewerHub {
    static let shared = ViewerHub()

    @ObservationIgnored private var sessions: [UUID: ViewerSession] = [:]
    /// The last file added from a viewer, until a shelf takes it.
    private(set) var added: AddedFromViewer?

    func register(_ session: ViewerSession) { sessions[session.id] = session }

    func session(_ id: UUID) -> ViewerSession? { sessions[id] }

    func remove(_ id: UUID) { sessions[id] = nil }

    func announce(_ item: AddedFromViewer) { added = item }

    func takeAdded() -> AddedFromViewer? {
        defer { added = nil }
        return added
    }
}
