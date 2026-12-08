import Foundation
import ReaderCore

// Handoff: the open book and the place on screen travel as a user activity, `{book, FilePos}`, so another
// device nearby can continue there. The place is over the book's files, so it means the same on a device that
// holds the book's files in another order or with other chapters hidden. Continuing goes through the forward
// rule against what the receiving device knows of the book: a place further on, or a jump made after its own
// place, opens; a stale place behind it does not pull the book back.

/// The book being read and its place, as a Handoff activity carries them.
public struct ReadingActivity: Sendable, Hashable {
    public var book: UUID
    public var place: FilePos
    /// The library the book is in, when known, so a device that syncs another library does not take it.
    public var library: UUID?

    public init(book: UUID, place: FilePos, library: UUID? = nil) {
        self.book = book
        self.place = place
        self.library = library
    }

    public static let version = 1

    /// The activity's user info: only property-list values, small, and the same bytes for the same place.
    public var userInfo: [String: Any] {
        var info: [String: Any] = ["v": Self.version, "b": book.uuidString]
        if let value = place.jsonOrNil { info["p"] = value.canonicalData }
        if let library { info["l"] = library.uuidString }
        return info
    }

    /// The keys a continuing device needs.
    public static let requiredKeys: Set<String> = ["v", "b", "p"]

    public init?(userInfo: [AnyHashable: Any]?) {
        guard let info = userInfo, (info["v"] as? Int) == Self.version, let text = info["b"] as? String,
              let book = UUID(uuidString: text), let data = info["p"] as? Data,
              let json = try? JSONValue(parsing: data), let place = FilePos(json: json),
              place.bf.isFinite, place.x.isFinite else { return nil }
        self.book = book
        self.place = place
        library = (info["l"] as? String).flatMap(UUID.init(uuidString:))
    }

    /// Which place a continuing device opens the book at: the activity's, or its own when that is newer and the
    /// activity's place does not win over it by the forward rule.
    public static func chosen(_ incoming: FilePos, over local: FilePos?) -> FilePos {
        guard let local else { return incoming }
        if incoming.lr >= local.lr { return ReplicaState.replaces(incoming, local) ? incoming : local }
        return ReplicaState.replaces(local, incoming) ? local : incoming
    }
}

extension SyncEngine {
    /// The activity for a book open here at `position`; `jump` when the place was reached by a jump.
    public func readingActivity(for book: Book, at position: ReadingPosition, jump: Bool = false, at date: Date? = nil) -> ReadingActivity? {
        guard let pos = Projection.filePos(position, lastRead: date ?? clock(), in: book.files, move: jump ? .jump : nil) else { return nil }
        return ReadingActivity(book: book.id, place: pos, library: v2?.library)
    }

    /// Where to open a book continued from another device: the place the forward rule picks between the
    /// activity's place and the one known here, over this device's files of the book. Nil when the book is not
    /// here, or the activity belongs to another library.
    public func continuing(_ activity: ReadingActivity) async -> (book: Book.ID, position: ReadingPosition, jump: Bool)? {
        if let library = activity.library, let mine = v2?.library, library != mine { return nil }
        var id = activity.book
        if store.book(id) == nil, let session = v2 { id = await session.replica.state.resolve(id) }
        guard let book = store.book(id) else { return nil }
        let local = book.position.flatMap { Projection.filePos($0, lastRead: book.lastRead ?? .distantPast, in: book.files) }
        let chosen = ReadingActivity.chosen(activity.place, over: local)
        if chosen == local, let position = book.position { return (book.id, position, false) }
        return (book.id, Projection.position(chosen, in: book.files), chosen.move == .jump)
    }
}
