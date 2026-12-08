import Foundation

/// The received files the app keeps. Files from AirDrop, Mail or another app's "Open in" are
/// moved out of the system's Inbox into `Application Support/Viewer/Received/` and stay there until the library holds
/// their bytes or the reader decides. Nothing in it is deleted on Just Open, Cancel or a failed import. A file the
/// reader discards goes to `Viewer/Discarded/` first and can be put back from there until its time is over, as a
/// removed book can.
public struct ReceivedBox: Sendable {
    /// `Application Support/Viewer` (Caches on tvOS: `StorageFolder`).
    public let root: URL

    public init(root: URL) {
        self.root = root
    }

    /// The app's own.
    public static let app = ReceivedBox(root: StorageFolder.base.appendingPathComponent("Viewer", isDirectory: true))

    public var received: URL { root.appendingPathComponent("Received", isDirectory: true) }
    public var discarded: URL { root.appendingPathComponent("Discarded", isDirectory: true) }

    /// A file kept here.
    public struct Item: Sendable, Identifiable, Hashable {
        public var url: URL
        public var size: Int
        /// When it arrived, or when it was discarded.
        public var date: Date
        public var id: URL { url }
        public var name: String { url.lastPathComponent }
    }

    /// How long a discarded file waits before it goes.
    public static let discardDays = 30

    /// How many files are kept and how many bytes they take, for Settings.
    public func summary() -> (count: Int, bytes: Int) {
        let kept = items()
        return (kept.count, kept.reduce(0) { $0 + $1.size })
    }

    /// Whether `url` is one of the files kept here (not a discarded one).
    public func holds(_ url: URL) -> Bool {
        ReceivedFiles.isInInbox(url, inboxes: [received])
    }

    /// Moves the files among `urls` that sit in one of `inboxes` into `received`, under their own names (another
    /// file of that name keeps its own: the new one gets a number). Returns `urls` with each moved one at its new
    /// place; a file that could not be moved stays where it is and is returned as it was.
    public func adopt(_ urls: [URL], from inboxes: [URL]) -> [URL] {
        urls.map { url in
            guard ReceivedFiles.isInInbox(url, inboxes: inboxes) else { return url }
            return move(url, into: received) ?? url
        }
    }

    /// Moves every file left in `inboxes` (received by an older build, or while the app was ended) into `received`.
    /// A file that came less than `settled` seconds ago is left for the open that brought it. Returns the moved ones
    /// at their new places.
    @discardableResult
    public func adoptLeftovers(from inboxes: [URL], settled: TimeInterval = 0, now: Date = .now) -> [URL] {
        var moved: [URL] = []
        for inbox in inboxes {
            for item in regularFiles(in: inbox) where now.timeIntervalSince(Self.arrival(of: item)) >= settled {
                if let url = move(item, into: received) { moved.append(url) }
            }
        }
        return moved
    }

    /// The files kept, newest first.
    public func items() -> [Item] {
        regularFiles(in: received).map { Item(url: $0, size: LibraryStore.fileSize($0), date: Self.date(of: $0)) }
            .sorted { ($0.date, $0.name) > ($1.date, $1.name) }
    }

    /// The files discarded and not gone yet, newest first; `date` is when each was discarded.
    public func discardedItems() -> [Item] {
        let folders = (try? FileManager.default.contentsOfDirectory(at: discarded, includingPropertiesForKeys: nil)) ?? []
        return folders.flatMap { folder -> [Item] in
            guard let when = Self.discardDate(folder.lastPathComponent) else { return [] }
            return regularFiles(in: folder).map { Item(url: $0, size: LibraryStore.fileSize($0), date: when) }
        }
        .sorted { ($0.date, $0.name) > ($1.date, $1.name) }
    }

    /// Moves a kept file to `discarded`, where it waits out its time before it goes.
    public func discard(_ url: URL, now: Date = .now) throws {
        let folder = discarded.appendingPathComponent("\(Int(now.timeIntervalSince1970))-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        do {
            try FileManager.default.moveItem(at: url, to: folder.appendingPathComponent(url.lastPathComponent))
        } catch {
            try? FileManager.default.removeItem(at: folder)
            throw error
        }
    }

    /// Puts a discarded file back among the kept ones. Returns where it is now; nil when it could not be moved.
    @discardableResult
    public func putBack(_ item: Item) -> URL? {
        guard let url = move(item.url, into: received) else { return nil }
        let folder = item.url.deletingLastPathComponent()
        if regularFiles(in: folder).isEmpty { try? FileManager.default.removeItem(at: folder) }
        return url
    }

    /// Deletes the discarded files whose time is over: discarded more than `days` ago.
    public func purgeDiscarded(now: Date = .now, days: Int) {
        let fm = FileManager.default
        let folders = (try? fm.contentsOfDirectory(at: discarded, includingPropertiesForKeys: nil)) ?? []
        for folder in folders {
            guard let when = Self.discardDate(folder.lastPathComponent),
                  now.timeIntervalSince(when) > Double(days) * 24 * 3600 else { continue }
            try? fm.removeItem(at: folder)
        }
    }

    private func move(_ url: URL, into folder: URL) -> URL? {
        let fm = FileManager.default
        guard (try? fm.createDirectory(at: folder, withIntermediateDirectories: true)) != nil else { return nil }
        let name = url.lastPathComponent
        let ext = (name as NSString).pathExtension
        let stem = (name as NSString).deletingPathExtension
        var target = folder.appendingPathComponent(name)
        var n = 2
        while fm.fileExists(atPath: target.path) {
            target = folder.appendingPathComponent(ext.isEmpty ? "\(stem) \(n)" : "\(stem) \(n).\(ext)")
            n += 1
        }
        guard (try? fm.moveItem(at: url, to: target)) != nil else { return nil }
        // When it arrived here, so the list shows the newest first.
        try? fm.setAttributes([.modificationDate: Date.now], ofItemAtPath: target.path)
        return target
    }

    private func regularFiles(in folder: URL) -> [URL] {
        let items = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.isRegularFileKey])) ?? []
        return items.filter { item in
            !item.lastPathComponent.hasPrefix(".") && (try? item.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true
        }
    }

    /// When a file came into its folder. A received copy keeps the date the sender's file was last changed, which
    /// can be long ago, so the date it was put in the folder counts first.
    static func arrival(of url: URL) -> Date {
        let values = try? url.resourceValues(forKeys: [.addedToDirectoryDateKey, .creationDateKey])
        return values?.addedToDirectoryDate ?? values?.creationDate ?? date(of: url)
    }

    private static func date(of url: URL) -> Date {
        (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
    }

    private static func discardDate(_ name: String) -> Date? {
        guard let seconds = name.split(separator: "-").first.flatMap({ Int($0) }) else { return nil }
        return Date(timeIntervalSince1970: Double(seconds))
    }
}

extension LibraryStore {
    /// The files among a viewer's `sources` to ask about when it closes: those kept in `box` whose bytes the library
    /// does not hold. Each is kept until the reader adds it, keeps it or discards it; one the library holds is the
    /// library's already, and goes (`removeReceivedCopies`).
    public func receivedFilesToAsk(_ sources: [URL], box: ReceivedBox = .app) async -> [URL] {
        var out: [URL] = []
        for url in sources where box.holds(url) && FileManager.default.fileExists(atPath: url.path) {
            if await !holdsVerifiedCopy(of: url) { out.append(url) }
        }
        return out
    }
}
