import Foundation
import ReaderCore
import Synchronization

/// A Mobipocket or Kindle book (.mobi, .prc, .azw, .azw3, with or without KF8) or a plain PalmDOC text.
/// Books locked with DRM are refused with `MOBIError.protected`.
public struct MOBIBook: BookContent {
    public let metadata: BookMetadata
    public let chapters: [ChapterInfo]
    /// The publisher the book names, if any.
    public let publisher: String?
    /// Amazon's number for the book, if it has one. It is not a comparable identifier, so it is not among
    /// `metadata.identifiers`.
    public let asin: String?
    /// The book was read from its KF8 part.
    public let isKF8: Bool

    private let store: MOBIStore?
    private let plain: TXTBook?
    private let pieces: [Source]
    /// Chapters already read and cut, packed out of memory.
    private let packed: PackedChapters?
    private let layout: KF8Layout?
    /// The `<style>` elements at the head of an older book, put in front of every chapter.
    private let headStyle: [UInt8]
    private let styles: StyleSheetCache<Int>
    /// The cover picture's path, so a page that shows it marks it as the cover.
    private let coverPath: String?

    enum Source {
        /// A stretch of the text of an older book.
        case range(Range<Int>)
        /// A KF8 part, by its number.
        case part(Int)
        /// A chapter already read and cut.
        case blocks([Block])
        /// The same, packed: its number in `packed`.
        case packed(Int)
    }

    /// A chapter before any cutting: where it comes from and the book's own title for it.
    struct Candidate {
        var source: Source
        var title: String?
        var weight: Int
        /// The text before the first entry of the contents, titled with the book's title.
        var lead = false
    }

    public init(url: URL, options: OpenOptions = OpenOptions(), context: OpenContext = OpenContext()) throws {
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        try self.init(data: data, fallbackTitle: context.stem(of: url), options: options)
    }

