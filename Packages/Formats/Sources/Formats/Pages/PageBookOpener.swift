import CoreGraphics
import Foundation
import ImageIO
import ReaderCore
import UniformTypeIdentifiers

/// Opens books of fixed pages, and draws their covers.
public enum PageBookOpener {
    /// Opens a stored file of pages with the reader for its format.
    public static func open(url: URL, format: BookFormat) throws -> any PageBook {
        guard BookOpener.isAllowed(format) else { throw FormatTurnedOff(format: format) }
        return switch format {
        case .pdf: try PDFPageBook(url: url)
        case .djvu: try DjVuBook(url: url)
        case .cbz, .cbr, .cb7: try ComicBook(url: url, format: format)
        default: throw PageBookError.unsupported(format.label)
        }
    }

    /// The longest side of a cover drawn from a page, in pixels: the size of the library's large cover.
    public static let coverPixels: CGFloat = 1200

    /// The book's cover page drawn as a JPEG, for the shelf; nil when it cannot be drawn.
    public static func cover(of book: any PageBook) -> Data? {
        guard book.pageCount > 0 else { return nil }
        let page = min(max(book.coverPage, 0), book.pageCount - 1)
        guard let image = try? book.render(page: page, fitting: CGSize(width: coverPixels, height: coverPixels)) else { return nil }
        return jpeg(image)
    }

    /// A picture as JPEG data.
    public static func jpeg(_ image: CGImage, quality: Double = 0.85) -> Data? {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return data as Data
    }
}
