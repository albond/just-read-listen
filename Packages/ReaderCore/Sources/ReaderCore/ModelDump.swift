import CryptoKit
import Foundation

/// Writes the model a reader made of a file as comparable text: `text` dumps every block, `coords` only the
/// chapter and block geometry that saved places depend on.
public enum ModelDump {
    // MARK: model

    /// Every block of a chapter, one line each, numbered.
    public static func text(_ blocks: [Block]) -> String {
        blocks.enumerated().map { "\($0.offset) \(line($0.element))" }.joined(separator: "\n")
    }

    /// One block as one line.
    public static func line(_ block: Block) -> String {
        switch block {
        case .heading(let runs, let level, let style):
            // A heading of one plain run is written as its text, as before headings had runs.
            if runs.count == 1, runs[0].sameStyle(as: TextRun("")) { return "H\(level) \(quoted(runs[0].text))" + styleText(style) }
            return "H\(level) " + runs.map(runText).joined(separator: " ") + styleText(style)
        case .paragraph(let runs, let style):
            return "P " + runs.map(runText).joined(separator: " ") + styleText(style)
        case .image(let picture):
            return "IMG \(quoted(picture.path))" + pictureText(picture)
        case .separator:
            return "SEP"
        case .blank:
            return "BLANK"
        }
    }

    /// A run: its text, then the fields that are not at their default, in `ChapterHash` order.
    static func runText(_ run: TextRun) -> String {
        var fields: [String] = []
        if run.bold { fields.append("b") }
        if run.italic { fields.append("i") }
        if run.underline { fields.append("u") }
        if run.scale != 1 { fields.append("scale=\(number(run.scale))") }
        if !run.family.isEmpty { fields.append("family=\(run.family.map(quoted).joined(separator: ","))") }
        if run.raised != 0 { fields.append("raised=\(run.raised)") }
        if run.strike { fields.append("strike") }
        if run.smallCaps { fields.append("smallCaps") }
        if run.code { fields.append("code") }
        if let role = run.role { fields.append("role=\(role)") }
        if let direction = run.direction { fields.append("dir=\(direction)") }
        if let link = run.link { fields.append("link=\(linkText(link))") }
        if let language = run.language { fields.append("lang=\(quoted(language))") }
        if let ruby = run.ruby { fields.append("ruby=\(quoted(ruby))") }
        if let anchor = run.anchor { fields.append("anchor=\(quoted(anchor))") }
        return "[" + quoted(run.text) + (fields.isEmpty ? "" : " " + fields.joined(separator: " ")) + "]"
    }

    static func linkText(_ link: Link) -> String {
        switch link {
        case .external(let address): "external(\(quoted(address)))"
        case .inside(let path, let fragment): "inside(\(quoted(path))" + (fragment.map { "#\(quoted($0))" } ?? "") + ")"
        case .note(let id): "note(\(quoted(id)))"
        }
    }

    static func roleText(_ role: BlockRole) -> String {
        switch role {
        case .quote(let depth): "quote(\(depth))"
        case .code(let group, let language): "code(\(group)" + (language.map { ",\(quoted($0))" } ?? "") + ")"
        case .caption: "caption"
        case .noteBody(let id): "noteBody(\(quoted(id)))"
        case .titlePage: "titlePage"
        case .signature: "signature"
        }
    }

    static func tableText(_ cell: TableCell) -> String {
        var text = "table=\(cell.table):\(cell.row):\(cell.column)"
        if cell.rowSpan != 1 { text += " rowSpan=\(cell.rowSpan)" }
        if cell.columnSpan != 1 { text += " colSpan=\(cell.columnSpan)" }
        if cell.header { text += " th" }
        if let align = cell.align { text += " cellAlign=\(align)" }
        return text
    }

    /// A picture's facts beyond its path, after a space; empty when it has none.
    static func pictureText(_ picture: Picture) -> String {
        var fields: [String] = []
        if !picture.alt.isEmpty { fields.append("alt=\(quoted(picture.alt))") }
        if let size = picture.size { fields.append("size=\(number(size.width))x\(number(size.height))") }
        if picture.inline { fields.append("inline") }
        if picture.tone != .unknown { fields.append("tone=\(picture.tone)") }
        if picture.role != .body { fields.append("role=\(picture.role)") }
        return fields.isEmpty ? "" : " {" + fields.joined(separator: " ") + "}"
    }

    /// A block's style, after a space; empty for a plain one.
    static func styleText(_ style: BlockStyle) -> String {
        guard style != .plain else { return "" }
        var fields: [String] = []
        if let align = style.align { fields.append("align=\(align)") }
        if let indent = style.indent { fields.append("indent=\(number(indent))") }
        if !style.left.isZero { fields.append("left=\(inset(style.left))") }
        if !style.right.isZero { fields.append("right=\(inset(style.right))") }
        if let top = style.top { fields.append("top=\(number(top))") }
        if let bottom = style.bottom { fields.append("bottom=\(number(bottom))") }
        if style.scale != 1 { fields.append("scale=\(number(style.scale))") }
        if !style.family.isEmpty { fields.append("family=\(style.family.map(quoted).joined(separator: ","))") }
        if style.hardLine { fields.append("hardLine") }
        if style.listLevel != 0 { fields.append("list=\(style.listLevel)") }
        if style.continues { fields.append("continues") }
        if style.verse { fields.append("verse") }
        if let direction = style.direction { fields.append("dir=\(direction)") }
        if style.flowsOn { fields.append("flowsOn") }
        if let language = style.language { fields.append("lang=\(quoted(language))") }
        if let role = style.role { fields.append("role=\(roleText(role))") }
        if let table = style.table { fields.append(tableText(table)) }
        if !style.anchors.isEmpty { fields.append("anchors=\(style.anchors.map(quoted).joined(separator: ","))") }
        return " {" + fields.joined(separator: " ") + "}"
    }