    public init(data: Data, fallbackTitle: String, options: OpenOptions = OpenOptions()) throws {
        if data.starts(with: Array("TPZ".utf8)) { throw MOBIError.unsupportedKind("Topaz") }
        if data.starts(with: [0xEA] + Array("DRMION".utf8)) { throw MOBIError.protected }
        if data.starts(with: Array("CONT".utf8)) || data.starts(with: [0xE0, 0x01, 0x00, 0xEA]) { throw MOBIError.unsupportedKind("KFX") }
        let database = try PalmDatabase(data: data)
        let kind = database.type + database.creator
        let first = try MOBIHeader(database: database, record: 0)
        guard kind == "BOOKMOBI" || kind == "TEXtREAd" || first.hasMOBI else { throw MOBIError.notABook }
        guard first.encryption == 0 else { throw MOBIError.protected }
        let styles = StyleSheetCache<Int>()
        self.styles = styles

        if !first.hasMOBI {
            // A PalmDOC book: plain text in Windows-1252, read like a text file.
            let store = try MOBIStore(database: database, header: first, firstResource: nil)
            let text = store.wholeText()
            let name = database.name.replacingOccurrences(of: "_", with: " ").trimmingCharacters(in: .whitespaces)
            let book = try TXTBook(data: text, fileName: name.isEmpty ? fallbackTitle : name, options: options)
            plain = book
            self.store = nil
            metadata = book.metadata
            chapters = book.chapters
            pieces = []
            packed = nil
            layout = nil
            headStyle = []
            coverPath = nil
            publisher = nil
            asin = nil
            isKF8 = false
            return
        }
        plain = nil

        // The KF8 part: the whole book in an .azw3, or the part after the boundary record of a combined file.
        var kf8: MOBIHeader?
        if first.version >= 8 {
            kf8 = first
        } else if let boundary = first.number(121) {
            for record in [boundary, boundary + 1] where kf8 == nil && record > 0 && record < database.count {
                if let header = try? MOBIHeader(database: database, record: record), header.hasMOBI, header.version >= 8 { kf8 = header }
            }
        }
        if let kf8, kf8.encryption != 0 { throw MOBIError.protected }

        var opened: (store: MOBIStore, layout: KF8Layout)?
        if let kf8, kf8.skeletonIndex != nil, kf8.fragmentIndex != nil {
            let resources = Self.firstResource(kf8, older: first, in: database)
            if let store = try? MOBIStore(database: database, header: kf8, firstResource: resources),
               let layout = try? KF8Layout(store: store) {
                opened = (store, layout)
            }
        }
        // EXTH metadata is in both headers of a combined file; the KF8 one is newer.
        let header = opened?.store.header ?? first
        let store = try opened?.store ?? MOBIStore(database: database, header: first, firstResource: first.firstResource)
        self.store = store
        let layout = opened?.layout
        self.layout = layout
        isKF8 = opened != nil

        let bookTitle: String
        let ownTitle = header.string(503) ?? (header.title.isEmpty ? nil : header.title)
            ?? (database.name.isEmpty ? nil : database.name.replacingOccurrences(of: "_", with: " "))
        bookTitle = ownTitle?.trimmingCharacters(in: .whitespacesAndNewlines) ?? fallbackTitle

        let rule = options.split
        let chosen: Bool
        switch rule {
        case .headings, .size: chosen = true
        default: chosen = false
        }

        var sources: [Candidate] = []
        let headStyle = layout == nil ? Self.headStyle(store) : []
        self.headStyle = headStyle
        if let layout {
            var titles: [Int: String] = [:]
            for entry in layout.contents where titles[entry.part] == nil { titles[entry.part] = entry.title }
            for part in layout.parts.indices {
                sources.append(Candidate(source: .part(part), title: titles[part], weight: layout.parts[part].length / 3))
            }
        } else {
            sources = Self.olderSources(store, bookTitle: bookTitle)
        }
        guard !sources.isEmpty else { throw FormatError.unreadableText }

        // A few chapters are read now to see whether one of them holds the whole text; a chosen rule needs
        // every one read. The rest are read when they are opened.
        let examine = chosen || (rule != .original && sources.count <= EPUBBook.fewFiles)
        let parsed: [[Block]?] = examine ? sources.map { try? Self.parse($0.source, store: store, layout: layout, headStyle: headStyle, styles: styles) } : []
        let whole = AutoChapters.alone(parsed.map { $0.map(AutoChapters.length) ?? 0 })
        var pieces: [Source] = []
        var chapters: [ChapterInfo] = []
        var counter = 0
        for (index, item) in sources.enumerated() {
            if examine, let blocks = parsed[index] {
                if case .range = item.source, blocks.isEmpty { continue }
                if let parts = AutoChapters.split(blocks, rule: rule, alone: index == whole, lead: item.title ?? bookTitle,
                                                  ownLead: item.title != nil && !item.lead, joins: options.joinsHeadingLines ?? false,
                                                  byLanguage: options.headingsByLanguage, counter: &counter) {
                    for part in parts {
                        chapters.append(ChapterInfo(index: chapters.count, title: part.title, automatic: true, madeUpTitle: part.madeUpTitle,
                                                    weight: AutoChapters.length(of: part.blocks)))
                        pieces.append(.blocks(part.blocks))
                    }
                    continue
                }
            }
            let weight = examine ? parsed[index].map(AutoChapters.length) ?? item.weight : item.weight
            let source: Source
            if examine, let blocks = parsed[index] { source = .blocks(blocks) } else { source = item.source }
            if case .blocks(let blocks) = item.source {
                // Cut at page breaks: titled by its first heading, or numbered.
                let heading = Self.firstHeading(blocks)
                chapters.append(ChapterInfo(index: chapters.count, title: heading ?? item.title ?? "Section \(index + 1)",
                                            automatic: heading == nil && item.title == nil, weight: weight))
            } else {
                chapters.append(ChapterInfo(index: chapters.count, title: item.title ?? "Section \(index + 1)",
                                            automatic: item.title == nil || item.lead, weight: weight))
            }
            pieces.append(source)
        }
        guard !pieces.isEmpty else { throw FormatError.unreadableText }
        // Chapters read while opening are packed rather than held as blocks.
        var read: [[Block]] = []
        self.pieces = pieces.map { piece in
            guard case .blocks(let blocks) = piece else { return piece }
            read.append(blocks)
            return .packed(read.count - 1)
        }
        packed = read.isEmpty ? nil : PackedChapters.pack(read)
        self.chapters = chapters

        publisher = header.string(101)
        asin = header.string(113) ?? header.string(504)
        var identifiers: [String] = []
        for isbn in header.strings(104) { identifiers.append(isbn.lowercased().contains("isbn") ? isbn : "isbn:" + isbn) }
        for source in header.strings(112) {
            identifiers.append(source.lowercased().hasPrefix("calibre:") ? "uuid:" + source.dropFirst("calibre:".count) : source)
        }
        var cover: Data?
        var coverNumber: Int?
        for type in [201, 202] where cover == nil {
            if let number = header.number(type), number != 0xFFFF_FFFF {
                cover = store.resource(number)
                if cover != nil { coverNumber = number }
            }
        }
        if cover == nil, let embed = header.string(129), let number = Self.embedNumber(embed) {
            cover = store.resource(number)
            if cover != nil { coverNumber = number }
        }
        coverPath = coverNumber.map { "res/\($0)" }
        metadata = BookMetadata(title: bookTitle,
                                author: header.strings(100).joined(separator: ", "),
                                language: header.string(524) ?? Self.language(header.locale),
                                cover: cover,
                                identifiers: BookIdentifier.normalised(identifiers),
                                titleFromFile: ownTitle == nil)
    }

