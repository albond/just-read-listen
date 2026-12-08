import CoreText
import ReaderCore
import ReaderLayout
import SwiftUI

/// One laid-out page of a chapter.
nonisolated struct BookPage: Identifiable, @unchecked Sendable {
    /// A line of the page, placed from the top left corner of the text block.
    struct Line: @unchecked Sendable {
        let line: CTLine
        let x: CGFloat
        let baseline: CGFloat
        /// Top of the line and where the next one would start, for finding the line under a finger.
        let top: CGFloat
        let bottom: CGFloat
        let source: LineSource
        /// What the line draws besides its glyphs: quotation bars, code boxes, table rules, struck words.
        var paint: LinePaint? = nil

        /// The line as the shared drawing takes it.
        var drawn: PageDrawing.Line { PageDrawing.Line(line: line, x: x, baseline: baseline, top: top, bottom: bottom, paint: paint) }
    }

    /// A picture small enough to stand among the lines of a page, placed from the top left corner of the text
    /// block; decoded when the page is drawn.
    struct Picture: @unchecked Sendable {
        let ref: BookPicture.Ref
        let frame: CGRect
    }

    enum Kind: @unchecked Sendable {
        /// Lines of text, shaped when first looked at: a page cut from a stored table sets only
        /// the lines of the pages that are shown.
        case text(PageLines)
        /// A picture alone on its page; decoded when the page is shown, at the size it is shown at.
        case image(BookPicture.Ref)
        /// A page left empty so that in a spread the reader's place opens the left page.
        case blank
        /// The last page of the book.
        case end

        /// A page with nothing of the chapter on it.
        var isFiller: Bool {
            switch self {
            case .blank, .end: true
            case .text, .image: false
            }
        }
    }

    let id: Int
    /// The chapter the page belongs to.
    var chapter = 0
    let kind: Kind
    /// The canonical place the page starts at (block, and offset into the block's own text): what the reading
    /// position remembers when the reader turns to this page.
    let block: Int
    var offset: Int = 0
    /// Plain text, for VoiceOver.
    let text: String
    /// Pictures that stand among the lines of a page of text.
    var pictures: [Picture] = []
}

/// The lines of one page of text, placed from the top left corner of its text block. They are made from the
/// chapter's column the first time anything looks at them, on whichever thread asks: a column made from a stored line
/// table shapes them then from their known breaks, so only the pages in the reader's window (`PageWindow`: the page
/// shown and one on each side) are shaped, and a page that leaves the window lets go of them (`forget`).
nonisolated final class PageLines: RandomAccessCollection, @unchecked Sendable {
    private let lock = NSLock()
    private var made: [BookPage.Line]?
    private let make: () -> [BookPage.Line]
    /// Lets go of what the column keeps for the page.
    private let release: (() -> Void)?

    /// `make` stops early when the task it runs in is cancelled; what it made then is not kept.
    init(_ make: @escaping () -> [BookPage.Line], release: (() -> Void)? = nil) {
        self.make = make
        self.release = release
    }

    init(_ lines: [BookPage.Line]) {
        made = lines
        make = { lines }
        release = nil
    }

    /// The lines, made now if they were not yet. Made in a task that is cancelled meanwhile, they are given but not kept.
    var all: [BookPage.Line] {
        lock.withLock {
            if let made { return made }
            let lines = make()
            if !Task.isCancelled { made = lines }
            return lines
        }
    }

    /// Lets go of the lines, here and in the column: the page left the reader's window. Looked at again, they are made
    /// again, the same.
    func forget() {
        guard let release else { return }
        lock.withLock { made = nil }
        release()
    }

    /// Whether the lines are made already.
    var isMade: Bool { lock.withLock { made != nil } }

    var startIndex: Int { 0 }
    var endIndex: Int { all.count }
    subscript(position: Int) -> BookPage.Line { all[position] }
}

/// The page number the pages on screen show: of the whole book once the page index has every chapter's table at this
/// width, of the chapter until then.
struct PageLabel: Equatable {
    var number: Int
    var total: Int
    var bookWide: Bool

