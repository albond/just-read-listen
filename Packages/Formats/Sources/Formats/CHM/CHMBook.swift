import Foundation
import ReaderCore
import Synchronization

/// A Microsoft HTML Help file (.chm) as a book. Chapters follow its contents (.hhc) file; pages are decoded
/// and parsed when opened.
public struct CHMBook: BookContent {
    public let metadata: BookMetadata
    public let chapters: [ChapterInfo]
    public let archive: CHMArchive
    private let pieces: [Source]
    /// The parts cut from pages already read, packed out of memory.
    private let parts: PackedChapters?
    private let encoding: String.Encoding
    private let styles: StyleSheetCache<String>
    /// The first chapter of each page, by `CHMArchive.key` of its path.
    private let pageChapters: [String: Int]

    enum Source {
        case page(String)
        /// A part cut from a page, by its number in `parts`.
        case part(Int)
    }

    /// A book with no more pages than this is read when opened, to see whether one page holds the whole text.
    static let fewPages = 5
    /// Pages of a book without contents are given their own `<title>`s when there are no more than this.
    static let titledPages = 64

    public init(url: URL, options: OpenOptions = OpenOptions(), context: OpenContext = OpenContext()) throws {
        try self.init(archive: CHMArchive(url: url), fallbackTitle: context.stem(of: url), options: options)
    }

    public init(data: Data, fallbackTitle: String, options: OpenOptions = OpenOptions()) throws {
        try self.init(archive: CHMArchive(data: data), fallbackTitle: fallbackTitle, options: options)
    }

