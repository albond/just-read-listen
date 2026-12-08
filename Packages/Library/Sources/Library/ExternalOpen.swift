import Foundation
import Formats
import ReaderCore
import Synchronization

/// What happens to a file opened in the app from Files, Finder, Mail or another app's share sheet.
public enum ExternalOpenChoice: String, CaseIterable, Sendable, Identifiable {
    /// Ask each time: add it to the library, or just open it.
    case ask
    /// Import it, as the import button does.
    case add
    /// Open it in the reader without putting it on the shelf.
    case view

    public var id: String { rawValue }
}

/// The remembered answer for files from other apps, kept on this device only.
public struct ExternalOpenPreference: @unchecked Sendable {
    /// The UserDefaults key, shared with the setting in the app.
    public static let key = "openFromOtherApps"

    private let defaults: UserDefaults

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    public var choice: ExternalOpenChoice {
        get { defaults.string(forKey: Self.key).flatMap(ExternalOpenChoice.init(rawValue:)) ?? .ask }
        nonmutating set {
            if newValue == .ask { defaults.removeObject(forKey: Self.key) } else { defaults.set(newValue.rawValue, forKey: Self.key) }
        }
    }
}

/// A file handed to the app from outside, as far as it could be read quickly.
public struct ExternalFile: Sendable, Identifiable, Equatable {
    public enum Kind: Sendable, Equatable {
        /// One book.
        case book(BookFormat)
        /// An archive of books, with how many books it holds (an archive inside counts as several).
        case archive(books: Int)
        /// Not something the app reads.
        case unreadable
    }

    public var id: URL { url }
    public var url: URL
    public var name: String
    public var kind: Kind
    /// SHA-256 of the file's bytes, in hex; nil for archives and files that could not be read.
    public var contentHash: String?
    /// The library book that holds the very same file.
    public var libraryBook: Book.ID?
    /// A book in Recently Deleted that holds the very same file, when no book on the shelf does.
    public var deletedBook: Book.ID?
    public var title: String?
    public var author: String?
    /// A small cover picture (JPEG), when the file has one.
    public var cover: Data?

    public init(url: URL, name: String? = nil, kind: Kind, contentHash: String? = nil, libraryBook: Book.ID? = nil,
                title: String? = nil, author: String? = nil, cover: Data? = nil) {
        self.url = url
        self.name = name ?? url.lastPathComponent
        self.kind = kind
        self.contentHash = contentHash
        self.libraryBook = libraryBook
        self.title = title
        self.author = author
        self.cover = cover
    }

    /// How many books opening this file can give.
    public var bookCount: Int {
        switch kind {
        case .book: 1
        case .archive(let books): books
        case .unreadable: 0
        }
    }

    /// The title to show: the book's own, else the file name without its ending.
    public var displayTitle: String {
        if let title, !title.isEmpty { return title }
        return BookFormat.stem(of: name)
    }
}

/// What to do with files opened from outside.
public enum ExternalOpenRoute: Sendable, Equatable {
    /// Every file is already in the library: open this book there.
    case openInLibrary(Book.ID)
    /// Ask whether to add these files or just open them. `known` are library books some of the files already are.
    case ask(files: [ExternalFile], known: [Book.ID])
    /// Import these files.
    case add([URL])
    /// Open this one book file in the viewer.
    case view(URL)
    /// Open in the viewer, but there are several books: the reader picks one first.
    case pick([URL])
    /// Nothing that can be opened.
    case nothing
    /// Some of the files are books in Recently Deleted: ask whether to restore those (`books`) or just open the
    /// files. `files` are all the files not in the library.
    case askRestore(books: [Book.ID], files: [ExternalFile])
}

/// Decides what happens to files opened from outside. Pure: it only looks at what was found out about the files.
public enum ExternalOpenRouter {
    /// The first step, before any question. Files already in the library are not asked about; when all of them
    /// are, the first one's book opens.
    public static func route(_ files: [ExternalFile], choice: ExternalOpenChoice) -> ExternalOpenRoute {
        let known = unique(files.compactMap(\.libraryBook))
        let fresh = files.filter { $0.libraryBook == nil && $0.kind != .unreadable }
        guard !fresh.isEmpty else {
            if let first = known.first { return .openInLibrary(first) }
            // Unreadable files go to the import, which says why each could not be opened.
            return files.isEmpty ? .nothing : .add(files.map(\.url))
        }
        // A file of a removed book: put the book back, with its place and notes, rather than add it again.
        let deleted = unique(fresh.compactMap(\.deletedBook))
        if !deleted.isEmpty { return .askRestore(books: deleted, files: fresh) }
        switch choice {
        case .ask: return .ask(files: fresh, known: known)
        case .add: return .add(fresh.map(\.url))
        case .view: return view(fresh)
        }
    }

