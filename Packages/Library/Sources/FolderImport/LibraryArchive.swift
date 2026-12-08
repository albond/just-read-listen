import AppleArchive
import Foundation
import Library
import ReaderCore
import System

/// The library in one file, to carry to another device: books with their files, covers, places, notes, statistics and synced settings.
public enum LibraryArchive {
    /// The file name extension; the app declares the type under its own identifier.
    public static let fileExtension = "jrlibrary"
    /// The list of the archive's book files.
    static let manifestName = "archive.json"
    static let format = "jrl-archive"
    static let version = 1

    public enum ArchiveError: Error, Sendable, Equatable, LocalizedError {
        /// The file is not a library archive of this app, or a newer one.
        case notAnArchive
        /// Too little free space to make or open it.
        case noSpace(needed: Int64)
        case failed(String)

        public var errorDescription: String? {
            switch self {
            case .notAnArchive: String(localized: "This file is not a library archive of this app.", bundle: .main)
            case .noSpace(let needed): String(localized: "Not enough free space: \(needed.formatted(.byteCount(style: .file))) is needed.", bundle: .main)
            case .failed(let text): text
            }
        }
    }

    /// One book file the archive holds.
    struct Entry: Codable, Sendable, Hashable {
        var book: UUID
        var file: UUID
        var sha: String
        var ext: String
        var size: Int64
    }

    struct Manifest: Codable, Sendable {
        var format: String
        var version: Int
        var created: Date
        var books: Int
        var files: [Entry]
        /// Book files the library lists that were not on the exporting device, so not in the archive.
        var notHere: Int
    }

    /// What `export` made.
    public struct Exported: Sendable, Equatable {
        public var books: Int
        public var files: Int
        public var bytes: Int64
        /// Book files not on this device, so not in the archive.
        public var notHere: Int
    }

    /// What an import checked.
    public struct Checked: Sendable, Equatable {
        /// Book files the archive lists.
        public var expected = 0
        /// Of those, files now here whose bytes are the archive's.
        public var verified = 0
        /// Files that are not here after the import: missing from the archive, damaged, or of a book not in the
        /// library.
        public var missing = 0
        /// Files put in place for books that were already in the library.
        public var attached = 0

        /// Every book file the archive lists is here with the archive's bytes: the archive itself is no longer
        /// needed.
        public var complete: Bool { missing == 0 && verified == expected }

        public init() {}
    }

    // MARK: Export

    /// Writes the library to `url`. The library is copied aside first (a clone on APFS, so it costs no space), and a
    /// sync engine of its own writes that copy into a fresh sync folder, which is packed into one file; the library
    /// itself is only read. `settings` is the app's synced settings, as the sync sends them.
    @MainActor
    public static func export(_ store: LibraryStore, stats: ReadingStats, settings: Data?, to url: URL) async throws -> Exported {
        let scratch = Self.scratch()
        defer { try? FileManager.default.removeItem(at: scratch) }
        let fm = FileManager.default
        // The clone is free, but the sync folder holds a real copy of every book file and the archive another one,
        // packed: twice the library at most.
        let need = 2 * Self.size(of: store.root) + 50_000_000
        if let free = Self.freeSpace(near: url), free < need { throw ArchiveError.noSpace(needed: need) }
        let libraryCopy = scratch.appendingPathComponent("Library", isDirectory: true)
        let statsCopy = scratch.appendingPathComponent("Stats", isDirectory: true)
        stats.saveNow()
        let libraryRoot = store.root, statsRoot = stats.root
        try await Task.detached(priority: .userInitiated) {
            let fm = FileManager.default
            try fm.copyItem(at: libraryRoot, to: libraryCopy)
            if fm.fileExists(atPath: statsRoot.path) { try fm.copyItem(at: statsRoot, to: statsCopy) }
        }.value
        let copy = LibraryStore(root: libraryCopy)
        let copyStats = ReadingStats(root: statsCopy, calendar: stats.calendar)
        // Every day counted, here and on the other devices, goes as the archive's own.
        copyStats.absorb(stats.allDays)
        let folder = scratch.appendingPathComponent("Archive", isDirectory: true)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let engine = SyncEngine(store: copy, stats: copyStats, deviceID: "archive-" + UUID().uuidString,
                                stateURL: scratch.appendingPathComponent("state.json"))
        // The archive has one sync to take every book file, so all of them are hashed in it, however large the library.
        engine.blobHashBudget = .max
        let options = SyncOptions(files: true, settings: settings != nil, stats: true, settingsProvider: { settings }, settingsApplier: { _ in })
        _ = try await engine.sync(with: FolderBackend(root: folder), options: options)

        // The list of book files, each by its hash: what the import checks.
        var entries: [Entry] = []
        var notHere = 0
        var bytes: Int64 = 0
        for book in copy.books {
            for file in book.files {
                guard copy.hasLocalFile(file) else {
                    notHere += 1
                    continue
                }
                let url = copy.fileURL(file)
                let hash = try await Task.detached { try BlobHash.of(fileAt: url) }.value
                let ext = file.format.fileExtension
                // The engine stored it under its hash; a file it could not store is not listed.
                guard fm.fileExists(atPath: folder.appendingPathComponent(BlobName.blob(hash.sha, ext: ext)).path) else {
                    notHere += 1
                    continue
                }
                entries.append(Entry(book: book.id, file: file.id, sha: hash.sha, ext: ext, size: hash.size))
                bytes += hash.size
            }
        }
        let manifest = Manifest(format: format, version: version, created: Date(), books: copy.books.count, files: entries, notHere: notHere)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(manifest).write(to: folder.appendingPathComponent(manifestName), options: .atomic)
        let part = url.deletingLastPathComponent().appendingPathComponent("." + url.lastPathComponent + ".part")
        try? fm.removeItem(at: part)
        try await Task.detached(priority: .userInitiated) { try Self.pack(folder, to: part) }.value
        try? fm.removeItem(at: url)
        try fm.moveItem(at: part, to: url)
        return Exported(books: copy.books.count, files: entries.count, bytes: bytes, notHere: notHere)
    }

