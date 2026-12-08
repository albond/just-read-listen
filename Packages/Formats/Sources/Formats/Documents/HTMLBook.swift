import Foundation
import ReaderCore

/// A single web page saved as a file: `.html`, `.htm`, `.xhtml`. It is read whole, cut into chapters at its
/// headings (or into even parts), and its images are those inside it as `data:` URLs or, when the page was
/// opened from a folder, files beside it.
public struct HTMLBook: BookContent {
    public let metadata: BookMetadata
    public let chapters: [ChapterInfo]
    private let parts: DocumentSupport.Parts
    private let images: [String: Data]
    /// The folder the page was opened from; images and stylesheets beside it are read from there.
    private let folder: URL?

    public init(url: URL, options: OpenOptions = OpenOptions(), context: OpenContext = OpenContext()) throws {
        try self.init(data: Data(contentsOf: url, options: .mappedIfSafe), fallbackTitle: context.stem(of: url),
                      options: options, folder: url.deletingLastPathComponent())
    }

    /// `folder` is where files the page names by relative path are looked for; nil reads none of them.
    public init(data: Data, fallbackTitle: String, options: OpenOptions = OpenOptions(), folder: URL? = nil) throws {
        let text = DocumentSupport.decodeHTML(data, chosen: options.encoding)
        let page = DocumentSupport.Page(text: text, folder: folder)
        self.folder = folder
        images = page.images
        metadata = DocumentSupport.metadata(title: page.title, author: page.author, language: page.language, cover: nil,
                                            fileName: fallbackTitle)
        parts = try DocumentSupport.parts(of: page.blocks, title: metadata.title, options: options)
        chapters = parts.chapters
    }

    public func blocks(inChapter index: Int) throws -> [Block] { try parts.blocks(index) }

    public func resource(at path: String) -> Data? {
        if let image = images[path] { return image }
        return DocumentSupport.Page.file(path, in: folder)
    }
}

extension DocumentSupport {
    /// A web page read into blocks, with what its head says about it.
    struct Page {
        var blocks: [Block]
        var title: String?
        var author: String?
        var language: String?
        var images: [String: Data]

        /// `resolve` turns a reference of the page into a resource path; nil drops the image. `stylesheet`
        /// returns the sheet a `<link>` names, `link` where an `href` goes. Inline `data:` images are always kept.
        init(text: String, resolve: @escaping (String) -> String? = { _ in nil },
             stylesheet: @escaping (String) -> StyleSheet? = { _ in nil },
             link: @escaping (String) -> Link? = { HTMLBlocks.link($0) }) {
            let tidy = Tidy.xhtml(from: text)
            let inline = InlineImages()
            let parsed = HTMLBlocks.parse(tidy.xhtml, resolve: { reference in
                let trimmed = reference.trimmingCharacters(in: .whitespacesAndNewlines)
                return inline.path(for: trimmed) ?? resolve(trimmed) ?? ""
            }, stylesheet: stylesheet, link: link)
            blocks = parsed.filter { block in
                if case .image(let picture) = block { return !picture.path.isEmpty }
                return true
            }
            images = inline.images
            title = tidy.title
            let meta = tidy.meta
            author = meta["author"] ?? meta["dc.creator"] ?? meta["dcterms.creator"] ?? meta["book:author"]
            language = meta["lang"] ?? meta["dc.language"] ?? meta["language"]
        }

        /// A page opened from `folder`: relative images become "file/…" paths read from beside it.
        init(text: String, folder: URL?) {
            self.init(text: text, resolve: { reference in
                guard folder != nil, let path = DocumentSupport.join("", reference) else { return nil }
                return "file/" + path
            }, stylesheet: { reference in
                guard let path = DocumentSupport.join("", reference), let data = Self.file("file/" + path, in: folder) else { return nil }
                return StyleSheet(data: data)
            })
        }

        /// Reads "file/<relative path>" from `folder`, never from outside it.
        static func file(_ path: String, in folder: URL?) -> Data? {
            guard let folder, path.hasPrefix("file/") else { return nil }
            let relative = String(path.dropFirst(5))
            guard !relative.split(separator: "/").contains("..") else { return nil }
            let url = folder.appendingPathComponent(relative)
            guard url.standardizedFileURL.path.hasPrefix(folder.standardizedFileURL.path) else { return nil }
            return try? Data(contentsOf: url, options: .mappedIfSafe)
        }
    }
}
