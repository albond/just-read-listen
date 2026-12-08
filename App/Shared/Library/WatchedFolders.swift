import Foundation
import Library
import Observation
import ReaderCore

/// Folders the library watches: new book files put in them are imported by themselves.
/// The list is kept as JSON in Application Support, next to the library folder; the bookmarks are too big for UserDefaults.
@MainActor @Observable
final class WatchedFolders {
    /// What a file looked like when it was handed to the library.
    typealias Seen = WatchedFolderScan.Seen
    typealias Folder = WatchedFolder
    /// A book file found in a folder.
    typealias Found = WatchedFolderScan.Found

    enum AddError: LocalizedError {
        case noAccess
        var errorDescription: String? { String(localized: "The app can't keep access to this folder.") }
    }

    private(set) var folders: [Folder] = []
    private(set) var checking = false
    /// The last import that brought something, for the shelf to show. `reportID` grows with each one.
    private(set) var lastReport: ImportReport?
    /// A forced check was asked for while another ran.
    @ObservationIgnored private var again = false
    /// Callers of `checkNow` that joined a check already running: answered by the check that runs for them.
    @ObservationIgnored private var waiters: [CheckedContinuation<ImportReport?, Never>] = []
    private(set) var reportID = 0

    /// How often folders are checked while the app is open.
    static let interval: Duration = .seconds(60)
    /// Automatic checks closer together than this are skipped.
    static let minimumGap: TimeInterval = 60
    /// A file changed this recently may still be being written.
    nonisolated static let settle: TimeInterval = 5

    private let listURL: URL
    private var lastCheck: Date?
    /// Waits until the shelf holds what the library held when this launch began: the sync's first pass is over (or the
    /// library does not sync). Set by the app; a check imports nothing before, so a file another device added while
    /// this one was away is found in the library by its hash and never added a second time.
    @ObservationIgnored var libraryReady: (@MainActor () async -> Void)?

    init(listURL: URL = LibraryStore.defaultRoot().deletingLastPathComponent().appendingPathComponent("WatchedFolders.json")) {
        self.listURL = listURL
        if let data = try? Data(contentsOf: listURL), let saved = Folder.list(from: data, decoder: Self.decoder) {
            folders = saved
        }
    }

    // MARK: Folders

    /// Adds a folder picked by the user, with the address of the server it is on when known. Returns false
    /// when it is already watched.
    @discardableResult
    func add(_ url: URL, server: String? = nil) throws -> Bool {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let path = Self.place(of: url)
        guard !folders.contains(where: { $0.path == path }) else { return false }
        guard let bookmark = try? SecurityBookmark.data(for: url, readOnly: true) else { throw AddError.noAccess }
        // Nothing is seen yet, so the next check imports the books already in it: that is why it was picked.
        var folder = Folder(name: url.lastPathComponent, path: path, bookmark: bookmark)
        folder.server = SyncCenter.serverAddress(of: url) ?? server
        folders.append(folder)
        save()
        return true
    }

    /// Stops watching a folder. The books already imported from it stay.
    func remove(_ id: Folder.ID) {
        folders.removeAll { $0.id == id }
        save()
    }

    /// Looks through every watched folder for a file of a library book that is missing here (the "Find in watched
    /// folders" action): files of the same size are offered to `place`, which checks them by their hash, until one
    /// fits. Returns the book it filled, or nil.
    func find(sizes: Set<Int>, place: (URL) async -> Book.ID?) async -> Book.ID? {
        for folder in folders {
            let bookmark = folder.bookmark
            let found = await Task.detached(priority: .userInitiated) { Self.resolve(bookmark) }.value
            guard let root = found.url else { continue }
            defer { if found.scoped { root.stopAccessingSecurityScopedResource() } }
            let files = await Task.detached(priority: .userInitiated) { await Self.list(root, skipping: .init([:])) }.value.files
            for file in files where file.downloaded && sizes.contains(file.size) {
                if let book = await place(file.url) { return book }
            }
        }
        return nil
    }

