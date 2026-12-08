import Foundation
import ImageIO
import ReaderCore

/// The sizes a cover is kept in. The large one is the book's cover file; the others sit next to it, so the
/// shelf never has to shrink a big picture to show a small one.
public enum CoverSize: Sendable, CaseIterable {
    case small, medium, large
    /// The one every device gets: 600 px on the longest side, JPEG quality 0.75, addressed by the
    /// hash of exactly these bytes. Made once, when a cover is chosen or imported here, and never shown here: this
    /// device keeps showing its sharper large one. A cover that came from another device is canonical already.
    case canonical

    /// The longest side, in pixels.
    public var pixels: Int {
        switch self {
        case .small: 200
        case .medium, .canonical: 600
        case .large: 1200
        }
    }

    /// The JPEG quality it is written at.
    var quality: Double { self == .canonical ? 0.75 : 0.8 }

    /// What is added to the cover file's name: "<name>-s.jpg", "<name>-m.jpg", "<name>-c.jpg".
    var suffix: String? {
        switch self {
        case .small: "-s"
        case .medium: "-m"
        case .large: nil
        case .canonical: "-c"
        }
    }
}

extension LibraryStore {
    /// The file of a cover of this size, next to the large one.
    nonisolated static func coverURL(_ size: CoverSize, ofCover large: URL) -> URL {
        guard let suffix = size.suffix else { return large }
        let stem = large.deletingPathExtension().lastPathComponent
        return large.deletingLastPathComponent().appendingPathComponent(stem + suffix + ".jpg")
    }

    /// The cover of this size, made from the large one when it is missing (covers stored before there were
    /// three sizes). Nil when it cannot be made. Safe to call off the main actor.
    public nonisolated static func preparedThumbnail(_ size: CoverSize, ofCover large: URL) -> URL? {
        let url = coverURL(size, ofCover: large)
        if size == .large || FileManager.default.fileExists(atPath: url.path) { return url }
        // The canonical bytes are made only when a cover is chosen: their hash names the cover in the library.
        if size == .canonical { return nil }
        guard let data = try? Data(contentsOf: large), let small = thumbnail(data, size: size),
              (try? small.write(to: url, options: .atomic)) != nil else { return nil }
        return url
    }

    /// The picture as a JPEG in every size; empty when it cannot be read.
    nonisolated static func coverImages(_ data: Data) -> [CoverSize: Data] {
        var images: [CoverSize: Data] = [:]
        for size in CoverSize.allCases { images[size] = thumbnail(data, size: size) }
        return images
    }

    /// The bytes of a cover that go to the library: the canonical ones when this device made them, otherwise the
    /// cover file itself (one that came from another device, or a cover kept from before there were canonical ones,
    /// whose hash the library already names).
    nonisolated static func syncedCoverData(named name: String, in coversFolder: URL) -> Data? {
        let large = coversFolder.appendingPathComponent(name)
        return (try? Data(contentsOf: coverURL(.canonical, ofCover: large))) ?? (try? Data(contentsOf: large))
    }

    /// The longest side of a picture in pixels; nil when it cannot be read.
    nonisolated static func longestSide(_ data: Data) -> Int? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int, let height = properties[kCGImagePropertyPixelHeight] as? Int
        else { return nil }
        return max(width, height)
    }

    /// The ThumbHash of a cover in every size, from its smallest picture.
    nonisolated static func coverThumb(_ images: [CoverSize: Data]) -> String? {
        (images[.small] ?? images[.canonical] ?? images[.large]).flatMap { ThumbHash.of(imageData: $0) }
    }

    /// Writes a cover in every size under `name` inside `coversFolder`. False when the large one could not be written.
    nonisolated static func writeCover(_ images: [CoverSize: Data], named name: String, in coversFolder: URL) -> Bool {
        let large = coversFolder.appendingPathComponent(name)
        guard let main = images[.large], (try? main.write(to: large, options: .atomic)) != nil else { return false }
        for size in CoverSize.allCases where size != .large {
            try? images[size]?.write(to: Self.coverURL(size, ofCover: large), options: .atomic)
        }
        return true
    }

    /// Writes a cover in every size under `name`. False when the large one could not be written.
    func writeCover(_ images: [CoverSize: Data], named name: String) -> Bool {
        Self.writeCover(images, named: name, in: coversFolder)
    }

    /// Copies a cover in every size it exists in to `name`. False when the large one could not be copied.
    func copyCover(_ large: URL, named name: String) -> Bool {
        let copy = coversFolder.appendingPathComponent(name)
        guard (try? FileManager.default.copyItem(at: large, to: copy)) != nil else { return false }
        for size in CoverSize.allCases where size != .large {
            try? FileManager.default.copyItem(at: Self.coverURL(size, ofCover: large), to: Self.coverURL(size, ofCover: copy))
        }
        return true
    }

    /// Renames a cover in every size inside `coversFolder`. False, with nothing renamed, when the new name is taken or
    /// the large one could not be moved.
    nonisolated static func renameCover(_ name: String, to newName: String, in coversFolder: URL) -> Bool {
        let fm = FileManager.default
        let from = coversFolder.appendingPathComponent(name), to = coversFolder.appendingPathComponent(newName)
        guard !fm.fileExists(atPath: to.path), (try? fm.moveItem(at: from, to: to)) != nil else { return false }
        for size in CoverSize.allCases where size != .large {
            try? fm.moveItem(at: Self.coverURL(size, ofCover: from), to: Self.coverURL(size, ofCover: to))
        }
        return true
    }

    /// Deletes a cover in every size.
    func removeCover(named name: String) {
        let large = coversFolder.appendingPathComponent(name)
        for size in CoverSize.allCases { try? FileManager.default.removeItem(at: Self.coverURL(size, ofCover: large)) }
    }
}

extension LibraryStore {
    /// Covers a sync fetched have landed here: views showing a likeness or a stand-in read their cover again.
    func noteCoversLanded() { coverLandings &+= 1 }

    /// Keeps the likeness of a book's cover worked out by the sync (a re-encode of a cover kept from before there
    /// were likenesses). Not an edit of the reader's: nothing else of the book changes.
    func noteCoverThumb(_ thumb: String, for id: Book.ID) {
        guard let index = indexOfBook(id), books[index].coverName != nil else { return }
        books[index].coverThumb = thumb
        save(modified: [id])
    }

    /// Puts the book's own cover, the stand-in its file gave on this device, on the book in place of a named cover
    /// that has not been found anywhere for a long time. It goes to every device like a cover
    /// the reader chose, as the file's cover. False when there is no stand-in, or the named cover is here after all.
    func retakeOwnCover(for id: Book.ID) -> Bool {
        guard let book = book(id), let name = book.coverName,
              !FileManager.default.fileExists(atPath: coversFolder.appendingPathComponent(name).path),
              let data = try? Data(contentsOf: standInCoverURL(id)) else { return false }
        setCover(data, for: id, source: .file)
        return self.book(id)?.coverName != name
    }
}