    /// The answer to the question, for the files it was about.
    public static func answer(_ choice: ExternalOpenChoice, for files: [ExternalFile]) -> ExternalOpenRoute {
        switch choice {
        case .ask: .ask(files: files, known: [])
        case .add: files.isEmpty ? .nothing : .add(files.map(\.url))
        case .view: view(files)
        }
    }

    /// After "Restore": the files of the restored books are in the library again and the first opens there; the
    /// other files go on as they would have.
    public static func afterRestore(_ files: [ExternalFile], restored: [Book.ID], choice: ExternalOpenChoice) -> ExternalOpenRoute {
        let others = files.filter { $0.deletedBook == nil }
        if others.isEmpty { return restored.first.map { .openInLibrary($0) } ?? .nothing }
        return route(others, choice: choice)
    }

    /// "Just Open" for files of removed books: they open in the viewer, as any file would.
    public static func justOpen(_ files: [ExternalFile]) -> ExternalOpenRoute { view(files) }

    /// One book opens at once; several books, in several files or in one archive, are picked from first.
    static func view(_ files: [ExternalFile]) -> ExternalOpenRoute {
        let readable = files.filter { $0.bookCount > 0 }
        let total = readable.reduce(0) { $0 + $1.bookCount }
        if total == 0 { return .nothing }
        if total == 1, let only = readable.first, case .book = only.kind { return .view(only.url) }
        return .pick(readable.map(\.url))
    }

    private static func unique(_ ids: [Book.ID]) -> [Book.ID] {
        var seen: Set<Book.ID> = []
        return ids.filter { seen.insert($0).inserted }
    }
}

/// SHA-256 of a file's bytes, read in pieces so a large file is never held in memory at once.
public enum ContentHash {
    public static func of(_ url: URL) -> String? {
        SecurityScopedAccess.withAccess(to: url) {
            (try? SHA256Hex.of(fileAt: url))?.sha
        }
    }

    public static func of(_ data: Data) -> String {
        SHA256Hex.of(data)
    }
}

extension LibraryStore {
    /// Hashes of stored library files, by path: a stored file never changes, so each is read once.
    nonisolated static let storedHashes = Mutex<[String: String]>([:])

    /// The library book that holds a file with exactly these bytes here. Only stored files of the same size and
    /// format are read, so the check stays quick in a large library. A file whose copy is not on this device (its
    /// download removed, or never fetched) does not count, whatever hash was seen for it before.
    public func book(withContentHash hash: String, size: Int, format: BookFormat?) async -> Book.ID? {
        let candidates: [(Book.ID, URL, String)] = books.flatMap { book in
            book.files.filter { $0.byteCount == size && (format == nil || $0.format == format) && hasLocalFile($0) }
                .map { (book.id, fileURL($0), fileURL($0).path) }
        }
        guard !candidates.isEmpty else { return nil }
        return await Task.detached(priority: .userInitiated) {
            for (id, url, name) in candidates {
                let known = Self.storedHashes.withLock { $0[name] }
                let found = known ?? ContentHash.of(url)
                if known == nil, let found { Self.storedHashes.withLock { $0[name] = found } }
                if found == hash { return id }
            }
            return nil
        }.value
    }

    /// `book(withContentHash:size:format:)` for many files at once, by their keys: each library file is looked at once,
    /// however many files ask, so an import of many files into a large library stays quick.
    func books(withContentHashes wanted: [Int: (hash: String, size: Int, format: BookFormat)]) async -> [Int: Book.ID] {
        let sizes = Set(wanted.values.map(\.size))
        var candidates: [Int: [(book: Book.ID, format: BookFormat, path: String)]] = [:]
        for book in books {
            for file in book.files where sizes.contains(file.byteCount) {
                let path = fileURL(file).path
                guard FileManager.default.fileExists(atPath: path) else { continue }
                candidates[file.byteCount, default: []].append((book.id, file.format, path))
            }
        }
        guard !candidates.isEmpty else { return [:] }
        return await Task.detached(priority: .userInitiated) {
            var out: [Int: Book.ID] = [:]
            for (key, item) in wanted.sorted(by: { $0.key < $1.key }) {
                for candidate in candidates[item.size] ?? [] where candidate.format == item.format {
                    let known = Self.storedHashes.withLock { $0[candidate.path] }
                    let found = known ?? ContentHash.of(URL(fileURLWithPath: candidate.path))
                    if known == nil, let found { Self.storedHashes.withLock { $0[candidate.path] = found } }
                    if found == item.hash {
                        out[key] = candidate.book
                        break
                    }
                }
            }
            return out
        }.value
    }

