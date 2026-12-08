import Foundation
import ReaderCore

/// A Markdown file (`.md`, `.markdown`). The text is turned into HTML by the CommonMark rules that matter
/// for reading — headings, emphasis, lists, block quotes, code, links, images, tables, rules — and read like
/// a web page. A YAML front matter block gives the title and author.
public struct MarkdownBook: BookContent {
    public let metadata: BookMetadata
    public let chapters: [ChapterInfo]
    private let parts: DocumentSupport.Parts
    private let images: [String: Data]
    private let folder: URL?

    public init(url: URL, options: OpenOptions = OpenOptions(), context: OpenContext = OpenContext()) throws {
        try self.init(data: Data(contentsOf: url, options: .mappedIfSafe), fallbackTitle: context.stem(of: url),
                      options: options, folder: url.deletingLastPathComponent())
    }

    /// `folder` is where images named by relative path are looked for; nil reads none.
    public init(data: Data, fallbackTitle: String, options: OpenOptions = OpenOptions(), folder: URL? = nil) throws {
        let text: String
        if let encoding = options.encoding {
            guard let decoded = encoding.decode(data) else { throw FormatError.unreadableText }
            text = decoded
        } else {
            text = try TXTBook.decode(data).text
        }
        let document = Markdown.document(text, generation: options.generation)
        let page = DocumentSupport.Page(text: document.html, folder: folder)
        self.folder = folder
        images = page.images
        let title = document.title ?? document.heading
        metadata = DocumentSupport.metadata(title: title, author: document.author, language: document.language, cover: nil,
                                            fileName: fallbackTitle)
        parts = try DocumentSupport.parts(of: page.blocks, title: metadata.title, options: options)
        chapters = parts.chapters
    }

    public func blocks(inChapter index: Int) throws -> [Block] { try parts.blocks(index) }

    public func resource(at path: String) -> Data? {
        images[path] ?? DocumentSupport.Page.file(path, in: folder)
    }
}

/// Markdown to HTML.
enum Markdown {
    struct Document {
        var html: String
        /// From the front matter.
        var title: String?
        var author: String?
        var language: String?
        /// The only top-level heading, when the document opens with it.
        var heading: String?
    }

    /// `generation` is the parser generation (`ParserGeneration`): 0 reads the text as every file added so far was
    /// read; 1 numbers footnotes, shows task boxes and reads tags that run over several lines as markup.
    static func document(_ text: String, generation: Int = 0) -> Document {
        var lines = Self.lines(text)
        var front: [String: String] = [:]
        if lines.first?.trimmingCharacters(in: .whitespaces) == "---",
           let end = lines.dropFirst().firstIndex(where: { ["---", "..."].contains($0.trimmingCharacters(in: .whitespaces)) }) {
            for line in lines[1..<end] {
                guard let colon = line.firstIndex(of: ":") else { continue }
                let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                var value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                if value.count >= 2, let first = value.first, first == "\"" || first == "'", value.last == first {
                    value = String(value.dropFirst().dropLast())
                }
                if !value.isEmpty { front[key] = value }
            }
            lines.removeSubrange(0...end)
        }
        var renderer = Renderer(generation: generation)
        lines = renderer.collectReferences(lines)
        if generation >= 1 { renderer.numberFootnotes(lines) }
        let html = renderer.render(lines[...])
        let heading = renderer.topHeadings.count == 1 && renderer.firstIsTopHeading ? renderer.topHeadings[0] : nil
        return Document(html: "<html><body>" + html + "</body></html>", title: front["title"],
                        author: front["author"] ?? front["authors"] ?? front["creator"], language: front["lang"] ?? front["language"],
                        heading: heading)
    }

    /// The lines of the text, cut at "\n", "\r\n" or "\r", with tabs expanded. Cut by bytes: a line break
    /// never sits inside a character.
    static func lines(_ text: String) -> [String] {
        var lines: [String] = []
        let utf8 = text.utf8
        var start = utf8.startIndex
        var index = start
        while index != utf8.endIndex {
            let byte = utf8[index]
            if byte == 0x0A || byte == 0x0D {
                lines.append(expandTabs(Substring(utf8[start..<index])))
                var next = utf8.index(after: index)
                if byte == 0x0D, next != utf8.endIndex, utf8[next] == 0x0A { next = utf8.index(after: next) }
                start = next
                index = next
                continue
            }
            index = utf8.index(after: index)
        }
        lines.append(expandTabs(Substring(utf8[start..<utf8.endIndex])))
        return lines
    }

    static func expandTabs(_ line: Substring) -> String {
        guard line.utf8.contains(0x09) else { return String(line) }
        var result = ""
        var column = 0
        for character in line {
            if character == "\t" {
                let spaces = 4 - column % 4
                result += String(repeating: " ", count: spaces)
                column += spaces
            } else {
                result.append(character)
                column += 1
            }
        }
        return result
    }

    static func indent(_ line: String) -> Int {
        var count = 0
        for character in line { if character == " " { count += 1 } else { break } }
        return count
    }

    static func isBlank(_ line: String) -> Bool { line.allSatisfy { $0 == " " } }