    var text: String { "\(number)/\(total)" }
}

/// The pages of a chapter, and the one that opens with the reader's place.
nonisolated struct ChapterPages: @unchecked Sendable {
    var pages: [BookPage] = []
    /// The page whose first line holds the place it was cut for (the left page of a spread).
    var anchorIndex = 0
    /// The column the pages were cut from and its cut, for finding the page that holds a place.
    var column: ChapterLines?
    var cut: [PageCut] = []

    /// The page that opens for a place, the left page in a spread, in pages cut from the chapter's start: the page that
    /// holds the place; the anchor page for a chapter opened at its end or a place past the text (`atEnd`); the closing
    /// page when the reader is on it. The reader and the picture that flies in when a book opens both take it from
    /// here, so the picture is the page the reader then shows.
    func opening(at place: (block: Int, offset: Int), spread: Bool, atEnd: Bool, closing: Bool) -> Int {
        let at = closing ? max(pages.count - 1, 0) : atEnd ? anchorIndex : index(of: place)
        return spread ? at / 2 * 2 : at
    }

    /// The page that shows a place: the page holding the line that shows it (`ChapterLines.entry(holding:)`, the one
    /// rule for every layout). A place past the text is on the last page of text; a blank or closing page never
    /// holds one.
    func index(of place: (block: Int, offset: Int)) -> Int {
        guard let column else { return Paginator.index(of: place, in: pages) }
        let found = PageCutter.page(holding: place, in: column, pages: cut, spread: false)
        // Pages are numbered as they were cut; a picture that could not be read left no page.
        return pages.firstIndex { $0.id >= found }.map { min($0, max(pages.count - 1, 0)) } ?? max(pages.count - 1, 0)
    }
}

/// A chapter set at one width in one look of the text, kept by the reader so a change of the page height only (a
/// window resized, a status line shown, a posture of a foldable) cuts pages again from its line table without setting
/// a line, and the scrolling column and the pages share one layout.
nonisolated struct ChapterColumnKey: Hashable, @unchecked Sendable {
    var chapter: Int
    var width: CGFloat
    var typography: Typography
}

typealias ChapterColumns = CostCache<ChapterColumnKey, ChapterLines>

/// A chapter's line table as it does not depend on the ink or on justification: a theme change, or justification
/// switched, cuts the same pages from it.
nonisolated struct ChapterTableKey: Hashable, @unchecked Sendable {
    var chapter: Int
    var width: CGFloat
    var typography: Typography

    init(chapter: Int, width: CGFloat, typography: Typography) {
        self.chapter = chapter
        self.width = width
        var look = typography
        look.ink = CGColor(gray: 0, alpha: 1)
        look.justify = false
        self.typography = look
    }
}

/// The parts of a layout the reader keeps besides whole columns: each chapter's segments in
/// the look of the text (they do not depend on the width, and carry the ink, so a theme change makes them again), and
/// line tables by width and layout. Both are cost-limited and emptied on a memory warning; a column made from them
/// shapes only the lines it shows.
nonisolated final class LayoutShelf: @unchecked Sendable {
    struct SegmentsKey: Hashable, @unchecked Sendable {
        var chapter: Int
        var typography: Typography
    }

    let tables: CostCache<ChapterTableKey, LineTable>
    private let segmentsCache: CostCache<SegmentsKey, [Paginator.Segment]>

    init(limit: Int) {
        tables = CostCache(limit: limit / 4)
        segmentsCache = CostCache(limit: limit)
    }

    /// A chapter's segments in a look of the text, made now unless kept.
    func segments(chapter: Int, blocks: [Block], typography: Typography, fonts: FontBook) -> [Paginator.Segment] {
        let key = SegmentsKey(chapter: chapter, typography: typography)
        if let kept = segmentsCache[key] { return kept }
        let made = Paginator.segments(blocks: blocks, typography: typography, fonts: fonts)
        // A cancelled layout may have cut the segments short: they are not kept.
        guard !Task.isCancelled else { return made }
        let cost = made.reduce(0) { total, segment in
            if case .text(let stretch) = segment { total + stretch.text.length * 24 + stretch.points.count * 24 } else { total + 64 }
        }
        segmentsCache.set(made, for: key, cost: cost)
        return made
    }

    func removeAll() {
        tables.removeAll()
        segmentsCache.removeAll()
    }
}

