import Foundation
import ReaderCore

// Recently Deleted: a book removed by the reader, here or on another device, is not deleted at
// once. Its record (marks, places, details and files as the shelf had them), its stored files and its cover move to
// `Recently Deleted/<book id>/` next to the library, and the book can be put back from there until it expires.

/// How long removed books stay in Recently Deleted, with the value it had before its last change: a book's time is
/// the one in force when it was removed, so lowering it never ends the time of books removed earlier.
public struct TrashRetention: Codable, Sendable, Hashable {
    /// Days a book removed now is kept.
    public var days: Int
    /// When `days` took effect, in seconds since 1970; nil when it was never changed.
    public var since: Int?
    /// The days in force before `since`.
    public var prev: Int?

    public init(days: Int, since: Int? = nil, prev: Int? = nil) {
        self.days = days
        self.since = since
        self.prev = prev
    }

    public static let standard = TrashRetention(days: 30)
    /// The choices offered. Above `ungatedLimit` only once every device heard from lately reads Recently Deleted
    /// (`Head.readerLevel` 3): older builds make a removed book gone for good after 30 days.
    public static let choices = [7, 30, 90]
    public static let ungatedLimit = 30
    /// The level a device must announce for longer times to be offered.
    public static let level = 3
    /// The name of the synced setting group.
    public static let settingGroup = "trash"

    /// The days in force for a book removed at `date`.
    public func days(at date: Date) -> Int {
        if let since, let prev, date.timeIntervalSince1970 < Double(since) { return prev }
        return days
    }

    /// The longest time any book removed so far may be kept.
    public var longest: Int { max(days, prev ?? 0) }

    /// The retention changed to `days` at `now`, remembering the value it replaces. Books removed before the last
    /// change may still be held under the time before that one: while they can be, the longer of the two is kept,
    /// so a second change soon after the first never shortens them.
    public func changed(to days: Int, at now: Date) -> TrashRetention {
        guard days != self.days else { return self }
        let earlierHeld = since.map { now.timeIntervalSince1970 - Double($0) < Double(longest) * 24 * 3600 + DeletedBook.grace } ?? false
        let before = earlierHeld ? max(self.days, prev ?? 0) : self.days
        return TrashRetention(days: days, since: Int(now.timeIntervalSince1970), prev: before)
    }

    /// The retention the library's synced settings hold (`s.trash.*`); the standard one when they hold none.
    static func read(from state: ReplicaState) -> TrashRetention {
        let leaves = SyncEngine.librarySettingRegs(state)
        guard let days = leaves["\(settingGroup).days"]?.v.int.flatMap({ Int(exactly: $0) }), days > 0 else { return .standard }
        return TrashRetention(days: days, since: leaves["\(settingGroup).since"]?.v.int.flatMap { Int(exactly: $0) },
                              prev: leaves["\(settingGroup).prev"]?.v.int.flatMap { Int(exactly: $0) })
    }
}

/// A book in Recently Deleted.
public struct DeletedBook: Codable, Sendable, Hashable, Identifiable {
    /// The book as the shelf had it when it was removed.
    public var book: Book
    /// When it was removed here.
    public var deleted: Date
    /// The days it is kept, as they were when it was removed.
    public var keepDays: Int
    /// It was removed on another device.
    public var elsewhere: Bool

    public var id: Book.ID { book.id }

    public init(book: Book, deleted: Date, keepDays: Int, elsewhere: Bool) {
        self.book = book
        self.deleted = deleted
        self.keepDays = keepDays
        self.elsewhere = elsewhere
    }

    /// When its time is over.
    public var expires: Date { deleted.addingTimeInterval(Double(keepDays) * 24 * 3600) }

    /// The last moment it can be put back. With a device on an older build in the library, which makes a removed
    /// book gone for good after 30 days, it closes a day before that.
    public func restorableUntil(olderDevices: Bool) -> Date {
        guard olderDevices else { return expires }
        return min(expires, deleted.addingTimeInterval(Double(TrashRetention.ungatedLimit - 1) * 24 * 3600))
    }

    /// Kept on this device a week past its time, so a restore made elsewhere in its last hours still finds it.
    public static let grace: TimeInterval = 7 * 24 * 3600
}

/// A Remove made on this device, for the shelf's line with "Undo".
public struct Removal: Sendable, Identifiable, Equatable {
    public let id = UUID()
    /// The books removed.
    public let books: [Book.ID]
    /// The first book's title, for the line.
    public let title: String
    /// Undo is offered: every book is in Recently Deleted here, and a copy of it survives (the caller says so when a
    /// device on an older build deletes it at once).
    public let undoable: Bool
}