    public func blocks(inChapter index: Int) throws -> [Block] {
        if let plain { return try plain.blocks(inChapter: index) }
        guard pieces.indices.contains(index), let store else { return [] }
        if case .packed(let number) = pieces[index] { return HTMLBlocks.markingCover(try packed?.blocks(number) ?? [], path: coverPath) }
        return HTMLBlocks.markingCover(try Self.parse(pieces[index], store: store, layout: layout, headStyle: headStyle, styles: styles),
                                       path: coverPath)
    }

    /// "res/N" is the N-th resource record, counted from 0: an image or a font.
    public func resource(at path: String) -> Data? {
        guard let store, path.hasPrefix("res/"), let number = Int(path.dropFirst(4)) else { return nil }
        return store.resource(number)
    }

    /// Fonts a KF8 book's stylesheets declare with `@font-face` and carries as font records.
    public var fonts: [BookFont] {
        guard let store, let layout else { return [] }
        return styles.fonts(
            for: Array(0..<layout.flows.count),
            sheet: { Self.sheet($0, store: store, layout: layout, styles: styles) },
            pickSource: { sources in sources.first { $0.hasPrefix("res/") && store.isFont(Int($0.dropFirst(4)) ?? -1) } }
        )
    }

    // MARK: Reading chapters

    static func parse(_ source: Source, store: MOBIStore, layout: KF8Layout?, headStyle: [UInt8], styles: StyleSheetCache<Int>) throws -> [Block] {
        switch source {
        case .blocks(let blocks):
            return blocks
        case .packed:
            return []
        case .range(let range):
            var bytes = headStyle
            bytes += MOBIText.utf8Bytes(store.text(range), utf8: store.header.utf8)
            return promotingHeadings(HTMLBlocks.parse(MOBIMarkup.xhtml(bytes), resolve: resolve, link: link))
        case .part(let part):
            guard let layout else { return [] }
            let bytes = MOBIText.utf8Bytes(layout.assemble(part, from: store), utf8: store.header.utf8)
            return HTMLBlocks.parse(MOBIMarkup.xhtml(bytes), resolve: { reference in
                // calibre's cover page names an SVG flow that only wraps the cover picture: the picture is shown.
                if let flow = flowNumber(reference), reference.lowercased().contains("svg"),
                   let picture = svgPicture(flow, store: store, layout: layout) {
                    return picture
                }
                return resolve(reference)
            }, stylesheet: { reference in
                guard let flow = flowNumber(reference) else { return nil }
                return sheet(flow, store: store, layout: layout, styles: styles)
            }, link: link)
        }
    }

