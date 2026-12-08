import Foundation
import ReaderCore
import Synchronization

extension BookReference {
    /// A note's body from `start` only where the block there carries the note's anchor: the place found for an anchor
    /// the book lacks is the start of its file, whose first paragraphs are no note. A reference without an anchor is
    /// taken as it is.
    static func exactNoteBody(in blocks: [Block], from start: Int, anchor: String?) -> [Block]? {
        guard blocks.indices.contains(start) else { return nil }
        if let anchor, block(anchored: anchor, in: [blocks[start]]) == nil { return nil }
        return noteBody(in: blocks, from: start)
    }
}

/// An EPUB 2 or 3 file. Chapters follow the spine; each one is read from the archive on demand.
///
/// A book whose whole text sits in one long file of the spine has, to the reader, no contents: that file is
/// cut at its headings, or into even parts, when the book is opened, and kept in memory.
public struct EPUBBook: BookContent {
    public let metadata: BookMetadata
    public let chapters: [ChapterInfo]
    private let archive: ZipArchive
    private let paths: [String]
    /// What each chapter is: a file of the spine read on demand, or a part of one already read.
    private let pieces: [Source]
    /// The parts cut from files already read, packed out of memory.
    private let parts: PackedChapters?
    /// Stylesheets named in the manifest, by path inside the archive.
    private let sheetPaths: [String]
    private let styles: StyleSheetCache<String>
    /// The chapters each file of the spine is read into, by its path in the archive.
    private let files: [String: Range<Int>]
    /// The cover picture's path, so a page that shows it marks it as the cover.
    private let coverPath: String?

    /// A spine with no more files than this is checked for one long file to cut: a cover, a title page,
    /// a copyright page, contents and the text.
    static let fewFiles = 5
    nonisolated(unsafe) private static let fullPathPattern = /full-path\s*=\s*["']([^"']+)["']/

    enum Source {
        case file(Int)
        /// A part cut from a file, by its number in `parts`.
        case part(Int)
    }

    /// `options.split` cuts every file of the spine by that rule; left out, only one long file in a short
    /// spine whose other files are front matter is cut, and `.original` cuts nothing.
    public init(url: URL, options: OpenOptions = OpenOptions(), context: OpenContext = OpenContext()) throws {
        try self.init(archive: ZipArchive(url: url), fallbackTitle: context.stem(of: url), options: options)
    }