extension LibraryStore {
    /// Notes a Remove for the shelf's "Undo" line.
    func noteRemoval(_ removed: [Book], offersUndo: Bool) {
        guard !removed.isEmpty else { return }
        let kept = Set(recentlyDeleted.map(\.id))
        lastRemoval = Removal(books: removed.map(\.id), title: removed[0].title,
                              undoable: offersUndo && removed.allSatisfy { kept.contains($0.id) })
    }

    /// The last Remove, once: the first shelf that asks offers its "Undo".
    public func takeRemoval() -> Removal? {
        defer { lastRemoval = nil }
        return lastRemoval
    }

    /// Undoes a Remove at once: every book of it still in Recently Deleted goes back to the shelf as it was. Returns
    /// how many came back.
    @discardableResult
    public func undo(_ removal: Removal) -> Int {
        removal.books.reduce(0) { count, id in indexOfBook(id) == nil && restore(id) ? count + 1 : count }
    }

    var deletedFolder: URL { root.appendingPathComponent("Recently Deleted", isDirectory: true) }
    var restoredURL: URL { root.appendingPathComponent("restored.json") }

    private func folder(of id: Book.ID) -> URL { deletedFolder.appendingPathComponent(id.uuidString, isDirectory: true) }

    /// The cover of a book in Recently Deleted in this size, where it is kept; nil when it has none there.
    public func deletedCoverURL(of entry: DeletedBook, size: CoverSize) -> URL? {
        guard let name = entry.book.coverName else { return nil }
        let large = folder(of: entry.id).appendingPathComponent("Covers").appendingPathComponent(name)
        guard FileManager.default.fileExists(atPath: large.path) else { return nil }
        return Self.coverURL(size, ofCover: large)
    }

    /// The book in Recently Deleted that holds a file with exactly these bytes, in its folder there or still in the
    /// library's files (one handed to another book stays there). Only files of the same size and format are read.
    public func deletedBook(withContentHash hash: String, size: Int, format: BookFormat?) async -> Book.ID? {
        await deletedFile(withContentHash: hash, size: size, format: format)?.book
    }

    /// The book in Recently Deleted and its file that hold these bytes: by the hash the library names for the file
    /// (kept on this device, so a book whose bytes are not here is found too) or the content id the bytes name, else
    /// by reading the kept copies of the same size and format.
    func deletedFile(withContentHash hash: String, size: Int, format: BookFormat?) async -> (book: Book.ID, file: UUID)? {
        let known = knownFileHashes
        for entry in recentlyDeleted {
            let named = ContentID.file(sha: hash, book: entry.id)
            if let file = entry.book.files.first(where: { $0.id == named || known[$0.id] == hash }) { return (entry.id, file.id) }
        }
        let fm = FileManager.default
        let candidates: [(Book.ID, UUID, URL)] = recentlyDeleted.flatMap { entry in
            entry.book.files.filter { $0.byteCount == size && (format == nil || $0.format == format) }
                .compactMap { file -> (Book.ID, UUID, URL)? in
                    let kept = folder(of: entry.id).appendingPathComponent("Files").appendingPathComponent(file.storedName)
                    if fm.fileExists(atPath: kept.path) { return (entry.id, file.id, kept) }
                    let stored = fileURL(file)
                    return fm.fileExists(atPath: stored.path) ? (entry.id, file.id, stored) : nil
                }
        }
        guard !candidates.isEmpty else { return nil }
        return await Task.detached(priority: .userInitiated) {
            candidates.first { ContentHash.of($0.2) == hash }.map { ($0.0, $0.1) }
        }.value
    }

