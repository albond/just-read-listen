import Formats
import Foundation
import ReaderCore

/// Files other apps hand over as copies in the app's Inbox (AirDrop, Mail, "Open in" on iPhone and iPad), and the
/// viewer's copies of opened files. A received copy may be the only one of a book on the device, so it is removed
/// only once the library holds the very same bytes in a stored file that is there now; the viewer's copies go only
/// while the files they were made from are still there. Anything in doubt is kept: an extra copy is fine, a lost
/// book is not.
public enum ReceivedFiles {
    /// The folders the system puts the app's received copies in: `Documents/Inbox` and `tmp/<bundle id>-Inbox`.
    public static var systemInboxes: [URL] {
        let manager = FileManager.default
        var folders = manager.urls(for: .documentDirectory, in: .userDomainMask)
            .map { $0.appendingPathComponent("Inbox", isDirectory: true) }
        if let bundle = Bundle.main.bundleIdentifier {
            folders.append(manager.temporaryDirectory.appendingPathComponent("\(bundle)-Inbox", isDirectory: true))
        }
        return folders
    }

    /// Every folder that holds the app's received copies: the system's Inboxes and `Viewer/Received`, where they are
    /// moved to and kept.
    public static var appInboxes: [URL] { systemInboxes + [ReceivedBox.app.received] }

    /// Whether `url` is a copy inside one of `inboxes`, and not a file of the user's that only sits in some folder
    /// named Inbox (on the Mac files are opened where they are).
    public static func isInInbox(_ url: URL, inboxes: [URL]) -> Bool {
        guard url.isFileURL else { return false }
        let path = canonicalPath(url)
        return inboxes.contains { inbox in
            let folder = canonicalPath(inbox)
            return !folder.isEmpty && folder != "/" && path.hasPrefix(folder + "/") && path.count > folder.count + 1
        }
    }

    /// One file a viewer's copies were made from: its path (one inside the app's home kept by its place in it, as an
    /// update may move the home) and, when one could be made, a bookmark that still finds it after a relaunch, where
    /// a sandboxed app may no longer reach the path alone.
    struct ViewerSource: Codable {
        var path: String
        var bookmark: Data?
    }

    /// What a viewer writes beside its copies: the files they were made from, so that a viewer left open when the
    /// app ended can be cleared later only if those files are still there. `bookmark` makes a bookmark of a source
    /// while the app can reach it; nil leaves the path alone.
    public static func viewerManifest(for sources: [URL], home: String = NSHomeDirectory(),
                                      bookmark: (URL) -> Data? = { _ in nil }) -> Data {
        let prefix = home.hasSuffix("/") ? home : home + "/"
        let entries = sources.map { url in
            let path = url.standardizedFileURL.path
            return ViewerSource(path: path.hasPrefix(prefix) ? "~/" + path.dropFirst(prefix.count) : path, bookmark: bookmark(url))
        }
        return (try? JSONEncoder().encode(entries)) ?? Data()
    }

    /// Whether a viewer's copies may go: every file they were made from is still where it was. No sources, or a
    /// manifest that is missing or cannot be read, keep the copies.
    public static func viewerCopiesMayGo(sources: [URL], exists: (URL) -> Bool) -> Bool {
        !sources.isEmpty && sources.allSatisfy(exists)
    }

    /// The same, for a viewer folder found later, by the manifest it holds. A source counts as there when its
    /// bookmark resolves (`resolve`) to a file that exists, or its path does.
    public static func viewerCopiesMayGo(manifest: Data?, home: String = NSHomeDirectory(), resolve: (Data) -> URL? = { _ in nil },
                                         exists: (URL) -> Bool) -> Bool {
        guard let manifest else { return false }
        let entries: [ViewerSource]
        if let read = try? JSONDecoder().decode([ViewerSource].self, from: manifest) {
            entries = read
        } else if let paths = try? JSONDecoder().decode([String].self, from: manifest) {
            entries = paths.map { ViewerSource(path: $0) }
        } else {
            return false
        }
        let base = URL(fileURLWithPath: home, isDirectory: true)
        return !entries.isEmpty && entries.allSatisfy { entry in
            if let bookmark = entry.bookmark, let found = resolve(bookmark), exists(found) { return true }
            let path = entry.path
            return exists(path.hasPrefix("~/") ? base.appendingPathComponent(String(path.dropFirst(2))) : URL(fileURLWithPath: path))
        }
    }

