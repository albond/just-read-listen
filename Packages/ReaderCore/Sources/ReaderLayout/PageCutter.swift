import CoreGraphics
import Foundation

/// One page cut from a chapter's column.
public struct PageCut: Hashable, Sendable {
    public enum Kind: Hashable, Sendable {
        /// Entries of the column, whole lines from the top of the page down, and the pictures small enough to stand
        /// among them.
        case text(Range<Int>)
        /// One picture entry, alone on its page: one taller than 0.6 of the page.
        case picture(Int)
        /// A page left empty so that, in a spread, the reader's place opens the left column.
        case blank
        /// The closing page after the last page of the book.
        case end
    }

    public let kind: Kind

    public init(_ kind: Kind) { self.kind = kind }

    /// The first entry the page shows, nil for a blank or closing page.
    public var firstEntry: Int? {
        switch kind {
        case .text(let range): range.lowerBound
        case .picture(let entry): entry
        case .blank, .end: nil
        }
    }
}

/// Cuts a chapter's column into pages so that the reader's place opens a page.
public enum PageCutter {
    /// The pages, and the index of the page that opens with the anchor entry.
    public struct Result: Hashable, Sendable {
        public var pages: [PageCut]
        public var anchorPage: Int
    }

    /// Cuts a column set at one width for a page height. The cut is made from the column's line table, in whole
    /// 1/32 pt, the same as `cut(_:heightQ:...)`.
    public static func cut(_ column: ChapterLines, height: CGFloat, anchor: Int? = nil, spread: Bool = false,
                           endsBook: Bool = false, atEnd: Bool = false) -> Result {
        cut(column.table, heightQ: LineTable.quantise(height: height), anchor: anchor, spread: spread, endsBook: endsBook, atEnd: atEnd)
    }

    /// Cuts `column` into pages of `heightQ` (1/32 pt), opening a page at `anchor` (nil cuts from the start of the chapter).
    /// `spread` shows pages two at a time; `endsBook` adds a closing page; `atEnd` cuts for a place past the chapter's text.
    public static func cut<C: CutColumn>(_ column: C, heightQ: Int, anchor: Int? = nil, spread: Bool = false,
                                         endsBook: Bool = false, atEnd: Bool = false) -> Result {
        let count = column.count
        var pages: [PageCut] = []
        var anchorPage = 0
        let anchor = atEnd ? nil : anchor.map { min(max($0, 0), max(count - 1, 0)) }
        // A picture taller than 0.6 of the page has a page of its own; a smaller one stands among the lines.
        func alone(_ entry: Int) -> Bool { column.isPicture(entry) && (column.qFoot(entry) - column.qTop(entry)) * 10 > heightQ * 6 }
        // Rows of tables set side by side: a later cell of a row stands higher than the lines before it. The lowest top
        // from each entry on tells where a page may end without leaving a cell's lines above its top.
        let lowest = column.hasOverlaps ? lowestTops(column) : nil
        var start = 0
        while start < count {
            // A run of entries cut into pages together: one big picture, or lines and the small pictures among them.
            if alone(start) {
                if start == anchor { anchorPage = pages.count }
                pages.append(PageCut(.picture(start)))
                start += 1
                continue
            }
            var end = start + 1
            // The picture bit first: on a line the cut costs what it did before small pictures shared pages.
            while end < count, !column.isPicture(end) || !alone(end) { end += 1 }
            if let anchor, anchor >= start, anchor < end {
                pages += backward(column, from: start, to: anchor, heightQ: heightQ, lowest: lowest)
                anchorPage = pages.count
                pages += forward(column, from: anchor, to: end, heightQ: heightQ, lowest: lowest)
            } else {
                pages += forward(column, from: start, to: end, heightQ: heightQ, lowest: lowest)
            }
            start = end
        }
        if spread, anchorPage % 2 == 1 {
            // An odd number of pages before the place: one page more before it. A page of the chapter's start that
            // has lines to spare is split in two; when none has (a picture opens the chapter), an empty page goes
            // right before the place.
            if let split = pages[..<anchorPage].firstIndex(where: { if case .text(let range) = $0.kind { range.count >= 2 } else { false } }),
               case .text(let range) = pages[split].kind {
                let middle = range.lowerBound + range.count / 2
                pages.replaceSubrange(split...split, with: [PageCut(.text(range.lowerBound..<middle)), PageCut(.text(middle..<range.upperBound))])
            } else {
                pages.insert(PageCut(.blank), at: anchorPage)
            }
            anchorPage += 1
        }
        if atEnd, !pages.isEmpty {
            var last = pages.count - 1
            while last > 0, pages[last].firstEntry == nil { last -= 1 }
            anchorPage = spread ? last - last % 2 : last
        }
        if endsBook { pages.append(PageCut(.end)) }
        return Result(pages: pages, anchorPage: anchorPage)
    }