    // MARK: Import

    /// Whether `url` names a library archive (by its name; `unpack` checks what is inside).
    public nonisolated static func isArchive(_ url: URL) -> Bool {
        url.pathExtension.lowercased() == fileExtension
    }

    /// Unpacks an archive into a folder of its own and checks it is one: a sync folder of this app with the list of
    /// its book files. The caller removes the folder (`discard`) when done.
    public nonisolated static func unpack(_ url: URL) async throws -> URL {
        let target = scratch().appendingPathComponent("Unpacked", isDirectory: true)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        do {
            try await Task.detached(priority: .userInitiated) {
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                try Self.unpack(url, into: target)
            }.value
            guard (try? manifest(in: target)) != nil, FolderImport.kind(of: target) == .ours else { throw ArchiveError.notAnArchive }
        } catch {
            discard(target)
            throw (error as? ArchiveError) ?? .notAnArchive
        }
        return target
    }

    /// Removes an unpacked archive.
    public nonisolated static func discard(_ folder: URL) {
        try? FileManager.default.removeItem(at: folder.deletingLastPathComponent())
    }

    /// After "Import from a folder" took in an unpacked archive: every book file it lists is checked where it lands.
    /// The archive as it was received (AirDrop, Mail, "Open in": a copy in the app's Inbox) goes once its import
    /// finished and every book file it lists was checked here (`checked.complete`); never before, and never a file
    /// outside the Inbox (one picked in Files stays where it is). Returns whether it went.
    @MainActor
    @discardableResult
    public static func removeReceived(_ archive: URL, checked: Checked, from store: LibraryStore,
                                      inboxes: [URL] = ReceivedFiles.appInboxes) async -> Bool {
        guard checked.complete else { return false }
        return await !store.removeReceivedCopies([archive], inboxes: inboxes) { _ in checked.complete }.isEmpty
    }

    /// A file of a book in the library that is not here is put in place from the archive, checked by its hash; a
    /// file whose book id is not in the library is offered to `attach` (another book of the same bytes takes it).
    /// The library is never told to remove anything.
    @MainActor
    public static func check(_ folder: URL, into store: LibraryStore, attach: @MainActor (URL) async -> Book.ID?) async throws -> Checked {
        let manifest = try manifest(in: folder)
        var out = Checked()
        out.expected = manifest.files.count
        let fm = FileManager.default
        for entry in manifest.files {
            let blob = folder.appendingPathComponent(BlobName.blob(entry.sha, ext: entry.ext))
            if let book = store.book(entry.book), let file = book.files.first(where: { $0.id == entry.file }) {
                let target = store.fileURL(file)
                if fm.fileExists(atPath: target.path) {
                    if await Self.hash(of: target) == entry.sha { out.verified += 1 } else { out.missing += 1 }
                    continue
                }
                guard fm.fileExists(atPath: blob.path), await Self.place(blob, sha: entry.sha, at: target) else {
                    out.missing += 1
                    continue
                }
                out.verified += 1
                out.attached += 1
            } else if fm.fileExists(atPath: blob.path), await Self.hash(of: blob) == entry.sha, await attach(blob) != nil {
                out.verified += 1
                out.attached += 1
            } else {
                out.missing += 1
            }
        }
        return out
    }