    /// A whole book: what the file says about itself, its contents and every chapter's blocks. A picture block is
    /// followed by whether `resource(at:)` finds its bytes, and how many there are.
    public static func text(_ book: any BookContent) throws -> String {
        let meta = book.metadata
        var lines: [String] = []
        lines.append("title \(quoted(meta.title))\(meta.titleFromFile ? " fromFile" : "")")
        lines.append("author \(quoted(meta.author))")
        if let language = meta.language { lines.append("language \(quoted(language))") }
        if let series = meta.series {
            lines.append("series \(quoted(series))" + (meta.seriesIndex.map { " #\(number($0))" } ?? ""))
        }
        if !meta.identifiers.isEmpty { lines.append("identifiers \(meta.identifiers.map(quoted).joined(separator: " "))") }
        if let cover = meta.cover { lines.append("cover \(cover.count) bytes \(digest(cover))") }
        for font in book.fonts {
            lines.append("font \(quoted(font.family))\(font.bold ? " b" : "")\(font.italic ? " i" : "") \(quoted(font.path))")
        }
        if book.chaptersArePages { lines.append("chaptersArePages") }
        for chapter in book.chapters {
            var flags: [String] = []
            if chapter.automatic { flags.append("automatic") }
            if chapter.madeUpTitle { flags.append("madeUpTitle") }
            lines.append("")
            lines.append("chapter \(chapter.index) \(quoted(chapter.title))" + (flags.isEmpty ? "" : " " + flags.joined(separator: " "))
                         + " weight=\(chapter.weight)")
            for (index, block) in try book.blocks(inChapter: chapter.index).enumerated() {
                var line = "  \(index) \(Self.line(block))"
                if case .image(let picture) = block {
                    line += book.resource(at: picture.path).map { " -> \($0.count) bytes" } ?? " -> missing"
                }
                lines.append(line)
            }
        }
        return lines.joined(separator: "\n") + "\n"
    }

    // MARK: coordinates

    /// The coordinates of a whole book, for the parser generation that cut it (nil in `OpenOptions` is 0).
    public static func coords(_ book: any BookContent, generation: Int = 0) throws -> String {
        var lines = ["generation \(generation)", "chapters \(book.chapters.count)"]
        for chapter in book.chapters {
            lines.append(coords(chapter: chapter.index, blocks: try book.blocks(inChapter: chapter.index)))
        }
        return lines.joined(separator: "\n") + "\n"
    }

    /// The coordinates of one chapter: its blocks, their lengths, where each starts and a digest of the text.
    public static func coords(chapter: Int, blocks: [Block]) -> String {
        let starts = ChapterText.starts(of: blocks)
        let lengths = zip(starts, starts.dropFirst()).map { $1 - $0 }
        let text = blocks.map(\.plainText).joined()
        return """
        chapter \(chapter) blocks \(blocks.count) length \(starts.last ?? 0) sha \(digest(Data(text.utf8)))
          lengths \(lengths.map(String.init).joined(separator: ","))
          starts \(starts.map(String.init).joined(separator: ","))
        """
    }

    /// The generation a coordinates dump was written for; nil when it does not say.
    public static func generation(ofCoords text: String) -> Int? {
        guard let first = text.split(separator: "\n", maxSplits: 1).first, first.hasPrefix("generation ") else { return nil }
        return Int(first.dropFirst("generation ".count))
    }

    // MARK: text

    /// The text in quotes with backslashes, quotes and every character a reader can't see escaped: controls,
    /// spaces other than the plain one, soft hyphens, joiners, direction marks, embeddings and isolates.
    public static func quoted(_ text: String) -> String {
        var out = "\""
        for scalar in text.unicodeScalars {
            switch scalar {
            case "\\": out += "\\\\"
            case "\"": out += "\\\""
            case "\n": out += "\\n"
            case "\t": out += "\\t"
            case "\r": out += "\\r"
            default:
                if isInvisible(scalar) {
                    out += "\\u{" + String(scalar.value, radix: 16, uppercase: true) + "}"
                } else {
                    out.unicodeScalars.append(scalar)
                }
            }
        }
        return out + "\""
    }

    static func isInvisible(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x00...0x1F, 0x7F...0x9F: true
        case 0xA0, 0xAD, 0x034F, 0x061C, 0x115F, 0x1160, 0x17B4, 0x17B5, 0x180E, 0x3000, 0x3164, 0xFEFF, 0xFFA0, 0xFFFC: true
        case 0x2000...0x200F, 0x2028...0x202F, 0x205F...0x206F, 0xFE00...0xFE0F, 0xFFF9...0xFFFB: true
        default: false
        }
    }

    static func number(_ value: Double) -> String {
        value == value.rounded() && abs(value) < 1e15 ? String(Int(value)) : String(value)
    }

    static func inset(_ inset: Inset) -> String {
        "\(number(inset.em))em+\(number(inset.part))"
    }

    /// The first 16 hex digits of a SHA-256.
    static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).prefix(8).map { String(format: "%02x", $0) }.joined()
    }
}