    /// Where a link of a Kindle book goes. Places inside the book ("kindle:pos:…", `filepos`) are not followed yet;
    /// web and mail addresses are.
    static func link(_ href: String) -> Link? {
        guard let target = HTMLBlocks.link(href), case .external(let address) = target,
              !address.lowercased().hasPrefix("kindle:") else { return nil }
        return target
    }

    nonisolated(unsafe) private static let svgImagePattern = /(?is)<image\b[^>]*?[\s:]href\s*=\s*["']([^"']+)["']/

    /// The raster picture an SVG flow wraps in an `<image>`, as a resource path; nil when the flow draws its own shapes.
    static func svgPicture(_ flow: Int, store: MOBIStore, layout: KF8Layout) -> String? {
        guard flow > 0, layout.flows.indices.contains(flow) else { return nil }
        let markup = String(decoding: MOBIText.utf8Bytes(store.text(layout.flows[flow]), utf8: store.header.utf8), as: UTF8.self)
        guard markup.range(of: "<svg", options: .caseInsensitive) != nil, let match = markup.firstMatch(of: svgImagePattern),
              let number = embedNumber(String(match.1)) else { return nil }
        return "res/\(number)"
    }

    /// Older books have no `<h1>`: a writer sets a heading as a short paragraph of large type
    /// (`<font size="6">`). Such a paragraph becomes a heading, so it is read and found as one.
    static func promotingHeadings(_ blocks: [Block]) -> [Block] {
        blocks.map { block in
            guard case .paragraph(let runs, let style) = block, !runs.isEmpty else { return block }
            let visible = runs.filter { !$0.text.allSatisfy(\.isWhitespace) }
            guard let smallest = visible.map(\.scale).min(), smallest >= 1.5 else { return block }
            let text = runs.map(\.text).joined().trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty, text.count <= 120 else { return block }
            let level = smallest >= 2.5 ? 1 : smallest >= 1.9 ? 2 : 3
            var plain = style
            plain.indent = nil
            // The runs keep their emphasis and links; the size is the heading's now.
            guard runs.plainText == text else { return .heading(text, level: level, style: plain) }
            return .heading(runs.map { run in
                var run = run
                run.scale = 1
                return run
            }, level: level, style: plain)
        }
    }

    /// Maps "kindle:embed:000A?mime=image/jpeg" to the resource path "res/9"; other references stay as they are.
    static func resolve(_ reference: String) -> String {
        embedNumber(reference).map { "res/\($0)" } ?? reference
    }

    /// The resource a "kindle:embed:XXXX" reference names, counted from 0. The number is in base 32, from 1.
    static func embedNumber(_ reference: String) -> Int? {
        guard let range = reference.range(of: "kindle:embed:") else { return nil }
        let digits = reference[range.upperBound...].prefix { $0.isLetter || $0.isNumber }
        guard let value = Int(digits, radix: 32), value > 0 else { return nil }
        return value - 1
    }

    /// The flow a "kindle:flow:XXXX?mime=text/css" reference names.
    static func flowNumber(_ reference: String) -> Int? {
        guard let range = reference.range(of: "kindle:flow:") else { return nil }
        return Int(reference[range.upperBound...].prefix { $0.isLetter || $0.isNumber }, radix: 32)
    }

