import Foundation
import ReaderCore

/// An OpenDocument text (`.odt`, and the flat `.fodt`). `content.xml` is read with the styles of
/// `styles.xml` and its own automatic styles: headings by outline level, bold, italic, underline and raised
/// text, alignment and first-line indents, numbered and bulleted lists, tables as one paragraph per row,
/// images, footnotes and endnotes after the text. Title and author come from `meta.xml`, the cover from the
/// document's thumbnail.
public struct ODTBook: BookContent {
    public let metadata: BookMetadata
    public let chapters: [ChapterInfo]
    private let parts: DocumentSupport.Parts
    private let archive: ZipArchive?

    public init(url: URL, options: OpenOptions = OpenOptions(), context: OpenContext = OpenContext()) throws {
        try self.init(data: Data(contentsOf: url, options: .mappedIfSafe), fallbackTitle: context.stem(of: url),
                      options: options)
    }

    public init(data: Data, fallbackTitle: String, options: OpenOptions = OpenOptions()) throws {
        let reader = ODF.Reader()
        var meta = ODF.Meta()
        var cover: Data?
        if data.starts(with: [0x50, 0x4B]) {
            let archive = try ZipArchive(data: data)
            self.archive = archive
            guard archive.contains("content.xml") else { throw FormatError.missingEntry("content.xml") }
            if let styles = try? archive.read("styles.xml") { reader.read(styles) }
            reader.read(try archive.read("content.xml"))
            if let data = try? archive.read("meta.xml") { meta = ODF.Meta(data: data) }
            cover = ["Thumbnails/thumbnail.png", "Thumbnails/thumbnail.jpg"].lazy.compactMap { try? archive.read($0) }.first
        } else {
            // A flat document: meta, styles and text in one XML file.
            archive = nil
            reader.read(data)
            meta = ODF.Meta(data: data)
        }
        guard reader.sawBody else { throw FormatError.unreadableText }
        var noteBlocks: [Block] = []
        for note in reader.notes {
            var blocks = note.blocks
            OOXML.prefix(&blocks, with: note.citation + ".\u{A0}")
            noteBlocks += DocumentSupport.markingNote(blocks, id: note.id)
        }
        let blocks = DocumentSupport.appendingNotes(noteBlocks, to: reader.blocks)
        if cover == nil, let archive, let first = blocks.first(where: { if case .image = $0 { true } else { !$0.plainText.isEmpty } }),
           case .image(let picture) = first {
            cover = try? archive.read(picture.path)
        }
        metadata = DocumentSupport.metadata(title: meta.title, author: meta.creator, language: meta.language, cover: cover,
                                            fileName: fallbackTitle, identifiers: meta.identifier.map { [$0] } ?? [])
        parts = try DocumentSupport.parts(of: blocks, title: metadata.title, options: options)
        chapters = parts.chapters
    }

    public func blocks(inChapter index: Int) throws -> [Block] { try parts.blocks(index) }

    public func resource(at path: String) -> Data? { try? archive?.read(path) }
}

/// OpenDocument parts.
enum ODF {
    /// `meta.xml`, or the meta of a flat document.
    struct Meta {
        var title: String?
        var creator: String?
        var language: String?
        var identifier: String?

        init() {}

        init(data: Data) {
            let reader = OOXML.TextCollector(names: ["title", "creator", "initial-creator", "language", "identifier"])
            reader.parse(data)
            title = reader.texts["title"]
            creator = reader.texts["creator"] ?? reader.texts["initial-creator"]
            language = reader.texts["language"]
            identifier = reader.texts["identifier"]
        }
    }

    struct Style {
        var parent: String?
        var family = ""
        var displayName = ""
        var bold: Bool?
        var italic: Bool?
        var underline: Bool?
        var raised: Int?
        var strike: Bool?
        var smallCaps: Bool?
        /// `fo:language` with `fo:country`, as a BCP 47 tag.
        var language: String?
        var align: TextAlign?
        var indent: Double?
        /// `style:writing-mode` of a paragraph style.
        var direction: TextDirection?
        var outline: Int?
        var listStyle: String?
    }

