import Foundation
import ReaderCore

/// A Word document (`.docx`, Office Open XML). The main part is read paragraph by paragraph: runs with
/// bold, italic, underline and raised text, headings by outline level or heading style, numbered and bulleted
/// lists from the numbering part, tables as one paragraph per row, images, footnotes and endnotes after the
/// text. Title and author come from `docProps/core.xml`, the cover from the document's thumbnail. Images are
/// read from the archive only when shown.
public struct DOCXBook: BookContent {
    public let metadata: BookMetadata
    public let chapters: [ChapterInfo]
    private let parts: DocumentSupport.Parts
    private let archive: ZipArchive

    public init(url: URL, options: OpenOptions = OpenOptions(), context: OpenContext = OpenContext()) throws {
        try self.init(archive: ZipArchive(url: url), fallbackTitle: context.stem(of: url), options: options)
    }

    public init(data: Data, fallbackTitle: String, options: OpenOptions = OpenOptions()) throws {
        try self.init(archive: ZipArchive(data: data), fallbackTitle: fallbackTitle, options: options)
    }

    init(archive: ZipArchive, fallbackTitle: String, options: OpenOptions) throws {
        self.archive = archive
        let packageRels = OOXML.relationships(in: archive, for: "")
        let main = packageRels.first { $0.type.hasSuffix("/officeDocument") }?.target ?? "word/document.xml"
        guard archive.contains(main) else { throw FormatError.missingEntry(main) }
        let folder = (main as NSString).deletingLastPathComponent
        let rels = OOXML.relationships(in: archive, for: main)
        func related(_ suffix: String, default name: String) -> String {
            rels.first { $0.type.hasSuffix(suffix) }?.target ?? DocumentSupport.join(folder, name) ?? name
        }
        let styles = OOXML.Styles(data: try? archive.read(related("/styles", default: "styles.xml")))
        let numbering = OOXML.Numbering(data: try? archive.read(related("/numbering", default: "numbering.xml")))
        let reader = OOXML.BodyReader(styles: styles, numbering: numbering, rels: rels)
        try reader.read(archive.read(main))
        // Notes are read with links of their own parts, for the images they hold.
        var notes: [String: [Block]] = [:]
        for (kind, suffix, name) in [("footnote", "/footnotes", "footnotes.xml"), ("endnote", "/endnotes", "endnotes.xml")] {
            let path = related(suffix, default: name)
            guard archive.contains(path), let data = try? archive.read(path) else { continue }
            let noteReader = OOXML.BodyReader(styles: styles, numbering: numbering, rels: OOXML.relationships(in: archive, for: path),
                                              notesKind: kind)
            noteReader.read(data)
            for (id, blocks) in noteReader.notes { notes[OOXML.noteID(kind, id)] = blocks }
        }
        var noteBlocks: [Block] = []
        for (number, key) in reader.noteOrder.enumerated() {
            guard var blocks = notes[key], !blocks.isEmpty else { continue }
            OOXML.prefix(&blocks, with: "\(number + 1).\u{A0}")
            noteBlocks += DocumentSupport.markingNote(blocks, id: key)
        }
        let blocks = DocumentSupport.appendingNotes(noteBlocks, to: reader.blocks)

        let core = OOXML.CoreProperties(data: try? archive.read("docProps/core.xml"))
        var cover: Data?
        if let thumbnail = packageRels.first(where: { $0.type.hasSuffix("/thumbnail") })?.target {
            cover = try? archive.read(thumbnail)
        }
        if cover == nil, let first = blocks.first(where: { if case .image = $0 { true } else { !$0.plainText.isEmpty } }),
           case .image(let picture) = first {
            cover = try? archive.read(picture.path)
        }
        metadata = DocumentSupport.metadata(title: core.title, author: core.creator, language: core.language, cover: cover,
                                            fileName: fallbackTitle, identifiers: core.identifier.map { [$0] } ?? [])
        parts = try DocumentSupport.parts(of: blocks, title: metadata.title, options: options)
        chapters = parts.chapters
    }

    public func blocks(inChapter index: Int) throws -> [Block] { try parts.blocks(index) }

    public func resource(at path: String) -> Data? { try? archive.read(path) }
}

