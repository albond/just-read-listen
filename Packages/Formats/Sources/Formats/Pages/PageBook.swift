import CoreGraphics
import Foundation
import ReaderCore

/// A book of fixed pages (PDF, DjVu or comic archive), drawn on demand at the size asked for.
/// Members may be called from any thread; `render` throws `CancellationError` when its task is cancelled.
public protocol PageBook: Sendable {
    /// What the file says about itself. `cover` is left nil: `PageBookOpener.cover(of:)` draws it from a page.
    var metadata: BookMetadata { get }
    var pageCount: Int { get }
    /// The size of a page in points (1/72 inch), as it is shown before any zoom: the media box of a PDF page
    /// after its rotation, a DjVu page's pixels at its resolution, a comic picture's pixels taken as points.
    /// Cheap after the first call for a page.
    func pageSize(_ page: Int) -> CGSize
    /// Draws a page, or a part of it, at the given size in pixels. Throws `CancellationError` when the task
    /// was cancelled, `PageBookError` when the page cannot be drawn.
    func render(_ request: PageRenderRequest) throws -> CGImage
    /// The book has text behind its pages, to search, select and read aloud. False for pictures only.
    var hasText: Bool { get }
    /// The text behind the pages was recognized from their pictures, as in a scan with a text layer added: the pages
    /// are pictures all the same, and what is lettered on them may be read off them (a translation of comics).
    var textIsRecognized: Bool { get }
    /// The pages are typeset text rather than pictures: a PDF that draws with real fonts. True even where the text
    /// cannot be read out (a PDF on Apple TV); false for scans, a text layer recognized from them included, and for
    /// comics. Typeset pages follow the reader's theme by default ("Match theme").
    var isTypeset: Bool { get }
    /// The text of a page with where each word is on it; nil when the page has none.
    func text(ofPage page: Int) throws -> PageText?
    /// The book's own table of contents, in reading order.
    var outline: [PageOutlineEntry] { get }
    /// The name the book gives a page ("iv", "A-3"); nil when it gives none and the page is known by its number.
    func label(ofPage page: Int) -> String?
    /// The page the cover is drawn from.
    var coverPage: Int { get }
    /// The way the file says its pages follow one another; nil when it does not say.
    var direction: PageDirection? { get }
    /// The page is a spread of two printed pages in one picture, shown alone even where pages pair up.
    func isSpread(_ page: Int) -> Bool
    /// Lets go of what the book keeps to draw faster (decoded layers, pictures, open documents), after a memory
    /// warning or when the app leaves the screen. Drawing still works afterwards, only slower at first.
    func releaseCaches()
    /// The app went to the background (true) or came back (false): a book keeps less while it is away.
    func setInBackground(_ background: Bool)
}

public extension PageBook {
    var hasText: Bool { false }
    var textIsRecognized: Bool { false }
    var isTypeset: Bool { false }
    func text(ofPage page: Int) throws -> PageText? { nil }
    var outline: [PageOutlineEntry] { [] }
    func label(ofPage page: Int) -> String? { nil }
    var coverPage: Int { 0 }
    var direction: PageDirection? { nil }
    func releaseCaches() {}
    func setInBackground(_ background: Bool) {}

    /// A page a good deal wider than it is tall holds two pages.
    func isSpread(_ page: Int) -> Bool {
        let size = pageSize(page)
        return size.height > 0 && size.width > size.height * 1.15
    }

    /// The page's name as the reader sees it: its own label, else its number counted from 1.
    func name(ofPage page: Int) -> String { label(ofPage: page) ?? String(page + 1) }

    /// Draws a whole page to fit in `box` pixels, keeping its proportions.
    func render(page: Int, fitting box: CGSize) throws -> CGImage {
        try render(PageRenderRequest(page: page, pixelSize: PageRenderRequest.fitted(pageSize(page), in: box)))
    }
}

/// What to draw: a page, or a part of it, at a size in pixels.
public struct PageRenderRequest: Sendable, Equatable {
    public var page: Int
    /// The size of the picture to make, in pixels. Its proportions should be those of `region`; when they are not,
    /// the region is stretched to it.
    public var pixelSize: CGSize
    /// The part of the page to draw, in page points with the origin at the top left; nil for the whole page.
    /// Zoomed in, the reader draws only the tiles on screen.
    public var region: CGRect? {
        didSet { region = Self.sanitized(region) }
    }

    public init(page: Int, pixelSize: CGSize, region: CGRect? = nil) {
        self.page = page
        self.pixelSize = pixelSize
        self.region = Self.sanitized(region)
    }

    /// Replaces `.null`, `.infinite`, or any rectangle with non-finite coordinates with `nil`, clamping negative sizes to `0`.
    public static func sanitized(_ region: CGRect?) -> CGRect? {
        guard let region, !region.isNull, !region.isInfinite,
              region.origin.x.isFinite, region.origin.y.isFinite,
              region.size.width.isFinite, region.size.height.isFinite else {
            return nil
        }
        return CGRect(x: region.origin.x, y: region.origin.y,
                      width: max(region.size.width, 0), height: max(region.size.height, 0))
    }