    struct ListLevel {
        var bullet: String?
        var format = "1"
        var prefix = ""
        var suffix = "."
        var start = 1
        var displayLevels = 1
    }

    struct Note {
        /// What the reference links to with a "#" before it, and what the body is marked with.
        var id: String
        var citation: String
        var blocks: [Block]
    }

    /// Converts an OpenDocument length ("0.5in", "1.27cm", "12pt") to ems of a 12-point font.
    static func ems(_ length: String?) -> Double? {
        guard let length else { return nil }
        let text = length.trimmingCharacters(in: .whitespaces).lowercased()
        let number = text.prefix { $0.isNumber || $0 == "." || $0 == "-" }
        guard let value = Double(number) else { return nil }
        let points: Double
        switch text.dropFirst(number.count) {
        case "in": points = value * 72
        case "cm": points = value * 72 / 2.54
        case "mm": points = value * 72 / 25.4
        case "pt": points = value
        case "pc": points = value * 12
        case "px": points = value * 0.75
        case "em": points = value * 12
        default: return nil
        }
        return (points / 12 * 100).rounded() / 100
    }

    /// Reads styles and text. Fed `styles.xml` first and `content.xml` after, or a flat document.
    final class Reader: NSObject, XMLParserDelegate {
        private(set) var blocks: [Block] = []
        private(set) var notes: [Note] = []
        private(set) var sawBody = false

        private var styles: [String: Style] = [:]
        private var resolved: [String: Style] = [:]
        private var listStyles: [String: [Int: ListLevel]] = [:]

        // Style definitions being read.
        private var definingStyle: (name: String, style: Style)?
        /// The language of the document's default paragraph style, which no paragraph or run repeats.
        private var defaultLanguage: String?
        private var definingDefault = false
        private var definingList: String?
        private var definingLevel: (level: Int, value: ListLevel)?

        // Text being read.
        private struct Paragraph {
            var style: String?
            var heading: Int?
            var runs: [TextRun] = []
            /// Bookmarks that start before the paragraph's first word.
            var anchors: [String] = []
            var continues = false
        }
        private var inBody = false
        private var paragraphs: [Paragraph] = []
        private var spans: [String?] = []
        private var skipDepth = 0
        private var lists: [(style: String?, item: Bool)] = []
        private var listCounters: [String: [Int: Int]] = [:]
        /// The list item whose first paragraph still waits for its marker.
        private var pendingMarker: String?
        private var tableDepth = 0
        private var row: [TextRun] = []
        private var cellHasText = false
        /// Tables read so far, the place of the row being read, the bookmarks of its cells and the depth inside
        /// `table:table-header-rows`.
        private var tables = 0
        private var rowCell: TableCell?
        private var rowAnchors: [String] = []
        private var headerRows = 0
        /// Where the `text:a` being read leads.
        private var link: Link?
        /// Bookmarks that start outside any paragraph, for the next block; one that starts inside a line, for the next run.
        private var anchors: [String] = []
        private var runAnchor: String?
        private var noteDepth = 0
        private var noteID = ""
        private var noteCitation = ""
        private var inCitation = false
        private var noteBlocks: [Block] = []
        private var frameHasImage = false

        func read(_ data: Data) {
            let parser = XMLParser(data: data)
            parser.delegate = self
            parser.parse()
        }

        private static let skipped: Set<String> = ["text:tracked-changes", "office:annotation", "text:table-of-content",
                                                    "text:alphabetical-index", "text:illustration-index", "text:bibliography",
                                                    "text:index-title", "office:annotation-end", "draw:object-ole",
                                                    "office:binary-data", "text:note-citation_skip", "svg:desc", "svg:title"]

