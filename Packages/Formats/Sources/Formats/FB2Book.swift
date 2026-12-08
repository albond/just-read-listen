import Foundation
import ReaderCore

/// A FictionBook 2 file, plain or zipped. Parsed in one pass; every section becomes a chapter. A book
/// whose whole text is one long section is cut at its headings or into even parts.
public struct FB2Book: BookContent {
    public let metadata: BookMetadata
    public let chapters: [ChapterInfo]
    /// The chapters' blocks and the pictures, packed into a mapped file: a chapter is unpacked when asked for.
    private let pack: Data
    private let index: PackIndex

    nonisolated(unsafe) static let extensionPattern = /(?i)\.(fb2\.zip|fbz|fb2)$/

    public init(url: URL, zipped: Bool, options: OpenOptions = OpenOptions(), context: OpenContext = OpenContext()) throws {
        let file = try Data(contentsOf: url, options: .mappedIfSafe)
        let fallbackTitle = context.fileName(of: url).replacing(Self.extensionPattern, with: "")
        // What the file was read into is kept by its contents and the options, so opening the book again parses nothing.
        let key = ChapterIndexCache.disabled ? nil
            : ChapterIndexCache.key(file, kind: "fb2", options: options, extra: "\(zipped)|\(fallbackTitle)")
        let place = key.flatMap { ChapterIndexCache.url($0, suffix: ".pack") }
        if let place, let book = Self.cached(at: place) {
            self = book
            return
        }
        var data = file
        if zipped {
            let archive = try ZipArchive(data: data)
            guard let name = archive.names.first(where: { $0.lowercased().hasSuffix(".fb2") }) ?? archive.names.first
            else { throw FormatError.missingEntry("*.fb2") }
            data = try archive.read(name)
        }
        try self.init(data: data, fallbackTitle: fallbackTitle, options: options, keepingAt: place)
    }

    /// `options.split` cuts every chapter by that rule; left out, only a book of one long chapter is cut.
    public init(data: Data, fallbackTitle: String, options: OpenOptions = OpenOptions()) throws {
        try self.init(data: data, fallbackTitle: fallbackTitle, options: options, keepingAt: nil)
    }

    private init(metadata: BookMetadata, chapters: [ChapterInfo], pack: Data, index: PackIndex) {
        self.metadata = metadata
        self.chapters = chapters
        self.pack = pack
        self.index = index
    }

    /// Parses the whole file once and packs what it holds; `keepingAt` keeps the pack there for the next opening.
    private init(data: Data, fallbackTitle: String, options: OpenOptions, keepingAt place: URL?) throws {
        let parsed = try Self.parse(data: data, fallbackTitle: fallbackTitle, options: options)
        var writer = PackWriter()
        var index = PackIndex(title: parsed.metadata.title, author: parsed.metadata.author, language: parsed.metadata.language,
                              identifiers: parsed.metadata.identifiers, series: parsed.metadata.series,
                              seriesIndex: parsed.metadata.seriesIndex, titleFromFile: parsed.metadata.titleFromFile,
                              coverID: parsed.coverID, chapters: [], binaries: [:])
        for (number, piece) in parsed.pieces.enumerated() {
            index.chapters.append(PackIndex.Entry(title: piece.title, automatic: piece.automatic, madeUpTitle: piece.madeUpTitle,
                                                  weight: parsed.weights[number], range: writer.add(blocks: piece.blocks)))
        }
        for (id, bytes) in parsed.binaries { index.binaries[id] = writer.add(bytes: bytes) }
        // The index goes last, then its length, so the pack is written in one pass.
        let header = (try? JSONEncoder().encode(index)) ?? Data()
        _ = writer.add(bytes: header)
        var length = UInt64(header.count).littleEndian
        _ = writer.add(bytes: withUnsafeBytes(of: &length) { Array($0) } + Self.magic)
        let pack = writer.finish(keepingAt: place)
        if place != nil { ChapterIndexCache.prune() }
        var metadata = parsed.metadata
        if let cover = index.binaries[parsed.coverID], cover.upperBound <= pack.count { metadata.cover = pack.subdata(in: cover) }
        self.init(metadata: metadata, chapters: index.infos, pack: pack, index: index)
    }

    /// Ends every pack, after the length of its index.
    private static let magic = Array("JRLFB2P2".utf8)

