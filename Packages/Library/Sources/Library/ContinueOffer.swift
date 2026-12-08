import Foundation
import ReaderCore

/// Which books the app offers to continue: the widgets, the watch's list, the choice after switching devices on the
/// shelf. One rule for every surface: only a book in Reading is offered, the one read last first (the choice on the
/// shelf keeps two kinds of rows beside it: see `ContinueChoice.offered`). A book moved to To Read, Paused,
/// Finished or Dropped (here or on another device) keeps its place and everything else; it is only not offered any
/// more. With no book in Reading the widgets and the watch offer nothing.
public enum ContinueOffer {
    /// Whether `book` may be offered to continue.
    public static func offers(_ book: Book) -> Bool {
        book.status == .reading
    }

    /// The books to offer, the one read last first; books in Reading that were never opened come after them, the
    /// one added last first.
    public static func books(_ books: [Book]) -> [Book] {
        books.filter(offers).sorted(by: before)
    }

    /// The book to offer: the book in Reading read last; nil when no book is in Reading.
    public static func book(in books: [Book]) -> Book? {
        books.filter(offers).min(by: before)
    }

    /// Whether `a` is offered before `b`.
    static func before(_ a: Book, _ b: Book) -> Bool {
        switch (a.lastRead, b.lastRead) {
        case let (x?, y?) where x != y: x > y
        case (.some, nil): true
        case (nil, .some): false
        default: a.added != b.added ? a.added > b.added : a.id.uuidString < b.id.uuidString
        }
    }
}

extension ContinueChoice {
    /// The rows the shelf may offer by the rule of `ContinueOffer`: those of books in Reading, with two exceptions.
    /// A finished row with the next book of the series offers that next book, so it is judged by the next book: kept
    /// unless the next book is Finished or Dropped. A live "Listen here" row (another device reads the book aloud
    /// right now) is kept whatever the book's status: listening again to a finished book is a choice made there.
    /// `book` gives a book as the shelf has it now (nil: not on this shelf, never offered). Nil when no row is left.
    public func offered(_ book: (Book.ID) -> Book?) -> ContinueChoice? {
        var kept = self
        kept.options = options.filter { Self.offers($0, book) }
        return kept.options.isEmpty ? nil : kept
    }

    static func offers(_ option: ContinueOption, _ book: (Book.ID) -> Book?) -> Bool {
        switch option.kind {
        case .listening:
            return book(option.book) != nil
        case .finished(let next?):
            guard book(option.book) != nil, let next = book(next) else { return false }
            return next.status == .reading || next.status == .toRead
        default:
            return book(option.book).map(ContinueOffer.offers) ?? false
        }
    }
}