        func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?,
                    attributes: [String: String]) {
            if skipDepth > 0 { skipDepth += 1; return }
            if Self.skipped.contains(name) { skipDepth = 1; return }
            switch name {
            // Styles.
            case "style:style":
                var style = Style()
                style.parent = attributes["style:parent-style-name"]
                style.family = attributes["style:family"] ?? ""
                style.displayName = attributes["style:display-name"] ?? attributes["style:name"] ?? ""
                style.outline = attributes["style:default-outline-level"].flatMap { Int($0) }
                style.listStyle = attributes["style:list-style-name"]
                definingStyle = (attributes["style:name"] ?? "", style)
            case "style:default-style":
                // Only its language is kept: the look it gives is left to the reader's own settings, as before.
                definingDefault = attributes["style:family"] == "paragraph"
                if definingDefault { definingStyle = ("", Style()) }
            case "style:text-properties":
                guard definingStyle != nil else { break }
                if let weight = attributes["fo:font-weight"] { definingStyle?.style.bold = weight == "bold" || (Int(weight) ?? 400) >= 600 }
                if let style = attributes["fo:font-style"] { definingStyle?.style.italic = style == "italic" || style == "oblique" }
                if let line = attributes["style:text-underline-style"] { definingStyle?.style.underline = line != "none" }
                if let line = attributes["style:text-line-through-style"] { definingStyle?.style.strike = line != "none" }
                if let decoration = attributes["fo:text-decoration"], decoration.contains("line-through") { definingStyle?.style.strike = true }
                if let variant = attributes["fo:font-variant"] { definingStyle?.style.smallCaps = variant == "small-caps" }
                if let language = attributes["fo:language"], !["none", "zxx", ""].contains(language) {
                    let country = attributes["fo:country"].flatMap { ["none", ""].contains($0) ? nil : $0 }
                    definingStyle?.style.language = country.map { language + "-" + $0 } ?? language
                }
                if let position = attributes["style:text-position"] {
                    let first = position.split(separator: " ").first.map(String.init) ?? ""
                    if first == "super" { definingStyle?.style.raised = 1 }
                    else if first == "sub" { definingStyle?.style.raised = -1 }
                    else if let percent = Double(first.replacingOccurrences(of: "%", with: "")) {
                        definingStyle?.style.raised = percent > 0 ? 1 : percent < 0 ? -1 : 0
                    }
                }
            case "style:paragraph-properties":
                guard definingStyle != nil else { break }
                switch attributes["fo:text-align"] {
                case "center": definingStyle?.style.align = .center
                case "end", "right": definingStyle?.style.align = .right
                case "justify": definingStyle?.style.align = .justify
                case "start", "left": definingStyle?.style.align = .left
                default: break
                }
                if let indent = ODF.ems(attributes["fo:text-indent"]) { definingStyle?.style.indent = indent }
                switch attributes["style:writing-mode"] {
                case "rl-tb", "rl": definingStyle?.style.direction = .rtl
                case "lr-tb", "lr": definingStyle?.style.direction = .ltr
                default: break
                }
            case "text:list-style":
                definingList = attributes["style:name"]
                if let list = definingList, listStyles[list] == nil { listStyles[list] = [:] }
            case "text:list-level-style-number", "text:list-level-style-bullet", "text:list-level-style-image":
                guard definingList != nil else { break }
                var level = ListLevel()
                if name == "text:list-level-style-bullet" { level.bullet = DocumentSupport.bullet(attributes["text:bullet-char"] ?? "\u{2022}") }
                if name == "text:list-level-style-image" { level.bullet = "\u{2022}" }
                level.format = attributes["style:num-format"] ?? "1"
                level.prefix = attributes["style:num-prefix"] ?? ""
                level.suffix = attributes["style:num-suffix"] ?? ""
                level.start = attributes["text:start-value"].flatMap { Int($0) } ?? 1
                level.displayLevels = attributes["text:display-levels"].flatMap { Int($0) } ?? 1
                definingLevel = (attributes["text:level"].flatMap { Int($0) } ?? 1, level)

            // Text.
            case "office:text":
                inBody = true
                sawBody = true
            case "text:p", "text:h":
                guard inBody else { break }
                var paragraph = Paragraph(style: attributes["text:style-name"])
                if name == "text:h" {
                    paragraph.heading = attributes["text:outline-level"].flatMap { Int($0) }
                        ?? style(paragraph.style)?.outline ?? 1
                }
                paragraphs.append(paragraph)
                spans.append(nil)
            case "text:span":
                spans.append(attributes["text:style-name"])
            case "text:a":
                spans.append(attributes["text:style-name"])
                link = attributes["xlink:href"].flatMap(DocumentSupport.link)
            case "text:bookmark", "text:bookmark-start":
                guard inBody, let name = attributes["text:name"], !name.isEmpty else { break }
                if let paragraph = paragraphs.last, paragraph.runs.contains(where: { !$0.text.allSatisfy(\.isWhitespace) }) {
                    runAnchor = name
                } else if !paragraphs.isEmpty {
                    paragraphs[paragraphs.count - 1].anchors.append(name)
                } else {
                    anchors.append(name)
                }
            case "text:s":
                let count = min(max(1, attributes["text:c"].flatMap { Int($0) } ?? 1), 1024)
                append(" " + String(repeating: "\u{A0}", count: count - 1))
            case "text:tab":
                append("\t")
            case "text:line-break":
                lineBreak()
            case "text:list":
                let inherited = lists.last?.style
                let style = attributes["text:style-name"] ?? inherited ?? paragraphs.last.flatMap { self.style($0.style)?.listStyle }
                if lists.isEmpty, let style, attributes["text:continue-numbering"] != "true", attributes["text:continue-list"] == nil {
                    listCounters[style] = nil
                }
                lists.append((style, false))
            case "text:list-item", "text:list-header":
                guard !lists.isEmpty else { break }
                lists[lists.count - 1].item = name == "text:list-item"
                pendingMarker = name == "text:list-item" ? nextMarker() : nil
            case "text:note":
                noteDepth += 1
                if noteDepth == 1 {
                    noteID = attributes["text:id"].flatMap { $0.isEmpty ? nil : $0 } ?? "note-\(notes.count + 1)"
                    noteCitation = ""
                    noteBlocks = []
                }
            case "text:note-citation":
                if noteDepth == 1 { inCitation = true }
            case "table:table":
                if tableDepth == 0 {
                    row = []
                    rowCell = TableCell(table: tables, row: -1, column: -1)
                    tables += 1
                }
                tableDepth += 1
            case "table:table-header-rows":
                if tableDepth == 1 { headerRows += 1 }
            case "table:table-row":
                if tableDepth == 1 {
                    row = []
                    rowAnchors = []
                    if let cell = rowCell { rowCell = TableCell(table: cell.table, row: cell.row + 1, column: -1, header: headerRows > 0) }
                }
            case "table:table-cell", "table:covered-table-cell":
                if tableDepth == 1, !row.isEmpty { row.append(DocumentSupport.run(" | ", role: .cellBreak)) }
                cellHasText = false
            case "draw:frame":
                frameHasImage = false
            case "draw:image":
                guard inBody, !frameHasImage, let href = attributes["xlink:href"], let path = DocumentSupport.join("", href) else { break }
                frameHasImage = true
                image(path)
            default:
                break
            }
        }

