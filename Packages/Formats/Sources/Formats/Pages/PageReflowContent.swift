import CoreGraphics
import Foundation
import ReaderCore
import Synchronization

/// A book of pages in the adapted view: the same chapters as `PageBookContent`, each page's text cut into
/// paragraphs and headings by `PageReflow`. A view over `PageBookContent`; pages are adapted lazily.
public final class PageReflowContent: BookContent, @unchecked Sendable {
    // Unchecked: `cache` and `running` are thread-safe; `headingsSeen` is behind a mutex; the rest is immutable.
    public let base: PageBookContent
    public let running: RunningLines
    private let cache: CostCache<Int, PageReflowPage>
    private let headingsSeen = Mutex<[Int: [PageContentsEntry]]>([:])
    private let finder: HeadingFinder
    public let figures: FigureSearch

    /// The cap of the cache of adapted pages, in bytes.
    public static let cachedBytes = 2 << 20
    /// How many pages after a page with no visible text are looked at for the continuation of a sentence.
    public static let continuationReach = 3

    /// How figures between the lines of a page are found.
    public enum FigureSearch: Hashable, Sendable {
        /// A small picture of the page is drawn and each tall gap in the text looked at for print.
        case drawn
        /// A tall gap between two lines of text is taken for a figure without drawing; gaps at the top and the foot
        /// of a page are left out.
        case betweenLines
        /// No figures: only pages without text are pictures.
        case off

        /// Drawn where a small picture of a page is cheap (typeset pages, DjVu, which decodes at the size asked),
        /// between lines elsewhere: a scanned PDF decodes each page's whole picture to draw it small (300 ms and
        /// more a page on a Mac).
        public static func automatic(for pages: any PageBook) -> FigureSearch {
            if let combined = pages as? CombinedPages {
                return combined.parts.allSatisfy { automatic(for: $0) == .drawn } ? .drawn : .betweenLines
            }
            return pages.isTypeset || pages is DjVuBook ? .drawn : .betweenLines
        }
    }

    /// Words scattered over a drawing are set as text rather than leaving the page its picture (`PageReflow.Input`).
    public let scatteredText: Bool

    /// `figures` nil chooses `FigureSearch.automatic(for:)`.
    public init(_ base: PageBookContent, running: RunningLines? = nil, cachedBytes: Int = PageReflowContent.cachedBytes,
                figures: FigureSearch? = nil, scatteredText: Bool = false) {
        self.base = base
        self.scatteredText = scatteredText
        self.running = running ?? RunningLines(pages: base.pages)
        self.cache = CostCache(limit: cachedBytes)
        self.figures = figures ?? FigureSearch.automatic(for: base.pages)
        // The same patterns for every page and every open, so a page is cut the same way whichever is read first.
        let languages = HeadingFinder.languages(detected: nil, metadata: base.metadata.language, cyrillic: true) + ["uk", "be"]
        self.finder = HeadingFinder(languages: languages)
    }

    public convenience init(pages: any PageBook) {
        self.init(PageBookContent(pages))
    }

    public var pages: any PageBook { base.pages }
    public var metadata: BookMetadata { base.metadata }
    public var chapters: [ChapterInfo] { base.chapters }
    public var chaptersArePages: Bool { true }

    // MARK: Pages

    /// The adapted page, from the cache or made now.
    public func page(_ index: Int) throws -> PageReflowPage {
        if let known = cache.value(for: index) { return known }
        let made = try adapt(index)
        cache.set(made, for: index, cost: Self.cost(of: made))
        let found = made.blocks.enumerated().compactMap { number, block in Self.entry(block, page: index, block: number) }
        headingsSeen.withLock { $0[index] = found }
        return made
    }

    private func adapt(_ index: Int) throws -> PageReflowPage {
        guard index >= 0, index < pages.pageCount else { return PageReflowPage(page: index, blocks: []) }
        try Task.checkCancellation()
        let text = pages.hasText ? try pages.text(ofPage: index) : nil
        let hidden = text == nil ? [] : (try? running.ranges(onPage: index)) ?? []
        var next: String?
        if let text, Self.lastVisibleLineEndsWithHyphen(text.string, hidden: hidden) {
            next = try continuationText(after: index)
        }
        let size = pages.pageSize(index)
        let book = pages
        let inked: (([CGRect]) -> [Bool])? = figures == .drawn ? { rects in Self.inked(book, page: index, rects: rects) } : nil
        return PageReflow.adapt(PageReflow.Input(page: index, text: text, size: size, hidden: hidden, next: next,
                                                 headings: finder, inked: inked, betweenLines: figures == .betweenLines,
                                                 scatteredText: scatteredText))
    }