    /// Reads what can be read quickly about files from outside: kind, content hash, title, author and cover,
    /// and whether the library already holds the same file. Metadata that takes longer than `metadataBudget`
    /// is left out, so the question is not held up by a large book.
    public func describeExternal(_ urls: [URL], metadataBudget: Duration = .seconds(1)) async -> [ExternalFile] {
        var result: [ExternalFile] = []
        for url in urls {
            var file = await Task.detached(priority: .userInitiated) { Self.quickLook(url) }.value
            if case .book(let format) = file.kind, let hash = file.contentHash {
                let size = Self.fileSize(url)
                file.libraryBook = await book(withContentHash: hash, size: size, format: format)
                if file.libraryBook == nil { file.deletedBook = await deletedBook(withContentHash: hash, size: size, format: format) }
                if file.libraryBook == nil {
                    let found = await Self.metadata(of: url, within: metadataBudget)
                    file.title = found?.title
                    file.author = found?.author
                    file.cover = found?.cover
                }
            }
            result.append(file)
        }
        return result
    }

    nonisolated static func fileSize(_ url: URL) -> Int {
        SecurityScopedAccess.withAccess(to: url) {
            (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0
        }
    }

    /// The kind of a file and its hash; for an archive, how many books it holds.
    nonisolated static func quickLook(_ url: URL) -> ExternalFile {
        let name = url.lastPathComponent
        if let format = BookFormat(fileName: name) {
            guard let hash = ContentHash.of(url) else { return ExternalFile(url: url, kind: .unreadable) }
            return ExternalFile(url: url, kind: .book(format), contentHash: hash)
        }
        guard ArchiveKind(fileName: name) != nil else { return ExternalFile(url: url, kind: .unreadable) }
        return SecurityScopedAccess.withAccess(to: url) {
            guard let archive = try? BookArchive(url: url) else { return ExternalFile(url: url, kind: .archive(books: 0)) }
            defer { archive.releaseMemory() }
            var books = 0
            for item in archive.items {
                let parts = item.path.split(separator: "/")
                guard !parts.contains(where: { $0.hasPrefix(".") || $0 == "__MACOSX" }) else { continue }
                if BookFormat(fileName: item.name) != nil { books += 1 }
                // An archive inside may hold any number of books: it is enough to know there is a choice.
                else if ArchiveKind(fileName: item.name) != nil, !ArchiveKind.isFollowingVolume(item.name) { books += 2 }
            }
            return ExternalFile(url: url, kind: .archive(books: books))
        }
    }

    /// Title, author and a small cover, unless reading them takes longer than `budget`. The reading goes on in the
    /// background when the time is up; only its answer is not waited for.
    nonisolated static func metadata(of url: URL, within budget: Duration) async -> QuickMetadata? {
        await withCheckedContinuation { (continuation: CheckedContinuation<QuickMetadata?, Never>) in
            let answered = Mutex(false)
            let finish: @Sendable (QuickMetadata?) -> Void = { value in
                let first = answered.withLock { done in
                    defer { done = true }
                    return !done
                }
                if first { continuation.resume(returning: value) }
            }
            let sleepTask = Task.detached {
                try? await Task.sleep(for: budget)
                guard !Task.isCancelled else { return }
                finish(nil)
            }
            Task.detached(priority: .userInitiated) {
                defer { sleepTask.cancel() }
                let candidate = ImportCandidate(url: url, name: url.lastPathComponent, unpacked: false)
                guard case .book(let found) = inspect(candidate) else { return finish(nil) }
                finish(QuickMetadata(title: found.metadata.title, author: found.metadata.author,
                                     cover: found.covers[.small] ?? found.covers[.large]))
            }
        }
    }

    struct QuickMetadata: Sendable {
        var title: String
        var author: String
        var cover: Data?
    }
}