    struct Renderer {
        nonisolated(unsafe) private static let referencePattern = /^ {0,3}\[([^\]]+)\]:\s*<?([^\s>]+)>?(?:\s+["'(](.*)["')])?\s*$/
        nonisolated(unsafe) private static let htmlBlockTagPattern = /^<\/?([a-z0-9]+|!--)(\s|\/?>|$)/
        nonisolated(unsafe) private static let htmlTagPattern = /<[^>]*>/
        /// "[^label]: " opening a footnote's text. Labels are letters, digits and hyphens only, so taking them out of the
        /// inline rules never changes which emphasis marks pair up.
        nonisolated(unsafe) private static let footnotePattern = /^ {0,3}\[\^([A-Za-z0-9\-]+)\]:[ ]/

        var references: [String: (url: String, title: String?)] = [:]
        /// The labels of the footnotes the text defines.
        var footnotes: Set<String> = []
        /// The labels of the footnotes in the order the text defines them.
        private var footnoteOrder: [String] = []
        /// Generation 1: the number each footnote is shown with, in the order the text first refers to them.
        private(set) var footnoteNumbers: [String: Int] = [:]
        /// The parser generation (`ParserGeneration`); 0 renders as every file added so far was read.
        let generation: Int
        var topHeadings: [String] = []
        var firstIsTopHeading = false
        private var blocksSeen = 0

        init(generation: Int = 0) {
            self.generation = generation
        }

        /// Takes out link reference definitions ("[name]: url"), outside code fences.
        mutating func collectReferences(_ lines: [String]) -> [String] {
            var kept: [String] = []
            var fence: String?
            for line in lines {
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                if let open = fence {
                    if trimmed.hasPrefix(open) { fence = nil }
                    kept.append(line)
                    continue
                }
                if trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") {
                    fence = String(trimmed.prefix(3))
                    kept.append(line)
                    continue
                }
                // A definition starts within the first few characters with a bracket; any other line is kept as it is.
                guard line.utf8.prefix(4).contains(UInt8(ascii: "[")) else {
                    kept.append(line)
                    continue
                }
                if let match = line.firstMatch(of: Self.footnotePattern), footnotes.insert(String(match.1)).inserted {
                    footnoteOrder.append(String(match.1))
                }
                if let match = line.wholeMatch(of: Self.referencePattern) {
                    let key = Self.referenceKey(String(match.1))
                    if references[key] == nil { references[key] = (String(match.2), match.3.map(String.init)) }
                    continue
                }
                kept.append(line)
            }
            return kept
        }

        static func referenceKey(_ text: String) -> String {
            text.lowercased().split(whereSeparator: \.isWhitespace).joined(separator: " ")
        }

        /// Generation 1: numbers the footnotes 1, 2, 3… in the order the text first refers to them, outside code
        /// fences and their own definitions; footnotes never referred to follow in the order they are defined.
        mutating func numberFootnotes(_ lines: [String]) {
            guard !footnotes.isEmpty else { return }
            var next = 1
            var fence: String?
            for line in lines {
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                if let open = fence {
                    if trimmed.hasPrefix(open) { fence = nil }
                    continue
                }
                if trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") {
                    fence = String(trimmed.prefix(3))
                    continue
                }
                guard line.contains("[^") else { continue }
                // A definition's own label is not a reference to it.
                let body = line.firstMatch(of: Self.footnotePattern).map { line[$0.range.upperBound...] } ?? line[...]
                let characters = Array(body.unicodeScalars)
                var index = 0
                while index < characters.count {
                    if characters[index] == "[", let label = footnote(in: characters, at: index) {
                        if footnoteNumbers[label] == nil {
                            footnoteNumbers[label] = next
                            next += 1
                        }
                        index += label.unicodeScalars.count + 3
                    } else {
                        index += 1
                    }
                }
            }
            for label in footnoteOrder where footnoteNumbers[label] == nil {
                footnoteNumbers[label] = next
                next += 1
            }
        }

        // MARK: Blocks