    // MARK: Checking

    /// Checks the folders and imports their new files, with the folders open the whole time.
    /// Returns nil when nothing new was found, or when an automatic check comes too soon or another check is running.
    @discardableResult
    func importNew(into store: LibraryStore, grouping: Bool?, force: Bool = false) async -> ImportReport? {
        // A check asked for while one runs (a folder just added, "Check now") runs right after it.
        if checking {
            if force { again = true }
            return nil
        }
        guard !folders.isEmpty else {
            answerWaiters(nil)
            return nil
        }
        if !force, let lastCheck, Date.now.timeIntervalSince(lastCheck) < Self.minimumGap { return nil }
        checking = true
        lastCheck = .now
        defer { checking = false }
        // What another device added while this one was away is on the shelf first, so the import knows its hash.
        await libraryReady?()

        var opened: [(id: Folder.ID, url: URL, scoped: Bool)] = []
        defer { for folder in opened where folder.scoped { folder.url.stopAccessingSecurityScopedResource() } }
        for folder in folders {
            let bookmark = folder.bookmark
            // Resolving can wait on a disk or a server; it is done away from the screen.
            let found = await Task.detached(priority: .utility) { Self.resolve(bookmark) }.value
            if let url = apply(found, to: folder.id) { opened.append((folder.id, url, found.scoped)) }
        }

        var batch: [URL] = []
        var handed: [Folder.ID: [String: Seen]] = [:]
        var handedFiles: [Folder.ID: [Found]] = [:]
        for folder in opened {
            guard let index = folders.firstIndex(where: { $0.id == folder.id }) else { continue }
            let skipping = WatchedFolderScan.SeenIndex(folders[index].seen)
            let root = folder.url
            let listed = await Task.detached(priority: .utility) { await Self.list(root, skipping: skipping) }.value
            guard let index = folders.firstIndex(where: { $0.id == folder.id }) else { continue }
            let picked = WatchedFolderScan.pick(listed.files, seen: folders[index].seen, present: listed.present,
                                                now: .now, settle: Self.settle)
            batch += picked.new.map(\.url)
            handed[folder.id] = picked.record
            handedFiles[folder.id] = picked.new
            folders[index].lastChecked = .now
        }

        // The import compares bytes with every book of the library, by the hash the library names for each file, whether
        // or not its copy is here: a book already in the library is not added twice (a copy missing here is filled from
        // the file), and one in Recently Deleted does not come back, whatever its file is called now.
        let report = batch.isEmpty ? nil : await store.importFiles(batch, grouping: grouping, skipDeleted: true)
        // Recorded even when a file could not be read, so it is not tried again and again; a book removed later stays removed.
        // One that could not be copied into the library (the disk full) is tried again by a later check.
        let notCopied = Set(report?.notCopied ?? [])
        for (id, record) in handed {
            guard let index = folders.firstIndex(where: { $0.id == id }) else { continue }
            let kept = WatchedFolderScan.record(record, handed: handedFiles[id] ?? [], notCopied: notCopied)
            folders[index].seen.merge(kept) { $1 }
        }
        save()
        let told = report.flatMap { $0.added + $0.attached + $0.skipped.count > 0 ? $0 : nil }
        if let told {
            lastReport = told
            reportID += 1
        }
        if again {
            again = false
            checking = false
            let next = await importNew(into: store, grouping: grouping, force: true)
            answerWaiters(next)
            return told ?? next
        }
        answerWaiters(told)
        return told
    }

    /// The Sync button and "Check now": checks every folder now and returns what it brought, once the check is
    /// really over. A check already running is joined: one more check runs right after it, and its result is the
    /// answer, so nothing added in between is missed.
    @discardableResult
    func checkNow(into store: LibraryStore, grouping: Bool?) async -> ImportReport? {
        guard checking else { return await importNew(into: store, grouping: grouping, force: true) }
        again = true
        return await withCheckedContinuation { waiters.append($0) }
    }