    init(archive: ZipArchive, fallbackTitle: String, options: OpenOptions = OpenOptions()) throws {
        self.archive = archive
        let styles = StyleSheetCache<String>()
        self.styles = styles
        let container = try archive.read("META-INF/container.xml")
        guard let containerText = String(data: container, encoding: .utf8),
              let match = containerText.firstMatch(of: Self.fullPathPattern)
        else { throw FormatError.damagedEntry("META-INF/container.xml") }
        let opfPath = String(match.1)
        let opfFolder = (opfPath as NSString).deletingLastPathComponent

        let package = PackageParser()
        let parser = XMLParser(data: try archive.read(opfPath))
        parser.delegate = package
        parser.parse()

        var spinePaths: [String] = []
        for id in package.spine {
            guard let item = package.items[id] else { continue }
            let path = Self.join(opfFolder, item.href)
            if archive.contains(path) { spinePaths.append(path) }
        }
        guard !spinePaths.isEmpty else { throw FormatError.damagedEntry(opfPath) }
        self.paths = spinePaths
        self.sheetPaths = package.items.values
            .filter { $0.mediaType == "text/css" || $0.href.lowercased().hasSuffix(".css") }
            .map { Self.join(opfFolder, $0.href) }
            .filter { archive.contains($0) }
            .sorted()

        // Titles come from the navigation document (EPUB 3) or the NCX (EPUB 2).
        var titles: [String: String] = [:]
        var entries: [(path: String, fragment: String?, title: String)] = []
        let navItem = package.items.values.first { $0.properties.contains("nav") }
        let ncxItem = package.items[package.tocID] ?? package.items.values.first { $0.mediaType == "application/x-dtbncx+xml" }
        for item in [navItem, ncxItem].compactMap({ $0 }) where titles.isEmpty {
            let path = Self.join(opfFolder, item.href)
            guard let data = try? archive.read(path) else { continue }
            let toc = TOCParser(folder: (path as NSString).deletingLastPathComponent)
            let tocParser = XMLParser(data: data)
            tocParser.delegate = toc
            tocParser.parse()
            titles = toc.titles
            entries = toc.entries
        }
        let coverItem = package.items.values.first { $0.properties.contains("cover-image") }
            ?? package.items[package.coverID]
            ?? package.items.first { $0.key.lowercased().contains("cover") && $0.value.mediaType.hasPrefix("image/") }?.value
        let coverPath = coverItem.flatMap { $0.mediaType.hasPrefix("image/") ? Self.join(opfFolder, $0.href) : nil }
        self.coverPath = coverPath
        let bookTitle = package.title.isEmpty ? fallbackTitle : package.title
        let series = package.series
        let rule = options.split
        let chosen: Bool
        switch rule {
        case .headings, .size: chosen = true
        default: chosen = false
        }
        // A short spine is read now to see whether one of its files holds the whole text; a chosen rule
        // needs every file read. The rest are read when they are opened.
        let examine = chosen || (rule != .original && spinePaths.count <= Self.fewFiles)
        let parsed = examine ? spinePaths.map { try? Self.parse($0, in: archive, styles: styles, cover: coverPath) } : []
        // Generation 1: a file the contents enters at several places is cut there, each part a chapter with its title.
        let places = options.generation >= 1 && !chosen && rule != .original ? Self.contentsPlaces(entries) : [:]
        let whole = AutoChapters.alone(parsed.map { $0.map(AutoChapters.length) ?? 0 })
        var pieces: [Source] = []
        var chapters: [ChapterInfo] = []
        var counter = 0
        var cut: [[Block]] = []
        var files: [String: Range<Int>] = [:]
        for (index, path) in spinePaths.enumerated() {
            let first = chapters.count
            defer { if chapters.count > first, files[path] == nil { files[path] = first..<chapters.count } }
            let title = titles[path]
            if let marks = places[path],
               let blocks = examine ? parsed[index] : try? Self.parse(path, in: archive, styles: styles, cover: coverPath),
               let parts = Self.cut(blocks, at: marks) {
                for part in parts {
                    chapters.append(ChapterInfo(index: chapters.count, title: part.title, automatic: false,
                                                weight: AutoChapters.length(of: part.blocks)))
                    pieces.append(.part(cut.count))
                    cut.append(part.blocks)
                }
                continue
            }
            if examine, let blocks = parsed[index],
               let parts = AutoChapters.split(blocks, rule: rule, alone: index == whole, lead: title ?? bookTitle,
                                              ownLead: title != nil, joins: options.joinsHeadingLines ?? false,
                                              byLanguage: options.headingsByLanguage, language: package.language.isEmpty ? nil : package.language,
                                              counter: &counter) {
                for part in parts {
                    chapters.append(ChapterInfo(index: chapters.count, title: part.title, automatic: true, madeUpTitle: part.madeUpTitle,
                                                weight: AutoChapters.length(of: part.blocks)))
                    pieces.append(.part(cut.count))
                    cut.append(part.blocks)
                }
                continue
            }
            // A file not read yet is weighed by its size; the markup in it is much the same from file to file.
            let bytes = (archive.size(of: path) ?? 0) / 3
            let weight = examine ? parsed[index].map(AutoChapters.length) ?? bytes : bytes
            chapters.append(ChapterInfo(index: chapters.count, title: title ?? "Section \(index + 1)", automatic: title == nil,
                                        weight: weight))
            pieces.append(.file(index))
        }
        self.chapters = chapters
        self.pieces = pieces
        self.files = files
        parts = cut.isEmpty ? nil : PackedChapters.pack(cut)

        let cover = coverPath.flatMap { try? archive.read($0) }
        metadata = BookMetadata(title: bookTitle,
                                author: package.authors.joined(separator: ", "),
                                language: package.language.isEmpty ? nil : package.language,
                                cover: cover,
                                identifiers: BookIdentifier.normalised(package.identifiers),
                                series: series?.name,
                                seriesIndex: series?.index,
                                titleFromFile: package.title.isEmpty)
    }