        mutating func render(_ lines: ArraySlice<String>, depth: Int = 0) -> String {
            var html = ""
            var paragraph: [String] = []
            var index = lines.startIndex
            func flush(_ html: inout String, _ paragraph: inout [String], renderer: inout Renderer) {
                guard !paragraph.isEmpty else { return }
                let text = paragraph.joined(separator: "\n")
                if depth == 0, let match = text.firstMatch(of: Self.footnotePattern), renderer.footnotes.contains(String(match.1)) {
                    // A footnote's text: the body of the note its references open. "[^label]:" stays, as its marker.
                    let colon = text.index(before: match.range.upperBound)
                    html += "<p id=\"\(Self.footnoteID(String(match.1)))\" role=\"doc-footnote\"><span \(HTMLBlocks.roleAttribute)=\"marker\">"
                        + Self.escape(String(text[..<colon])) + "</span>" + renderer.inline(String(text[colon...])) + "</p>\n"
                } else {
                    html += "<p>" + renderer.inline(text) + "</p>\n"
                }
                paragraph.removeAll()
                renderer.noteBlock(depth: depth)
            }
            while index < lines.endIndex {
                let line = lines[index]
                if Markdown.isBlank(line) {
                    flush(&html, &paragraph, renderer: &self)
                    index += 1
                    continue
                }
                let indent = Markdown.indent(line)
                let content = String(line.dropFirst(indent))
                // Indented code, only where it cannot continue a paragraph.
                if indent >= 4, paragraph.isEmpty {
                    var code: [String] = []
                    while index < lines.endIndex, Markdown.isBlank(lines[index]) || Markdown.indent(lines[index]) >= 4 {
                        code.append(String(lines[index].dropFirst(min(4, Markdown.indent(lines[index])))))
                        index += 1
                    }
                    while code.last.map(Markdown.isBlank) == true { code.removeLast() }
                    html += "<pre><code>" + Self.escape(code.joined(separator: "\n")) + "</code></pre>\n"
                    noteBlock(depth: depth)
                    continue
                }
                if indent < 4, let fence = Self.fence(content) {
                    flush(&html, &paragraph, renderer: &self)
                    index += 1
                    var code: [String] = []
                    while index < lines.endIndex {
                        let inner = lines[index]
                        let trimmed = inner.trimmingCharacters(in: .whitespaces)
                        if trimmed.hasPrefix(fence.marker), trimmed.allSatisfy({ String($0) == String(fence.marker.first!) }) {
                            index += 1
                            break
                        }
                        code.append(String(inner.dropFirst(min(indent, Markdown.indent(inner)))))
                        index += 1
                    }
                    // The first word of the info string names the language.
                    let language = fence.info.split(whereSeparator: \.isWhitespace).first
                        .map { " class=\"language-\(DocumentSupport.escapeXML(String($0), attribute: true))\"" } ?? ""
                    html += "<pre><code\(language)>" + Self.escape(code.joined(separator: "\n")) + "</code></pre>\n"
                    noteBlock(depth: depth)
                    continue
                }
                if indent < 4, let heading = Self.atxHeading(content) {
                    flush(&html, &paragraph, renderer: &self)
                    appendHeading(heading.text, level: heading.level, depth: depth, to: &html)
                    index += 1
                    continue
                }
                if indent < 4, !paragraph.isEmpty, let level = Self.setextLevel(content) {
                    let text = paragraph.joined(separator: "\n")
                    paragraph.removeAll()
                    appendHeading(text, level: level, depth: depth, to: &html)
                    index += 1
                    continue
                }
                if indent < 4, Self.isThematicBreak(content) {
                    flush(&html, &paragraph, renderer: &self)
                    html += "<hr/>\n"
                    noteBlock(depth: depth)
                    index += 1
                    continue
                }
                if indent < 4, content.hasPrefix(">") {
                    flush(&html, &paragraph, renderer: &self)
                    var quoted: [String] = []
                    while index < lines.endIndex {
                        let inner = lines[index]
                        let innerIndent = Markdown.indent(inner)
                        let stripped = inner.dropFirst(innerIndent)
                        if innerIndent < 4, stripped.hasPrefix(">") {
                            var rest = stripped.dropFirst()
                            if rest.hasPrefix(" ") { rest = rest.dropFirst() }
                            quoted.append(String(rest))
                        } else if !Markdown.isBlank(inner), let last = quoted.last, !Markdown.isBlank(last), !Self.startsBlock(String(stripped)) {
                            // A lazy continuation of the quoted paragraph.
                            quoted.append(String(stripped))
                        } else {
                            break
                        }
                        index += 1
                    }
                    html += "<blockquote>" + render(quoted[...], depth: depth + 1) + "</blockquote>\n"
                    noteBlock(depth: depth)
                    continue
                }
                if indent < 4, let marker = Self.listMarker(content, indent: indent), paragraph.isEmpty || marker.canInterrupt {
                    flush(&html, &paragraph, renderer: &self)
                    html += renderList(lines, from: &index, first: marker, depth: depth)
                    noteBlock(depth: depth)
                    continue
                }
                if indent < 4, paragraph.isEmpty, index + 1 < lines.endIndex, content.contains("|"),
                   let aligns = Self.tableDelimiter(lines[index + 1]), Self.cells(content).count == aligns.count {
                    html += renderTable(lines, from: &index, aligns: aligns)
                    noteBlock(depth: depth)
                    continue
                }
                if indent < 4, paragraph.isEmpty, generation >= 1, let close = Self.closingMarker(content) {
                    // Generation 1: a comment, or the text of `pre`, `script`, `style` or `textarea`, runs to its end
                    // whatever empty lines it holds, as CommonMark reads it.
                    var raw: [String] = []
                    while index < lines.endIndex {
                        let line = lines[index]
                        raw.append(line)
                        index += 1
                        if line.lowercased().contains(close) { break }
                    }
                    html += raw.joined(separator: "\n") + "\n"
                    noteBlock(depth: depth)
                    continue
                }
                if indent < 4, paragraph.isEmpty, Self.startsHTMLBlock(content) {
                    var raw: [String] = []
                    while index < lines.endIndex, !Markdown.isBlank(lines[index]) {
                        raw.append(lines[index])
                        index += 1
                    }
                    html += raw.joined(separator: "\n") + "\n"
                    noteBlock(depth: depth)
                    continue
                }
                if generation >= 1, depth == 0, paragraph.isEmpty, indent < 4, let match = line.firstMatch(of: Self.footnotePattern),
                   let number = footnoteNumbers[String(match.1)] {
                    html += renderFootnote(lines, from: &index, label: String(match.1), number: number)
                    noteBlock(depth: depth)
                    continue
                }
                paragraph.append(paragraph.isEmpty ? content : line)
                index += 1
            }
            flush(&html, &paragraph, renderer: &self)
            return html
        }