/// Office Open XML parts.
enum OOXML {
    struct Relationship {
        var id: String
        var type: String
        /// The path inside the package, or the URL of an external target.
        var target: String
        var external: Bool
    }

    /// The relationships of the part at `path` ("" for the package itself).
    static func relationships(in archive: ZipArchive, for path: String) -> [Relationship] {
        let folder = (path as NSString).deletingLastPathComponent
        let name = (path as NSString).lastPathComponent
        let relsPath = (folder.isEmpty ? "" : folder + "/") + "_rels/" + name + ".rels"
        guard let data = try? archive.read(relsPath) else { return [] }
        let reader = ElementCollector(names: ["Relationship"])
        reader.parse(data)
        return reader.found.compactMap { attributes in
            guard let id = attributes["Id"], let target = attributes["Target"] else { return nil }
            let external = attributes["TargetMode"]?.lowercased() == "external"
            let resolved = external ? target : (DocumentSupport.join(folder, target) ?? target)
            return Relationship(id: id, type: attributes["Type"] ?? "", target: resolved, external: external)
        }
    }

    /// Prefixes the first paragraph of note blocks with its number, a mark the reader made.
    static func prefix(_ blocks: inout [Block], with marker: String) {
        let mark = DocumentSupport.run(marker, role: .marker)
        guard let first = blocks.firstIndex(where: { if case .paragraph = $0 { true } else { false } }),
              case .paragraph(var runs, let style) = blocks[first] else {
            blocks.insert(.paragraph([mark]), at: 0)
            return
        }
        runs.insert(mark, at: 0)
        blocks[first] = .paragraph(runs, style: style)
    }

    /// The id a Word note goes by: its reference links to "#" and this, its body is marked with it.
    static func noteID(_ kind: String, _ id: String) -> String { "\(kind)-\(id)" }

    /// The local name of an element or attribute: "w:p" is "p".
    static func local(_ name: String) -> Substring {
        guard let colon = name.lastIndex(of: ":") else { return name[...] }
        return name[name.index(after: colon)...]
    }

    /// An attribute by its local name, whatever its prefix.
    static func attribute(_ attributes: [String: String], _ name: String) -> String? {
        if let value = attributes["w:" + name] { return value }
        for (key, value) in attributes where local(key) == name { return value }
        return nil
    }

    /// A Word on/off property: `<w:b/>` is on, `w:val="0"`, `"false"` or `"none"` off.
    static func isOn(_ attributes: [String: String]) -> Bool {
        guard let value = attribute(attributes, "val")?.lowercased() else { return true }
        return !(value == "0" || value == "false" || value == "off" || value == "none")
    }

    /// Collects the attributes of every element of the given names.
    final class ElementCollector: NSObject, XMLParserDelegate {
        let names: Set<String>
        var found: [[String: String]] = []

        init(names: Set<String>) { self.names = names }

        func parse(_ data: Data) {
            let parser = XMLParser(data: data)
            parser.delegate = self
            parser.parse()
        }

