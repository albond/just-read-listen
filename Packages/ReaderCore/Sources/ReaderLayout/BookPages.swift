import CoreGraphics
import Foundation

/// Page numbers for the whole book: every chapter's line table cut for the page on screen,
/// the pages before each chapter summed up. Only pages that carry the book count: a blank page that puts a place on
/// the left of a spread and the closing page after the last chapter have no number. The whole book is cut again on
/// any change of the page height or of one and two columns (well under a millisecond).
public struct BookPages: Sendable, Equatable {
    /// Where each chapter's numbered pages start: the numbered pages of every chapter before it.
    public let before: [Int]
    /// Numbered pages in the book.
    public let total: Int

    /// Numbers for a book whose chapters have these many numbered pages each.
    public init(counts: [Int]) {
        var before: [Int] = []
        before.reserveCapacity(counts.count)
        var sum = 0
        for count in counts {
            before.append(sum)
            sum += count
        }
        self.before = before
        total = sum
    }

    /// Every chapter's table cut at a page height (1/32 pt), one page or a spread at a time: cut from each chapter's
    /// start, as the reader cuts the chapter it shows.
    public init(tables: [LineTable], heightQ: Int, spread: Bool) {
        self.init(counts: tables.map { Self.count(PageCutter.cut($0, heightQ: heightQ, spread: spread).pages) })
    }

    /// The pages of a cut that carry text or a picture.
    public static func count(_ pages: [PageCut]) -> Int {
        pages.reduce(0) { $0 + ($1.firstEntry == nil ? 0 : 1) }
    }

    /// The number of page `index` of a chapter's cut in the whole book, from 1; nil for a blank or closing page, a
    /// page out of the cut or a chapter not in the book.
    public func number(ofPage index: Int, in pages: [PageCut], chapter: Int) -> Int? {
        guard before.indices.contains(chapter), pages.indices.contains(index), pages[index].firstEntry != nil else { return nil }
        return before[chapter] + Self.count(Array(pages[...index]))
    }

    /// The number of page `index` within its chapter alone, from 1, among the pages that carry the chapter; nil for a
    /// blank or closing page.
    public static func number(ofPage index: Int, in pages: [PageCut]) -> Int? {
        guard pages.indices.contains(index), pages[index].firstEntry != nil else { return nil }
        return count(Array(pages[...index]))
    }
}

/// The book as one scrolling column: each chapter stands below the ones before it and the
/// gap after each, by their heights. A chapter's height is its line table's, the same whether its lines were searched
/// or come from the disk index, so a chapter joined above moves the text by a height known before any of its lines is
/// shaped.
public enum BookColumn {
    /// The gap between two chapters: seven times the size of the text.
    public static func gap(fontSize: CGFloat) -> CGFloat { fontSize * 7 }

    /// The top of every chapter, and the height of the whole column last.
    public static func tops(heights: [CGFloat], gap: CGFloat) -> [CGFloat] {
        var tops: [CGFloat] = []
        tops.reserveCapacity(heights.count + 1)
        var y: CGFloat = 0
        for height in heights {
            tops.append(y)
            y += height + gap
        }
        tops.append(max(y - gap, 0))
        return tops
    }

    /// The tops by the chapters' line tables.
    public static func tops(tables: [LineTable], gap: CGFloat) -> [CGFloat] {
        tops(heights: tables.map(height), gap: gap)
    }

    /// A chapter's height by its table, in points.
    public static func height(_ table: LineTable) -> CGFloat { CGFloat(table.heightQ) / CGFloat(LineTable.scale) }

    /// A line's top in the book's column: its chapter's top and its own top in the chapter.
    public static func y(chapter: Int, entry: Int, tables: [LineTable], tops: [CGFloat]) -> CGFloat {
        tops[chapter] + CGFloat(tables[chapter].qTop(entry)) / CGFloat(LineTable.scale)
    }
}