    /// A book from a pack kept from an earlier opening; nil when there is none or it is broken.
    private static func cached(at url: URL) -> FB2Book? {
        guard let pack = try? Data(contentsOf: url, options: .alwaysMapped), pack.count >= 16,
              Array(pack.suffix(8)) == magic else { return nil }
        var length: UInt64 = 0
        withUnsafeMutableBytes(of: &length) { $0.copyBytes(from: pack[(pack.count - 16)..<(pack.count - 8)]) }
        guard let size = Int(exactly: UInt64(littleEndian: length)), size >= 0, size > 0, size <= pack.count - 16 else { return nil }
        guard let index = try? JSONDecoder().decode(PackIndex.self, from: pack.subdata(in: (pack.count - 16 - size)..<(pack.count - 16))),
              index.chapters.allSatisfy({ $0.range.lowerBound >= 0 && $0.range.upperBound <= pack.count }),
              index.binaries.values.allSatisfy({ $0.lowerBound >= 0 && $0.upperBound <= pack.count }) else { return nil }
        ChapterIndexCache.touch(url)
        let cover = index.binaries[index.coverID].map { pack.subdata(in: $0) }
        let metadata = BookMetadata(title: index.title, author: index.author, language: index.language, cover: cover,
                                    identifiers: index.identifiers, series: index.series, seriesIndex: index.seriesIndex,
                                    titleFromFile: index.titleFromFile)
        return FB2Book(metadata: metadata, chapters: index.infos, pack: pack, index: index)
    }

    /// Where the chapters and pictures are in a pack, and what the book says about itself.
    struct PackIndex: Codable, Sendable {
        struct Entry: Codable, Sendable {
            var title: String
            var automatic: Bool
            var madeUpTitle: Bool
            var weight: Int
            var range: Range<Int>
        }

        var title: String
        var author: String
        var language: String?
        var identifiers: [String]
        var series: String?
        var seriesIndex: Double?
        var titleFromFile: Bool
        var coverID: String
        var chapters: [Entry]
        var binaries: [String: Range<Int>]

        var infos: [ChapterInfo] {
            chapters.enumerated().map {
                ChapterInfo(index: $0.offset, title: $0.element.title, automatic: $0.element.automatic,
                            madeUpTitle: $0.element.madeUpTitle, weight: $0.element.weight)
            }
        }
    }

    /// What one reading of the whole file gives.
    struct Parsed {
        var metadata: BookMetadata
        var pieces: [Piece]
        var weights: [Int]
        var binaries: [String: Data]
        var coverID: String
    }

    /// Reads the whole file and cuts it into chapters, as FictionBook has always been read.
    static func parse(data: Data, fallbackTitle: String, options: OpenOptions) throws -> Parsed {
        var handler = Handler()
        let parser = XMLParser(data: data)
        parser.delegate = handler
        var wellFormed = parser.parse()
        if !wellFormed, options.mendsMarkup ?? false {
            // Not well-formed: the strict pass stopped at the first mistake. The file is mended and read again,
            // and the reading that got further is kept.
            let mended = Handler()
            if let fixed = FB2Repair.mend(data) {
                let again = XMLParser(data: fixed)
                again.delegate = mended
                let mendedWhole = again.parse()
                if mendedWhole || mended.chapters.count > handler.chapters.count {
                    handler = mended
                    wellFormed = mendedWhole
                }
            }
        }
        guard wellFormed || !handler.chapters.isEmpty else { throw FormatError.unreadableText }
        handler.closeChapter()
        var kept = handler.chapters.filter { chapter in
            chapter.blocks.contains {
                switch $0 {
                case .heading, .blank: false
                default: true
                }
            }
        }
        // Links to ids the file does not hold are plain text (a note section with nothing but its number is not kept).
        if kept.contains(where: { DocumentSupport.hasInsideLinks($0.blocks) }) {
            var linked = DocumentSupport.droppingDeadLinks(kept.flatMap(\.blocks))[...]
            for index in kept.indices {
                let count = kept[index].blocks.count
                kept[index].blocks = Array(linked.prefix(count))
                linked = linked.dropFirst(count)
            }
        }
        guard !kept.isEmpty else { throw FormatError.unreadableText }
        let bookTitle = handler.title.isEmpty ? fallbackTitle : handler.title
        var pieces: [Piece] = []
        var counter = 0
        let whole = AutoChapters.alone(kept.map { AutoChapters.length(of: $0.blocks) })
        for (index, chapter) in kept.enumerated() {
            let lead = chapter.title.isEmpty ? (index == 0 ? bookTitle : "Section \(index + 1)") : chapter.title
            if let parts = AutoChapters.split(chapter.blocks, rule: options.split, alone: index == whole, lead: lead,
                                              ownLead: !chapter.title.isEmpty, joins: options.joinsHeadingLines ?? false,
                                              byLanguage: options.headingsByLanguage, language: handler.language.isEmpty ? nil : handler.language,
                                              counter: &counter) {
                pieces += parts
            } else if chapter.title.isEmpty {
                pieces.append(Piece(title: "Section \(index + 1)", blocks: chapter.blocks, automatic: true))
            } else {
                pieces.append(Piece(title: chapter.title, blocks: chapter.blocks, automatic: false))
            }
        }
        var decoded: [String: Data] = [:]
        for (id, text) in handler.binaries {
            decoded[id] = Data(base64Encoded: text, options: .ignoreUnknownCharacters)
        }
        let metadata = BookMetadata(title: bookTitle,
                                author: handler.authors.joined(separator: ", "),
                                language: handler.language.isEmpty ? nil : handler.language,
                                cover: decoded[handler.coverID],
                                identifiers: BookIdentifier.normalised(handler.identifiers),
                                series: handler.series,
                                seriesIndex: handler.seriesIndex,
                                titleFromFile: handler.title.isEmpty)
        return Parsed(metadata: metadata, pieces: pieces, weights: pieces.map { AutoChapters.length(of: $0.blocks) },
                      binaries: decoded, coverID: handler.coverID)
    }

