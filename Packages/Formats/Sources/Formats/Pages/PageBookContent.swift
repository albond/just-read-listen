import CoreGraphics
import Foundation
import ReaderCore

/// A book of pages seen as a book of chapters, so the library, the shelf, places and progress treat it like any
/// other: every page is one chapter, and its text, when it has any, is that chapter's one paragraph. The reading
/// screen draws the pages themselves through `pages`.
public struct PageBookContent: BookContent {
    public let pages: any PageBook
    public let metadata: BookMetadata
    public let chapters: [ChapterInfo]

    public init(_ pages: any PageBook) {
        self.pages = pages
        var metadata = pages.metadata
        // The cover is drawn from a page only at import, never each time the book opens.
        metadata.cover = nil
        self.metadata = metadata
        // Page names are made up: two volumes of a comic both have a "Page 1", and that does not make them the same
        // pages, so the library never matches files by them. Every page weighs the same.
        self.chapters = (0..<pages.pageCount).map {
            ChapterInfo(index: $0, title: "Page \(pages.name(ofPage: $0))", automatic: false, madeUpTitle: true, weight: 1)
        }
    }

    public func blocks(inChapter index: Int) throws -> [Block] {
        guard index >= 0, index < pages.pageCount, pages.hasText else { return [] }
        guard let text = try pages.text(ofPage: index), !text.string.isEmpty else { return [] }
        return [.paragraph([TextRun(text.string)])]
    }

    public func resource(at path: String) -> Data? { nil }

    public var chaptersArePages: Bool { true }

    /// The cover drawn from the book's cover page, as a JPEG.
    public func coverImage() -> Data? { PageBookOpener.cover(of: pages) }
}

/// Several books of pages read as one: page numbers run through all of them, as chapters do in `CombinedContent`,
/// and the pages a file leaves out (its hidden leading and trailing chapters) are left out here too, so page N of
/// the reader is always chapter N of the book.
public struct CombinedPages: PageBook {
    public let parts: [any PageBook]
    /// The pages of each part that are shown, in the part's own numbering.
    public let shown: [Range<Int>]
    /// The first page of each part in the whole book.
    private let starts: [Int]
    public let pageCount: Int

    public init(parts: [any PageBook], shown: [Range<Int>]? = nil) {
        self.parts = parts
        let ranges = parts.enumerated().map { index, part -> Range<Int> in
            let all = 0..<part.pageCount
            guard let shown, shown.indices.contains(index) else { return all }
            let given = shown[index]
            return given.clamped(to: all)
        }
        self.shown = ranges
        var starts: [Int] = []
        var count = 0
        for range in ranges {
            starts.append(count)
            count += range.count
        }
        self.starts = starts
        self.pageCount = count
    }

    /// The part that holds a page of the whole book, and the page's number in that part.
    public func locate(_ page: Int) -> (part: Int, local: Int)? {
        guard page >= 0, page < pageCount else { return nil }
        // A part with no pages starts where the next one does; the last part starting at or before the page holds it.
        guard let part = starts.lastIndex(where: { $0 <= page }) else { return nil }
        return (part, page - starts[part] + shown[part].lowerBound)
    }

    /// What these pages are made of: the opened files, in order, and the pages shown of each. Two values are equal
    /// only for the same opened files, so a reader showing the pages knows when they were opened anew.
    public struct Identity: Hashable, Sendable {
        let parts: [ObjectIdentifier?]
        let shown: [Range<Int>]
    }

    public var identity: Identity {
        Identity(parts: parts.map { part in type(of: part) is AnyClass ? ObjectIdentifier(part as AnyObject) : nil }, shown: shown)
    }

    /// The page of the whole book that a part's own page is, nil when that page is left out.
    public func global(part: Int, local: Int) -> Int? {
        guard shown.indices.contains(part), shown[part].contains(local) else { return nil }
        return starts[part] + local - shown[part].lowerBound
    }

    public var metadata: BookMetadata { parts.first?.metadata ?? BookMetadata(title: "", author: "") }

    public func pageSize(_ page: Int) -> CGSize {
        guard let place = locate(page) else { return .zero }
        return parts[place.part].pageSize(place.local)
    }

    public func render(_ request: PageRenderRequest) throws -> CGImage {
        guard let place = locate(request.page) else { throw PageBookError.noPage(request.page) }
        var local = request
        local.page = place.local
        return try parts[place.part].render(local)
    }

    public var hasText: Bool { parts.contains { $0.hasText } }
    public var isTypeset: Bool { parts.contains { $0.isTypeset } }

    /// Every part with text has it recognized from its pictures.
    public var textIsRecognized: Bool {
        let withText = parts.filter(\.hasText)
        return !withText.isEmpty && withText.allSatisfy(\.textIsRecognized)
    }

    public func text(ofPage page: Int) throws -> PageText? {
        guard let place = locate(page), parts[place.part].hasText else { return nil }
        return try parts[place.part].text(ofPage: place.local)
    }

    public var outline: [PageOutlineEntry] {
        parts.indices.flatMap { index in
            parts[index].outline.compactMap { entry in
                global(part: index, local: entry.page).map { PageOutlineEntry(title: entry.title, page: $0, level: entry.level) }
            }
        }
    }

    public func label(ofPage page: Int) -> String? {
        // Labels of a later file would repeat those of the first; only a book of one file keeps them.
        guard parts.count == 1, let place = locate(page) else { return nil }
        return parts[0].label(ofPage: place.local)
    }

    public var coverPage: Int { parts.first.flatMap { global(part: 0, local: $0.coverPage) } ?? 0 }
    public var direction: PageDirection? { parts.lazy.compactMap(\.direction).first }

    public func isSpread(_ page: Int) -> Bool {
        guard let place = locate(page) else { return false }
        return parts[place.part].isSpread(place.local)
    }

    public func releaseCaches() {
        for part in parts { part.releaseCaches() }
    }

    public func setInBackground(_ background: Bool) {
        for part in parts { part.setInBackground(background) }
    }
}

public extension CombinedContent {
    /// The pages of a book whose files are all books of pages, read as one; nil for a book of text. The pages a
    /// file hides (the reader can leave some out by hand) are left out, as they are from `chapters`.
    var pageBook: CombinedPages? {
        let pages = parts.compactMap { ($0 as? PageBookContent)?.pages }
        guard !pages.isEmpty, pages.count == parts.count else { return nil }
        return CombinedPages(parts: pages, shown: shownRanges)
    }
}