        /// Generation 1: a footnote's text as the body of its note, numbered as its references are ("1. "). Its first
        /// paragraph runs to an empty line or the start of another block; paragraphs indented by four spaces after it
        /// belong to the note too.
        private mutating func renderFootnote(_ lines: ArraySlice<String>, from index: inout Int, label: String, number: Int) -> String {
            var first: [String] = []
            while index < lines.endIndex, !Markdown.isBlank(lines[index]) {
                let line = lines[index]
                if !first.isEmpty {
                    let content = String(line.dropFirst(Markdown.indent(line)))
                    if line.firstMatch(of: Self.footnotePattern) != nil || Self.startsBlock(content) || Self.isThematicBreak(content) { break }
                }
                first.append(first.isEmpty ? String(line[line.firstMatch(of: Self.footnotePattern)!.range.upperBound...]) : line)
                index += 1
            }
            var more: [String] = []
            while true {
                var probe = index
                while probe < lines.endIndex, Markdown.isBlank(lines[probe]) { probe += 1 }
                guard probe > index, probe < lines.endIndex, Markdown.indent(lines[probe]) >= 4 else { break }
                more.append(contentsOf: repeatElement("", count: probe - index))
                index = probe
                while index < lines.endIndex, !Markdown.isBlank(lines[index]), Markdown.indent(lines[index]) >= 4 {
                    more.append(String(lines[index].dropFirst(4)))
                    index += 1
                }
            }
            var html = "<div id=\"\(Self.footnoteID(label))\" role=\"doc-footnote\"><p><span \(HTMLBlocks.roleAttribute)=\"marker\">\(number).&#xA0;</span>"
                + inline(first.joined(separator: "\n")) + "</p>\n"
            if !more.isEmpty { html += render(more[...], depth: 1) }
            return html + "</div>\n"
        }

        private mutating func noteBlock(depth: Int) {
            if depth == 0 { blocksSeen += 1 }
        }

        private mutating func appendHeading(_ text: String, level: Int, depth: Int, to html: inout String) {
            if depth == 0, level == 1 {
                topHeadings.append(TextTidy.text(Self.plain(inline(text))))
                if blocksSeen == 0 { firstIsTopHeading = true }
            }
            html += "<h\(level)>" + inline(text) + "</h\(level)>\n"
            noteBlock(depth: depth)
        }

        struct ListMarker {
            var ordered: Bool
            /// "-", "*", "+" or the delimiter after the number, "." or ")".
            var symbol: Character
            var start: Int
            /// Columns from the line's start to the item's content.
            var contentOffset: Int
            var empty: Bool
            /// A list may start in the middle of a paragraph only with a bullet or the number 1, and not empty.
            var canInterrupt: Bool { !empty && (!ordered || start == 1) }
        }

        static func listMarker(_ content: String, indent: Int) -> ListMarker? {
            guard let first = content.first else { return nil }
            var ordered = false
            var symbol = first
            var start = 1
            var width = 1
            if first == "-" || first == "*" || first == "+" {
                width = 1
            } else if first.isASCII, first.isNumber {
                let digits = content.prefix { $0.isASCII && $0.isNumber }
                guard digits.count <= 9, let number = Int(digits) else { return nil }
                let after = content.dropFirst(digits.count).first
                guard let after, after == "." || after == ")" else { return nil }
                ordered = true
                symbol = after
                start = number
                width = digits.count + 1
            } else {
                return nil
            }
            let rest = content.dropFirst(width)
            if rest.isEmpty { return ListMarker(ordered: ordered, symbol: symbol, start: start, contentOffset: indent + width + 1, empty: true) }
            guard rest.first == " " else { return nil }
            let spaces = rest.prefix { $0 == " " }.count
            let gap = spaces > 4 || spaces == rest.count ? 1 : spaces
            return ListMarker(ordered: ordered, symbol: symbol, start: start, contentOffset: indent + width + gap,
                              empty: spaces == rest.count)
        }

        private mutating func renderList(_ lines: ArraySlice<String>, from index: inout Int, first: ListMarker, depth: Int) -> String {
            var items: [[String]] = []
            var current: [String] = []
            var marker = first
            var loose = false
            var sawBlank = false
            // The first line of the first item.
            func start(_ line: String, _ marker: ListMarker) -> String {
                let dropped = line.dropFirst(min(line.count, marker.contentOffset))
                return String(dropped)
            }
            current.append(start(lines[index], marker))
            index += 1
            while index < lines.endIndex {
                let line = lines[index]
                if Markdown.isBlank(line) {
                    current.append("")
                    sawBlank = true
                    index += 1
                    continue
                }
                let indent = Markdown.indent(line)
                if indent >= marker.contentOffset {
                    if sawBlank { loose = true }
                    current.append(String(line.dropFirst(marker.contentOffset)))
                    sawBlank = false
                    index += 1
                    continue
                }
                let content = String(line.dropFirst(indent))
                if indent < 4, let next = Self.listMarker(content, indent: indent), next.ordered == first.ordered, next.symbol == first.symbol {
                    if sawBlank { loose = true }
                    items.append(current)
                    current = [start(line, next)]
                    marker = next
                    sawBlank = false
                    index += 1
                    continue
                }
                // A lazy continuation line of the item's paragraph.
                if !sawBlank, !Self.startsBlock(content), !Self.isThematicBreak(content) {
                    current.append(content)
                    index += 1
                    continue
                }
                break
            }
            items.append(current)
            // Trailing blank lines belong after the list.
            var html = first.ordered ? (first.start == 1 ? "<ol>\n" : "<ol start=\"\(first.start)\">\n") : "<ul>\n"
            for var item in items {
                while item.last.map(Markdown.isBlank) == true { item.removeLast() }
                // Generation 1: "[ ]" or "[x]" opening an item is its box, set as the item's marker.
                var open = "<li>"
                if generation >= 1, let first = item.first, let task = first.firstMatch(of: Self.taskPattern) {
                    open = "<li \(HTMLBlocks.taskAttribute)=\"\(task.1 == " " ? "open" : "done")\">"
                    item[0] = String(first[task.range.upperBound...])
                }
                var body = render(item[...], depth: depth + 1)
                if !loose { body = Self.unwrapParagraphs(body) }
                html += open + body + "</li>\n"
            }
            html += first.ordered ? "</ol>\n" : "</ul>\n"
            return html
        }