    public func blocks(inChapter index: Int) throws -> [Block] {
        guard self.index.chapters.indices.contains(index) else { return [] }
        let range = self.index.chapters[index].range
        guard range.lowerBound >= 0, range.upperBound <= pack.count else { throw FormatError.unreadableText }
        return try pack.withUnsafeBytes { try BlockCodec.decode(UnsafeRawBufferPointer(rebasing: $0[range])) }
    }

    public func resource(at path: String) -> Data? {
        guard let range = index.binaries[path], range.lowerBound >= 0, range.upperBound <= pack.count else { return nil }
        return pack.subdata(in: range)
    }

    struct Chapter {
        var title = ""
        var blocks: [Block] = []
    }

    final class Handler: NSObject, XMLParserDelegate {
        var title = ""
        var authors: [String] = []
        var language = ""
        var coverID = ""
        /// The document's id, its ISBN and the address it was taken from, as written.
        var identifiers: [String] = []
        /// The author's series from `title-info`: the first, outermost `<sequence>`.
        var series: String?
        var seriesIndex: Double?
        var chapters: [Chapter] = []
        var binaries: [String: String] = [:]

        /// What the paragraph being read is, beyond the containers around it.
        private enum Line { case plain, verse, signature }

        private var path: [String] = []
        private var current = Chapter()
        private var runs: [TextRun] = []
        private var text = ""
        private var bold = 0
        private var italic = 0
        private var superscript = 0
        private var `subscript` = 0
        private var code = 0
        private var strike = 0
        private var epigraph = 0
        private var cite = 0
        private var sectionDepth = 0
        private var stanzas = 0
        /// Verse lines already written in the stanza being read.
        private var verses = 0
        private var cells = 0
        /// Tables of the chapter so far, and the place of the row being read (`header` once it has a `th` cell).
        private var tables = 0
        private var row: TableCell?
        private var line = Line.plain
        private var titleDepth = 0
        private var titleParts: [[TextRun]] = []
        /// The language the file gives each open element (its own `xml:lang` or its parent's), and that of the
        /// paragraph and the title being read.
        private var languages: [String?] = []
        private var paragraphLanguage: String?
        private var titleLanguage: String?
        /// Where the `<a>` being read leads, and whether it is a note reference.
        private var link: Link?
        private var noteLink = false
        /// Ids of elements whose text has not started yet: they go on the next block.
        private var anchors: [String] = []
        /// Inside the notes body (`<body name="notes">`): the id of the note being read and the depth of its section.
        private var inNotes = false
        private var note: (id: String, depth: Int)?
        private var binaryID: String?
        private var authorParts: [String] = []
        private var inBody = false

        private var inTitleInfo: Bool { path.contains("title-info") }

