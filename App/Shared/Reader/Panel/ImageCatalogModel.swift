import CoreGraphics
import ImageIO
import ReaderCore
import SwiftUI

/// The pictures of the open book for the panel, found a chapter at a time off the main thread, and their
/// thumbnails, decoded off the main thread and kept while the reader is open.
@MainActor @Observable
final class ImageCatalogModel {
    private(set) var entries: [BookPictureEntry] = []
    /// True once every chapter was looked through.
    private(set) var finished = false
    @ObservationIgnored private let thumbnails = NSCache<NSString, CGImage>()

    init() {
        thumbnails.countLimit = 300
        // Thumbnails are small; the limit is on their bytes, so a few large ones never crowd memory.
        thumbnails.totalCostLimit = 24 << 20
    }

    /// Looks through the book unless that was done; stops when the calling task is cancelled (the panel closed
    /// or the tab changed) and starts over the next time.
    func load(_ content: any BookContent) async {
        guard !finished else { return }
        var found: [BookPictureEntry] = []
        for await batch in ImageCatalog.scan(content) {
            found += batch
            // A look that was stopped earlier starts over; what it had found stays until this one finds more.
            if found.count > entries.count { entries = found }
        }
        guard !Task.isCancelled else { return }
        entries = found
        finished = true
    }

    func cachedThumbnail(_ path: String, pixels: Int) -> CGImage? {
        thumbnails.object(forKey: "\(pixels)|\(path)" as NSString)
    }

    /// A thumbnail whose longer side has `pixels` pixels.
    func thumbnail(_ path: String, pixels: Int, from content: any BookContent) async -> CGImage? {
        let key = "\(pixels)|\(path)" as NSString
        if let cached = thumbnails.object(forKey: key) { return cached }
        let image = await Task.detached(priority: .utility) { () -> CGImage? in
            guard !Task.isCancelled, let data = content.resource(at: path),
                  let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
            let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                            kCGImageSourceCreateThumbnailWithTransform: true,
                                            kCGImageSourceThumbnailMaxPixelSize: pixels]
            return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
        }.value
        if let image { thumbnails.setObject(image, forKey: key, cost: image.bytesPerRow * image.height) }
        return image
    }
}
