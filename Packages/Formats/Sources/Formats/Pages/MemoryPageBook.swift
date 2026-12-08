import CoreGraphics
import Foundation
import ReaderCore
import Synchronization

/// A book of pages held in memory, for tests and previews: each page is paper with one dark block of "print" on
/// it, and may carry text. It draws without any file, counts its renders, and honours cancellation like a real one.
public final class MemoryPageBook: PageBook {
    public struct Page: Sendable {
        public var size: CGSize
        /// Where the print is, in page points from the top left; nil for a blank page.
        public var ink: CGRect?
        /// Grey level of the paper, 0 black to 1 white.
        public var paper: CGFloat
        public var text: PageText?
        public var label: String?

        public init(size: CGSize = CGSize(width: 400, height: 600), ink: CGRect? = nil, paper: CGFloat = 1, text: PageText? = nil,
                    label: String? = nil) {
            self.size = size
            self.ink = ink
            self.paper = paper
            self.text = text
            self.label = label
        }
    }

    public let pages: [Page]
    public let metadata: BookMetadata
    public let outline: [PageOutlineEntry]
    public let direction: PageDirection?
    public let coverPage: Int
    private let count = Mutex(0)

    public init(pages: [Page], metadata: BookMetadata = BookMetadata(title: "Pages", author: ""), outline: [PageOutlineEntry] = [],
                direction: PageDirection? = nil, coverPage: Int = 0) {
        self.pages = pages
        self.metadata = metadata
        self.outline = outline
        self.direction = direction
        self.coverPage = coverPage
    }

    /// `count` plain pages of one size, each with a block of print inside a margin of a tenth of the page.
    public convenience init(count: Int, size: CGSize = CGSize(width: 400, height: 600)) {
        let ink = CGRect(x: size.width * 0.1, y: size.height * 0.1, width: size.width * 0.8, height: size.height * 0.8)
        self.init(pages: Array(repeating: Page(size: size, ink: ink), count: count))
    }

    /// How many pictures were drawn so far.
    public var renderCount: Int { count.withLock { $0 } }

    public var pageCount: Int { pages.count }

    public func pageSize(_ page: Int) -> CGSize {
        pages.indices.contains(page) ? pages[page].size : .zero
    }

    public func render(_ request: PageRenderRequest) throws -> CGImage {
        try Task.checkCancellation()
        guard pages.indices.contains(request.page) else { throw PageBookError.noPage(request.page) }
        let page = pages[request.page]
        let width = request.pixelWidth, height = request.pixelHeight
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        else { throw PageBookError.damaged }
        let region = request.region ?? CGRect(origin: .zero, size: page.size)
        context.setFillColor(gray: page.paper, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        if let ink = page.ink, region.width > 0, region.height > 0 {
            // Page points from the top left to pixels from the bottom left, as the context counts them.
            let sx = CGFloat(width) / region.width, sy = CGFloat(height) / region.height
            let rect = CGRect(x: (ink.minX - region.minX) * sx, y: CGFloat(height) - (ink.maxY - region.minY) * sy,
                              width: ink.width * sx, height: ink.height * sy)
            context.setFillColor(gray: page.paper > 0.5 ? 0.1 : 0.9, alpha: 1)
            context.fill(rect)
        }
        try Task.checkCancellation()
        guard let image = context.makeImage() else { throw PageBookError.damaged }
        count.withLock { $0 += 1 }
        return image
    }

    public var hasText: Bool { pages.contains { $0.text != nil } }

    public func text(ofPage page: Int) throws -> PageText? {
        pages.indices.contains(page) ? pages[page].text : nil
    }

    public func label(ofPage page: Int) -> String? {
        pages.indices.contains(page) ? pages[page].label : nil
    }
}