    /// Folders that could not be read at their last check.
    var unreachable: [Folder] { folders.filter { $0.problem != nil } }

    private func answerWaiters(_ report: ImportReport?) {
        let waiting = waiters
        waiters = []
        for waiter in waiting { waiter.resume(returning: report) }
    }

    #if os(macOS)
    /// "Connect" on a folder whose server is not connected: mounts the share and checks the folder again.
    /// True when the folder can be read now.
    func connect(_ id: Folder.ID) async -> Bool {
        guard let folder = folders.first(where: { $0.id == id }), let server = folder.server,
              case .success(let address) = SyncCenter.checkSMB(server) else { return false }
        await SyncCenter.connect(to: address)
        let bookmark = folder.bookmark
        let found = await Task.detached(priority: .utility) { Self.resolve(bookmark, mounting: true) }.value
        let url = apply(found, to: id)
        if found.scoped { found.url?.stopAccessingSecurityScopedResource() }
        save()
        return url != nil
    }
    #endif

    /// The report not shown yet, given to the one shelf that shows it.
    func takeReport() -> ImportReport? {
        defer { lastReport = nil }
        return lastReport
    }

    /// Checks now and then while the caller's task lives: right away, then every `interval`.
    func keepChecking(into store: LibraryStore, grouping: @escaping () -> Bool?) async {
        while !Task.isCancelled {
            await importNew(into: store, grouping: grouping())
            try? await Task.sleep(for: Self.interval)
        }
    }

    /// What resolving a folder's bookmark gave: the open folder, or why it can't be read.
    nonisolated struct Resolved: Sendable {
        var url: URL?
        var scoped = false
        var fresh: Data?
        var problem: String?
    }