        func closeChapter() {
            current.blocks = current.blocks.withoutStrayBlanks(nearHeadings: false)
            if !current.blocks.isEmpty { chapters.append(current) }
            current = Chapter()
            tables = 0
        }

        /// The format has no stylesheet: where a paragraph sits says what it is. Epigraphs, quotations and their
        /// authors are told by their role, and the reader sets them.
        private var blockStyle: BlockStyle {
            var style = BlockStyle.plain
            switch line {
            case .plain: break
            case .verse:
                style.left.em += 2.5
                style.indent = 0
                style.top = 0
                style.bottom = 0
                style.continues = verses > 0
                style.verse = true
            case .signature: style.role = .signature
            }
            if style.role == nil, epigraph + cite > 0 { style.role = .quote(depth: epigraph + cite) }
            style.table = row
            style.language = paragraphLanguage
            return style
        }

        /// Adds a block to the chapter, with the ids waiting for it and, in a note, the note's id.
        private func add(_ block: Block) {
            switch block {
            case .paragraph(let runs, var style):
                mark(&style)
                current.blocks.append(.paragraph(runs, style: style))
            case .heading(let runs, let level, var style):
                mark(&style)
                current.blocks.append(.heading(runs, level: level, style: style))
            case .image, .separator, .blank:
                current.blocks.append(block)
            }
        }

        private func mark(_ style: inout BlockStyle) {
            if !anchors.isEmpty {
                style.anchors += anchors
                anchors = []
            }
            if let note { style.role = .noteBody(id: note.id) }
        }

        private func flushParagraph() {
            let tidy = TextTidy.runs(runs)
            runs = []
            guard !tidy.isEmpty else { return }
            if titleDepth > 0 { titleParts.append(tidy) } else { add(.paragraph(tidy, style: blockStyle)) }
            if line == .verse, titleDepth == 0 { verses += 1 }
        }

        /// The target of an `<a>`, whatever prefix the file gave the XLink namespace.
        private static func href(_ attributes: [String: String]) -> String? {
            attributes["l:href"] ?? attributes["xlink:href"] ?? attributes["href"]
                ?? attributes.first(where: { $0.key.hasSuffix(":href") })?.value
        }