        func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?,
                    attributes: [String: String]) {
            if names.contains(String(OOXML.local(name))) { found.append(attributes) }
        }
    }

    /// Title, author and language from `docProps/core.xml`.
    struct CoreProperties {
        var title: String?
        var creator: String?
        var language: String?
        var identifier: String?

        init(data: Data?) {
            guard let data else { return }
            let reader = TextCollector(names: ["title", "creator", "language", "identifier"])
            reader.parse(data)
            title = reader.texts["title"]
            creator = reader.texts["creator"]
            language = reader.texts["language"]
            identifier = reader.texts["identifier"]
        }
    }

    /// The text of the first element of each of the given local names.
    final class TextCollector: NSObject, XMLParserDelegate {
        let names: Set<String>
        var texts: [String: String] = [:]
        private var current: String?
        private var buffer = ""

        init(names: Set<String>) { self.names = names }

        func parse(_ data: Data) {
            let parser = XMLParser(data: data)
            parser.delegate = self
            parser.parse()
        }

        func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?,
                    attributes: [String: String]) {
            let local = String(OOXML.local(name))
            if current == nil, names.contains(local), texts[local] == nil {
                current = local
                buffer = ""
            }
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) {
            if current != nil { buffer += string }
        }

        func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
            guard let key = current, OOXML.local(name) == key else { return }
            let text = buffer.trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty { texts[key] = text }
            current = nil
        }
    }

    // MARK: Styles

    /// Run properties as far as a reader cares; nil is "not said here".
    struct RunProperties {
        var bold: Bool?
        var italic: Bool?
        var underline: Bool?
        var raised: Int?
        var hidden: Bool?
        var strike: Bool?
        var smallCaps: Bool?
        var rtl: Bool?
        /// `w:lang`: the language of ordinary text and that of right-to-left text.
        var language: String?
        var bidiLanguage: String?

        mutating func lay(_ other: RunProperties) {
            if let value = other.bold { bold = value }
            if let value = other.italic { italic = value }
            if let value = other.underline { underline = value }
            if let value = other.raised { raised = value }
            if let value = other.hidden { hidden = value }
            if let value = other.strike { strike = value }
            if let value = other.smallCaps { smallCaps = value }
            if let value = other.rtl { rtl = value }
            if let value = other.language { language = value }
            if let value = other.bidiLanguage { bidiLanguage = value }
        }

        /// The language of the text these properties set: right-to-left text has a language of its own.
        var textLanguage: String? { rtl == true ? bidiLanguage ?? language : language }

        /// Reads one child element of `w:rPr`.
        mutating func read(_ local: Substring, _ attributes: [String: String]) {
            switch local {
            case "b": bold = OOXML.isOn(attributes)
            case "i": italic = OOXML.isOn(attributes)
            case "u": underline = OOXML.isOn(attributes)
            case "vanish": hidden = OOXML.isOn(attributes)
            case "strike": strike = OOXML.isOn(attributes)
            case "dstrike": if OOXML.isOn(attributes) { strike = true }
            case "smallCaps": smallCaps = OOXML.isOn(attributes)
            case "rtl": rtl = OOXML.isOn(attributes)
            case "lang":
                if let value = OOXML.attribute(attributes, "val"), !value.isEmpty { language = value }
                if let value = OOXML.attribute(attributes, "bidi"), !value.isEmpty { bidiLanguage = value }
            case "vertAlign":
                switch OOXML.attribute(attributes, "val") {
                case "superscript": raised = 1
                case "subscript": raised = -1
                default: raised = 0
                }
            default: break
            }
        }
    }

    struct Style {
        var name = ""
        var basedOn: String?
        var outline: Int?
        var numID: String?
        var level: Int?
        var align: TextAlign?
        /// `w:bidi`: the paragraph runs right to left.
        var bidi: Bool?
        var run = RunProperties()

        /// Word's own quotation styles, by name.
        var isQuote: Bool { ["quote", "intense quote"].contains(name.lowercased()) }
    }

    /// `styles.xml`: paragraph and character styles by id, with what they inherit.
    final class Styles: NSObject, XMLParserDelegate, @unchecked Sendable {
        private(set) var styles: [String: Style] = [:]
        private(set) var defaultParagraph: String?
        private var defaults = RunProperties()
        private var current: (id: String, style: Style)?
        private var inParagraphProperties = false
        private var inRunProperties = false
        private var inDefaults = false
        private var resolved: [String: Style] = [:]

        init(data: Data?) {
            super.init()
            guard let data else { return }
            let parser = XMLParser(data: data)
            parser.delegate = self
            parser.parse()
        }

        /// A style with everything it inherits from the styles it is based on.
        func style(_ id: String?) -> Style? {
            guard let id else { return nil }
            if let found = resolved[id] { return found }
            var chain: [Style] = []
            var next: String? = id
            var seen: Set<String> = []
            while let key = next, let style = styles[key], seen.insert(key).inserted, chain.count < 16 {
                chain.append(style)
                next = style.basedOn
            }
            guard !chain.isEmpty else { return nil }
            var result = Style(name: chain[0].name)
            result.run = defaults
            for style in chain.reversed() {
                if let value = style.outline { result.outline = value }
                if let value = style.numID { result.numID = value }
                if let value = style.level { result.level = value }
                if let value = style.align { result.align = value }
                if let value = style.bidi { result.bidi = value }
                result.run.lay(style.run)
            }
            // A style named as a heading is one even without an outline level.
            if result.outline == nil {
                let name = result.name.lowercased()
                if name.hasPrefix("heading "), let level = Int(name.dropFirst(8)), (1...9).contains(level) { result.outline = level - 1 }
                if name == "title" { result.outline = 0 }
            }
            resolved[id] = result
            return result
        }

        var documentDefaults: RunProperties { defaults }

        func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?,
                    attributes: [String: String]) {
            let local = OOXML.local(name)
            switch local {
            case "docDefaults": inDefaults = true
            case "style":
                let id = OOXML.attribute(attributes, "styleId") ?? ""
                current = (id, Style())
                if OOXML.attribute(attributes, "default") == "1", OOXML.attribute(attributes, "type") == "paragraph" {
                    defaultParagraph = id
                }
            case "name": current?.style.name = OOXML.attribute(attributes, "val") ?? ""
            case "basedOn": current?.style.basedOn = OOXML.attribute(attributes, "val")
            case "pPr": inParagraphProperties = true
            case "rPr": inRunProperties = true
            case "outlineLvl": if inParagraphProperties { current?.style.outline = OOXML.attribute(attributes, "val").flatMap { Int($0) } }
            case "numId": if inParagraphProperties { current?.style.numID = OOXML.attribute(attributes, "val") }
            case "ilvl": if inParagraphProperties { current?.style.level = OOXML.attribute(attributes, "val").flatMap { Int($0) } }
            case "jc": if inParagraphProperties, !inRunProperties { current?.style.align = OOXML.alignment(OOXML.attribute(attributes, "val")) }
            case "bidi": if inParagraphProperties, !inRunProperties { current?.style.bidi = OOXML.isOn(attributes) }
            default:
                if inRunProperties {
                    if current != nil {
                        current?.style.run.read(local, attributes)
                    } else if inDefaults {
                        defaults.read(local, attributes)
                    }
                }
            }
        }

        func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
            switch OOXML.local(name) {
            case "docDefaults": inDefaults = false
            case "style":
                if let current, !current.id.isEmpty { styles[current.id] = current.style }
                current = nil
            case "pPr": inParagraphProperties = false
            case "rPr": inRunProperties = false
            default: break
            }
        }
    }

    static func alignment(_ value: String?) -> TextAlign? {
        switch value {
        case "center": .center
        case "right", "end": .right
        case "both", "distribute", "justify", "lowKashida", "mediumKashida", "highKashida", "thaiDistribute": .justify
        case "left", "start": .left
        default: nil
        }
    }

    // MARK: Numbering

    /// `numbering.xml`: how each level of each list is numbered.
    final class Numbering: NSObject, XMLParserDelegate, @unchecked Sendable {
        struct Level {
            var start = 1
            var format = "decimal"
            var text = "%1."
        }

        private var abstract: [String: [Int: Level]] = [:]
        private var instances: [String: (abstract: String, starts: [Int: Int])] = [:]
        private var currentAbstract: String?
        private var currentNum: String?
        private var currentLevel: Int?
        private var level = Level()
        private var overrideLevel: Int?
        /// The numbers given so far, by list and level.
        private var counters: [String: [Int: Int]] = [:]

        init(data: Data?) {
            super.init()
            guard let data else { return }
            let parser = XMLParser(data: data)
            parser.delegate = self
            parser.parse()
        }

        /// The marker of the next item of list `id` at `depth` (0 for the top), such as "1.", "a)" or "•";
        /// nil when the list has no such level or is numbered with nothing.
        func nextMarker(_ id: String, depth: Int) -> String? {
            guard id != "0", let instance = instances[id], let levels = abstract[instance.abstract] else { return nil }
            let level = levels[depth] ?? Level(format: "bullet", text: "\u{2022}")
            var numbers = counters[id] ?? [:]
            let start = instance.starts[depth] ?? level.start
            numbers[depth] = (numbers[depth] ?? (start - 1)) + 1
            // A higher item starts the levels under it again.
            for deeper in numbers.keys where deeper > depth { numbers[deeper] = nil }
            counters[id] = numbers
            if level.format == "bullet" { return DocumentSupport.bullet(level.text) }
            if level.format == "none" { return level.text.isEmpty ? nil : level.text }
            var text = level.text
            for at in (0...min(depth, 8)).reversed() {
                let format = levels[at]?.format ?? "decimal"
                let value = numbers[at] ?? (instance.starts[at] ?? levels[at]?.start ?? 1)
                text = text.replacingOccurrences(of: "%\(at + 1)", with: DocumentSupport.listNumber(value, format: format))
            }
            return text.isEmpty ? nil : text
        }

        func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?,
                    attributes: [String: String]) {
            switch OOXML.local(name) {
            case "abstractNum":
                currentAbstract = OOXML.attribute(attributes, "abstractNumId")
                abstract[currentAbstract ?? ""] = abstract[currentAbstract ?? ""] ?? [:]
            case "num":
                currentNum = OOXML.attribute(attributes, "numId")
            case "abstractNumId":
                if let num = currentNum, let value = OOXML.attribute(attributes, "val") { instances[num] = (value, [:]) }
            case "lvlOverride":
                overrideLevel = OOXML.attribute(attributes, "ilvl").flatMap { Int($0) }
            case "startOverride":
                if let num = currentNum, let at = overrideLevel, let value = OOXML.attribute(attributes, "val").flatMap({ Int($0) }) {
                    instances[num]?.starts[at] = value
                }
            case "lvl":
                if currentAbstract != nil {
                    currentLevel = OOXML.attribute(attributes, "ilvl").flatMap { Int($0) }
                    level = Level()
                }
            case "start": if currentLevel != nil { level.start = OOXML.attribute(attributes, "val").flatMap { Int($0) } ?? 1 }
            case "numFmt": if currentLevel != nil { level.format = OOXML.attribute(attributes, "val") ?? "decimal" }
            case "lvlText": if currentLevel != nil { level.text = OOXML.attribute(attributes, "val") ?? "" }
            default: break
            }
        }

        func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
            switch OOXML.local(name) {
            case "abstractNum": currentAbstract = nil
            case "num": currentNum = nil
            case "lvlOverride": overrideLevel = nil
            case "lvl":
                if let id = currentAbstract, let at = currentLevel { abstract[id, default: [:]][at] = level }
                currentLevel = nil
            default: break
            }
        }
    }

    // MARK: Body

    /// Reads `document.xml` (or the notes parts) into blocks.
    final class BodyReader: NSObject, XMLParserDelegate {
        private struct Paragraph {
            var styleID: String?
            var numID: String?
            var level: Int?
            var align: TextAlign?
            var outline: Int?
            var indent: Double?
            var bidi: Bool?
            var runs: [TextRun] = []
            /// Bookmarks that start before the paragraph's first word.
            var anchors: [String] = []
            /// The paragraph goes on after a line break in it.
            var continues = false
        }

        let styles: Styles
        let numbering: Numbering
        /// Pictures by relationship id, as paths in the package.
        let links: [String: String]
        /// Web addresses of hyperlinks by relationship id.
        let addresses: [String: String]
        /// "footnote" or "endnote" when reading a notes part: blocks go to `notes` by note id.
        let notesKind: String?

        private(set) var blocks: [Block] = []
        private(set) var notes: [String: [Block]] = [:]
        /// Notes in the order the text refers to them, by `OOXML.noteID`.
        private(set) var noteOrder: [String] = []

        private var paragraphs: [Paragraph] = []
        private var run = RunProperties()
        private var runStyle: String?
        /// The look of the run being read, worked out once for all its text.
        private var runLook: (style: TextRun, hidden: Bool)?
        private var inRun = false
        private var inRunProperties = false
        private var inParagraphProperties = false
        private var inText = false
        /// Depth inside elements whose content is not shown (mc:Fallback, deleted text, field code).
        private var skipDepth = 0
        private var tableDepth = 0
        private var row: [TextRun] = []
        private var cellHasText = false
        /// Tables read so far, the place of the row being read, and the bookmarks of its cells' paragraphs.
        private var tables = 0
        private var rowCell: TableCell?
        private var rowAnchors: [String] = []
        private var noteID: String?
        private var noteBlocks: [Block] = []
        /// Where the `w:hyperlink` being read leads.
        private var link: Link?
        /// Bookmarks that start outside any paragraph, for the next block; one that starts inside a line, for the next run.
        private var anchors: [String] = []
        private var runAnchor: String?

        init(styles: Styles, numbering: Numbering, rels: [Relationship], notesKind: String? = nil) {
            self.styles = styles
            self.numbering = numbering
            var links: [String: String] = [:]
            var addresses: [String: String] = [:]
            for rel in rels {
                if !rel.external { links[rel.id] = rel.target } else if rel.type.hasSuffix("/hyperlink") { addresses[rel.id] = rel.target }
            }
            self.links = links
            self.addresses = addresses
            self.notesKind = notesKind
        }

        func read(_ data: Data) {
            let parser = XMLParser(data: data)
            parser.delegate = self
            parser.parse()
        }

        private static let skipped: Set<Substring> = ["Fallback", "delText", "instrText", "delInstrText", "commentReference",
                                                      "annotationRef", "footnoteRef", "endnoteRef", "separator",
                                                      "continuationSeparator"]

        func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?,
                    attributes: [String: String]) {
            let local = OOXML.local(name)
            if skipDepth > 0 { skipDepth += 1; return }
            if Self.skipped.contains(local) || (local == "del" && name.hasPrefix("w:")) || local == "pPrChange" || local == "rPrChange" {
                skipDepth = 1
                return
            }
            switch local {
            case "footnote", "endnote":
                if let kind = notesKind, local == kind {
                    let type = OOXML.attribute(attributes, "type") ?? "normal"
                    if type == "normal" { noteID = OOXML.attribute(attributes, "id"); noteBlocks = [] } else { skipDepth = 1 }
                }
            case "p":
                guard name != "a:p" else { skipDepth = 1; return }
                paragraphs.append(Paragraph())
            case "pPr":
                inParagraphProperties = true
            case "rPr":
                inRunProperties = !inParagraphProperties
            case "pStyle":
                if inParagraphProperties { paragraphs.lastModify { $0.styleID = OOXML.attribute(attributes, "val") } }
            case "numId":
                if inParagraphProperties { paragraphs.lastModify { $0.numID = OOXML.attribute(attributes, "val") } }
            case "ilvl":
                if inParagraphProperties { paragraphs.lastModify { $0.level = OOXML.attribute(attributes, "val").flatMap { Int($0) } } }
            case "outlineLvl":
                if inParagraphProperties { paragraphs.lastModify { $0.outline = OOXML.attribute(attributes, "val").flatMap { Int($0) } } }
            case "jc":
                if inParagraphProperties, !inRunProperties { paragraphs.lastModify { $0.align = OOXML.alignment(OOXML.attribute(attributes, "val")) } }
            case "bidi":
                if inParagraphProperties, !inRunProperties { paragraphs.lastModify { $0.bidi = OOXML.isOn(attributes) } }
            case "hyperlink":
                let anchor = OOXML.attribute(attributes, "anchor").flatMap { $0.isEmpty ? nil : $0 }
                if let id = OOXML.attribute(attributes, "id"), let address = addresses[id] {
                    link = .external(anchor.map { address + "#" + $0 } ?? address)
                } else if let anchor {
                    link = .inside(path: "", fragment: anchor)
                }
            case "bookmarkStart":
                // Word's own mark of the last edit is no place a link leads to.
                guard let name = OOXML.attribute(attributes, "name"), !name.isEmpty, name != "_GoBack" else { break }
                if let paragraph = paragraphs.last, paragraph.runs.contains(where: { !$0.text.allSatisfy(\.isWhitespace) }) {
                    runAnchor = name
                } else if !paragraphs.isEmpty {
                    paragraphs.lastModify { $0.anchors.append(name) }
                } else {
                    anchors.append(name)
                }
            case "ind":
                if inParagraphProperties {
                    let twips = OOXML.attribute(attributes, "firstLine").flatMap { Double($0) }
                        ?? OOXML.attribute(attributes, "hanging").flatMap { Double($0) }.map { -$0 }
                    if let twips { paragraphs.lastModify { $0.indent = (twips / 240 * 100).rounded() / 100 } }
                }
            case "r":
                guard !name.hasPrefix("a:") else { skipDepth = 1; return }
                inRun = true
                run = RunProperties()
                runStyle = nil
                runLook = nil
            case "rStyle":
                if inRunProperties { runStyle = OOXML.attribute(attributes, "val"); runLook = nil }
            case "t":
                inText = inRun && !name.hasPrefix("a:")
            case "tab":
                if inRun, !inParagraphProperties { append("\t") }
            case "br", "cr":
                guard inRun else { break }
                if OOXML.attribute(attributes, "type") == "page" || OOXML.attribute(attributes, "type") == "column" { break }
                lineBreak()
            case "noBreakHyphen": if inRun { append("\u{2011}") }
            case "softHyphen": if inRun { append("\u{AD}") }
            case "sym":
                if inRun, let code = OOXML.attribute(attributes, "char"), let value = UInt32(code, radix: 16), let scalar = Unicode.Scalar(value) {
                    append(DocumentSupport.bullet(String(scalar)))
                }
            case "blip":
                if let id = OOXML.attribute(attributes, "embed") ?? OOXML.attribute(attributes, "link"), let path = links[id] { image(path) }
            case "imagedata":
                if let id = OOXML.attribute(attributes, "id"), let path = links[id] { image(path) }
            case "footnoteReference", "endnoteReference":
                guard let id = OOXML.attribute(attributes, "id") else { break }
                let note = OOXML.noteID(local == "footnoteReference" ? "footnote" : "endnote", id)
                noteOrder.append(note)
                var style = currentRun()
                style.raised = 1
                style.role = .noteRef
                style.link = .note(id: "#" + note)
                appendRun("\(noteOrder.count)", style: style)
            case "tbl":
                if tableDepth == 0 {
                    row = []
                    rowCell = TableCell(table: tables, row: -1, column: -1)
                    tables += 1
                }
                tableDepth += 1
            case "tc":
                if tableDepth == 1, !row.isEmpty { row.append(DocumentSupport.run(" | ", role: .cellBreak)) }
                cellHasText = false
            case "tr":
                if tableDepth == 1 {
                    row = []
                    rowAnchors = []
                    if let cell = rowCell { rowCell = TableCell(table: cell.table, row: cell.row + 1, column: -1) }
                }
            case "tblHeader":
                if tableDepth == 1, !inParagraphProperties, !inRunProperties { rowCell?.header = OOXML.isOn(attributes) }
            default:
                if inRunProperties, inRun {
                    run.read(local, attributes)
                    runLook = nil
                }
            }
        }

        func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
            if skipDepth > 0 { skipDepth -= 1; return }
            let local = OOXML.local(name)
            switch local {
            case "p": endParagraph()
            case "pPr": inParagraphProperties = false
            case "rPr": inRunProperties = false
            case "r": inRun = false
            case "t": inText = false
            case "tr":
                if tableDepth == 1 {
                    let clean = TextTidy.runs(row.trimmingSeparators())
                    if !clean.isEmpty {
                        var style = BlockStyle.plain
                        style.table = rowCell
                        style.anchors = rowAnchors
                        emit(.paragraph(clean, style: style))
                    }
                    row = []
                    rowAnchors = []
                }
            case "tbl":
                tableDepth = max(0, tableDepth - 1)
                if tableDepth == 0 { rowCell = nil }
            case "hyperlink":
                link = nil
            case "footnote", "endnote":
                if let id = noteID, let kind = notesKind, local == kind {
                    notes[id] = noteBlocks.withoutStrayBlanks(nearHeadings: false)
                    noteID = nil
                    noteBlocks = []
                }
            default: break
            }
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) {
            guard inText, skipDepth == 0 else { return }
            append(string)
        }

        // MARK: Building

        private func currentRun() -> TextRun {
            var properties = styles.documentDefaults
            if let paragraph = paragraphs.last, let style = styles.style(paragraph.styleID ?? styles.defaultParagraph) {
                properties.lay(style.run)
            }
            if let style = styles.style(runStyle) { properties.lay(style.run) }
            properties.lay(run)
            var look = TextRun("", bold: properties.bold ?? false, italic: properties.italic ?? false,
                               underline: properties.underline ?? false, raised: properties.raised ?? 0)
            look.strike = properties.strike ?? false
            look.smallCaps = properties.smallCaps ?? false
            if properties.rtl == true { look.direction = .rtl }
            // Only a language other than the document's own is the run's.
            var defaults = styles.documentDefaults
            defaults.rtl = properties.rtl
            look.language = DocumentSupport.language(properties.textLanguage, around: defaults.textLanguage)
            look.link = link
            return look
        }

        private func isHidden() -> Bool {
            var hidden = run.hidden
            if hidden == nil, let style = styles.style(runStyle) { hidden = style.run.hidden }
            return hidden ?? false
        }

        private func append(_ text: String) {
            let look = runLook ?? (currentRun(), isHidden())
            runLook = look
            guard !look.hidden else { return }
            var style = look.style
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
            if tableDepth > 0 { appendRun(" ", style: TextRun("")); return }
            let hadText = paragraph.runs.contains { !$0.text.allSatisfy(\.isWhitespace) }
            endParagraph(keepOpen: true)
            if hadText { paragraphs.lastModify { $0.continues = true } }
        }

        private func image(_ path: String) {
            if tableDepth > 0 { emit(.image(path)); return }
            if paragraphs.last?.runs.contains(where: { !$0.text.allSatisfy(\.isWhitespace) }) == true {
                endParagraph(keepOpen: true)
            }
            emit(.image(path))
        }

        /// Ends the innermost paragraph; with `keepOpen` a new one with the same properties goes on after it.
        private func endParagraph(keepOpen: Bool = false) {
            guard let paragraph = paragraphs.popLast() else { return }
            if keepOpen {
                var next = paragraph
                next.runs = []
                next.anchors = []
                next.continues = false
                paragraphs.append(next)
            }
            let style = styles.style(paragraph.styleID ?? styles.defaultParagraph)
            var runs = TextTidy.runs(paragraph.runs)
            if tableDepth > 0 {
                // Paragraphs of a cell are one line of the row.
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
            let numID = paragraph.numID ?? style?.numID
            let level = paragraph.level ?? style?.level ?? 0
            var block = BlockStyle(align: paragraph.align ?? style?.align, indent: paragraph.indent)
            if paragraph.continues {
                block.continues = true
                block.top = 0
                if block.indent != nil { block.indent = 0 }
            }
            if (paragraph.bidi ?? style?.bidi) == true { block.direction = .rtl }
            if style?.isQuote == true { block.role = .quote(depth: 1) }
            block.anchors = paragraph.anchors
            let outline = paragraph.outline ?? style?.outline
            if let outline, outline >= 0, outline < 9, !paragraph.continues {
                // A numbered heading ("Chapter 1", "2.3") keeps its number, a mark the reader made.
                if let number = numID.flatMap({ numbering.nextMarker($0, depth: level) }) {
                    runs.insert(DocumentSupport.run(number + " ", role: .marker), at: 0)
                }
                emit(.heading(runs, level: min(6, outline + 1), style: block))
                return
            }
            if let numID, !paragraph.continues, let marker = numbering.nextMarker(numID, depth: level) {
                block.listLevel = level + 1
                block.indent = nil
                runs.insert(DocumentSupport.run(marker + "\u{A0}", role: .marker), at: 0)
            } else if numID != nil, numID != "0" {
                block.listLevel = level + 1
            }
            emit(.paragraph(runs, style: block))
        }

        /// Hands a block on: to the text or to the note being read, with the bookmarks waiting for it.
        private func emit(_ block: Block) {
            let block = DocumentSupport.anchoring(block, &anchors)
            if notesKind != nil {
                if noteID != nil { noteBlocks.append(block) }
            } else {
                blocks.append(block)
            }
        }
    }
}

private extension Array {
    mutating func lastModify(_ change: (inout Element) -> Void) {
        guard !isEmpty else { return }
        change(&self[count - 1])
    }
}

private extension Array where Element == TextRun {
    /// A row ends without the mark between cells.
    func trimmingSeparators() -> [TextRun] {
        var runs = self
        while let last = runs.last, last.role == .cellBreak { runs.removeLast() }
        while let first = runs.first, first.role == .cellBreak { runs.removeFirst() }
        return runs
    }
}