    private static func clampedPixels(_ value: CGFloat) -> Int {
        guard value.isFinite, value >= 1 else { return 1 }
        let rounded = value.rounded()
        guard rounded < CGFloat(Int.max) else { return Int.max }
        return max(Int(rounded), 1)
    }

    /// Whole pixels, at least one each way, for `pixelSize`.
    public var pixelWidth: Int { Self.clampedPixels(pixelSize.width) }
    public var pixelHeight: Int { Self.clampedPixels(pixelSize.height) }

    /// The largest size with the proportions of `size` that fits in `box`.
    public static func fitted(_ size: CGSize, in box: CGSize) -> CGSize {
        guard size.width.isFinite, size.height.isFinite, box.width.isFinite, box.height.isFinite,
              size.width > 0, size.height > 0, box.width > 0, box.height > 0 else {
            return CGSize(width: 1, height: 1)
        }
        let scale = min(box.width / size.width, box.height / size.height)
        guard scale.isFinite, scale > 0 else { return CGSize(width: 1, height: 1) }
        return CGSize(width: max((size.width * scale).rounded(), 1), height: max((size.height * scale).rounded(), 1))
    }
}

/// The text of one page and where its words are.
public struct PageText: Sendable, Hashable {
    /// The page's text in reading order: words split by spaces, lines by line breaks. It is the one paragraph the
    /// page's chapter holds (`PageBookContent`), so a find, a highlight or the voice's place, an offset into that
    /// paragraph, is an offset into this string.
    public var string: String
    /// The words, in the order of `string`.
    public var words: [PageWord]

    public init(string: String, words: [PageWord]) {
        self.string = string
        self.words = words
    }

    /// Builds the text from lines of words, each with its place on the page: words joined by a space, lines by a
    /// line break.
    public init(lines: [[(text: String, rect: CGRect)]]) {
        var string = ""
        var words: [PageWord] = []
        for (number, line) in lines.enumerated() {
            if number > 0 { string += "\n" }
            for (index, word) in line.enumerated() {
                if index > 0 { string += " " }
                let start = string.utf16.count
                string += word.text
                words.append(PageWord(range: start..<string.utf16.count, rect: word.rect, line: number))
            }
        }
        self.init(string: string, words: words)
    }

    /// Where a span of `string` (UTF-16 offsets) is on the page: one rectangle for each line it crosses, around the
    /// words it touches.
    public func rects(for range: Range<Int>) -> [CGRect] {
        var rects: [CGRect] = []
        var line = -1
        for word in words where word.range.overlaps(range) || (range.isEmpty && word.range.contains(range.lowerBound)) {
            if word.line == line, let last = rects.popLast() {
                rects.append(last.union(word.rect))
            } else {
                rects.append(word.rect)
                line = word.line
            }
        }
        return rects
    }

    /// The word at a point of the page, in page points, if there is one.
    public func word(at point: CGPoint) -> PageWord? {
        words.first { $0.rect.contains(point) }
    }
}

/// One word of a page's text.
public struct PageWord: Sendable, Hashable {
    /// Where the word is in `PageText.string`, in UTF-16 offsets.
    public var range: Range<Int>
    /// Where the word is on the page, in page points with the origin at the top left.
    public var rect: CGRect
    /// The line of the page the word is on, counted from 0.
    public var line: Int

    public init(range: Range<Int>, rect: CGRect, line: Int) {
        self.range = range
        self.rect = rect
        self.line = line
    }
}

/// An entry of a book's own table of contents.
public struct PageOutlineEntry: Sendable, Hashable {
    public var title: String
    /// The page it leads to, counted from 0.
    public var page: Int
    /// 0 for the top level, 1 for an entry under it, and so on.
    public var level: Int

    public init(title: String, page: Int, level: Int = 0) {
        self.title = title
        self.page = page
        self.level = level
    }
}

/// Why a book of pages cannot be opened or a page drawn.
public enum PageBookError: Error, Equatable, Sendable, LocalizedError {
    /// The format is not read yet, or the file uses a part of it that is not.
    case unsupported(String)
    /// The file is locked with a password or DRM.
    case protected
    /// The file is broken.
    case damaged
    /// The book has no pages.
    case empty
    /// There is no such page.
    case noPage(Int)

    public var errorDescription: String? {
        switch self {
        case .unsupported(let what): String(localized: "\(what) cannot be read yet.", bundle: .main)
        case .protected: String(localized: "This book is protected with a password.", bundle: .main)
        case .damaged: String(localized: "This book is damaged.", bundle: .main)
        case .empty: String(localized: "This book has no pages.", bundle: .main)
        case .noPage(let page): String(localized: "This book has no page \(page + 1).", bundle: .main)
        }
    }
}