        func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?, attributes: [String: String]) {
            path.append(name)
            languages.append(attributes["xml:lang"].flatMap { $0.isEmpty ? nil : $0 } ?? languages.last ?? nil)
            text = ""
            if name == "binary" { binaryID = attributes["id"]; return }
            if name == "image" {
                let reference = (attributes["l:href"] ?? attributes["xlink:href"] ?? attributes["href"] ?? "").trimmingCharacters(in: ["#"])
                if path.contains("coverpage") { coverID = reference }
                else if inBody, !reference.isEmpty { flushParagraph(); add(.image(reference)) }
                return
            }
            guard inBody || name == "body" else {
                if name == "author", inTitleInfo { authorParts = [] }
                // `publish-info` has the publisher's series; only `title-info` has the author's.
                if name == "sequence", inTitleInfo, series == nil,
                   let named = attributes["name"]?.trimmingCharacters(in: .whitespacesAndNewlines), !named.isEmpty {
                    series = named
                    seriesIndex = BookMetadata.seriesIndex(attributes["number"])
                }
                return
            }
            if let id = attributes["id"], !id.isEmpty { anchors.append(id) }
            switch name {
            case "body":
                inBody = true
                closeChapter()
                sectionDepth = 0
                if let bodyName = attributes["name"], !bodyName.isEmpty { current.title = bodyName.capitalized }
                inNotes = ["notes", "comments", "footnotes"].contains(attributes["name"]?.lowercased() ?? "")
            case "section":
                flushParagraph()
                sectionDepth += 1
                if inNotes, note == nil, let id = attributes["id"], !id.isEmpty { note = (id, sectionDepth) }
                // A section that so far holds only headings is a part title: keep it with the first chapter.
                let hasText = current.blocks.contains {
                    switch $0 {
                    case .paragraph, .image: true
                    default: false
                    }
                }
                if hasText { closeChapter() }
            case "title", "subtitle":
                flushParagraph()
                titleDepth += 1
                titleParts = []
                titleLanguage = languages.last ?? nil
            case "p":
                flushParagraph()
                paragraphLanguage = languages.last ?? nil
            case "v":
                flushParagraph()
                line = .verse
                paragraphLanguage = languages.last ?? nil
            case "text-author":
                flushParagraph()
                line = .signature
                paragraphLanguage = languages.last ?? nil
            case "poem":
                flushParagraph()
                stanzas = 0
                verses = 0
            case "stanza":
                flushParagraph()
                if stanzas > 0 { add(.blank) }
                stanzas += 1
                verses = 0
            case "epigraph":
                flushParagraph()
                epigraph += 1
            case "cite":
                flushParagraph()
                cite += 1
            case "table":
                flushParagraph()
                row = TableCell(table: tables, row: -1, column: -1)
                tables += 1
            case "tr":
                flushParagraph()
                cells = 0
                // A whole row is one paragraph, its cells parted by marks the reader made.
                row = TableCell(table: row?.table ?? tables, row: (row?.row ?? -1) + 1, column: -1)
                paragraphLanguage = languages.last ?? nil
            case "td", "th":
                if cells > 0 { runs.append(DocumentSupport.run(" | ", role: .cellBreak)) }
                cells += 1
                if name == "th" { row?.header = true }
            case "empty-line":
                flushParagraph()
                if titleDepth == 0 { add(.blank) }
            case "a":
                noteLink = attributes["type"] == "note"
                link = Self.href(attributes).flatMap { noteLink ? .note(id: $0) : DocumentSupport.link($0) }
            case "strikethrough": strike += 1
            case "strong": bold += 1
            case "emphasis": italic += 1
            case "sup": superscript += 1
            case "sub": `subscript` += 1
            case "code": code += 1
            default: break
            }
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) {
            if binaryID != nil || !inBody { text += string; return }
            let raised = superscript > 0 ? 1 : `subscript` > 0 ? -1 : 0
            var run = TextRun(string, bold: bold > 0, italic: italic > 0, scale: raised == 0 ? 1 : 0.75,
                              family: code > 0 ? ["monospace"] : [], raised: raised)
            run.strike = strike > 0
            run.code = code > 0
            run.link = link
            if noteLink { run.role = .noteRef }
            // Only a language other than the paragraph's is the run's.
            run.language = DocumentSupport.language(languages.last ?? nil, around: titleDepth > 0 ? titleLanguage : paragraphLanguage)
            runs.append(run)
        }

        func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
            defer {
                if path.last == name {
                    path.removeLast()
                    languages.removeLast()
                }
            }
            let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if name == "binary" {
                if let id = binaryID { binaries[id] = text }
                binaryID = nil
                text = ""
                return
            }
            if !inBody {
                if inTitleInfo {
                    switch name {
                    case "book-title": if !value.isEmpty { title = value }
                    case "lang": language = value
                    case "first-name", "middle-name", "last-name", "nickname":
                        if path.contains("author"), !value.isEmpty { authorParts.append(value) }
                    case "author":
                        let full = authorParts.joined(separator: " ")
                        if !full.isEmpty { authors.append(full) }
                    default: break
                    }
                }
                // Only the book's own numbers count: an `id` inside `document-info/author` names the person who
                // made the file, the same on every book they made.
                let parent = path.count > 1 ? path[path.count - 2] : ""
                if parent == "document-info", name == "id" || name == "src-url", !value.isEmpty {
                    identifiers.append(value)
                } else if parent == "publish-info", name == "isbn", !value.isEmpty {
                    identifiers.append(value.lowercased().hasPrefix("isbn") ? value : "isbn:" + value)
                }
                text = ""
                return
            }
            switch name {
            case "body":
                flushParagraph()
                closeChapter()
                inBody = false
                inNotes = false
                note = nil
            case "section":
                flushParagraph()
                if note?.depth == sectionDepth { note = nil }
                sectionDepth = max(0, sectionDepth - 1)
            case "p", "tr", "stanza": flushParagraph()
            case "table":
                flushParagraph()
                row = nil
            case "a":
                link = nil
                noteLink = false
            case "strikethrough": strike = max(0, strike - 1)
            case "v", "text-author":
                flushParagraph()
                line = .plain
            case "poem":
                flushParagraph()
                add(.blank)
            case "epigraph":
                flushParagraph()
                epigraph = max(0, epigraph - 1)
            case "cite":
                flushParagraph()
                cite = max(0, cite - 1)
            case "title", "subtitle":
                flushParagraph()
                titleDepth = max(0, titleDepth - 1)
                // The lines of a title become one heading, joined by ". " the reader made.
                var runs: [TextRun] = []
                for part in titleParts {
                    if !runs.isEmpty { runs.append(DocumentSupport.run(". ", role: .generated)) }
                    runs += part
                }
                titleParts = []
                guard !runs.isEmpty else { break }
                let heading = runs.plainText
                var style = BlockStyle.plain
                style.language = titleLanguage
                let parent = path.count > 1 ? path[path.count - 2] : ""
                if name == "subtitle" {
                    style.align = .center
                    add(.heading(runs, level: 4, style: style))
                } else if parent == "section" || parent == "body" {
                    // The book's own title is the largest; a chapter inside a part is one step below the part.
                    add(.heading(runs, level: parent == "body" ? 1 : min(4, sectionDepth + 1), style: style))
                    if current.title.isEmpty || !current.blocks.contains(where: { if case .paragraph = $0 { true } else { false } }) {
                        current.title = heading
                    }
                } else {
                    // The title of a poem or a quotation is not a chapter.
                    add(.heading(runs, level: 4, style: style))
                }
            case "strong": bold = max(0, bold - 1)
            case "emphasis": italic = max(0, italic - 1)
            case "sup": superscript = max(0, superscript - 1)
            case "sub": `subscript` = max(0, `subscript` - 1)
            case "code": code = max(0, code - 1)
            default: break
            }
        }
    }
}