    /// Removes the other copies in `inboxes` with exactly the bytes of one of `urls` (the same file received again),
    /// keeping `urls` themselves: each kept one is a verified copy of those that go. Files outside the inboxes, and
    /// `urls` that are not in one, are never touched. Returns the removed ones.
    @discardableResult
    public static func removeDuplicateCopies(of urls: [URL], inboxes: [URL] = appInboxes) async -> [URL] {
        let kept = urls.filter { isInInbox($0, inboxes: inboxes) }
        guard !kept.isEmpty else { return [] }
        return await Task.detached(priority: .utility) {
            let manager = FileManager.default
            let keptPaths = Set(kept.map(canonicalPath))
            var candidates: [URL] = []
            for inbox in inboxes {
                let items = (try? manager.contentsOfDirectory(at: inbox, includingPropertiesForKeys: [.isRegularFileKey])) ?? []
                candidates += items.filter { item in
                    (try? item.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true
                        && !keptPaths.contains(canonicalPath(item)) && isInInbox(item, inboxes: inboxes)
                }
            }
            var removed: [URL] = []
            for url in kept {
                let size = LibraryStore.fileSize(url)
                guard size > 0, let hash = ContentHash.of(url) else { continue }
                for candidate in candidates where !removed.contains(candidate) && LibraryStore.fileSize(candidate) == size
                    && ContentHash.of(candidate) == hash {
                    if (try? manager.removeItem(at: candidate)) != nil { removed.append(candidate) }
                }
            }
            return removed
        }.value
    }

    private static func canonicalPath(_ url: URL) -> String {
        url.standardizedFileURL.resolvingSymlinksInPath().path
    }
}

extension LibraryStore {
    /// Whether the library holds the bytes of `url`, in stored files on this device now. A book file is held when a
    /// stored file of its format has exactly its bytes. An archive is held when it holds only books (hidden entries
    /// aside) and every one is held so; one with anything else in it, an archive inside, or an entry that cannot be
    /// read is not. Files are read afresh: a remembered hash could outlive the stored file it was made from.
    public func holdsVerifiedCopy(of url: URL) async -> Bool {
        let name = url.lastPathComponent
        let stored = books.flatMap(\.files).map { (format: $0.format, url: fileURL($0)) }
        guard !stored.isEmpty else { return false }
        if let format = BookFormat(fileName: name) {
            let same = stored.filter { $0.format == format }.map(\.url)
            return await Task.detached(priority: .utility) { Self.holds(url, among: same) }.value
        }
        guard ArchiveKind(fileName: name) != nil else { return false }
        return await Task.detached(priority: .utility) { Self.holdsEveryBook(of: url, among: stored) }.value
    }

    /// Whether one of `stored` has exactly the bytes of `url`.
    nonisolated static func holds(_ url: URL, among stored: [URL]) -> Bool {
        let size = fileSize(url)
        guard size > 0 else { return false }
        let sameSize = stored.filter { fileSize($0) == size }
        guard !sameSize.isEmpty, let hash = ContentHash.of(url) else { return false }
        return sameSize.contains { ContentHash.of($0) == hash }
    }

    /// Whether an archive holds only books, at least one, and each has its exact bytes in a stored file of its format.
    nonisolated static func holdsEveryBook(of url: URL, among stored: [(format: BookFormat, url: URL)]) -> Bool {
        SecurityScopedAccess.withAccess(to: url) {
            guard let archive = try? BookArchive(url: url) else { return false }
            defer { archive.releaseMemory() }
            let manager = FileManager.default
            let scratch = manager.temporaryDirectory.appendingPathComponent("received-check-\(UUID().uuidString)", isDirectory: true)
            guard (try? manager.createDirectory(at: scratch, withIntermediateDirectories: true)) != nil else { return false }
            defer { try? manager.removeItem(at: scratch) }
            var books = 0
            for item in archive.items {
                // What an import skips: macOS's resource forks and hidden files.
                if item.path.split(separator: "/").contains(where: { $0.hasPrefix(".") || $0 == "__MACOSX" }) { continue }
                guard ArchiveKind(fileName: item.name) == nil, let format = BookFormat(fileName: item.name) else { return false }
                books += 1
                let entry = scratch.appendingPathComponent("\(books).\(format.fileExtension)")
                guard (try? archive.extract(item, to: entry)) != nil,
                      holds(entry, among: stored.filter { $0.format == format }.map(\.url)) else { return false }
                try? manager.removeItem(at: entry)
            }
            return books > 0
        }
    }

    /// Removes the received copies among `urls` that sit in one of `inboxes` and whose bytes the library holds;
    /// every other file is kept. Returns the removed ones.
    @discardableResult
    public func removeReceivedCopies(_ urls: [URL], inboxes: [URL] = ReceivedFiles.appInboxes) async -> [URL] {
        await removeReceivedCopies(urls, inboxes: inboxes) { url in await self.holdsVerifiedCopy(of: url) }
    }

    /// The same, with the check made by the caller: a received library archive (`.jrlibrary`) goes once its import
    /// finished and every book file it lists was checked here (`verified`), never before.
    @discardableResult
    public func removeReceivedCopies(_ urls: [URL], inboxes: [URL] = ReceivedFiles.appInboxes,
                                     verified: (URL) async -> Bool) async -> [URL] {
        var removed: [URL] = []
        for url in urls where ReceivedFiles.isInInbox(url, inboxes: inboxes) {
            guard await verified(url) else { continue }
            if (try? FileManager.default.removeItem(at: url)) != nil { removed.append(url) }
        }
        return removed
    }
}