    /// Resolves a bookmark and opens the folder, without asking anything. Automatic checks never mount a disk
    /// or a share, so they can't hang on a server; `mounting` is for "Connect". The folder stays open (its access
    /// started) only when it can be read.
    nonisolated static func resolve(_ saved: Data, mounting: Bool = false) -> Resolved {
        var stale = false
        let options = SecurityBookmark.resolveOptions(mounting: mounting)
        guard let url = try? URL(resolvingBookmarkData: saved, options: options, relativeTo: nil, bookmarkDataIsStale: &stale) else {
            return Resolved(problem: String(localized: "The folder can't be found, or its disk isn't connected."))
        }
        let scoped = url.startAccessingSecurityScopedResource()
        var isFolder: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isFolder), isFolder.boolValue else {
            if scoped { url.stopAccessingSecurityScopedResource() }
            return Resolved(problem: String(localized: "The folder is gone, or its disk isn't connected."))
        }
        guard FileManager.default.isReadableFile(atPath: url.path) else {
            if scoped { url.stopAccessingSecurityScopedResource() }
            return Resolved(problem: String(localized: "Access to the folder was lost. Add it again."))
        }
        // A moved or renamed folder gets a fresh bookmark while it is open.
        return Resolved(url: url, scoped: scoped, fresh: stale ? try? SecurityBookmark.data(for: url, readOnly: true) : nil)
    }

    /// Notes what resolving gave on the folder; the open folder's address, or nil.
    private func apply(_ found: Resolved, to id: Folder.ID) -> URL? {
        guard let index = folders.firstIndex(where: { $0.id == id }) else {
            if found.scoped { found.url?.stopAccessingSecurityScopedResource() }
            return nil
        }
        guard let url = found.url else {
            folders[index].problem = folders[index].server != nil ? String(localized: "Not connected") : found.problem
            return nil
        }
        if let fresh = found.fresh { folders[index].bookmark = fresh }
        folders[index].name = url.lastPathComponent
        folders[index].path = Self.place(of: url)
        folders[index].problem = nil
        return url
    }

    // MARK: Reading a folder

    /// The book files of a folder that are not in `skipping`, each looked at twice a moment apart, and the paths of
    /// all its book files, the skipped ones too. Cloud files not on the device yet are asked to download, so a later
    /// check gets them.
    nonisolated static func list(_ root: URL, skipping: WatchedFolderScan.SeenIndex) async -> (files: [Found], present: Set<String>) {
        askToDownloadPlaceholders(in: root)
        var found: [Found] = []
        var present: Set<String> = []
        for url in LibraryStore.bookFiles(inFolder: root) {
            let path = WatchedFolderScan.relativePath(of: url, root: root)
            present.insert(path)
            guard !skipping.containsPath(path), let values = stat(url) else { continue }
            var file = Found(path: path, url: url, size: values.fileSize ?? 0, sizeAgain: values.fileSize ?? 0,
                             modified: values.contentModificationDate ?? .distantPast)
            if values.isUbiquitousItem == true, values.ubiquitousItemDownloadingStatus != .current {
                file.downloaded = false
                try? FileManager.default.startDownloadingUbiquitousItem(at: url)
            }
            found.append(file)
        }
        guard found.contains(where: \.downloaded) else { return (found, present) }
        try? await Task.sleep(for: .seconds(1))
        for index in found.indices where found[index].downloaded {
            found[index].sizeAgain = stat(found[index].url)?.fileSize ?? -1
        }
        return (found, present)
    }

    /// Older iCloud folders keep a file that is not downloaded as a hidden ".Name.epub.icloud".
    nonisolated private static func askToDownloadPlaceholders(in root: URL) {
        guard let walker = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil) else { return }
        for case let url as URL in walker {
            let name = url.lastPathComponent
            guard name.hasPrefix("."), name.hasSuffix(".icloud") else { continue }
            let real = String(name.dropFirst().dropLast(".icloud".count))
            guard LibraryStore.isImportable(fileName: real) else { continue }
            let item = url.deletingLastPathComponent().appendingPathComponent(real)
            if (try? FileManager.default.startDownloadingUbiquitousItem(at: item)) == nil {
                try? FileManager.default.startDownloadingUbiquitousItem(at: url)
            }
        }
    }

    nonisolated private static func stat(_ url: URL) -> URLResourceValues? {
        // A fresh URL, so the values are read again and not taken from the URL's cache.
        try? URL(fileURLWithPath: url.path).resourceValues(forKeys: [
            .fileSizeKey, .contentModificationDateKey, .isUbiquitousItemKey, .ubiquitousItemDownloadingStatusKey,
        ])
    }

    // MARK: Storage

    nonisolated private static func place(of url: URL) -> String {
        url.standardizedFileURL.resolvingSymlinksInPath().path
    }

    private func save() {
        do {
            try FileManager.default.createDirectory(at: listURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Self.encoder.encode(folders).write(to: listURL, options: .atomic)
        } catch {
            // The list is rebuilt by adding the folders again; a failed write loses nothing else.
        }
    }

    private static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = .sortedKeys
        return encoder
    }()

    private static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }()
}

/// Shared security-scoped folder bookmark creation and resolution options across `WatchedFolders` and `SyncCenter`.
nonisolated enum SecurityBookmark {
    static func resolveOptions(mounting: Bool = false) -> URL.BookmarkResolutionOptions {
        #if os(macOS)
        var options: URL.BookmarkResolutionOptions = [.withSecurityScope, .withoutUI]
        #else
        var options: URL.BookmarkResolutionOptions = [.withoutUI]
        #endif
        if !mounting { options.insert(.withoutMounting) }
        return options
    }

    static func data(for url: URL, readOnly: Bool = false) throws -> Data {
        #if os(macOS)
        let options: URL.BookmarkCreationOptions = readOnly ? [.withSecurityScope, .securityScopeAllowOnlyReadAccess] : [.withSecurityScope]
        return try url.bookmarkData(options: options)
        #else
        // On iOS a minimal bookmark loses access, so the default kind is kept.
        return try url.bookmarkData()
        #endif
    }
}