    static func sheet(_ flow: Int, store: MOBIStore, layout: KF8Layout, styles: StyleSheetCache<Int>) -> StyleSheet? {
        styles.sheet(flow, load: { flow in
            guard layout.flows.indices.contains(flow), flow > 0 else { return nil }
            let data = store.text(layout.flows[flow])
            // A flow that is markup (an SVG image) is no stylesheet.
            guard let first = data.first(where: { !$0.isASCIIWhitespace }), first != UInt8(ascii: "<") else { return nil }
            var sheet = StyleSheet(data: Data(MOBIText.utf8Bytes(data, utf8: store.header.utf8)))
            sheet.resolveFontSources(resolve)
            return sheet
        })
    }

    // MARK: Older books

    /// The chapters of a book without KF8: where its contents point, or else its page breaks.
    private static func olderSources(_ store: MOBIStore, bookTitle: String) -> [Candidate] {
        let length = store.length
        var entries = contents(store)
        if entries.isEmpty { entries = inlineContents(store) }
        entries = entries.filter { $0.position < length }.sorted { $0.position < $1.position }
        var unique: [(position: Int, title: String)] = []
        for entry in entries where unique.last?.position != entry.position { unique.append(entry) }
        if !unique.isEmpty {
            var sources: [Candidate] = []
            if unique[0].position > 0 {
                // The text before the first entry: a cover, a title page. Kept when it shows anything.
                let lead = 0..<unique[0].position
                if let blocks = try? parse(.range(lead), store: store, layout: nil, headStyle: [], styles: StyleSheetCache<Int>()), !blocks.isEmpty {
                    sources.append(Candidate(source: .range(lead), title: bookTitle, weight: lead.count / 3, lead: true))
                }
            }
            for (index, entry) in unique.enumerated() {
                let end = index + 1 < unique.count ? unique[index + 1].position : length
                sources.append(Candidate(source: .range(entry.position..<end), title: entry.title, weight: (end - entry.position) / 3))
            }
            return sources
        }
        // No contents: the text is cut at its page breaks.
        let text = store.wholeText()
        var breaks = [0]
        text.withUnsafeBytes { raw in
            let bytes = raw.bindMemory(to: UInt8.self)
            let marker = Array("<mbp:pagebreak".utf8)
            var index = 0
            while index + marker.count <= bytes.count {
                if bytes[index] == 0x3C, (0..<marker.count).allSatisfy({ bytes[index + $0] | 0x20 == marker[$0] | 0x20 }) {
                    breaks.append(index)
                    index += marker.count
                } else {
                    index += 1
                }
            }
        }
        breaks.append(text.count)
        let headStyle = headStyle(store)
        var sources: [Candidate] = []
        for (start, end) in zip(breaks, breaks.dropFirst()) where end > start {
            let bytes = headStyle + MOBIText.utf8Bytes(text[(text.startIndex + start)..<(text.startIndex + end)], utf8: store.header.utf8)
            let blocks = promotingHeadings(HTMLBlocks.parse(MOBIMarkup.xhtml(bytes), resolve: resolve, link: link))
            let shows = blocks.contains {
                switch $0 {
                case .blank: false
                default: true
                }
            }
            if shows { sources.append(Candidate(source: .blocks(blocks), title: nil, weight: AutoChapters.length(of: blocks))) }
        }
        return sources
    }

    /// Entries of the NCX index: a position in the text and a title.
    private static func contents(_ store: MOBIStore) -> [(position: Int, title: String)] {
        guard let record = store.header.ncxIndex,
              let index = try? MOBIIndex(database: store.database, record: record, decode: { MOBIText.decode($0, utf8: store.header.utf8) })
        else { return [] }
        return index.entries.compactMap { entry in
            guard let position = entry.value(1) else { return nil }
            let title = entry.value(3).flatMap { index.strings[$0] }.map(clean) ?? ""
            return title.isEmpty ? nil : (position, title)
        }
    }

