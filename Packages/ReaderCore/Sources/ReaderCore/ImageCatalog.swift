import Foundation
import ImageIO

/// A picture of a book of text: where it stands and the resource it is drawn from.
public struct BookPictureEntry: Hashable, Sendable, Identifiable {
    public var chapter: Int
    public var block: Int
    /// The resource path, for `BookContent.resource(at:)`.
    public var path: String
    public var id: String { path }

    public init(chapter: Int, block: Int, path: String) {
        self.chapter = chapter
        self.block = block
        self.path = path
    }

    /// The place to open the book at to show the picture.
    public func position(chapterTitle: String = "") -> ReadingPosition {
        ReadingPosition(chapter: chapter, block: block, fractionInChapter: 0, chapterTitle: chapterTitle, offset: 0)
    }
}

/// Every picture of a book, in the order of the book. A picture used more than once is listed where it first
/// stands; ornaments, rules and spacers too small to be pictures are left out.
public enum ImageCatalog {
    /// A picture whose longer side has fewer pixels than this is an ornament, not a picture.
    public static let smallestSide = 48

    /// The pictures among one chapter's blocks that were not `seen` before; adds them to `seen`.
    public static func pictures(in blocks: [Block], chapter: Int, seen: inout Set<String>) -> [BookPictureEntry] {
        var found: [BookPictureEntry] = []
        for (index, block) in blocks.enumerated() {
            guard case .image(let picture) = block, picture.role != .decoration, picture.role != .pageRegion else { continue }
            let path = picture.path
            guard !path.isEmpty, seen.insert(path).inserted else { continue }
            found.append(BookPictureEntry(chapter: chapter, block: index, path: path))
        }
        return found
    }

    /// True when a picture of `width` × `height` pixels is worth listing.
    public static func isPicture(width: Int, height: Int) -> Bool {
        max(width, height) >= smallestSide && min(width, height) >= 8
    }

    /// The pixel size of an image file, read from its header without decoding it.
    public static func pixelSize(of data: Data) -> (width: Int, height: Int)? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int else { return nil }
        return (width, height)
    }

    /// The book's pictures, a chapter at a time as each is read, off the main thread. Stops when the stream is
    /// dropped. A picture whose file cannot be read or measured is listed all the same (an SVG, say).
    public static func scan(_ content: any BookContent) -> AsyncStream<[BookPictureEntry]> {
        AsyncStream { continuation in
            let task = Task.detached(priority: .utility) {
                var seen = Set<String>()
                for chapter in content.chapters.indices {
                    if Task.isCancelled { break }
                    guard let blocks = try? content.blocks(inChapter: chapter) else { continue }
                    let found = pictures(in: blocks, chapter: chapter, seen: &seen).filter { entry in
                        guard let data = content.resource(at: entry.path), let size = pixelSize(of: data) else { return true }
                        return isPicture(width: size.width, height: size.height)
                    }
                    if !found.isEmpty { continuation.yield(found) }
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}
