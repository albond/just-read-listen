import Foundation

public extension ChapterInfo {
    /// The title the contents list shows beside the entry's position "#N": nil when there is none, or when the app
    /// made it up as a bare number ("Section 3", "Part 3"), which only repeats the position, or worse, disagrees
    /// with it. A heading the app cut the text at, and the book's title before the first heading, are kept.
    var shownTitle: String? {
        let title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        if title.isEmpty { return nil }
        if madeUpTitle, title.wholeMatch(of: /(?:Part|Section) \d+/) != nil { return nil }
        return title
    }
}