nonisolated extension Paginator {
    /// Cuts a chapter into pages of whole lines so that the line holding `anchor` opens a page (a left page when
    /// `spread`); without an anchor the pages are cut from the chapter's start. A chapter of a few thousand words
    /// takes a few milliseconds.
    static func pages(blocks: [Block], size: CGSize, typography: Typography, fonts: FontBook, endsBook: Bool, chapter: Int = 0,
                      anchor: (block: Int, offset: Int)? = nil, spread: Bool = false, atEnd: Bool = false,
                      columns: ChapterColumns? = nil, stored: LineTable? = nil, shelf: LayoutShelf? = nil) -> ChapterPages {
        guard size.width > 40, size.height > 40 else { return ChapterPages() }
        let column = Self.column(chapter: chapter, blocks: blocks, width: size.width, typography: typography, fonts: fonts, columns: columns,
                                 stored: stored, shelf: shelf)
        return pages(column: column, height: size.height, blockCount: blocks.count, endsBook: endsBook, chapter: chapter, anchor: anchor,
                     spread: spread, atEnd: atEnd)
    }

    /// Returns the chapter set at a width, from a kept column or line table when one exists, otherwise by laying it out.
    static func column(chapter: Int, blocks: [Block], width: CGFloat, typography: Typography, fonts: FontBook,
                       columns: ChapterColumns?, stored: LineTable? = nil, shelf: LayoutShelf? = nil) -> ChapterLines {
        let key = ChapterColumnKey(chapter: chapter, width: width, typography: typography)
        if let kept = columns?[key] { return kept }
        let segments = shelf?.segments(chapter: chapter, blocks: blocks, typography: typography, fonts: fonts)
            ?? Self.segments(blocks: blocks, typography: typography, fonts: fonts)
        let tableKey = ChapterTableKey(chapter: chapter, width: width, typography: typography)
        if let table = shelf?.tables[tableKey] ?? stored,
           let given = ChapterLines(segments: segments, width: width, typography: typography, table: table) {
            columns?.set(given, for: key, cost: cost(of: given))
            shelf?.tables.set(table, for: tableKey, cost: table.cost)
            return given
        }
        let column = ChapterLines(segments: segments, width: width, typography: typography)
        if column.isComplete {
            columns?.set(column, for: key, cost: cost(of: column))
            shelf?.tables.set(column.table, for: tableKey, cost: column.table.cost)
        }
        return column
    }

    /// Roughly the bytes a column holds: its typeset lines, their text and the line table.
    static func cost(of column: ChapterLines) -> Int {
        (column.isGiven ? column.shapedCount : column.entries.count) * 1_024 + column.entries.count * 48 + column.table.cost
    }

    /// Cuts a column already set into pages for a page height: a cut from its line table, no line is set again.
    static func pages(column: ChapterLines, height: CGFloat, blockCount: Int, endsBook: Bool, chapter: Int = 0,
                      anchor: (block: Int, offset: Int)? = nil, spread: Bool = false, atEnd: Bool = false) -> ChapterPages {
        guard column.width > 40, height > 40 else { return ChapterPages() }
        let entry = anchor.flatMap { column.entry(holding: $0.block, offset: $0.offset) }
        let cut = PageCutter.cut(column.table, heightQ: LineTable.quantise(height: height), anchor: entry, spread: spread,
                                 endsBook: endsBook, atEnd: atEnd)
        var pages: [BookPage] = []
        pages.reserveCapacity(cut.pages.count)
        let lastBlock = max(0, blockCount - 1)
        for (number, page) in cut.pages.enumerated() {
            switch page.kind {
            case .picture(let index):
                let entry = column.entries[index]
                guard case .image(let picture, _) = column.segments[entry.segment] else { continue }
                pages.append(BookPage(id: number, chapter: chapter, kind: .image(picture), block: entry.block, text: ""))
            case .text(let range):
                let first = column.entries[range.lowerBound], top = first.top
                // A page holds lines of one or more stretches of text and the small pictures between them.
                var pictures: [BookPage.Picture] = []
                var text = ""
                var runStart = range.lowerBound
                for index in range {
                    let entry = column.entries[index]
                    if case .picture(let segment) = entry.kind {
                        if case .image(let ref, _) = column.segments[segment], let frame = column.pictureFrames[segment] {
                            pictures.append(BookPage.Picture(ref: ref, frame: frame.offsetBy(dx: 0, dy: -top)))
                        }
                        runStart = index + 1
                        continue
                    }
                    let ends = index + 1 == range.upperBound || column.entries[index + 1].segment != entry.segment
                    if ends, let stretch = column.stretch(of: entry), let characters = column.characters(of: runStart..<(index + 1)) {
                        text += (stretch.text.string as NSString).substring(with: characters)
                    }
                    if ends { runStart = index + 1 }
                }
                // A page of small pictures with no line beside them (a title page's ornament) stands in the middle of
                // the page, as a page of one big picture does.
                if !pictures.isEmpty, range.allSatisfy({ column.entries[$0].isPicture }) {
                    let top = pictures.map(\.frame.minY).min() ?? 0, foot = pictures.map(\.frame.maxY).max() ?? 0
                    let shift = max(0, (height - (foot - top)) / 2) - top
                    pictures = pictures.map { BookPage.Picture(ref: $0.ref, frame: $0.frame.offsetBy(dx: 0, dy: shift)) }
                }
                // Placed from the page's first line by the tops the column keeps, the same on a page cut from a stored
                // table and from a search; shaped when the page is first looked at.
                let lines = PageLines({
                    var strings: [Int: NSString] = [:]
                    return range.compactMap { index in
                        // A layout the reader's window no longer needs stops here.
                        guard !Task.isCancelled else { return nil }
                        let entry = column.entries[index]
                        guard let line = column.placed(index), let stretch = column.stretch(of: entry) else { return nil }
                        let string = strings[entry.segment] ?? (stretch.text.string as NSString)
                        strings[entry.segment] = string
                        return BookPage.Line(line: line.line, x: line.x, baseline: line.baseline - top, top: line.top - top,
                                             bottom: line.bottom - top, source: LineSource(line, in: stretch, string: string), paint: line.paint)
                    }
                }, release: { column.forget(range) })
                var page = BookPage(id: number, chapter: chapter, kind: .text(lines), block: first.block, offset: first.offset, text: text)
                page.pictures = pictures
                pages.append(page)
            case .blank:
                // It stands where the page after it starts, so a place is never found on it.
                let next = cut.pages[(number + 1)...].lazy.compactMap(\.firstEntry).first.map { column.entries[$0] }
                pages.append(BookPage(id: number, chapter: chapter, kind: .blank, block: next?.block ?? lastBlock, offset: next?.offset ?? 0,
                                      text: ""))
            case .end:
                pages.append(BookPage(id: number, chapter: chapter, kind: .end, block: lastBlock, offset: Int.max, text: ""))
            }
        }
        // Pages are numbered as they stand; a picture that could not be read leaves no page.
        let anchorPage = cut.pages.indices.contains(cut.anchorPage) ? pages.firstIndex { $0.id == cut.anchorPage } ?? 0 : 0
        return ChapterPages(pages: pages, anchorIndex: anchorPage, column: column, cut: cut.pages)
    }

    /// The character under a point of a page, the point measured from the top left corner of its text block.
    static func spot(at point: CGPoint, on page: BookPage) -> TextSpot? {
        guard case .text(let lines) = page.kind,
              let line = lines.first(where: { point.y >= $0.top && point.y < $0.bottom }) ?? lines.last(where: { point.y >= $0.top && point.y < $0.bottom + 6 })
        else { return nil }
        return TextSpot(chapter: page.chapter, source: line.source, index: line.source.index(at: point.x, line: line.line, lineX: line.x))
    }

    /// The page that shows a place in pages handed over without their column: the last one that starts at or
    /// before it. Pages with their column use `ChapterPages.index(of:)`; at every page start the two agree.
    static func index(of place: (block: Int, offset: Int), in pages: [BookPage]) -> Int {
        // The closing page sorts after every real page of the last block (its offset is Int.max), so a place at
        // or past the end of the text still lands on the last page of text.
        var found = pages.lastIndex { ($0.block, $0.offset) <= place } ?? 0
        while found > 0, pages[safe: found]?.kind.isFiller == true { found -= 1 }
        return found
    }
}