    /// The books in Recently Deleted, newest first. A folder whose record cannot be read is left as it is.
    static func readDeleted(in folder: URL) -> [DeletedBook] {
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) else { return [] }
        return items.compactMap { item -> DeletedBook? in
            guard UUID(uuidString: item.lastPathComponent) != nil,
                  let data = try? Data(contentsOf: item.appendingPathComponent("book.json")) else { return nil }
            return try? ISO8601JSON.decoder.decode(DeletedBook.self, from: data)
        }
        .sorted { ($0.deleted, $0.id.uuidString) > ($1.deleted, $1.id.uuidString) }
    }

    static func readRestored(_ url: URL) -> [Book.ID: Date] {
        guard let data = try? Data(contentsOf: url),
              let read = try? ISO8601JSON.decoder.decode([String: Date].self, from: data) else { return [:] }
        return Dictionary(read.compactMap { key, date in UUID(uuidString: key).map { ($0, date) } }, uniquingKeysWith: max)
    }

    func saveRestored() {
        if restoredIDs.isEmpty {
            try? FileManager.default.removeItem(at: restoredURL)
            return
        }
        let entries = Dictionary(uniqueKeysWithValues: restoredIDs.map { ($0.key.uuidString, $0.value) })
        if let data = try? ISO8601JSON.sortedEncoder.encode(entries) { try? data.write(to: restoredURL, options: .atomic) }
    }

    /// Puts removed books into Recently Deleted: the record first, then the stored files and cover no remaining book lists.
    /// Returns the books whose record was written.
    @discardableResult
    func keepDeleted(_ removed: [Book], elsewhere: Bool, removedAt: Date? = nil, keepingFiles: Set<String> = [],
                     keepingCover: Bool = false) -> Set<Book.ID> {
        guard !removed.isEmpty else { return [] }
        let fm = FileManager.default
        let now = clock()
        let deleted = min(removedAt ?? now, now)
        var kept: Set<Book.ID> = []
        for book in removed {
            let folder = folder(of: book.id)
            let entry = DeletedBook(book: book, deleted: deleted, keepDays: trashRetention.days(at: deleted), elsewhere: elsewhere)
            guard (try? fm.createDirectory(at: folder.appendingPathComponent("Files"), withIntermediateDirectories: true)) != nil,
                  (try? fm.createDirectory(at: folder.appendingPathComponent("Covers"), withIntermediateDirectories: true)) != nil,
                  let data = try? ISO8601JSON.sortedEncoder.encode(entry),
                  (try? data.write(to: folder.appendingPathComponent("book.json"), options: .atomic)) != nil else { continue }
            kept.insert(book.id)
            recentlyDeleted.removeAll { $0.id == book.id }
            recentlyDeleted.insert(entry, at: 0)
        }
        guard !storedLibraryUnreadable else { return kept }
        // A book whose record could not be written stays on the shelf: its files and cover are still in use.
        let staying = removed.filter { !kept.contains($0.id) }
        let usedFiles = Set((books + staying).flatMap { $0.files.map(\.storedName) })
        let usedCovers = Set((books + staying).compactMap(\.coverName))
        let moving = removed.filter { kept.contains($0.id) }
        for (n, book) in moving.enumerated() {
            let folder = folder(of: book.id)
            // A file or cover another removed book still to come lists is copied, so each folder holds its own.
            let later = moving.dropFirst(n + 1)
            for file in book.files where !usedFiles.contains(file.storedName) && !keepingFiles.contains(file.storedName) {
                let from = fileURL(file), to = folder.appendingPathComponent("Files").appendingPathComponent(file.storedName)
                guard fm.fileExists(atPath: from.path), !fm.fileExists(atPath: to.path) else { continue }
                if later.contains(where: { $0.files.contains { $0.storedName == file.storedName } }) {
                    try? fm.copyItem(at: from, to: to)
                } else {
                    try? fm.moveItem(at: from, to: to)
                }
            }
            if !keepingCover, let cover = book.coverName, !usedCovers.contains(cover) {
                let copy = later.contains { $0.coverName == cover }
                for size in CoverSize.allCases {
                    let from = Self.coverURL(size, ofCover: coversFolder.appendingPathComponent(cover))
                    let to = Self.coverURL(size, ofCover: folder.appendingPathComponent("Covers").appendingPathComponent(cover))
                    guard fm.fileExists(atPath: from.path), !fm.fileExists(atPath: to.path) else { continue }
                    if copy { try? fm.copyItem(at: from, to: to) } else { try? fm.moveItem(at: from, to: to) }
                }
            }
        }
        return kept
    }

    /// Moves a removed book's files and cover from its folder back to the library. A file already in place with the
    /// same bytes is the same stored file; one with other bytes there is left in the folder, so the kept copy is
    /// not lost. Returns what moved, and whether everything is back.
    private func moveBack(_ id: Book.ID) -> (moved: [(from: URL, to: URL)], complete: Bool) {
        let fm = FileManager.default
        let folder = folder(of: id)
        var moved: [(from: URL, to: URL)] = []
        var complete = true
        for (from, into) in [("Files", filesFolder), ("Covers", coversFolder)] {
            let items = (try? fm.contentsOfDirectory(at: folder.appendingPathComponent(from), includingPropertiesForKeys: nil)) ?? []
            for item in items {
                let target = into.appendingPathComponent(item.lastPathComponent)
                if fm.fileExists(atPath: target.path) {
                    if !Self.sameBytes(item, target) { complete = false }
                    continue
                }
                if (try? fm.moveItem(at: item, to: target)) == nil { complete = false } else { moved.append((item, target)) }
            }
        }
        return (moved, complete)
    }

    /// Two files hold the same bytes: the same size, and then the same hash.
    static func sameBytes(_ a: URL, _ b: URL) -> Bool {
        let fm = FileManager.default
        guard let sa = (try? fm.attributesOfItem(atPath: a.path))?[.size] as? Int,
              let sb = (try? fm.attributesOfItem(atPath: b.path))?[.size] as? Int, sa == sb,
              let ha = ContentHash.of(a) else { return false }
        return ha == ContentHash.of(b)
    }

    /// Moves a removed book's files and cover back to the library and drops its folder once all are back. False
    /// when nothing is kept for it.
    @discardableResult
    func takeBack(_ id: Book.ID) -> Bool {
        let folder = folder(of: id)
        guard FileManager.default.fileExists(atPath: folder.path) else { return false }
        // A file that could not be moved, or other bytes under its name in the library, keep the folder.
        if moveBack(id).complete { try? FileManager.default.removeItem(at: folder) }
        recentlyDeleted.removeAll { $0.id == id }
        return true
    }

    /// Puts a book back from Recently Deleted as it was removed: its files and cover return, nothing of it is dated
    /// as an edit made now, and the next sync tells the library it is back (`restoredIDs`). Its folder goes only once
    /// the library file holds the book; when that cannot be written, everything stays as it was and it returns false.
    @discardableResult
    public func restore(_ id: Book.ID) -> Bool {
        guard let entry = recentlyDeleted.first(where: { $0.id == id }) else { return false }
        let fm = FileManager.default
        let (moved, complete) = moveBack(id)
        let added = indexOfBook(id) == nil
        let removalsBefore = removedIDs, partsBefore = savedParts[id], restoredBefore = restoredIDs[id]
        if added {
            books.append(entry.book)
            rebuildBookIndex()
            savedParts[id] = Self.parts(of: entry.book)
        }
        restoredIDs[id] = clock()
        saveRestored()
        guard save() else {
            if added {
                books.removeAll { $0.id == id }
                rebuildBookIndex()
                savedParts[id] = partsBefore
            }
            if removedIDs != removalsBefore {
                removedIDs = removalsBefore
                saveRemovals()
            }
            restoredIDs[id] = restoredBefore
            saveRestored()
            for item in moved.reversed() { try? fm.moveItem(at: item.to, to: item.from) }
            return false
        }
        // A file that could not be moved, or other bytes under its name in the library, keep the folder.
        if complete { try? fm.removeItem(at: folder(of: id)) }
        recentlyDeleted.removeAll { $0.id == id }
        explicitRevision = revision
        return true
    }

    /// Deletes a book in Recently Deleted on this device now, at the reader's request. A file or cover a book on the
    /// shelf lists goes back to the library instead.
    public func deleteNow(_ ids: Set<Book.ID>) {
        for id in ids { purge(id) }
    }

    /// The restores the library now knows of.
    func forgetRestored(_ ids: some Sequence<Book.ID>) {
        var changed = false
        for id in ids where restoredIDs[id] != nil {
            restoredIDs[id] = nil
            changed = true
        }
        if changed { saveRestored() }
    }

    /// Deletes the books in Recently Deleted whose time is over: once the library has them gone for good, or, where
    /// the library does not say (no sync) or never makes them gone (merged into another book elsewhere), a week
    /// after their time. One the library still holds in the trash waits for the device that writes it gone
    /// (`ReplicaState.maintenanceEdits`); one back on the shelf there is put back by the sync. `life` gives the
    /// library's state of a book; nil when it is not known.
    public func purgeRecentlyDeleted(now: Date, life: (Book.ID) -> BookLife.State?) {
        guard !storedLibraryUnreadable else { return }
        for entry in recentlyDeleted {
            switch life(entry.id) {
            case .gone?: purge(entry.id)
            case nil where now >= entry.expires.addingTimeInterval(DeletedBook.grace),
                 .into? where now >= entry.expires.addingTimeInterval(DeletedBook.grace): purge(entry.id)
            default: continue
            }
        }
    }

    private func purge(_ id: Book.ID) {
        let fm = FileManager.default
        let folder = folder(of: id)
        // Bytes a book on the shelf names stay: they go back where that book looks for them.
        let usedFiles = Set(books.flatMap { $0.files.map(\.storedName) })
        let usedCovers = Set(books.compactMap(\.coverName))
        let files = (try? fm.contentsOfDirectory(at: folder.appendingPathComponent("Files"), includingPropertiesForKeys: nil)) ?? []
        for item in files where usedFiles.contains(item.lastPathComponent) {
            let target = filesFolder.appendingPathComponent(item.lastPathComponent)
            if !fm.fileExists(atPath: target.path) { try? fm.moveItem(at: item, to: target) }
        }
        let covers = (try? fm.contentsOfDirectory(at: folder.appendingPathComponent("Covers"), includingPropertiesForKeys: nil)) ?? []
        for item in covers {
            let name = item.lastPathComponent
            guard usedCovers.contains(where: { name == $0 || name.hasPrefix(($0 as NSString).deletingPathExtension + "-") }) else { continue }
            let target = coversFolder.appendingPathComponent(name)
            if !fm.fileExists(atPath: target.path) { try? fm.moveItem(at: item, to: target) }
        }
        try? fm.removeItem(at: folder)
        recentlyDeleted.removeAll { $0.id == id }
    }
}
