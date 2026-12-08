import CoreGraphics
import Foundation
import ImageIO
import ReaderCore

/// Pictures of a book as the reader sets them.
public enum BookPicture {
    /// Largest side a picture is set at, in points; a bigger picture is laid out at this size.
    public static let largestSide = 1600
    /// Largest side a picture is ever decoded at, in pixels, whatever the screen.
    public static let largestPixels = 2048

    /// A picture in a chapter: where the book keeps it and the size it is set at. The pixels are not held; they are
    /// decoded at the size shown when the picture comes near the screen, and kept in `PictureCache`.
    public struct Ref: Hashable, @unchecked Sendable {
        public let path: String
        /// The size `size(of:)` gives the picture; nil when the data is not a picture.
        public let size: CGSize?
        /// The book the picture is read from when it has to be decoded.
        public let book: FontBook
        /// Black line art on a clear ground (a drawn letter, an ornament): drawn in the ink of the page, so it reads on
        /// dark paper too.
        public let lineArt: Bool

        public init(path: String, size: CGSize?, book: FontBook, lineArt: Bool = false) {
            self.path = path
            self.size = size
            self.book = book
            self.lineArt = lineArt
        }

        public static func == (a: Ref, b: Ref) -> Bool { a.path == b.path && a.size == b.size && a.book.scope == b.book.scope }

        public func hash(into hasher: inout Hasher) {
            hasher.combine(path)
            hasher.combine(book.scope)
        }

        /// The cache entry for this picture drawn in a frame on a screen of a scale.
        public func key(frame: CGSize, scale: CGFloat) -> PictureCache.Key {
            PictureCache.Key(scope: book.scope, path: path, pixels: BookPicture.pixels(for: frame, scale: scale))
        }

        /// The picture decoded for a frame on screen: from the shared cache, or decoded now.
        public func image(frame: CGSize, scale: CGFloat) -> CGImage? {
            PictureCache.shared.image(key(frame: frame, scale: scale)) { book.resource(at: path) }
        }

        /// The picture if it is already decoded for a frame on screen; never decodes.
        public func cachedImage(frame: CGSize, scale: CGFloat) -> CGImage? {
            PictureCache.shared.cached(key(frame: frame, scale: scale))
        }
    }

    /// The picture decoded for drawing with its largest side no larger than `pixels`. A thumbnail is made straight
    /// from the file, so a big picture is never held whole.
    public static func decode(_ data: Data, pixels: Int = largestSide) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary) else { return nil }
        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                        kCGImageSourceThumbnailMaxPixelSize: max(pixels, 1),
                                        kCGImageSourceShouldCacheImmediately: true]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }

    /// The size the picture is set at, read from its header without decoding it. Nil when the data is not a picture.
    public static func size(of data: Data) -> CGSize? {
        guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.doubleValue,
              let height = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.doubleValue,
              width > 0, height > 0 else { return nil }
        return size(pixels: CGSize(width: width, height: height))
    }

    /// The size a picture of so many pixels is set at: its own, no larger than `largestSide`.
    public static func size(pixels: CGSize) -> CGSize {
        let width = Double(pixels.width), height = Double(pixels.height)
        let scale = min(1, Double(largestSide) / max(width, height))
        return CGSize(width: max((width * scale).rounded(), 1), height: max((height * scale).rounded(), 1))
    }

    /// The pixels to decode a picture at for a frame on screen: the frame's largest side at the screen's scale,
    /// rounded up to a step of 64 so nearby sizes share one decoded picture.
    public static func pixels(for frame: CGSize, scale: CGFloat) -> Int {
        let side = max(frame.width, frame.height) * max(scale, 1)
        guard side.isFinite, side > 0 else { return 64 }
        let stepped = (Int(side.rounded(.up)) + 63) / 64 * 64
        return min(max(stepped, 64), largestPixels)
    }
}

/// Decoded pictures of the books being read, shared by every view of them: one entry per book, picture and size
/// on screen. It is limited by the bytes the bitmaps hold, so a book of hundreds of pictures keeps only those near
/// the place being read, and a memory warning empties it.
public final class PictureCache: @unchecked Sendable {
    public static let shared = PictureCache()

    public struct Key: Hashable, Sendable {
        /// Which book, as `FontBook.scope` names it.
        public var scope: String
        public var path: String
        /// Largest side decoded, in pixels.
        public var pixels: Int

        public init(scope: String, path: String, pixels: Int) {
            self.scope = scope
            self.path = path
            self.pixels = pixels
        }
    }

    private struct SizeKey: Hashable, Sendable {
        var scope: String
        var path: String
    }

    private let images: CostCache<Key, CGImage>
    /// The sizes pictures are set at, read once per book from their headers. Tiny, so kept far longer.
    private let sizes: CostCache<SizeKey, Header>

    public init(limit: Int = ProcessMemory.budget(share: 48, lower: 24 << 20, upper: 160 << 20)) {
        images = CostCache(limit: limit)
        sizes = CostCache(limit: 2 << 20, purgesOnPressure: false)
    }

    /// The decoded picture if it is at hand; never decodes.
    public func cached(_ key: Key) -> CGImage? { images[key] }

    /// The decoded picture, decoded now from `load` when it is not at hand.
    public func image(_ key: Key, load: () -> Data?) -> CGImage? {
        if let known = images[key] { return known }
        guard let data = load(), let image = BookPicture.decode(data, pixels: key.pixels) else { return nil }
        images.set(image, for: key, cost: image.bytesPerRow * image.height)
        return image
    }

    /// What the header of a picture says: whether the book has the file, and the size it is set at (nil when the
    /// file is not a picture).
    public struct Header: Hashable, Sendable {
        public var exists: Bool
        public var size: CGSize?
    }

    /// The header of a picture, read once per book.
    public func header(scope: String, path: String, load: () -> Data?) -> Header {
        let key = SizeKey(scope: scope, path: path)
        if let known = sizes[key] { return known }
        let data = load()
        let header = Header(exists: data != nil, size: data.flatMap(BookPicture.size(of:)))
        sizes.set(header, for: key, cost: 64 + path.utf8.count)
        return header
    }

    /// Lets go of every decoded picture.
    public func purge() { images.purge() }

    /// Bytes the decoded pictures hold, and how lookups fared; for the memory tests.
    public var cost: Int { images.cost }
    public var limit: Int { images.limit }
    public var hits: Int { images.hits }
    public var misses: Int { images.misses }
}

public extension FontBook {
    /// Whether this book has a picture and the size it is set at; its header is read once per book.
    func pictureHeader(at path: String) -> PictureCache.Header {
        PictureCache.shared.header(scope: scope, path: path) { resource(at: path) }
    }
}