    // MARK: Parts

    static func manifest(in folder: URL) throws -> Manifest {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let manifest = try decoder.decode(Manifest.self, from: Data(contentsOf: folder.appendingPathComponent(manifestName)))
        guard manifest.format == format, manifest.version <= version else { throw ArchiveError.notAnArchive }
        return manifest
    }

    nonisolated static func hash(of url: URL) async -> String? {
        await Task.detached { try? BlobHash.of(fileAt: url).sha }.value
    }

    /// Copies `blob` to `target` through a part file, keeping it only when its bytes are `sha`.
    nonisolated static func place(_ blob: URL, sha: String, at target: URL) async -> Bool {
        await Task.detached {
            let fm = FileManager.default
            let part = target.deletingLastPathComponent().appendingPathComponent("." + target.lastPathComponent + ".archive")
            try? fm.removeItem(at: part)
            try? fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            guard (try? fm.copyItem(at: blob, to: part)) != nil, (try? BlobHash.of(fileAt: part))?.sha == sha,
                  (try? fm.moveItem(at: part, to: target)) != nil else {
                try? fm.removeItem(at: part)
                return false
            }
            return true
        }.value
    }

    nonisolated static func pack(_ folder: URL, to file: URL) throws {
        guard let out = ArchiveByteStream.fileStream(path: FilePath(file.path), mode: .writeOnly, options: [.create, .truncate],
                                                     permissions: FilePermissions(rawValue: 0o644)) else { throw ArchiveError.failed("archive") }
        defer { try? out.close() }
        guard let compressed = ArchiveByteStream.compressionStream(using: .lzfse, writingTo: out) else { throw ArchiveError.failed("archive") }
        defer { try? compressed.close() }
        guard let encoder = ArchiveStream.encodeStream(writingTo: compressed) else { throw ArchiveError.failed("archive") }
        defer { try? encoder.close() }
        guard let keys = ArchiveHeader.FieldKeySet("TYP,PAT,DAT,MOD,MTM") else { throw ArchiveError.failed("archive") }
        try encoder.writeDirectoryContents(archiveFrom: FilePath(folder.path), keySet: keys)
    }

    /// Unpacks into `target`; nothing is written outside it.
    nonisolated static func unpack(_ file: URL, into target: URL) throws {
        guard let input = ArchiveByteStream.fileStream(path: FilePath(file.path), mode: .readOnly, options: [],
                                                       permissions: FilePermissions(rawValue: 0o644)) else { throw ArchiveError.notAnArchive }
        defer { try? input.close() }
        guard let decompressed = ArchiveByteStream.decompressionStream(readingFrom: input) else { throw ArchiveError.notAnArchive }
        defer { try? decompressed.close() }
        guard let decoder = ArchiveStream.decodeStream(readingFrom: decompressed) else { throw ArchiveError.notAnArchive }
        defer { try? decoder.close() }
        // An archive may come from anyone (AirDrop): only plain files and folders come out of it, never a link that
        // could point the import at files outside the unpacked folder.
        let plain: ArchiveHeader.EntryFilter = { message, _, data in
            guard message == .extractBegin, case .header(let header)? = data else { return .ok }
            guard case .uint(_, let type)? = header.field(forKey: ArchiveHeader.FieldKey("TYP")),
                  type == UInt64(ArchiveHeader.EntryType.regularFile.rawValue) || type == UInt64(ArchiveHeader.EntryType.directory.rawValue)
            else { return .skip }
            return .ok
        }
        guard let extractor = ArchiveStream.extractStream(extractingTo: FilePath(target.path), selectUsing: plain,
                                                          flags: [.ignoreOperationNotPermitted])
        else { throw ArchiveError.failed("archive") }
        defer { try? extractor.close() }
        _ = try ArchiveStream.process(readingFrom: decoder, writingTo: extractor)
    }

    nonisolated static func scratch() -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("library-archive-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    nonisolated static func size(of folder: URL) -> Int64 {
        guard let walker = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: [.fileSizeKey]) else { return 0 }
        var total: Int64 = 0
        for case let url as URL in walker { total += Int64((try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0) }
        return total
    }

    nonisolated static func freeSpace(near url: URL) -> Int64? {
        let folder = url.deletingLastPathComponent()
        #if os(tvOS)
        // Apple TV has no "important usage" figure: the plain free space.
        return (try? folder.resourceValues(forKeys: [.volumeAvailableCapacityKey]))?.volumeAvailableCapacity.map(Int64.init)
        #else
        return (try? folder.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?.volumeAvailableCapacityForImportantUsage
        #endif
    }
}
