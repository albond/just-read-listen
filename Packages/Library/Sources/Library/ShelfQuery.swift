import Foundation
import ReaderCore

public enum ShelfSort: String, CaseIterable, Codable, Sendable, Identifiable {
    case recent, added, title, author, progress, series

    public var id: String { rawValue }
}

/// The shelf filter the user set. It is remembered and, later, synced to every device including the watch.
public struct ShelfQuery: Codable, Equatable, Sendable {
    public var hidden: Set<ReadingStatus> = []
    public var sort: ShelfSort = .recent
    public var search = ""

    public init() {}

    /// `progress` is the share read that the shelf shows for a book; the Progress order follows it.
    public func apply(to books: [Book], progress: (Book) -> Double = { $0.progress }) -> [Book] {
        let needle = search.trimmingCharacters(in: .whitespaces)
        let visible = books.filter { book in
            !hidden.contains(book.status)
                && (needle.isEmpty || book.title.localizedCaseInsensitiveContains(needle) || book.author.localizedCaseInsensitiveContains(needle)
                    || book.series?.localizedCaseInsensitiveContains(needle) == true)
        }
        switch sort {
        case .recent:
            return visible
                .map { (book: $0, recent: $0.lastRead ?? $0.added) }
                .sorted { $0.recent != $1.recent ? $0.recent > $1.recent : Self.tieBreak($0.book, $1.book) }
                .map(\.book)
        case .added:
            return visible.sorted { $0.added != $1.added ? $0.added > $1.added : Self.tieBreak($0, $1) }
        case .title:
            return visible.sorted { Self.byTitle($0, $1) }
        case .author:
            return visible
                .map { book -> (book: Book, author: String) in
                    (book, book.author.trimmingCharacters(in: .whitespacesAndNewlines))
                }
                .sorted { a, b in
                    switch (!a.author.isEmpty, !b.author.isEmpty) {
                    case (true, false):
                        return true
                    case (false, true):
                        return false
                    case (true, true):
                        let cmp = a.author.localizedStandardCompare(b.author)
                        if cmp != .orderedSame { return cmp == .orderedAscending }
                    case (false, false):
                        break
                    }
                    return Self.byTitle(a.book, b.book)
                }
                .map(\.book)
        case .progress:
            return visible
                .map { (book: $0, progress: progress($0)) }
                .sorted { $0.progress != $1.progress ? $0.progress > $1.progress : Self.tieBreak($0.book, $1.book) }
                .map(\.book)
        case .series:
            return visible
                .map { (book: $0, series: Self.series(of: $0)) }
                .sorted { a, b in Self.seriesOrder(a.book, aSeries: a.series, b.book, bSeries: b.series) }
                .map(\.book)
        }
    }

    /// Books of a series first, series by name, each in its order (unnumbered ones last); then the rest by title.
    static func seriesOrder(_ a: Book, _ b: Book) -> Bool {
        seriesOrder(a, aSeries: series(of: a), b, bSeries: series(of: b))
    }

    private static func seriesOrder(_ a: Book, aSeries: String?, _ b: Book, bSeries: String?) -> Bool {
        switch (aSeries, bSeries) {
        case (nil, .some): return false
        case (.some, nil): return true
        case let (.some(x), .some(y)):
            if !same(x, y) { return x.localizedStandardCompare(y) == .orderedAscending }
            switch (a.seriesIndex, b.seriesIndex) {
            case let (i?, j?) where i != j: return i < j
            case (_?, nil): return true
            case (nil, _?): return false
            default: break
            }
        case (nil, nil): break
        }
        return byTitle(a, b)
    }

    /// By title, then the tie-break.
    static func byTitle(_ a: Book, _ b: Book) -> Bool {
        let order = a.title.localizedStandardCompare(b.title)
        return order != .orderedSame ? order == .orderedAscending : tieBreak(a, b)
    }

    /// The order of books the chosen sort cannot tell apart (two volumes of one title, books added at the same
    /// moment): their number in the series, then the file name, then the id. Every device shows the same order.
    static func tieBreak(_ a: Book, _ b: Book) -> Bool {
        switch (a.seriesIndex, b.seriesIndex) {
        case let (i?, j?) where i != j: return i < j
        case (_?, nil): return true
        case (nil, _?): return false
        default: break
        }
        let x = a.files.first?.originalName ?? "", y = b.files.first?.originalName ?? ""
        let order = x.localizedStandardCompare(y)
        if order != .orderedSame { return order == .orderedAscending }
        return a.id.uuidString < b.id.uuidString
    }

    private static func series(of book: Book) -> String? {
        guard let name = book.series?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty else { return nil }
        return name
    }

    /// Cuts books already in series order into runs of one series each; nil is the run of books in none.
    public static func seriesGroups(_ books: [Book]) -> [(series: String?, books: [Book])] {
        var groups: [(series: String?, books: [Book])] = []
        for book in books {
            let name = series(of: book)
            if let last = groups.last, Self.same(last.series, name) {
                groups[groups.count - 1].books.append(book)
            } else {
                groups.append((name, [book]))
            }
        }
        return groups
    }

    private static func same(_ a: String?, _ b: String?) -> Bool {
        switch (a, b) {
        case (nil, nil): true
        case let (x?, y?): x.caseInsensitiveCompare(y) == .orderedSame
        default: false
        }
    }
}
