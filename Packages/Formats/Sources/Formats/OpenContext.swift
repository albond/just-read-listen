import Foundation
import ReaderCore

/// What the library knows about a stored file that the file's own bytes and path do not say. The library keeps a
/// file under a made-up name, so a reader that names a book or a chapter after its file needs the name the file
/// was added under.
///
/// It changes titles only: never the text, the blocks or the chapters, so every saved place stays where it was.
public struct OpenContext: Sendable, Hashable {
    /// The file's name as it was added, with its extension. Nil, or empty, means the stored file's own name.
    public var displayName: String?

    public init(displayName: String? = nil) {
        self.displayName = displayName
    }

    /// The file name a reader names the book after: `displayName` when there is one, else the stored file's own.
    public func fileName(of url: URL) -> String {
        let shown = displayName.map { ($0 as NSString).lastPathComponent.trimmingCharacters(in: .whitespacesAndNewlines) }
        guard let shown, !shown.isEmpty else { return url.lastPathComponent }
        return shown
    }

    /// `fileName(of:)` without its last extension, as `URL.deletingPathExtension()` cuts it.
    public func stem(of url: URL) -> String {
        let name = fileName(of: url)
        let stem = (name as NSString).deletingPathExtension
        return stem.isEmpty ? name : stem
    }
}

extension BookOpener {
    /// What the reader for `format` names a book, and a chapter it makes up, after a file called `fileName` when the
    /// file has no title of its own: "Author - Title.txt" gives "Title", "Book.fb2.zip" gives "Book".
    public static func titleFromFileName(_ fileName: String, format: BookFormat) -> String {
        let name = OpenContext(displayName: fileName).fileName(of: URL(fileURLWithPath: fileName))
        let stem = OpenContext(displayName: name).stem(of: URL(fileURLWithPath: name))
        return switch format {
        case .fb2, .fb2zip: name.replacing(FB2Book.extensionPattern, with: "")
        case .txt: TXTBook.metadata(fileName: stem).title
        case .docx, .odt, .rtf, .html, .mhtml, .markdown, .umd: DocumentSupport.titleAndAuthor(fromFileName: stem).title
        case .epub, .mobi, .azw3, .chm, .pdf, .djvu, .cbz, .cbr, .cb7: stem
        }
    }
}
