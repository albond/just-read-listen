import Foundation
import ReaderCore

/// The one order every sync queue takes its books in: book files, covers, requests for other devices and background work.
public struct SyncPriority: Sendable {
    /// One book as the order sees it.
    public struct Entry: Sendable, Hashable {
        public var id: UUID
        public var status: ReadingStatus?
        /// The latest reading of the book on any device; nil when it was never read.
        public var lastRead: Date?
        public var added: Date

        public init(id: UUID, status: ReadingStatus?, lastRead: Date?, added: Date) {
            self.id = id
            self.status = status
            self.lastRead = lastRead
            self.added = added
        }
    }

    /// Books being opened here or asked for by another device.
    public var opening: Set<UUID>
    /// Books shown on screen now.
    public var visible: Set<UUID>

    public init(opening: Set<UUID> = [], visible: Set<UUID> = []) {
        self.opening = opening
        self.visible = visible
    }

    /// The rank of a status: Reading first, books without one last.
    public static func rank(_ status: ReadingStatus?) -> Int {
        switch status {
        case .reading: 0
        case .toRead: 1
        case .paused: 2
        case .finished: 3
        case .dropped: 4
        case nil: 5
        }
    }

    /// Whether `a` goes before `b`.
    public func precedes(_ a: Entry, _ b: Entry) -> Bool {
        let oa = opening.contains(a.id), ob = opening.contains(b.id)
        if oa != ob { return oa }
        let ra = Self.rank(a.status), rb = Self.rank(b.status)
        if ra != rb { return ra < rb }
        let la = a.lastRead ?? .distantPast, lb = b.lastRead ?? .distantPast
        if la != lb { return la > lb }
        let va = visible.contains(a.id), vb = visible.contains(b.id)
        if va != vb { return va }
        if a.added != b.added { return a.added > b.added }
        return a.id.uuidString < b.id.uuidString
    }

    /// The entries in this order.
    public func sorted(_ entries: [Entry]) -> [Entry] { entries.sorted(by: precedes) }

    /// Books in this order. `lastRead` gives the latest reading of a book on any device; by default the book's own.
    public func sorted(_ books: [Book], lastRead: (Book) -> Date? = { $0.lastRead }) -> [Book] {
        let entries = Dictionary(books.map { ($0.id, Entry(id: $0.id, status: $0.status, lastRead: lastRead($0), added: $0.added)) },
                                 uniquingKeysWith: { a, _ in a })
        return books.sorted { a, b in precedes(entries[a.id]!, entries[b.id]!) }
    }

    /// The position of each book in this order, for queues keyed by something else (a cover's name, a file's hash):
    /// sort them by the rank of the book they belong to.
    public func ranks(_ books: [Book], lastRead: (Book) -> Date? = { $0.lastRead }) -> [UUID: Int] {
        var out: [UUID: Int] = [:]
        for (i, book) in sorted(books, lastRead: lastRead).enumerated() where out[book.id] == nil { out[book.id] = i }
        return out
    }
}