    public init(archive: CHMArchive, fallbackTitle: String, options: OpenOptions = OpenOptions()) throws {
        self.archive = archive
        let locale = archive.system.locale ?? archive.headerLocale
        let encoding = CHMText.encoding(locale: locale)
        self.encoding = encoding
        let styles = StyleSheetCache<String>()
        self.styles = styles
        let system = archive.system

        func text(_ path: String) -> String? {
            guard let data = try? archive.read(path) else { return nil }
            return CHMText.decode(data, fallback: encoding)
        }
        let defaultTopic = system.defaultTopic.map { Self.resolve($0, in: "") }.flatMap { path in archive.contains(path) ? path : nil }
        let defaultText = defaultTopic.flatMap(text)
        let ownTitle = system.title ?? defaultText.flatMap(CHMMarkup.title)
        let bookTitle = ownTitle ?? fallbackTitle

        // The pages in reading order, with the titles the contents give them.
        var pages: [(path: String, title: String?)] = []
        var used = Set<String>()
        if let contents = Self.contentsFile(of: archive), let sitemap = text(contents) {
            let folder = (contents as NSString).deletingLastPathComponent
            for entry in CHMMarkup.sitemap(sitemap) {
                guard let local = entry.local, Self.isInternal(local) else { continue }
                let path = Self.resolve(local, in: folder)
                guard let stored = archive.entry(path), stored.length > 0, Self.isPage(path),
                      used.insert(CHMArchive.key(path)).inserted else { continue }
                pages.append((path, entry.name.isEmpty ? nil : entry.name))
            }
        }
        let fromContents = !pages.isEmpty
        if let defaultTopic, used.insert(CHMArchive.key(defaultTopic)).inserted, Self.isPage(defaultTopic) {
            pages.insert((defaultTopic, defaultText.flatMap(CHMMarkup.title)), at: 0)
        }
        if !fromContents {
            let rest = archive.files.filter { Self.isPage($0) && !used.contains(CHMArchive.key($0)) }
            let titled = pages.count + rest.count <= Self.titledPages
            for path in rest {
                used.insert(CHMArchive.key(path))
                pages.append((path, titled ? text(path).flatMap(CHMMarkup.title) : nil))
            }
        }
        guard !pages.isEmpty else { throw FormatError.unsupported("a help file without pages") }

        let rule = options.split
        let chosen: Bool
        switch rule {
        case .headings, .size: chosen = true
        default: chosen = false
        }
        let examine = chosen || (rule != .original && pages.count <= Self.fewPages)
        let parsed = examine ? pages.map { try? Self.parse($0.path, in: archive, encoding: encoding, styles: styles) } : []
        let whole = AutoChapters.alone(parsed.map { $0.map(AutoChapters.length) ?? 0 })
        var pieces: [Source] = []
        var chapters: [ChapterInfo] = []
        var counter = 0
        var cut: [[Block]] = []
        var pageChapters: [String: Int] = [:]
        for (index, page) in pages.enumerated() {
            if pageChapters[CHMArchive.key(page.path)] == nil { pageChapters[CHMArchive.key(page.path)] = chapters.count }
            if examine, let blocks = parsed[index],
               let parts = AutoChapters.split(blocks, rule: rule, alone: index == whole, lead: page.title ?? bookTitle,
                                              ownLead: page.title != nil, joins: options.joinsHeadingLines ?? false,
                                              byLanguage: options.headingsByLanguage, counter: &counter) {
                for part in parts {
                    chapters.append(ChapterInfo(index: chapters.count, title: part.title, automatic: true, madeUpTitle: part.madeUpTitle,
                                                weight: AutoChapters.length(of: part.blocks)))
                    pieces.append(.part(cut.count))
                    cut.append(part.blocks)
                }
                continue
            }
            // A page not read yet is weighed by its size, as an EPUB's is.
            let bytes = (archive.size(of: page.path) ?? 0) / 3
            let weight = examine ? parsed[index].map(AutoChapters.length) ?? bytes : bytes
            if let title = page.title {
                chapters.append(ChapterInfo(index: chapters.count, title: title, weight: weight))
            } else if index == 0, defaultTopic.map(CHMArchive.key) == CHMArchive.key(page.path) {
                chapters.append(ChapterInfo(index: chapters.count, title: bookTitle, automatic: true, madeUpTitle: true, weight: weight))
            } else {
                chapters.append(ChapterInfo(index: chapters.count, title: "Section \(index + 1)", automatic: true, weight: weight))
            }
            pieces.append(.page(page.path))
        }
        self.chapters = chapters
        self.pieces = pieces
        self.pageChapters = pageChapters
        parts = cut.isEmpty ? nil : PackedChapters.pack(cut)

        let cover = archive.files.first { path in
            let name = (path as NSString).deletingPathExtension.lowercased()
            return Self.imageTypes.contains((path as NSString).pathExtension.lowercased())
                && (name == "cover" || name.hasSuffix("/cover") || name.hasPrefix("cover") && !name.contains("/"))
        }.flatMap { try? archive.read($0) }
        metadata = BookMetadata(title: bookTitle, author: "", language: CHMText.language(locale: locale), cover: cover,
                                titleFromFile: ownTitle == nil)
    }

    public func blocks(inChapter index: Int) throws -> [Block] {
        guard pieces.indices.contains(index) else { return [] }
        switch pieces[index] {
        case .part(let part): return try parts?.blocks(part) ?? []
        case .page(let path): return try Self.parse(path, in: archive, encoding: encoding, styles: styles)
        }
    }

    /// A picture or other file of the book, by its path in any case.
    public func resource(at path: String) -> Data? { try? archive.read(path) }

    /// The first chapter a page of the help file is read into; the path is compared as the archive compares names.
    public func chapter(forPath path: String) -> Int? { pageChapters[CHMArchive.key(path)] }

    /// The body of a note, only where its anchor is: a page without the anchor gives no note, not its first paragraphs.
    public func note(_ id: String) -> [Block]? {
        guard let place = locate(id), let blocks = try? self.blocks(inChapter: place.chapter) else { return nil }
        return BookReference.exactNoteBody(in: blocks, from: place.block, anchor: BookReference.split(id).fragment)
    }