/// Cleans the text of a paragraph the same way for every format.
enum TextTidy {
    /// Whitespace that means nothing at either end of a paragraph: spaces, tabs, line breaks, no-break and
    /// full-width spaces, a stray byte-order mark.
    static func isEdgeSpace(_ scalar: Unicode.Scalar) -> Bool {
        scalar.properties.isWhitespace || scalar == "\u{FEFF}"
    }

    /// Drops whitespace of every kind at both ends, makes each run of spaces, tabs and line breaks one space,
    /// and joins neighbours that look the same. No-break spaces and soft hyphens inside the text are kept.
    static func runs(_ runs: [TextRun]) -> [TextRun] {
        var result: [TextRun] = []
        var started = false
        var afterSpace = false
        var bytes: [UInt8] = []
        for run in runs {
            var text = run.text.unicodeScalars[...]
            if !started {
                guard let first = text.firstIndex(where: { !isEdgeSpace($0) }) else { continue }
                text = text[first...]
                started = true
            }
            // Spaces, tabs and line breaks are single bytes that no other character's bytes contain: the text is
            // collapsed byte by byte, and what is left is still whole characters.
            bytes.removeAll(keepingCapacity: true)
            for byte in Substring(text).utf8 {
                if byte == 0x20 || byte == 0x09 || byte == 0x0A || byte == 0x0D {
                    if !afterSpace { bytes.append(0x20) }
                    afterSpace = true
                } else {
                    bytes.append(byte)
                    afterSpace = false
                }
            }
            guard !bytes.isEmpty else { continue }
            let kept = String(decoding: bytes, as: UTF8.self)
            if let last = result.indices.last, result[last].sameStyle(as: run) {
                result[last].text += kept
            } else {
                var copy = run
                copy.text = kept
                result.append(copy)
            }
        }
        while var last = result.popLast() {
            var scalars = last.text.unicodeScalars
            while let scalar = scalars.last, isEdgeSpace(scalar) { scalars.removeLast() }
            guard !scalars.isEmpty else { continue }
            last.text = String(scalars)
            result.append(last)
            break
        }
        return result
    }

    static func text(_ text: some StringProtocol) -> String {
        runs([TextRun(String(text))]).first?.text ?? ""
    }
}

extension Array where Element == Block {
    /// Keeps a blank line only where it separates two pieces of text: never two in a row, none at either end
    /// of the chapter or beside an image, and none beside a heading when `nearHeadings` is true.
    func withoutStrayBlanks(nearHeadings: Bool) -> [Block] {
        func repels(_ block: Block) -> Bool {
            switch block {
            case .blank, .image: true
            case .heading: nearHeadings
            default: false
            }
        }
        var result: [Block] = []
        result.reserveCapacity(count)
        for block in self {
            if block == .blank {
                if let last = result.last, !repels(last) { result.append(block) }
            } else {
                if result.last == .blank, repels(block) { result.removeLast() }
                result.append(block)
            }
        }
        if result.last == .blank { result.removeLast() }
        return result
    }
}