    /// The places the contents enters each file at, for files it enters at two places or more and at least once past the
    /// start ("ch1.xhtml#part2"), in the order of the contents, each place once.
    static func contentsPlaces(_ entries: [(path: String, fragment: String?, title: String)]) -> [String: [(fragment: String?, title: String)]] {
        var byPath: [String: [(fragment: String?, title: String)]] = [:]
        for entry in entries {
            var list = byPath[entry.path] ?? []
            guard !list.contains(where: { $0.fragment == entry.fragment }) else { continue }
            list.append((entry.fragment, entry.title))
            byPath[entry.path] = list
        }
        return byPath.filter { $0.value.count >= 2 && $0.value.contains { $0.fragment != nil } }
    }

    /// A file's blocks cut at the places of the contents: each part runs from its place to the next one found after
    /// it, the blocks before the first place going with the first part. Nil when fewer than two places are found.
    static func cut(_ blocks: [Block], at places: [(fragment: String?, title: String)]) -> [(title: String, blocks: [Block])]? {
        var starts: [(block: Int, title: String)] = []
        for place in places {
            let found: Int? = place.fragment.map { BookReference.block(anchored: $0, in: blocks) } ?? 0
            guard let block = found, block > (starts.last?.block ?? -1) else { continue }
            starts.append((block, place.title))
        }
        guard starts.count >= 2 else { return nil }
        starts[0].block = 0
        return starts.indices.map { index in
            let end = index + 1 < starts.count ? starts[index + 1].block : blocks.count
            return (starts[index].title, Array(blocks[starts[index].block..<end]))
        }
    }

    public func blocks(inChapter index: Int) throws -> [Block] {
        guard pieces.indices.contains(index) else { return [] }
        switch pieces[index] {
        case .part(let part): return try parts?.blocks(part) ?? []
        case .file(let file): return try Self.parse(paths[file], in: archive, styles: styles, cover: coverPath)
        }
    }

    static func parse(_ path: String, in archive: ZipArchive, styles: StyleSheetCache<String>, cover: String?) throws -> [Block] {
        let folder = (path as NSString).deletingLastPathComponent
        let blocks = HTMLBlocks.parse(try archive.read(path), resolve: { Self.join(folder, $0) },
                                      stylesheet: { [styles, archive] in Self.sheet(at: Self.join(folder, $0), in: archive, styles: styles) },
                                      link: { HTMLBlocks.link($0, document: path, resolvePath: { Self.join(folder, $0) }) })
        return HTMLBlocks.markingCover(blocks, path: cover)
    }

    /// The first chapter a file of the spine is read into.
    public func chapter(forPath path: String) -> Int? { files[path]?.lowerBound }

    /// The place an inside link leads to: the anchor among the chapters of the file it names (a long file may be cut
    /// into several), or, for a bare "#name", among every chapter. A file outside the spine has no place in the text.
    public func locate(_ reference: String) -> (chapter: Int, block: Int)? {
        let (path, fragment) = BookReference.split(reference)
        let range: Range<Int>
        if let path {
            guard let named = files[path] else { return nil }
            guard fragment != nil else { return (named.lowerBound, 0) }
            range = named
        } else {
            range = chapters.indices
        }
        guard let fragment else { return nil }
        for chapter in range {
            guard let blocks = try? self.blocks(inChapter: chapter) else { continue }
            if let block = BookReference.block(anchored: fragment, in: blocks) { return (chapter, block) }
        }
        return path == nil ? nil : (range.lowerBound, 0)
    }