    /// The first visible text of the next page that has any, within `continuationReach` pages: running lines are
    /// left out, a page of pictures only is passed over.
    func continuationText(after index: Int) throws -> String? {
        var page = index + 1
        while page < pages.pageCount, page <= index + Self.continuationReach {
            if let text = try pages.text(ofPage: page) {
                let hidden = (try? running.ranges(onPage: page)) ?? []
                if let first = Self.firstVisibleLine(text.string, hidden: hidden) { return first }
            }
            page += 1
        }
        return nil
    }

    public func blocks(inChapter index: Int) throws -> [Block] {
        try page(index).blocks.map(\.block)
    }

    /// The picture of a page region (`PageRegion.path`), as a JPEG drawn at `Picture.regionPixels` (twice its size in
    /// points, at most 2048 pixels on its longer side), the size the layout gives it without drawing; nil for any
    /// other path.
    public func resource(at path: String) -> Data? {
        guard let region = PageRegion(path: path), region.page < pages.pageCount else { return nil }
        let request = PageRenderRequest(page: region.page, pixelSize: Picture.regionPixels(points: region.rect.size), region: region.rect)
        guard let image = try? pages.render(request) else { return nil }
        return PageBookOpener.jpeg(image)
    }

    // MARK: Positions

    /// A place of Original, `(page, 0, offset)`, in the adapted view.
    public func adapted(chapter: Int, offset: Int) throws -> (block: Int, offset: Int)? {
        try page(chapter).adapted(offset: offset)
    }

    /// A place of the adapted view as Original stores it: the offset in the page string (block 0).
    public func original(chapter: Int, block: Int, offset: Int) throws -> Int {
        try page(chapter).original(block: block, offset: offset)
    }

    /// A span of Original (a search hit, a highlight) as pieces of adapted blocks.
    public func adapted(chapter: Int, range: Range<Int>) throws -> [(block: Int, range: Range<Int>)] {
        try page(chapter).adapted(range: range)
    }

    /// Where reading starts on a page, for "go to page": its first visible character; block 0 at 0 for a page of
    /// pictures only.
    public func start(ofPage index: Int) throws -> (block: Int, offset: Int) {
        try page(index).firstVisible ?? (0, 0)
    }

    // MARK: Height on the page

    /// The tops of a few pages' words, by where each word starts in the page string: a place of Adapted becomes how far
    /// down its page Original shows it, and back.
    private let tops = Mutex<[(page: Int, words: [(start: Int, top: CGFloat)])]>([])

    private func wordTops(_ index: Int) -> [(start: Int, top: CGFloat)] {
        if let known = tops.withLock({ $0.first { $0.page == index }?.words }) { return known }
        let words = ((try? pages.text(ofPage: index))?.words ?? []).filter { !$0.rect.isEmpty }.map { ($0.range.lowerBound, $0.rect.minY) }
        let sorted = words.sorted { $0.0 < $1.0 }
        tops.withLock { kept in
            kept.removeAll { $0.page == index }
            kept.append((index, sorted))
            if kept.count > 6 { kept.removeFirst(kept.count - 6) }
        }
        return sorted
    }

    /// How far down its page a character of the page string is, 0...1: the top of the word it is in, over the page's
    /// height; 0 where the page's words have no places.
    public func within(page index: Int, offset: Int) -> Double {
        let height = pages.pageSize(index).height
        guard height > 0, let word = wordTops(index).last(where: { $0.start <= offset }) ?? wordTops(index).first else { return 0 }
        return min(max(Double(word.top / height), 0), 1)
    }

    /// The first character of the page string at or below a height on the page (0...1): the start of the first word
    /// whose top is there; nil where the page's words have no places.
    public func offset(page index: Int, within: Double) -> Int? {
        let height = pages.pageSize(index).height
        let words = wordTops(index)
        guard height > 0, !words.isEmpty else { return nil }
        let line = CGFloat(within) * height - 1
        return words.first { $0.top >= line }?.start ?? words.last?.start
    }

    /// The page a reader means by a page name: the book's own label ("xiv", "A-3"), compared without regard to case,
    /// else a number counted from 1.
    public func page(named name: String) -> Int? {
        let wanted = name.trimmingCharacters(in: .whitespaces)
        guard !wanted.isEmpty else { return nil }
        for index in 0..<pages.pageCount {
            if let label = pages.label(ofPage: index), label.compare(wanted, options: .caseInsensitive) == .orderedSame { return index }
        }
        if let number = Int(wanted), number >= 1, number <= pages.pageCount { return number - 1 }
        return nil
    }

