import Foundation

/// Whether the app may post notifications.
public enum NoticePermission: Sendable, Hashable {
    case notAsked
    case allowed
    case denied
}

/// The system's notification center in the app, a recorder in tests.
@MainActor
public protocol NoticeCenter: AnyObject {
    func permission() async -> NoticePermission
    /// Asks the user once; returns whether notifications are allowed.
    func askPermission() async -> Bool
    /// Posts a notice; `book` comes back when the user taps it.
    func post(id: String, title: String, body: String, book: UUID) async
}

/// The local notification posted when the files of a book asked for from another device have arrived. The
/// user is asked for permission at the moment they first ask another device for a book, never before; without
/// permission nothing is posted.
@MainActor
public final class ArrivalNotices {
    let center: any NoticeCenter
    /// Books told about already, so a book is told about once per request.
    public private(set) var told: Set<UUID> = []

    public init(center: any NoticeCenter) { self.center = center }

    /// The user asked another device for a book: the first time, permission to tell them when it arrives is asked.
    public func requested(_ book: UUID) async {
        told.remove(book)
        if await center.permission() == .notAsked { _ = await center.askPermission() }
    }

    /// Requested books arrived. Each is told about once, and only with permission, and only while the app is away:
    /// with the app in front the card shows it, and a book that opens on its own as it arrives needs no notice.
    /// Returns the books told about.
    @discardableResult
    public func arrived(_ books: [(id: UUID, title: String, body: String)], appActive: Bool = false,
                        opening: Set<UUID> = []) async -> [UUID] {
        let fresh = books.filter { !told.contains($0.id) }
        let quiet = fresh.filter { appActive || opening.contains($0.id) }
        told.formUnion(quiet.map(\.id))
        let loud = fresh.filter { !appActive && !opening.contains($0.id) }
        guard !loud.isEmpty, await center.permission() == .allowed else { return [] }
        for book in loud {
            told.insert(book.id)
            await center.post(id: "arrived." + book.id.uuidString, title: book.title, body: book.body, book: book.id)
        }
        return loud.map(\.id)
    }
}
