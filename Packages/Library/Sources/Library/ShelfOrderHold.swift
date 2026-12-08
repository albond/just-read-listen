import Foundation
import ReaderCore

/// Holds the shelf order while a book is open and until the shelf has been still for `settle`.
public struct ShelfOrderHold: Equatable, Sendable {
    /// How long the shelf must stay still before the held order is let go.
    public var settle: TimeInterval
    /// The order held, or nil while the shelf follows its sort.
    public private(set) var order: [Book.ID]?
    /// Since when the shelf has been on screen with nothing moving or touching it; nil while something is.
    public private(set) var stillSince: Date?

    public init(settle: TimeInterval = 2) {
        self.settle = settle
    }

    public var isHolding: Bool { order != nil }

    /// Holds `ids`, the order on screen now. An order already held stays: it is the one the reader saw.
    public mutating func hold(_ ids: [Book.ID]) {
        if order == nil { order = ids }
        stillSince = nil
    }

    /// Whether the shelf is on screen and nothing moves or touches it (`still`) as of `now`.
    public mutating func update(still: Bool, at now: Date) {
        if !still {
            stillSince = nil
        } else if stillSince == nil {
            stillSince = now
        }
    }

    /// Something happened on a still shelf (a pointer moved over it): the wait starts again.
    /// Nothing is held: there is no wait to restart, and the shelf's state does not change.
    public mutating func touched(at now: Date) {
        if order != nil, stillSince != nil { stillSince = now }
    }

    /// When the held order is let go, if nothing changes before then; nil while nothing is held or the shelf is busy.
    public var releaseAt: Date? {
        guard order != nil, let stillSince else { return nil }
        return stillSince.addingTimeInterval(settle)
    }

    /// Lets the held order go if the shelf has been still long enough by `now`; true when it was let go.
    @discardableResult
    public mutating func releaseIfSettled(at now: Date) -> Bool {
        guard let releaseAt, now >= releaseAt else { return false }
        release()
        return true
    }

    /// Lets the held order go now: the reader asked for another order.
    public mutating func release() {
        order = nil
    }

    /// `sorted` (already filtered and sorted) as the shelf shows it: while an order is held, the books it holds keep
    /// their order among themselves in the places they take in `sorted`, and books it does not know (just added)
    /// take their sorted places. Books gone from `sorted` are gone.
    public func arrange(_ sorted: [Book]) -> [Book] {
        guard let order else { return sorted }
        let rank = Dictionary(order.enumerated().map { ($0.element, $0.offset) }, uniquingKeysWith: { first, _ in first })
        let held = sorted.filter { rank[$0.id] != nil }.sorted { rank[$0.id]! < rank[$1.id]! }
        var next = held.makeIterator()
        return sorted.map { book in rank[book.id] == nil ? book : next.next()! }
    }
}