    static func parse(_ path: String, in archive: CHMArchive, encoding: String.Encoding, styles: StyleSheetCache<String>) throws -> [Block] {
        let page = CHMMarkup.xhtml(CHMText.decode(try archive.read(path), fallback: encoding))
        let folder = (path as NSString).deletingLastPathComponent
        return HTMLBlocks.parse(page, resolve: { resolve($0, in: folder) },
                                stylesheet: { sheet(at: resolve($0, in: folder), in: archive, styles: styles) },
                                link: { link($0, from: path) })
    }

    /// Where a link of the page at `page` goes: a page of this help file ("ms-its:book.chm::/page.htm" included), or
    /// an address outside it.
    static func link(_ href: String, from page: String) -> Link? {
        let folder = (page as NSString).deletingLastPathComponent
        let reference = href.trimmingCharacters(in: .whitespacesAndNewlines)
        guard reference.contains("::") else {
            return HTMLBlocks.link(reference, document: page, resolvePath: { resolve($0, in: folder) })
        }
        let hash = reference.firstIndex(of: "#")
        let fragment = hash.map { String(reference[reference.index(after: $0)...]) }.flatMap { $0.isEmpty ? nil : $0 }
        let path = resolve(hash.map { String(reference[..<$0]) } ?? reference, in: folder)
        guard !path.isEmpty else { return nil }
        return .inside(path: path, fragment: fragment)
    }

    private static func readSheet(_ path: String, in archive: CHMArchive) -> StyleSheet? {
        guard let data = try? archive.read(path) else { return nil }
        return StyleSheet(css: CHMText.decode(data, fallback: .windowsCP1252, declared: false))
    }

    private static func sheet(at path: String, in archive: CHMArchive, styles: StyleSheetCache<String>) -> StyleSheet? {
        let key = CHMArchive.key(path)
        let folder = (path as NSString).deletingLastPathComponent
        return styles.sheet(key, dropEmpty: true, load: { _ in readSheet(path, in: archive) }, resolveImport: { reference in
            let importedPath = resolve(reference, in: folder)
            return (CHMArchive.key(importedPath), { readSheet(importedPath, in: archive) })
        })
    }

    // MARK: Paths

    static let pageTypes: Set<String> = ["htm", "html", "xhtml", "xhtm", "shtml"]
    static let imageTypes: Set<String> = ["jpg", "jpeg", "png", "gif", "bmp", "webp"]

    static func isPage(_ path: String) -> Bool { pageTypes.contains((path as NSString).pathExtension.lowercased()) }

    /// True for a link into the help file itself, not to the web, mail or a script.
    static func isInternal(_ link: String) -> Bool {
        let lower = link.lowercased()
        if lower.contains("::") { return true }
        for scheme in ["http:", "https:", "ftp:", "mailto:", "javascript:", "file:", "news:"] where lower.hasPrefix(scheme) { return false }
        return !lower.hasPrefix("#")
    }

    /// A link of a page in `folder` as an archive path. Links into another or the same help file
    /// ("ms-its:book.chm::/page.htm", "mk:@MSITStore:book.chm::/page.htm") are read as links into this one.
    static func resolve(_ link: String, in folder: String) -> String {
        var link = link.replacingOccurrences(of: "\\", with: "/")
        if let separator = link.range(of: "::") {
            link = String(link[separator.upperBound...])
            if !link.hasPrefix("/") { link = "/" + link }
        }
        return EPUBBook.join(folder, link)
    }

    /// The contents file: the one #SYSTEM names, else the one named after the compiled file, else any.
    static func contentsFile(of archive: CHMArchive) -> String? {
        if let named = archive.system.contentsFile, archive.contains(named) { return named }
        if let compiled = archive.system.compiledFile, archive.contains(compiled + ".hhc") { return compiled + ".hhc" }
        return archive.files.first { $0.lowercased().hasSuffix(".hhc") }
    }
}