        /// In a tight list the paragraphs of an item are set without the gap of a paragraph.
        static func unwrapParagraphs(_ html: String) -> String {
            var text = html
            if text.hasPrefix("<p>"), let end = text.range(of: "</p>\n") {
                text = String(text[text.index(text.startIndex, offsetBy: 3)..<end.lowerBound]) + "\n" + text[end.upperBound...]
            }
            return text
        }

        private mutating func renderTable(_ lines: ArraySlice<String>, from index: inout Int, aligns: [String?]) -> String {
            var html = "<table>\n<tr>"
            for (column, cell) in Self.cells(lines[index]).enumerated() {
                html += "<th\(Self.alignAttribute(aligns, column))>" + inline(cell) + "</th>"
            }
            html += "</tr>\n"
            index += 2
            while index < lines.endIndex, !Markdown.isBlank(lines[index]), lines[index].contains("|") {
                var row = lines[index]
                // Generation 1: a row whose last tag runs on to the next line goes on there.
                while generation >= 1, Self.opensTag(row), index + 1 < lines.endIndex, !Markdown.isBlank(lines[index + 1]) {
                    index += 1
                    row += "\n" + lines[index]
                }
                let cells = Self.cells(row)
                html += "<tr>"
                for column in aligns.indices {
                    html += "<td\(Self.alignAttribute(aligns, column))>" + (column < cells.count ? inline(cells[column]) : "") + "</td>"
                }
                html += "</tr>\n"
                index += 1
            }
            return html + "</table>\n"
        }

        /// The line ends inside a tag: its last "<" opens one ("<a href=…") that no ">" closes.
        static func opensTag(_ line: String) -> Bool {
            guard let open = line.lastIndex(of: "<"), !line[open...].contains(">") else { return false }
            let next = line.index(after: open)
            guard next < line.endIndex else { return false }
            return line[next].isLetter || line[next] == "/" || line[next] == "!"
        }

        static func alignAttribute(_ aligns: [String?], _ column: Int) -> String {
            guard column < aligns.count, let align = aligns[column] else { return "" }
            return " align=\"\(align)\""
        }

        static func cells(_ line: String) -> [String] {
            var text = line.trimmingCharacters(in: .whitespaces)
            if text.hasPrefix("|") { text.removeFirst() }
            if text.hasSuffix("|"), !text.hasSuffix("\\|") { text.removeLast() }
            var cells: [String] = []
            var cell = ""
            var escaped = false
            var inCode = false
            for character in text {
                if escaped { cell.append(character == "|" ? "|" : "\\\(character)"); escaped = false; continue }
                if character == "\\" { escaped = true; continue }
                if character == "`" { inCode.toggle() }
                if character == "|", !inCode {
                    cells.append(cell.trimmingCharacters(in: .whitespaces))
                    cell = ""
                } else {
                    cell.append(character)
                }
            }
            cells.append(cell.trimmingCharacters(in: .whitespaces))
            return cells
        }

        /// The alignments of a table's delimiter row ("|:--|:-:|--:|"), or nil when the line is not one.
        static func tableDelimiter(_ line: String) -> [String?]? {
            guard line.contains("-") else { return nil }
            let cells = cells(line)
            var aligns: [String?] = []
            for cell in cells {
                guard cell.count >= 1, cell.allSatisfy({ $0 == "-" || $0 == ":" }), cell.contains("-") else { return nil }
                switch (cell.hasPrefix(":"), cell.hasSuffix(":")) {
                case (true, true): aligns.append("center")
                case (false, true): aligns.append("right")
                case (true, false): aligns.append("left")
                default: aligns.append(nil)
                }
            }
            guard line.contains("|") || cells.count > 1 else { return nil }
            return aligns
        }

        static func fence(_ content: String) -> (marker: String, info: String)? {
            guard let first = content.first, first == "`" || first == "~" else { return nil }
            let run = content.prefix { $0 == first }
            guard run.count >= 3 else { return nil }
            let info = content.dropFirst(run.count).trimmingCharacters(in: .whitespaces)
            if first == "`", info.contains("`") { return nil }
            return (String(run), info)
        }

        static func atxHeading(_ content: String) -> (level: Int, text: String)? {
            guard content.hasPrefix("#") else { return nil }
            let level = content.prefix { $0 == "#" }.count
            guard level <= 6 else { return nil }
            let rest = content.dropFirst(level)
            guard rest.isEmpty || rest.first == " " else { return nil }
            var text = rest.trimmingCharacters(in: .whitespaces)
            // A closing run of "#" goes when a space stands before it.
            if let last = text.lastIndex(where: { $0 != "#" }) {
                let tail = text[text.index(after: last)...]
                if !tail.isEmpty, text[last] == " " { text = String(text[...last]).trimmingCharacters(in: .whitespaces) }
            } else {
                text = ""
            }
            return (level, text)
        }

        static func setextLevel(_ content: String) -> Int? {
            guard let lead = content.utf8.first, lead == 0x3D || lead == 0x2D else { return nil }
            let trimmed = content.trimmingCharacters(in: .whitespaces)
            guard let first = trimmed.first, first == "=" || first == "-", trimmed.allSatisfy({ $0 == first }) else { return nil }
            return first == "=" ? 1 : 2
        }