    /// Where the sentence of a page's flowing block goes on: the first visible block of the next page with visible
    /// text, within `continuationReach` pages. Nil when the page does not flow on, or a heading comes first there.
    public func continuation(ofPage index: Int) throws -> (page: Int, block: Int)? {
        guard try page(index).flowingBlock != nil else { return nil }
        var next = index + 1
        while next < pages.pageCount, next <= index + Self.continuationReach {
            let adapted = try page(next)
            if let first = adapted.blocks.firstIndex(where: \.isVisible) {
                return adapted.blocks[first].isHeading ? nil : (next, first)
            }
            next += 1
        }
        return nil
    }

    /// How the flowing block of a page meets its continuation (`PageReflowJoin.across`); nil when it does not flow on.
    public func join(afterPage index: Int) throws -> PageReflowJoin.Across? {
        let adapted = try page(index)
        guard let flowing = adapted.flowingBlock, let (nextPage, block) = try continuation(ofPage: index) else { return nil }
        // The end of the flowing block as printed: its last visible text, with a split-word hyphen kept on it.
        let printed = adapted.blocks[flowing].runs.filter { $0.role == nil || $0.role == .wrapHyphen }
        if printed.last?.role == .wrapHyphen { return .word }
        let end = printed.last { $0.text.contains { !$0.isWhitespace } }?.text ?? ""
        let start = try page(nextPage).blocks[block].runs.first { $0.role == nil && $0.text.contains { !$0.isWhitespace } }?.text ?? ""
        return PageReflowJoin.across(end, start)
    }

    /// The set text of pages run together as the adapted view reads them: blocks apart by a line break, a flowing
    /// block joined to its continuation by the join rules.
    public func setText(pages range: Range<Int>) throws -> String {
        var out = ""
        var pendingJoin: PageReflowJoin.Across?
        for index in range {
            let adapted = try page(index)
            // A page of pictures only is read past: a join pending from the page before waits for text.
            guard adapted.blocks.contains(where: \.isVisible) else { continue }
            for block in adapted.blocks where block.isVisible {
                let text = block.setText
                if let join = pendingJoin {
                    var trimmed = out
                    while trimmed.last?.isWhitespace == true { trimmed.removeLast() }
                    if join == .word, trimmed.last.map(PageReflowJoin.isHyphen) == true { trimmed.removeLast() }
                    out = trimmed + (join == .space ? " " : "") + text.drop(while: \.isWhitespace)
                    pendingJoin = nil
                } else {
                    if !out.isEmpty { out += "\n" }
                    out += text
                }
            }
            pendingJoin = try join(afterPage: index)
        }
        return out
    }

    // MARK: Contents

    /// The headings found on the pages adapted so far, in page order.
    public var headingsFound: [PageContentsEntry] {
        headingsSeen.withLock { seen in seen.keys.sorted().flatMap { seen[$0] ?? [] } }
    }

    /// The contents of the adapted view for `range` of pages (the whole book when nil): the book's own outline,
    /// with the headings found in the text where the outline says nothing (`PageContentsEntry.merged`). Adapts
    /// every page of the range it has not adapted yet, so call it off the main thread; it checks for cancellation.
    public func contents(pages range: Range<Int>? = nil) throws -> [PageContentsEntry] {
        let range = (range ?? 0..<pages.pageCount).clamped(to: 0..<pages.pageCount)
        var found: [PageContentsEntry] = []
        for index in range {
            try Task.checkCancellation()
            if let known = headingsSeen.withLock({ $0[index] }) {
                found += known
            } else {
                _ = try page(index)
                found += headingsSeen.withLock { $0[index] } ?? []
            }
        }
        let outline = pages.outline.filter { range.contains($0.page) }
        return PageContentsEntry.merged(outline: outline, headings: found) { page, title in
            guard let adapted = try? self.page(page) else { return 0 }
            let wanted = PageContentsEntry.key(title)
            return adapted.blocks.firstIndex { $0.isHeading && PageContentsEntry.key($0.setText) == wanted }
                ?? adapted.firstVisible?.block ?? 0
        }
    }

    static func entry(_ block: PageReflowBlock, page: Int, block number: Int) -> PageContentsEntry? {
        // Headings of the first two levels: set larger than the body, or found by a chapter pattern. Lines only set
        // apart in capitals or centred (a poem's title, a signature) stay out of the contents.
        guard case .heading(let level) = block.kind, level <= 2 else { return nil }
        let title = block.setText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else { return nil }
        return PageContentsEntry(title: title, page: page, block: number, level: max(level - 1, 0), fromOutline: false)
    }

    // MARK: Helpers

    static func cost(of page: PageReflowPage) -> Int {
        page.blocks.reduce(128) { total, block in
            total + 64 + block.runs.reduce(0) { $0 + 32 + $1.text.utf8.count }
        }
    }

