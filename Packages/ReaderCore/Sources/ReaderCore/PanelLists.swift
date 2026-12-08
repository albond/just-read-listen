import Foundation

/// The tabs of the reader's side panel.
public enum PanelTab: String, CaseIterable, Sendable, Identifiable {
    /// Chapters of a book of text; the outline of a book of pages.
    case chapters
    case bookmarks
    /// Pictures of a book of text; page thumbnails of a book of pages.
    case images
    public var id: String { rawValue }

    /// The tabs a book shows. A book of pages without an outline has nothing for the first tab.
    public static func shown(pages: Bool, hasOutline: Bool) -> [PanelTab] {
        pages && !hasOutline ? [.bookmarks, .images] : allCases
    }

    /// The tab to show: the one remembered if the book has it, else the first it has.
    public static func resolved(_ remembered: PanelTab, among shown: [PanelTab]) -> PanelTab {
        shown.contains(remembered) ? remembered : shown.first ?? .chapters
    }
}

/// One order toggle per tab: the book's order, or the other way round (newest first for bookmarks).
public enum PanelOrder: String, Sendable {
    case forward, reversed

    public var toggled: PanelOrder { self == .forward ? .reversed : .forward }

    public func apply<Item>(_ items: [Item]) -> [Item] {
        self == .forward ? items : items.reversed()
    }
}

/// A row of the bookmarks tab: a bookmark, or a highlight (with or without its note).
public struct PanelMark: Identifiable, Hashable, Sendable {
    public enum Kind: Hashable, Sendable {
        case bookmark
        case highlight(colour: Int, note: String)
    }

    public var id: UUID
    public var kind: Kind
    public var position: ReadingPosition
    public var text: String
    public var created: Date

    public init(id: UUID, kind: Kind, position: ReadingPosition, text: String, created: Date) {
        self.id = id
        self.kind = kind
        self.position = position
        self.text = text
        self.created = created
    }

    /// Bookmarks and highlights together: in the book's order (`forward`), or the newest first (`reversed`).
    public static func list(bookmarks: [Bookmark], highlights: [Highlight], order: PanelOrder) -> [PanelMark] {
        let marks = bookmarks.map { PanelMark(id: $0.id, kind: .bookmark, position: $0.position, text: $0.text, created: $0.created) }
            + highlights.map {
                PanelMark(id: $0.id, kind: .highlight(colour: $0.colour, note: $0.note), position: $0.position, text: $0.shownText,
                          created: $0.created)
            }
        switch order {
        case .forward:
            return marks.sorted { $0.position.precedes($1.position) || !$1.position.precedes($0.position) && $0.created < $1.created }
        case .reversed:
            return marks.sorted { $0.created > $1.created }
        }
    }
}

/// The panel's footer: where the reader is, as "42/151".
public enum PanelFooter {
    /// `current` counts from 0; nil when there is nothing to count.
    public static func count(current: Int, of total: Int) -> String? {
        place(current: current, of: total).map { "\($0.number)/\($0.total)" }
    }

    /// The place counted from 1 and kept within the total, for the words the panel says it in ("#42 of 151");
    /// nil when there is nothing to count.
    public static func place(current: Int, of total: Int) -> (number: Int, total: Int)? {
        guard total > 0 else { return nil }
        return (min(max(current, 0), total - 1) + 1, total)
    }
}