        static func isThematicBreak(_ content: String) -> Bool {
            guard let lead = content.utf8.first, lead == 0x2D || lead == 0x2A || lead == 0x5F else { return false }
            let marks = content.filter { $0 != " " }
            guard marks.count >= 3, let first = marks.first, first == "-" || first == "*" || first == "_" else { return false }
            return marks.allSatisfy { $0 == first }
        }

        static func startsBlock(_ content: String) -> Bool {
            content.hasPrefix(">") || content.hasPrefix("#") || fence(content) != nil
                || listMarker(content, indent: 0).map { !$0.empty } == true
        }

        static func startsHTMLBlock(_ content: String) -> Bool {
            guard content.hasPrefix("<") else { return false }
            let lower = content.lowercased()
            guard let match = lower.firstMatch(of: htmlBlockTagPattern) else { return false }
            return Self.htmlBlockTags.contains(String(match.1))
        }

        /// The end of an HTML block that runs past empty lines (CommonMark kinds 1 and 2), for a line that opens one:
        /// "-->" for a comment, "</pre>" for `pre` and the like; nil for any other line.
        static func closingMarker(_ content: String) -> String? {
            guard content.hasPrefix("<") else { return nil }
            if content.hasPrefix("<!--") { return "-->" }
            let lower = content.lowercased()
            for tag in ["pre", "script", "style", "textarea"] where lower.hasPrefix("<" + tag) {
                let after = lower.dropFirst(tag.count + 1).first
                if after == nil || after == ">" || after == " " { return "</\(tag)>" }
            }
            return nil
        }

        static let htmlBlockTags: Set<String> = [
            "address", "article", "aside", "blockquote", "body", "center", "details", "dialog", "dd", "div", "dl", "dt",
            "fieldset", "figcaption", "figure", "footer", "form", "h1", "h2", "h3", "h4", "h5", "h6", "header", "hr", "html",
            "iframe", "li", "main", "nav", "ol", "p", "pre", "section", "summary", "table", "tbody", "td", "tfoot", "th",
            "thead", "tr", "ul", "!--",
        ]

        static func escape(_ text: String) -> String { DocumentSupport.escapeXML(text) }

        /// The most characters a tag over several lines is looked for in (generation 1), so text full of "<" stays quick.
        static let longestTag = 4000

        /// "[ ] " or "[x] " opening a list item: a task box (GitHub's task lists).
        nonisolated(unsafe) static let taskPattern = /^\[([ xX])\](?:[ ]+|$)/