    /// Pages of whole lines from `from` on: each starts at its first line (space above a paragraph is not carried
    /// over to a new page) and takes the lines that fit. A heading is not left alone at the foot of a page: it goes
    /// over with the text it heads.
    static func forward<C: CutColumn>(_ column: C, from: Int, to: Int, heightQ: Int, lowest: [Int]? = nil) -> [PageCut] {
        var pages: [PageCut] = []
        var first = from
        while first < to {
            let top = column.qTop(first)
            var end = first + 1
            while end < to, column.qFoot(end) - top <= heightQ { end += 1 }
            if end < to, column.isHeading(end - 1) {
                var kept = end
                while kept > first, column.isHeading(kept - 1) { kept -= 1 }
                if kept > first { end = kept }
            }
            if let lowest, end < to {
                // Not in the middle of a row of a table: the page ends before the row when the row fits on a page.
                var cut = end
                while cut > first + 1, lowest[cut] < column.qFoot(cut - 1) - 16 { cut -= 1 }
                if lowest[cut] >= column.qFoot(cut - 1) - 16 { end = cut }
            }
            pages.append(PageCut(.text(first..<end)))
            first = end
        }
        return pages
    }

    /// Pages of whole lines ending right above `to`, filled from the bottom up; the first one may be short.
    static func backward<C: CutColumn>(_ column: C, from: Int, to: Int, heightQ: Int, lowest: [Int]? = nil) -> [PageCut] {
        var pages: [PageCut] = []
        var end = to
        while end > from {
            let foot = column.qFoot(end - 1)
            var first = end - 1
            while first > from, foot - column.qTop(first - 1) <= heightQ { first -= 1 }
            if lowest != nil, first > from {
                // Not from the middle of a row of a table: the page starts after the row when it would start inside it.
                func clean(_ start: Int) -> Bool {
                    var low = Int.max
                    for entry in start..<end { low = min(low, column.qTop(entry)) }
                    return low >= column.qTop(start) - 16
                }
                while first < end - 1, !clean(first) { first += 1 }
            }
            pages.append(PageCut(.text(first..<end)))
            end = first
        }
        return pages.reversed()
    }

    /// The lowest top from each entry to the end of the column.
    static func lowestTops<C: CutColumn>(_ column: C) -> [Int] {
        var lowest = [Int](repeating: Int.max, count: column.count + 1)
        var low = Int.max
        for entry in stride(from: column.count - 1, through: 0, by: -1) {
            low = min(low, column.qTop(entry))
            lowest[entry] = low
        }
        return lowest
    }

    /// The page that shows an entry.
    public static func page(holding entry: Int, in pages: [PageCut]) -> Int? {
        pages.firstIndex {
            switch $0.kind {
            case .text(let range): range.contains(entry)
            case .picture(let index): index == entry
            case .blank, .end: false
            }
        }
    }

    /// The page that opens for a place in pages cut from the chapter's start (`anchor` nil): the page holding the
    /// line that shows the place (`ChapterLines.entry(holding:)`), the left page of its spread in a spread. A place
    /// past the text is on the last page of text; a blank page or the closing page never holds a place.
    public static func page(holding place: (block: Int, offset: Int), in column: ChapterLines, pages: [PageCut],
                            spread: Bool) -> Int {
        guard let entry = column.entry(holding: place.block, offset: place.offset),
              let found = page(holding: entry, in: pages) else { return 0 }
        return spread ? found - found % 2 : found
    }
}