    /// The body of a note: at its place in the text, or in a file the spine leaves out (`linear="no"`, or not listed),
    /// which is read for it. Only where its anchor is: a missing anchor is no note, not the start of its file.
    public func note(_ id: String) -> [Block]? {
        let (path, fragment) = BookReference.split(id)
        if let place = locate(id), let blocks = try? self.blocks(inChapter: place.chapter) {
            return BookReference.exactNoteBody(in: blocks, from: place.block, anchor: fragment)
        }
        guard let path, let fragment, files[path] == nil, archive.contains(path),
              ["xhtml", "html", "htm", "xml"].contains((path as NSString).pathExtension.lowercased()),
              let blocks = try? Self.parse(path, in: archive, styles: styles, cover: coverPath),
              let start = BookReference.block(anchored: fragment, in: blocks) else { return nil }
        return BookReference.noteBody(in: blocks, from: start)
    }

    public func resource(at path: String) -> Data? { try? archive.read(path) }

    /// Fonts declared with `@font-face` in the book's stylesheets whose files are in the archive.
    /// Read on first use, so opening a book does not touch its stylesheets.
    public var fonts: [BookFont] {
        styles.fonts(for: sheetPaths, sheet: { Self.sheet(at: $0, in: archive, styles: styles) },
                     pickSource: { StyleSheetCache<String>.preferredFontSource($0, exists: archive.contains) })
    }

    private static func loadPlainSheet(_ path: String, in archive: ZipArchive) -> StyleSheet? {
        guard let data = try? archive.read(path) else { return nil }
        var sheet = StyleSheet(data: data)
        let folder = (path as NSString).deletingLastPathComponent
        sheet.resolveFontSources { EPUBBook.join(folder, $0) }
        return sheet
    }

    private static func sheet(at path: String, in archive: ZipArchive, styles: StyleSheetCache<String>) -> StyleSheet? {
        let folder = (path as NSString).deletingLastPathComponent
        return styles.sheet(path, load: { loadPlainSheet($0, in: archive) }, resolveImport: { reference in
            let importedPath = EPUBBook.join(folder, reference)
            return (importedPath, { loadPlainSheet(importedPath, in: archive) })
        })
    }

    /// Resolves a reference relative to a folder inside the archive: drops the fragment, decodes percent escapes, folds `..`.
    static func join(_ folder: String, _ reference: String) -> String {
        FormatSupport.joinPath(folder, reference, clamped: true) ?? ""
    }

    struct Item {
        var href = ""
        var mediaType = ""
        var properties = ""
    }

    final class PackageParser: NSObject, XMLParserDelegate {
        var title = ""
        var authors: [String] = []
        var language = ""
        var coverID = ""
        var tocID = ""
        var items: [String: Item] = [:]
        var spine: [String] = []
        /// Every `dc:identifier`, an ISBN given by an EPUB 2 `opf:scheme` written with its "isbn:" prefix.
        var identifiers: [String] = []
        private var text = ""
        private var scheme = ""
        /// Calibre writes the series as `<meta name="calibre:series" content="…">`.
        private var calibreSeries = ""
        private var calibreIndex: String?
        /// EPUB 3 collections in the order they come: their id and name.
        private var collections: [(id: String?, name: String)] = []
        /// EPUB 3 refinements, by the id they refine ("#c1" without "#") and their property.
        private var refinements: [String: [String: String]] = [:]
        /// Attributes of the `meta` being read, for the value that comes as its text.
        private var metaProperty = ""
        private var metaID: String?
        private var metaRefines: String?

        /// The series: an EPUB 3 collection (one marked "series" first), else Calibre's.
        var series: (name: String, index: Double?)? {
            let named = collections.filter { !$0.name.isEmpty }
            let kind = { (id: String?) in id.flatMap { self.refinements[$0]?["collection-type"] }?.lowercased() }
            let chosen = named.first { kind($0.id) == "series" }
                ?? named.first { kind($0.id) == nil || kind($0.id) == "set" }
            if let chosen {
                let position = chosen.id.flatMap { refinements[$0]?["group-position"] }
                return (chosen.name, BookMetadata.seriesIndex(position))
            }
            guard !calibreSeries.isEmpty else { return nil }
            return (calibreSeries, BookMetadata.seriesIndex(calibreIndex))
        }