        nonisolated(unsafe) private static let openTagPattern =
            /[A-Za-z][A-Za-z0-9\-]*(?:\s+[A-Za-z_:][A-Za-z0-9_.:\-]*(?:\s*=\s*(?:[^\s"'=<>`]+|'[^']*'|"[^"]*"))?)*\s*\/?/
        nonisolated(unsafe) private static let closeTagPattern = /\/[A-Za-z][A-Za-z0-9\-]*\s*/

        /// The text between "<" and ">" is a whole tag by the CommonMark rules for raw HTML: an opening tag with its
        /// attributes, a closing tag or a comment. Only a tag of several lines is checked so (generation 1).
        static func isTag(_ inner: String) -> Bool {
            if inner.hasPrefix("!--") { return inner.count >= 5 && inner.hasSuffix("--") }
            return inner.wholeMatch(of: openTagPattern) != nil || inner.wholeMatch(of: closeTagPattern) != nil
        }

        /// The id a footnote's text gets in the page, and its references point at.
        static func footnoteID(_ label: String) -> String { "fn-" + label }

        /// The text of rendered inline HTML, for a title.
        static func plain(_ html: String) -> String {
            HTMLEntities.decode(html.replacing(htmlTagPattern, with: ""))
        }

        // MARK: Inline

        private enum Piece {
            case text(String)
            case delimiter(Delimiter)
        }

        private struct Delimiter {
            var character: Unicode.Scalar
            var count: Int
            var canOpen: Bool
            var canClose: Bool
            var opens: [String] = []
            var closes: [String] = []
            var active = true
        }

        func inline(_ source: String) -> String {
            let characters = Array(source.unicodeScalars)
            var pieces: [Piece] = []
            var text = ""
            var index = 0
            func flushText() {
                if !text.isEmpty { pieces.append(.text(text)); text = "" }
            }
            while index < characters.count {
                let character = characters[index]
                switch character {
                case "\\":
                    if characters[(index + 1)...].allSatisfy({ $0 == " " || $0 == "\t" }) {
                        // A backslash that ends the text is a hard line break with nothing after it: kept for places,
                        // never shown or spoken.
                        text += "<span \(HTMLBlocks.roleAttribute)=\"hidden\">\\</span>"
                        index += 1
                        continue
                    }
                    if index + 1 < characters.count {
                        let next = characters[index + 1]
                        if next == "\n" {
                            text += "<br/>"
                            index += 2
                            continue
                        }
                        if next.isASCII, Self.isPunctuation(next) {
                            text += Self.escape(String(Character(next)))
                            index += 2
                            continue
                        }
                    }
                    text.append("\\")
                    index += 1
                case "`":
                    let run = characters[index...].prefix { $0 == "`" }.count
                    var search = index + run
                    var found: Int?
                    while search < characters.count {
                        if characters[search] == "`" {
                            let closing = characters[search...].prefix { $0 == "`" }.count
                            if closing == run { found = search; break }
                            search += closing
                        } else {
                            search += 1
                        }
                    }
                    if let found {
                        var code = Self.string(characters[(index + run)..<found]).replacingOccurrences(of: "\n", with: " ")
                        if code.count >= 2, code.hasPrefix(" "), code.hasSuffix(" "), code.contains(where: { $0 != " " }) {
                            code = String(code.dropFirst().dropLast())
                        }
                        text += "<code>" + Self.escape(code) + "</code>"
                        index = found + run
                    } else {
                        text += String(repeating: "`", count: run)
                        index += run
                    }
                case "*", "_", "~":
                    let run = characters[index...].prefix { $0 == character }.count
                    if character == "~", run != 2 {
                        text += String(repeating: "~", count: run)
                        index += run
                        continue
                    }
                    let before: Unicode.Scalar = index > 0 ? characters[index - 1] : " "
                    let after: Unicode.Scalar = index + run < characters.count ? characters[index + run] : " "
                    let leftFlanking = !after.properties.isWhitespace && (!Self.isPunctuation(after) || before.properties.isWhitespace || Self.isPunctuation(before))
                    let rightFlanking = !before.properties.isWhitespace && (!Self.isPunctuation(before) || after.properties.isWhitespace || Self.isPunctuation(after))
                    var canOpen = leftFlanking
                    var canClose = rightFlanking
                    if character == "_" {
                        canOpen = leftFlanking && (!rightFlanking || Self.isPunctuation(before))
                        canClose = rightFlanking && (!leftFlanking || Self.isPunctuation(after))
                    }
                    flushText()
                    pieces.append(.delimiter(Delimiter(character: character, count: run, canOpen: canOpen, canClose: canClose)))
                    index += run
                case "!" where index + 1 < characters.count && characters[index + 1] == "[":
                    if let link = link(in: characters, at: index + 1) {
                        let source = DocumentSupport.escapeXML(link.url, attribute: true)
                        let alt = DocumentSupport.escapeXML(Self.plain(inline(link.label)), attribute: true)
                        text += "<img src=\"\(source)\" alt=\"\(alt)\"/>"
                        index = link.end
                    } else {
                        text.append("!")
                        index += 1
                    }
                case "[":
                    if let link = link(in: characters, at: index) {
                        text += "<a href=\"\(DocumentSupport.escapeXML(link.url, attribute: true))\">" + inline(link.label) + "</a>"
                        index = link.end
                    } else if let label = footnote(in: characters, at: index) {
                        if generation >= 1, let number = footnoteNumbers[label] {
                            // Generation 1: the note's number, raised, as a book prints it.
                            text += "<a href=\"#\(Self.footnoteID(label))\" role=\"doc-noteref\"><sup>\(number)</sup></a>"
                        } else {
                            // A reference to a footnote: its text stays as it is written, and opens the note.
                            text += "<a href=\"#\(Self.footnoteID(label))\" role=\"doc-noteref\">[^" + label + "]</a>"
                        }
                        index += label.unicodeScalars.count + 3
                    } else {
                        text.append("[")
                        index += 1
                    }
                case "<":
                    // An autolink, raw inline HTML that is a whole tag, or a plain "<".
                    var end = index + 1
                    // Generation 1 reads a tag that runs over several lines, as converters write long ones
                    // ("<a href=…⏎class=…>"); generation 0 stops at the end of the line and shows it as text.
                    let spans = generation >= 1
                    let limit = spans ? min(characters.count, index + Self.longestTag) : characters.count
                    while end < limit, characters[end] != ">", characters[end] != "<", spans || characters[end] != "\n" { end += 1 }
                    if end < limit, characters[end] == ">" {
                        let inner = Self.string(characters[(index + 1)..<end])
                        if spans, inner.contains("\n"), !Self.isTag(inner) {
                            text += "&lt;"
                            index += 1
                            continue
                        }
                        if inner.contains("://") || inner.hasPrefix("mailto:"), !inner.contains(" ") {
                            text += "<a href=\"\(DocumentSupport.escapeXML(inner, attribute: true))\">" + Self.escape(inner) + "</a>"
                            index = end + 1
                            continue
                        }
                        if let first = inner.first, first.isLetter || first == "/" || first == "!" {
                            text += Self.string(characters[index...end])
                            index = end + 1
                            continue
                        }
                    }
                    text += "&lt;"
                    index += 1
                case "\n":
                    // Two spaces before the end of a line make a line break.
                    if text.hasSuffix("  ") {
                        while text.hasSuffix(" ") { text.removeLast() }
                        text += "<br/>"
                    } else {
                        while text.hasSuffix(" ") { text.removeLast() }
                        text += "\n"
                    }
                    index += 1
                case ">":
                    text += "&gt;"
                    index += 1
                default:
                    // Plain text up to the next character that may mean something, in one go.
                    var end = index + 1
                    while end < characters.count, !Self.isSpecial(characters[end].value) { end += 1 }
                    text.unicodeScalars.append(contentsOf: characters[index..<end])
                    index = end
                }
            }
            flushText()
            return Self.resolveEmphasis(pieces)
        }

        /// Characters `inline` looks at; everything else is copied as it is.
        private static func isSpecial(_ value: UInt32) -> Bool {
            switch value {
            case 0x5C, 0x60, 0x2A, 0x5F, 0x7E, 0x21, 0x5B, 0x3C, 0x3E, 0x0A: true
            default: false
            }
        }

        private static func isPunctuation(_ scalar: Unicode.Scalar) -> Bool {
            switch scalar.properties.generalCategory {
            case .connectorPunctuation, .dashPunctuation, .openPunctuation, .closePunctuation, .initialPunctuation,
                 .finalPunctuation, .otherPunctuation, .mathSymbol, .currencySymbol, .modifierSymbol, .otherSymbol: true
            default: false
            }
        }

        private static func string(_ scalars: ArraySlice<Unicode.Scalar>) -> String {
            var text = ""
            text.unicodeScalars.append(contentsOf: scalars)
            return text
        }

        /// Matches emphasis delimiters the CommonMark way: each closer takes the nearest opener of its kind.
        private static func resolveEmphasis(_ input: [Piece]) -> String {
            var pieces = input
            for closer in pieces.indices {
                guard case .delimiter(var close) = pieces[closer], close.canClose else { continue }
                var opener = closer - 1
                while close.count > 0, opener >= 0 {
                    guard case .delimiter(var open) = pieces[opener], open.active, open.canOpen, open.count > 0,
                          open.character == close.character else {
                        opener -= 1
                        continue
                    }
                    // The rule of three: a run that can both open and close does not pair with one whose lengths
                    // add up to a multiple of three, unless both are.
                    if (open.canClose || close.canOpen), (open.count + close.count) % 3 == 0, open.count % 3 != 0 || close.count % 3 != 0 {
                        opener -= 1
                        continue
                    }
                    let tag: String
                    let used: Int
                    if close.character == "~" {
                        tag = "s"
                        used = 2
                    } else {
                        used = open.count >= 2 && close.count >= 2 ? 2 : 1
                        tag = used == 2 ? "strong" : "em"
                    }
                    open.count -= used
                    close.count -= used
                    open.opens.insert("<\(tag)>", at: 0)
                    close.closes.append("</\(tag)>")
                    // Delimiters between the two can no longer pair.
                    for between in (opener + 1)..<closer {
                        if case .delimiter(var inner) = pieces[between] {
                            inner.active = false
                            pieces[between] = .delimiter(inner)
                        }
                    }
                    pieces[opener] = .delimiter(open)
                    if open.count == 0 { opener -= 1 }
                }
                pieces[closer] = .delimiter(close)
            }
            var html = ""
            for piece in pieces {
                switch piece {
                case .text(let text): html += text
                case .delimiter(let delimiter):
                    html += delimiter.closes.joined()
                    html += String(repeating: String(Character(delimiter.character)), count: delimiter.count)
                    html += delimiter.opens.joined()
                }
            }
            return html
        }

        /// The label of a reference "[^label]" at `start` to a footnote the text defines.
        private func footnote(in characters: [Unicode.Scalar], at start: Int) -> String? {
            guard !footnotes.isEmpty, start + 3 < characters.count, characters[start + 1] == "^" else { return nil }
            var end = start + 2
            while end < characters.count, characters[end].isASCII,
                  characters[end].properties.isAlphabetic || ("0"..."9").contains(characters[end]) || characters[end] == "-" {
                end += 1
            }
            guard end > start + 2, end < characters.count, characters[end] == "]" else { return nil }
            let label = Self.string(characters[(start + 2)..<end])
            return footnotes.contains(label) ? label : nil
        }

        /// "[label](url "title")", "[label][ref]", "[label][]" or "[label]" with a definition.
        private func link(in characters: [Unicode.Scalar], at start: Int) -> (label: String, url: String, end: Int)? {
            var depth = 0
            var index = start
            var close: Int?
            while index < characters.count {
                let character = characters[index]
                if character == "\\" { index += 2; continue }
                if character == "`" {
                    // A code span hides brackets.
                    let run = characters[index...].prefix { $0 == "`" }.count
                    var search = index + run
                    while search < characters.count, characters[search] != "`" { search += 1 }
                    index = search + run
                    continue
                }
                if character == "[" { depth += 1 }
                if character == "]" {
                    depth -= 1
                    if depth == 0 { close = index; break }
                }
                index += 1
            }
            guard let close else { return nil }
            let label = Self.string(characters[(start + 1)..<close])
            let after = close + 1
            if after < characters.count, characters[after] == "(" {
                var end = after + 1
                var parens = 1
                while end < characters.count {
                    if characters[end] == "\\" { end += 2; continue }
                    if characters[end] == "(" { parens += 1 }
                    if characters[end] == ")" { parens -= 1; if parens == 0 { break } }
                    end += 1
                }
                guard end < characters.count else { return nil }
                var inside = Self.string(characters[(after + 1)..<end]).trimmingCharacters(in: .whitespacesAndNewlines)
                var url: String
                if inside.hasPrefix("<"), let closeAngle = inside.firstIndex(of: ">") {
                    url = String(inside[inside.index(after: inside.startIndex)..<closeAngle])
                } else {
                    if let space = inside.firstIndex(where: { $0 == " " || $0 == "\n" }) { inside = String(inside[..<space]) }
                    url = inside
                }
                url = url.replacingOccurrences(of: "\\", with: "")
                return (label, url, end + 1)
            }
            var key = Renderer.referenceKey(label)
            var end = after
            if after + 1 < characters.count, characters[after] == "[" {
                if let closeRef = characters[(after + 1)...].firstIndex(of: "]") {
                    let reference = Self.string(characters[(after + 1)..<closeRef])
                    if !reference.isEmpty { key = Renderer.referenceKey(reference) }
                    end = closeRef + 1
                }
            }
            guard let found = references[key] else { return nil }
            return (label, found.url, end)
        }
    }
}