    nonisolated(unsafe) private static let tocGuidePattern = /(?i)<reference\b[^>]*\btype\s*=\s*["']?toc["']?[^>]*>/
    nonisolated(unsafe) private static let fileposPattern = /(?i)filepos\s*=\s*["']?0*(\d+)/
    nonisolated(unsafe) private static let pagebreakPattern = /(?i)<mbp:pagebreak/
    nonisolated(unsafe) private static let tocLinkPattern = /(?is)<a\b[^>]*\bfilepos\s*=\s*["']?0*(\d+)["']?[^>]*>(.*?)<\/a>/
    nonisolated(unsafe) private static let anyTagPattern = /<[^>]*>/
    nonisolated(unsafe) private static let bodyTagPattern = /(?i)<body/
    nonisolated(unsafe) private static let styleElementPattern = /(?is)<style\b[^>]*>.*?<\/style>/

    /// Contents written as a page of links, which the guide of an older book points to:
    /// `<reference type="toc" filepos=…>`, then `<a filepos=…>Title</a>` up to the next page break.
    private static func inlineContents(_ store: MOBIStore) -> [(position: Int, title: String)] {
        let head = MOBIText.decode(store.text(0..<min(store.length, 16_384)), utf8: store.header.utf8)
        guard let guide = head.firstMatch(of: tocGuidePattern),
              let found = String(guide.0).firstMatch(of: fileposPattern), let start = Int(found.1), start < store.length
        else { return [] }
        let text = MOBIText.decode(store.text(start..<min(store.length, start + 65_536)), utf8: store.header.utf8)
        let page = text.firstRange(of: pagebreakPattern).map { String(text[..<$0.lowerBound]) } ?? text
        var entries: [(position: Int, title: String)] = []
        for link in page.matches(of: tocLinkPattern) {
            let title = clean(String(link.2).replacing(anyTagPattern, with: ""))
            guard let position = Int(link.1), !title.isEmpty else { continue }
            entries.append((position, title))
        }
        return entries.count >= 2 ? entries : []
    }

    /// The `<style>` elements before the body of an older book.
    private static func headStyle(_ store: MOBIStore) -> [UInt8] {
        let head = MOBIText.decode(store.text(0..<min(store.length, 32_768)), utf8: store.header.utf8)
        let before = head.firstRange(of: bodyTagPattern).map { String(head[..<$0.lowerBound]) } ?? ""
        let styles = before.matches(of: styleElementPattern).map { String($0.0) }
        return Array(styles.joined().utf8)
    }

    // MARK: Helpers

    /// Picks the first resource record of a KF8 header. In a combined file the images sit before the boundary,
    /// and writers count the number from either part, so the record that looks like a resource wins.
    private static func firstResource(_ header: MOBIHeader, older: MOBIHeader, in database: PalmDatabase) -> Int? {
        var candidates: [Int] = []
        if let relative = header.firstResource {
            candidates.append(relative)
            if header.base > 0 { candidates.append(relative - header.base) }
        }
        if header.base > 0, let earlier = older.firstResource { candidates.append(earlier) }
        candidates = candidates.filter { $0 > 0 && $0 < database.count }
        return candidates.first { MOBIStore.looksLikeResource(database.record($0)) } ?? candidates.first
    }

    private static func firstHeading(_ blocks: [Block]) -> String? {
        for block in blocks.prefix(4) {
            if case .heading(let runs, _, _) = block {
                let title = clean(runs.plainText)
                if !title.isEmpty { return title }
            }
        }
        return nil
    }

    static func clean(_ text: String) -> String {
        let decoded = HTMLEntities.decode(text)
        let normalized = decoded.contains("\u{A0}") ? decoded.replacingOccurrences(of: "\u{A0}", with: " ") : decoded
        return TextTidy.text(normalized)
    }

    /// The language of a Windows locale number.
    static func language(_ locale: Int) -> String? {
        FormatSupport.windowsLanguage(UInt32(bitPattern: Int32(truncatingIfNeeded: locale)))
    }
}

private extension UInt8 {
    var isASCIIWhitespace: Bool { self == 0x20 || self == 0x09 || self == 0x0A || self == 0x0D || self == 0x0C }
}