/// Draws one page. Text goes through Core Text so it sits exactly where the paginator put it.
struct PageFace: View {
    let page: BookPage?
    let textSize: CGSize
    let paper: Color
    /// Offset of the text block from the page centre, for an uneven border.
    var shift: CGSize = .zero
    /// Passages to colour on the page.
    var paint: MarkPaint = .none
    var ink: CGColor = CGColor(gray: 0, alpha: 1)
    let finish: () -> Void
    @Environment(\.displayScale) private var displayScale

    var body: some View {
        ZStack {
            paper
            content.offset(shift)
        }
    }

    @ViewBuilder
    private var content: some View {
        Group {
            if let page {
                switch page.kind {
                case .text(let lines):
                    let marks = paint.marksByBlock(in: page.chapter)
                    let found = paint.foundByBlock(in: page.chapter)
                    let spoken = paint.spoken(in: page.chapter)
                    Canvas { context, size in
                        context.withCGContext { cg in
                            let shown = lines.all
                            var under: [PageDrawing.Pass] = []
                            var over: [PageDrawing.Pass] = []
                            if spoken != nil {
                                under.append { i, x, baseline, cg in
                                    paint.paintSpoken(spoken, line: shown[i].line, x: x, baseline: baseline, source: shown[i].source, in: cg)
                                }
                            }
                            if !found.isEmpty {
                                under.append { i, x, baseline, cg in
                                    paint.paintFound(found, line: shown[i].line, x: x, baseline: baseline, source: shown[i].source, in: cg)
                                }
                            }
                            if !marks.isEmpty {
                                under.append { i, x, baseline, cg in
                                    paint.paint(marks, line: shown[i].line, x: x, baseline: baseline, source: shown[i].source, in: cg)
                                }
                                over.append { i, x, baseline, cg in
                                    paint.paintNotes(marks, line: shown[i].line, x: x, baseline: baseline, source: shown[i].source, ink: ink, in: cg)
                                }
                            }
                            let pictures = page.pictures.compactMap { picture in
                                picture.ref.image(frame: picture.frame.size, scale: displayScale).map {
                                    PageDrawing.Picture(image: $0, frame: picture.frame, tint: picture.ref.lineArt ? ink : nil)
                                }
                            }
                            PageDrawing.draw(in: cg, height: size.height, width: textSize.width, ink: ink, lines: shown.map(\.drawn),
                                             pictures: pictures, under: under, over: over)
                        }
                    }
                    .frame(width: textSize.width, height: textSize.height)
                    .accessibilityLabel(page.text)
                case .image(let picture):
                    BookImage(picture: picture, fit: textSize, tint: picture.lineArt ? Color(cgColor: ink) : nil)
                        .frame(maxWidth: textSize.width, maxHeight: textSize.height)
                case .blank:
                    Color.clear
                case .end:
                    VStack(spacing: 14) {
                        Text("The end").font(.system(.title3, design: .serif)).foregroundStyle(.secondary)
                        Button("Mark as finished", action: finish).primaryActionStyle()
                    }
                }
            }
        }
    }
}
