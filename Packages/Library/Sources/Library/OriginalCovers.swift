import Foundation
import Formats
import ReaderCore

/// A cover picture a book's own file carries, to bring back after the reader chose another.
public struct FileCover: Identifiable, Sendable {
    public var id: BookFile.ID { file }
    public let file: BookFile.ID
    /// The file's name as the reader imported it.
    public let fileName: String
    public let image: Data
}

extension LibraryStore {
    /// The cover pictures the book's files carry, in the book's order of files. Files not on this device yet
    /// (kept in the sync folder until read) and files without a cover picture are left out.
    public func fileCovers(for id: Book.ID) async -> [FileCover] {
        guard let book = book(id) else { return [] }
        let files = book.files.map { (file: $0, url: fileURL($0)) }
        return await Task.detached(priority: .userInitiated) {
            files.compactMap { entry -> FileCover? in
                guard FileManager.default.fileExists(atPath: entry.url.path),
                      let image = Self.coverPicture(of: entry.url, format: entry.file.format) else { return nil }
                return FileCover(file: entry.file.id, fileName: entry.file.originalName, image: image)
            }
        }.value
    }

    /// Puts a file's own cover back on the book: by default the last file's, as the newest part of a book of many
    /// files usually carries the current cover. False when no file of the book has a cover picture here.
    @discardableResult
    public func restoreFileCover(for id: Book.ID, from file: BookFile.ID? = nil) async -> Bool {
        let covers = await fileCovers(for: id)
        guard let chosen = file.flatMap({ wanted in covers.first { $0.file == wanted } }) ?? covers.last else { return false }
        setCover(chosen.image, for: id, source: .file)
        return true
    }

    /// The cover picture inside a book file, as the import reads it.
    nonisolated static func coverPicture(of url: URL, format: BookFormat) -> Data? {
        guard let content = try? BookOpener.open(url: url, format: format) else { return nil }
        return content.metadata.cover ?? (content as? PageBookContent)?.coverImage()
    }
}