    /// The lines of a page string that are not running lines.
    static func visibleLines(_ string: String, hidden: [Range<Int>]) -> [Substring] {
        var lines: [Substring] = []
        var offset = 0
        for line in string.split(separator: "\n", omittingEmptySubsequences: false) {
            let range = offset..<(offset + line.utf16.count)
            offset = range.upperBound + 1
            if line.allSatisfy(\.isWhitespace) { continue }
            if hidden.contains(where: { $0.lowerBound <= range.lowerBound && $0.upperBound >= range.upperBound }) { continue }
            lines.append(line)
        }
        return lines
    }

    static func firstVisibleLine(_ string: String, hidden: [Range<Int>]) -> String? {
        visibleLines(string, hidden: hidden).first.map(String.init)
    }

    static func lastVisibleLineEndsWithHyphen(_ string: String, hidden: [Range<Int>]) -> Bool {
        visibleLines(string, hidden: hidden).contains { PageReflowJoin.endsWithWordHyphen($0) }
    }

    /// The side of the small grey copy of a page that figures are looked for on, in pixels.
    static let probe: CGFloat = 200

    /// Which parts of a page have print on them: the page drawn once, small and grey, and in each part more than one
    /// pixel in a hundred dark.
    static func inked(_ book: any PageBook, page: Int, rects: [CGRect]) -> [Bool] {
        let size = book.pageSize(page)
        guard !rects.isEmpty, size.width > 0, size.height > 0,
              let image = try? book.render(PageRenderRequest(page: page, pixelSize: PageRenderRequest.fitted(size, in: CGSize(width: probe, height: probe))))
        else { return rects.map { _ in false } }
        let width = image.width, height = image.height
        var pixels = [UInt8](repeating: 255, count: width * height)
        let drawn = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width,
                                          space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return false }
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard drawn else { return rects.map { _ in false } }
        let sx = CGFloat(width) / size.width, sy = CGFloat(height) / size.height
        return rects.map { rect in
            // Page points from the top left to rows of the bitmap, which also run from the top.
            let x0 = max(Int((rect.minX * sx).rounded(.down)), 0), x1 = min(Int((rect.maxX * sx).rounded(.up)), width)
            let y0 = max(Int((rect.minY * sy).rounded(.down)), 0), y1 = min(Int((rect.maxY * sy).rounded(.up)), height)
            guard x1 > x0, y1 > y0 else { return false }
            var dark = 0
            for y in y0..<y1 { for x in x0..<x1 where pixels[y * width + x] < 160 { dark += 1 } }
            return dark * 100 > (x1 - x0) * (y1 - y0)
        }
    }
}

/// An entry of the adapted view's contents.
public struct PageContentsEntry: Hashable, Sendable {
    public var title: String
    public var page: Int
    /// The block the entry leads to on its page.
    public var block: Int
    /// 0 for the top level.
    public var level: Int
    /// The entry is the book's own (its outline), not a heading found in the text.
    public var fromOutline: Bool

    public init(title: String, page: Int, block: Int, level: Int, fromOutline: Bool) {
        self.title = title
        self.page = page
        self.block = block
        self.level = level
        self.fromOutline = fromOutline
    }

    /// The outline with the headings found in the text added where it says nothing, in reading order. The outline
    /// wins: a heading found on a page the outline already leads to, or with the title of an outline entry on the
    /// page before or after, is left out. `block` finds the block an outline entry leads to on its page.
    public static func merged(outline: [PageOutlineEntry], headings: [PageContentsEntry],
                              block: (_ page: Int, _ title: String) -> Int = { _, _ in 0 }) -> [PageContentsEntry] {
        let outlinePages = Set(outline.map(\.page))
        let keyed = outline.map { (key: key($0.title), page: $0.page) }
        // The same title: equal, or one holding the other ("96 ПРО ЦЕ ВИДАННЯ", a running head with its number, over
        // the outline's "Про це видання").
        func same(_ one: String, _ other: String) -> Bool {
            one == other || (min(one.count, other.count) >= 4 && (one.contains(other) || other.contains(one)))
        }
        let added = headings.filter { heading in
            guard !outlinePages.contains(heading.page) else { return false }
            let wanted = key(heading.title)
            return !keyed.contains { abs($0.page - heading.page) <= 1 && same($0.key, wanted) }
        }
        // The outline's own order stays; a found heading goes after the outline entries on pages before it.
        var result: [PageContentsEntry] = []
        var pending = added[...]
        for entry in outline {
            while let next = pending.first, next.page < entry.page {
                result.append(next)
                pending = pending.dropFirst()
            }
            result.append(PageContentsEntry(title: entry.title, page: entry.page, block: block(entry.page, entry.title),
                                            level: entry.level, fromOutline: true))
        }
        result.append(contentsOf: pending)
        return result
    }

    /// A title made comparable: letters and digits only, in lower case.
    static func key(_ title: String) -> String {
        String(title.lowercased().filter { $0.isLetter || $0.isNumber })
    }
}