        func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
            if skipDepth > 0 { skipDepth -= 1; return }
            switch name {
            case "style:style":
                if let defining = definingStyle, !defining.name.isEmpty {
                    styles[defining.name] = defining.style
                    resolved[defining.name] = nil
                }
                definingStyle = nil
            case "style:default-style":
                if definingDefault, let language = definingStyle?.style.language { defaultLanguage = language }
                definingDefault = false
                definingStyle = nil
            case "text:list-style":
                definingList = nil
            case "text:list-level-style-number", "text:list-level-style-bullet", "text:list-level-style-image":
                if let list = definingList, let level = definingLevel { listStyles[list, default: [:]][level.level] = level.value }
                definingLevel = nil
            case "office:text":
                inBody = false
            case "text:p", "text:h":
                guard !paragraphs.isEmpty else { break }
                spans.removeLast()
                endParagraph()
            case "text:span":
                if !spans.isEmpty { spans.removeLast() }
            case "text:a":
                if !spans.isEmpty { spans.removeLast() }
                link = nil
            case "text:list":
                if !lists.isEmpty { lists.removeLast() }
                pendingMarker = nil
            case "text:note-citation":
                inCitation = false
            case "text:note":
                if noteDepth == 1 {
                    let citation = noteCitation.trimmingCharacters(in: .whitespaces)
                    let number = citation.isEmpty ? "\(notes.count + 1)" : citation
                    notes.append(Note(id: noteID, citation: number, blocks: noteBlocks.withoutStrayBlanks(nearHeadings: false)))
                    var style = currentRun()
                    style.raised = 1
                    style.role = .noteRef
                    style.link = .note(id: "#" + noteID)
                    appendRun(number, style: style)
                }
                noteDepth = max(0, noteDepth - 1)
            case "table:table-row":
                if tableDepth == 1 {
                    var runs = row
                    while runs.last?.role == .cellBreak { runs.removeLast() }
                    let clean = TextTidy.runs(runs)
                    if !clean.isEmpty {
                        var style = BlockStyle.plain
                        style.table = rowCell
                        style.anchors = rowAnchors
                        emit(.paragraph(clean, style: style))
                    }
                    row = []
                    rowAnchors = []
                }
            case "table:table-header-rows":
                if tableDepth == 1 { headerRows = max(0, headerRows - 1) }
            case "table:table":
                tableDepth = max(0, tableDepth - 1)
                if tableDepth == 0 { rowCell = nil }
            default:
                break
            }
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) {
            if inCitation { noteCitation += string; return }
            guard skipDepth == 0, inBody, !paragraphs.isEmpty else { return }
            append(string)
        }

        // MARK: Styles

        /// A style with what it inherits from its parents.
        private func style(_ name: String?) -> Style? {
            guard let name else { return nil }
            if let found = resolved[name] { return found }
            var chain: [Style] = []
            var next: String? = name
            var seen: Set<String> = []
            while let key = next, let style = styles[key], seen.insert(key).inserted, chain.count < 16 {
                chain.append(style)
                next = style.parent
            }
            guard !chain.isEmpty else { return nil }
            var result = Style()
            result.family = chain[0].family
            result.displayName = chain[0].displayName
            for style in chain.reversed() {
                if let value = style.bold { result.bold = value }
                if let value = style.italic { result.italic = value }
                if let value = style.underline { result.underline = value }
                if let value = style.raised { result.raised = value }
                if let value = style.strike { result.strike = value }
                if let value = style.smallCaps { result.smallCaps = value }
                if let value = style.language { result.language = value }
                if let value = style.direction { result.direction = value }
                if let value = style.align { result.align = value }
                if let value = style.indent { result.indent = value }
                if let value = style.outline { result.outline = value }
                if let value = style.listStyle { result.listStyle = value }
            }
            resolved[name] = result
            return result
        }

        private func currentRun() -> TextRun {
            var bold = false, italic = false, underline = false, raised = 0, strike = false, smallCaps = false
            var language: String?
            func lay(_ style: Style?) {
                guard let style else { return }
                if let value = style.bold { bold = value }
                if let value = style.italic { italic = value }
                if let value = style.underline { underline = value }
                if let value = style.raised { raised = value }
                if let value = style.strike { strike = value }
                if let value = style.smallCaps { smallCaps = value }
                if let value = style.language { language = value }
            }
            let paragraph = style(paragraphs.last?.style)
            lay(paragraph)
            for span in spans { lay(style(span)) }
            var run = TextRun("", bold: bold, italic: italic, underline: underline, raised: raised)
            run.strike = strike
            run.smallCaps = smallCaps
            // The paragraph's own language is the block's; only another one is the run's.
            run.language = DocumentSupport.language(language, around: paragraph?.language ?? defaultLanguage)
            run.link = link
            return run
        }

        private func nextMarker() -> String? {
            guard let list = lists.last?.style ?? lists.first(where: { $0.style != nil })?.style,
                  let levels = listStyles[list] else { return lists.isEmpty ? nil : "\u{2022}" }
            let depth = lists.count
            let level = levels[depth] ?? ListLevel(bullet: "\u{2022}")
            var counters = listCounters[list] ?? [:]
            counters[depth] = (counters[depth] ?? (level.start - 1)) + 1
            for deeper in counters.keys where deeper > depth { counters[deeper] = nil }
            listCounters[list] = counters
            if let bullet = level.bullet { return bullet }
            let shown = max(1, min(level.displayLevels, depth))
            let numbers = ((depth - shown + 1)...depth).map { at -> String in
                let format = levels[at]?.format ?? "1"
                return DocumentSupport.listNumber(counters[at] ?? levels[at]?.start ?? 1, format: format)
            }
            let text = level.prefix + numbers.joined(separator: ".") + level.suffix
            return text.isEmpty ? nil : text
        }

        // MARK: Building

        private func append(_ text: String) {
            var style = currentRun()
            if let anchor = runAnchor {
                style.anchor = anchor
                runAnchor = nil
            }
            appendRun(text, style: style)
        }

        private func appendRun(_ text: String, style: TextRun) {
            guard !paragraphs.isEmpty else { return }
            let last = paragraphs.count - 1
            if let index = paragraphs[last].runs.indices.last, paragraphs[last].runs[index].sameStyle(as: style) {
                paragraphs[last].runs[index].text += text
            } else {
                var run = style
                run.text = text
                paragraphs[last].runs.append(run)
            }
        }

        private func lineBreak() {
            guard let paragraph = paragraphs.last else { return }
            if tableDepth > 0 { append(" "); return }
            let hadText = paragraph.runs.contains { !$0.text.allSatisfy(\.isWhitespace) }
            endParagraph(keepOpen: true)
            if hadText, !paragraphs.isEmpty { paragraphs[paragraphs.count - 1].continues = true }
        }

        private func image(_ path: String) {
            if tableDepth == 0, paragraphs.last?.runs.contains(where: { !$0.text.allSatisfy(\.isWhitespace) }) == true {
                endParagraph(keepOpen: true)
            }
            emit(.image(path))
        }

        private func endParagraph(keepOpen: Bool = false) {
            guard let paragraph = paragraphs.popLast() else { return }
            if keepOpen {
                var next = paragraph
                next.runs = []
                next.anchors = []
                next.continues = false
                paragraphs.append(next)
            }
            var runs = TextTidy.runs(paragraph.runs)
            if tableDepth > 0, noteDepth == 0 {
                if !runs.isEmpty {
                    if cellHasText { row.append(TextRun(" ")) }
                    row += runs
                    cellHasText = true
                }
                if tableDepth == 1 { rowAnchors += paragraph.anchors } else { anchors += paragraph.anchors }
                return
            }
            guard !runs.isEmpty else {
                anchors += paragraph.anchors
                if !keepOpen { emit(.blank) }
                return
            }
            let style = style(paragraph.style)
            var block = BlockStyle(align: style?.align, indent: style?.indent)
            if paragraph.continues {
                block.continues = true
                block.top = 0
                if block.indent != nil { block.indent = 0 }
            }
            block.direction = style?.direction
            block.language = DocumentSupport.language(style?.language, around: defaultLanguage)
            block.anchors = paragraph.anchors
            if let heading = paragraph.heading ?? (style?.outline).flatMap({ $0 > 0 ? $0 : nil }), !paragraph.continues {
                if let marker = pendingMarker, lists.last?.item == true {
                    runs.insert(DocumentSupport.run(marker + " ", role: .marker), at: 0)
                    pendingMarker = nil
                }
                emit(.heading(runs, level: min(6, max(1, heading)), style: block))
                return
            }
            if !lists.isEmpty {
                block.listLevel = lists.count
                block.indent = nil
                if let marker = pendingMarker, !paragraph.continues {
                    runs.insert(DocumentSupport.run(marker + "\u{A0}", role: .marker), at: 0)
                    pendingMarker = nil
                }
            }
            emit(.paragraph(runs, style: block))
        }

        /// Hands a block on: to the text or to the note being read, with the bookmarks waiting for it.
        private func emit(_ block: Block) {
            let block = DocumentSupport.anchoring(block, &anchors)
            if noteDepth > 0 { noteBlocks.append(block) } else { blocks.append(block) }
        }
    }
}