        func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?, attributes: [String: String]) {
            text = ""
            switch name.split(separator: ":").last.map(String.init) ?? name {
            case "item":
                if let id = attributes["id"], let href = attributes["href"] {
                    items[id] = Item(href: href, mediaType: attributes["media-type"] ?? "", properties: attributes["properties"] ?? "")
                }
            case "itemref":
                if let id = attributes["idref"], attributes["linear"] != "no" { spine.append(id) }
            case "spine":
                tocID = attributes["toc"] ?? ""
            case "meta":
                let content = (attributes["content"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                switch attributes["name"] ?? attributes["opf:name"] {
                case "cover": coverID = content
                case "calibre:series": if calibreSeries.isEmpty { calibreSeries = content }
                case "calibre:series_index": if calibreIndex == nil { calibreIndex = content }
                default: break
                }
                metaProperty = attributes["property"] ?? ""
                metaID = attributes["id"]
                metaRefines = attributes["refines"].map { $0.hasPrefix("#") ? String($0.dropFirst()) : $0 }
            case "identifier":
                scheme = (attributes["opf:scheme"] ?? attributes["scheme"] ?? "").lowercased()
            default: break
            }
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) { text += string }

        func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
            let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if (name.split(separator: ":").last.map(String.init) ?? name) == "meta" {
                if metaProperty == "belongs-to-collection", metaRefines == nil {
                    collections.append((metaID, value))
                } else if let id = metaRefines, !metaProperty.isEmpty, refinements[id]?[metaProperty] == nil {
                    refinements[id, default: [:]][metaProperty] = value
                }
                metaProperty = ""
                metaID = nil
                metaRefines = nil
            }
            switch name {
            case "dc:title": if title.isEmpty { title = value }
            case "dc:creator": if !value.isEmpty { authors.append(value) }
            case "dc:language": if language.isEmpty { language = value }
            case "dc:identifier":
                if !value.isEmpty { identifiers.append(scheme == "isbn" && !value.lowercased().contains("isbn") ? "isbn:" + value : value) }
            default: break
            }
            text = ""
        }
    }

    /// Reads both `nav.xhtml` (`<a href>`) and `toc.ncx` (`<navPoint><text/><content src/>`).
    final class TOCParser: NSObject, XMLParserDelegate {
        nonisolated(unsafe) private static let whitespaceRunPattern = /\s+/
        var titles: [String: String] = [:]
        /// Every entry of the contents in its order: the file it opens, the place in it ("#part2") and its title.
        var entries: [(path: String, fragment: String?, title: String)] = []
        private let folder: String
        private var text = ""
        private var pendingHref: String?
        private var pendingLabel: String?

        init(folder: String) { self.folder = folder }

        private func record(_ href: String, _ label: String) {
            let path = EPUBBook.join(folder, href)
            let clean = label.replacing(Self.whitespaceRunPattern, with: " ").trimmingCharacters(in: .whitespaces)
            if !clean.isEmpty, titles[path] == nil { titles[path] = clean }
            if !clean.isEmpty { entries.append((path, BookReference.split(href).fragment, clean)) }
        }

        func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?, attributes: [String: String]) {
            switch name {
            case "a": pendingHref = attributes["href"]; text = ""
            case "text": text = ""
            case "content":
                if let source = attributes["src"], let label = pendingLabel { record(source, label); pendingLabel = nil }
            default: break
            }
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) { text += string }

        func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
            switch name {
            case "a": if let href = pendingHref { record(href, text) }; pendingHref = nil
            case "text": pendingLabel = text
            default: break
            }
        }
    }
}
