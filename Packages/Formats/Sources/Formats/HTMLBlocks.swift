import CoreGraphics
import Foundation
import ReaderCore

/// Turns an XHTML document into reader blocks, with the styling the document and its stylesheets ask for.
///
/// Structure goes into the model's fields without touching the text: strike, small caps, inline
/// code, links and note references, `id` anchors, direction and language, ruby, list markers as `.marker` runs,
/// quotes, code lines, captions, note bodies and table cells as block roles, and what an `<img>` says about itself.
enum HTMLBlocks {
    nonisolated(unsafe) private static let scriptOrStylePattern = /(?is)<(script|style)\b[^>]*>.*?<\/(script|style)>/
    nonisolated(unsafe) private static let blockBreakPattern = /(?i)<\/(p|div|h[1-6]|li|blockquote)>|<br\s*\/?>/
    nonisolated(unsafe) private static let anyTagPattern = /<[^>]+>/
    nonisolated(unsafe) private static let schemePattern = /^[A-Za-z][A-Za-z0-9+.\-]*:/

    /// The attribute the app's own converters (Markdown) use to give a run a role: `hidden` or `marker`.
    static let roleAttribute = "data-jrl-role"
    /// The attribute the app's Markdown converter puts on a task list item (generation 1): `open` or `done`. The item's
    /// marker is then its box, "☐" or "☑" (after the number in a numbered list).
    static let taskAttribute = "data-jrl-task"

    /// `resolve` maps an image reference in the document to a path inside the book.
    /// `stylesheet` returns the sheet a `<link>` of the document points to, by the reference as written.
    /// `link` says where an `href` of the document goes; nil leaves the text without a link.
    static func parse(_ data: Data, resolve: @escaping (String) -> String,
                      stylesheet: @escaping (String) -> StyleSheet? = { _ in nil },
                      link: @escaping (String) -> Link? = { HTMLBlocks.link($0) }) -> [Block] {
        let prepared = HTMLEntities.replacingNamed(in: data)
        let builder = Builder(resolve: resolve, stylesheet: stylesheet, link: link)
        let parser = XMLParser(data: prepared)
        parser.delegate = builder
        parser.shouldResolveExternalEntities = false
        let complete = parser.parse()
        let blocks = builder.finish()
        if complete || !blocks.isEmpty { return blocks }
        return fallback(prepared)
    }

    /// Where an `href` goes: "#name" to the name in `document` (the document's own path in the book, "" for a book of
    /// one page), an address with a scheme (http, mailto) outside the book, anything else to a file of the book that
    /// `resolvePath` finds, and the name in it. Nil for an empty link or a script.
    static func link(_ href: String, document: String = "", resolvePath: (String) -> String = { $0 }) -> Link? {
        let trimmed = href.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let hash = trimmed.firstIndex(of: "#")
        let path = hash.map { String(trimmed[..<$0]) } ?? trimmed
        let fragment = hash.map { String(trimmed[trimmed.index(after: $0)...]) }
            .flatMap { $0.isEmpty ? nil : ($0.removingPercentEncoding ?? $0) }
        if path.isEmpty { return fragment.map { .inside(path: document, fragment: $0) } }
        if path.firstMatch(of: schemePattern) != nil {
            let lower = path.lowercased()
            if lower.hasPrefix("javascript:") || lower.hasPrefix("data:") { return nil }
            return .external(trimmed)
        }
        let resolved = resolvePath(path)
        guard !resolved.isEmpty || fragment != nil else { return nil }
        return .inside(path: resolved, fragment: fragment)
    }

    /// For markup an XML parser refuses: cut at block tags and drop the rest of the tags.
    static func fallback(_ data: Data) -> [Block] {
        var text = HTMLEntities.decodeText(data)
        guard !text.isEmpty else { return [] }
        if let body = text.range(of: "<body", options: .caseInsensitive) { text = String(text[body.lowerBound...]) }
        text = text.replacing(Self.scriptOrStylePattern, with: "")
        text = text.replacing(Self.blockBreakPattern, with: "\n")
        text = text.replacing(Self.anyTagPattern, with: "")
        text = HTMLEntities.decode(text)
        return text.split(whereSeparator: \.isNewline).compactMap { line in
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            return trimmed.isEmpty ? nil : .paragraph([TextRun(trimmed)])
        }
    }

    /// Drops the blank lines that would only double a gap: at either end of the chapter, after another
    /// blank line, and beside a separator or an image.
    static func tidyBlanks(_ blocks: [Block]) -> [Block] {
        func standsAlone(_ block: Block) -> Bool {
            switch block {
            case .blank, .separator, .image: true
            case .heading, .paragraph: false
            }
        }
        var result: [Block] = []
        result.reserveCapacity(blocks.count)
        for (index, block) in blocks.enumerated() {
            if block == .blank {
                guard let previous = result.last, !standsAlone(previous) else { continue }
                guard let next = blocks[(index + 1)...].first(where: { $0 != .blank }), !standsAlone(next) else { continue }
            }
            result.append(block)
        }
        return result
    }

    /// The pictures of `blocks` at `path` marked as the book's cover.
    static func markingCover(_ blocks: [Block], path: String?) -> [Block] {
        guard let path, !path.isEmpty else { return blocks }
        return blocks.map { block in
            guard case .image(var picture) = block, picture.path == path, picture.role == .body else { return block }
            picture.role = .cover
            return .image(picture)
        }
    }

    /// A note mark a link's text may be when the link has no `noteref` of its own: a number in brackets, or a short
    /// raised number, star, dagger or letter.
    static func isNoteMark(_ text: String, raised: Bool) -> Bool {
        let mark = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !mark.isEmpty, mark.count <= 6 else { return false }
        if mark.wholeMatch(of: /\[[0-9]{1,4}\]/) != nil { return true }
        guard raised else { return false }
        return mark.wholeMatch(of: /[\[(]?([0-9]{1,4}|[*†‡§¶]{1,3}|[a-z])[\])]?/) != nil
    }

    /// The style an element ends up with: its own rules laid over what it inherits.
    struct Computed {
        var bold = false
        var italic = false
        var underline = false
        /// Size relative to the reader's size.
        var scale = 1.0
        var family: [String] = []
        var align: TextAlign?
        var indent: Double?
        var raised = 0
        /// Side insets of this element and of every block around it.
        var left = Inset()
        var right = Inset()
        /// The element's own space above and below.
        var top: Double?
        var bottom: Double?
        var marker = true
        var strike = false
        var smallCaps = false
        /// Inline code (`code`, `kbd`, `samp`, `tt`), not inside `<pre>`.
        var code = false
        var direction: TextDirection?
        var language: String?
        var link: Link?
        var role: RunRole?

        func applying(_ declarations: StyleDeclarations, block: Bool, insets: Bool) -> Computed {
            var result = self
            result.top = nil
            result.bottom = nil
            if let value = declarations.bold { result.bold = value }
            if let value = declarations.italic { result.italic = value }
            if let value = declarations.underline { result.underline = value }
            if let value = declarations.strike { result.strike = value }
            if let value = declarations.smallCaps { result.smallCaps = value }
            if let value = declarations.direction { result.direction = value }
            switch declarations.size {
            case .relative(let factor): result.scale = scale * factor
            case .absolute(let factor): result.scale = factor
            case nil: break
            }
            result.scale = min(4, max(0.5, result.scale))
            if let value = declarations.family { result.family = value }
            if let value = declarations.align { result.align = value }
            if let value = declarations.indent { result.indent = value }
            if let value = declarations.marker { result.marker = value }
            if block {
                result.raised = 0
            } else if let value = declarations.raised {
                result.raised = value
            }
            if block, insets {
                for inset in [declarations.marginLeft, declarations.paddingLeft] {
                    result.left.em += inset?.em ?? 0
                    result.left.part += inset?.part ?? 0
                }
                for inset in [declarations.marginRight, declarations.paddingRight] {
                    result.right.em += inset?.em ?? 0
                    result.right.part += inset?.part ?? 0
                }
                if declarations.marginTop != nil || declarations.paddingTop != nil {
                    result.top = (declarations.marginTop ?? 0) + (declarations.paddingTop ?? 0)
                }
                if declarations.marginBottom != nil || declarations.paddingBottom != nil {
                    result.bottom = (declarations.marginBottom ?? 0) + (declarations.paddingBottom ?? 0)
                }
            }
            return result
        }

        var blockStyle: BlockStyle {
            var style = BlockStyle(align: align, indent: indent,
                                   left: Inset(em: max(0, rounded(left.em)), part: max(0, rounded(left.part))),
                                   right: Inset(em: max(0, rounded(right.em)), part: max(0, rounded(right.part))),
                                   scale: rounded(scale), family: family)
            style.direction = direction
            style.language = language
            return style
        }

        /// An empty run styled as text of this element looks inside `block`. Direction and language are the run's
        /// only where they differ from the block's.
        func run(in block: Computed) -> TextRun {
            var run = TextRun("", bold: bold, italic: italic, underline: underline, scale: rounded(scale / block.scale),
                              family: family == block.family ? [] : family, raised: raised)
            run.strike = strike
            run.smallCaps = smallCaps
            run.code = code
            run.role = role
            if direction != block.direction { run.direction = direction }
            if language != block.language, let language { run.language = language }
            if let link { run.link = link }
            return run
        }

        private func rounded(_ value: Double) -> Double { (value * 10_000).rounded() / 10_000 }
    }

    final class Builder: NSObject, XMLParserDelegate {
        private struct Frame {
            var style: Computed
            /// An empty run styled as this element's text.
            var run: TextRun
            var isBlock: Bool
            var isParagraph = false
            var isList = false
            var isItem = false
            var isPre = false
            /// 1...6 inside a heading, else 0.
            var heading = 0
            /// The heading was given a size of its own, not only the one everything around it has.
            var headingSized = false
            /// List marker waiting for the item's first line.
            var marker: String?
            /// True once something of this element is on the page, so its top space is spent.
            var started = false
            var emittedAtStart = 0
            /// How many `<blockquote>`s are open around and at this element.
            var quoteDepth = 0
            /// The element is the body of a note; `noteID` is its id, or the first id inside it.
            var isNote = false
            var noteID: String?
            /// The table cell the element is in.
            var cell: TableCell?
            var isTable = false
            var isTableHead = false
            /// Inside a `<figcaption>` or a table's `<caption>`.
            var caption = false
            /// Inside an element whose `epub:type` is `titlepage`.
            var titlePage = false
            var isRuby = false
            /// An `<a>`: the place in `runs` its text starts, the line it started on, and whether the book calls it a
            /// note reference.
            var linkRuns: Int?
            var linkLine = 0
            var noteRef = false
        }

        private struct TableState {
            var number: Int
            var row = -1
            var column = 0
            var head = false
            /// The last row each column is taken up to by a cell that spans rows.
            var taken: [Int: Int] = [:]
        }

        private var blocks: [Block] = []
        private let resolve: (String) -> String
        private let stylesheet: (String) -> StyleSheet?
        private let link: (String) -> Link?
        private var sheets: [StyleSheet] = []
        private var inlineStyles: [String: StyleDeclarations] = [:]
        private var frames: [Frame] = []
        private var path: [StyleSheet.Element] = []
        /// Whether each element of `path` marks poetry by its class name, and how many of them do.
        private var pathVerse: [Bool] = []
        private var verseDepth = 0
        /// Indexes into `frames` of the open block elements and of the open list items.
        private var blockFrames: [Int] = []
        private var itemFrames: [Int] = []
        private var lists: [(ordered: Bool, next: Int)] = []
        private var skipDepth = 0
        private var styleText: String?
        /// The text of the `<rt>` being skipped, for the ruby around it.
        private var rubyText: String?
        private var inBody = false
        private var runs: [TextRun] = []
        /// Counts the lines collected so far, so a place in `runs` is known to belong to the line still open.
        private var line = 0
        /// The next text starts a run of its own, even when it looks like the one before.
        private var splitNext = false
        private var emitted = 0
        /// Index into `frames` of the block element that owns the latest block.
        private var lastOwner = -1
        /// The block a `<br>` cut short; the text that follows continues it without a gap.
        private var breakIndex: Int?
        /// The previous line of the `<pre>` being read.
        private var preLine: Int?
        /// An empty line of the `<pre>` is waiting for the text after it.
        private var preGap = false
        /// The code group of the `<pre>` being read and the language its class names.
        private var preGroup = 0
        private var preLanguage: String?
        private var codeGroups = 0
        /// Ids waiting for the next block, and for the next text of the line.
        private var blockAnchors: [String] = []
        private var runAnchors: [String] = []
        private var tables: [TableState] = []
        private var tableCount = 0
        /// Where the base of the open `<ruby>` starts in `runs`, and on which line.
        private var rubyStart: Int?
        private var rubyLine = 0
        /// The latest picture, the block element it stands in and whether text stood before it on its line; text after
        /// it in the same element makes it a picture inside a line.
        private var lastImage: (block: Int, owner: Int)?

        init(resolve: @escaping (String) -> String, stylesheet: @escaping (String) -> StyleSheet?, link: @escaping (String) -> Link?) {
            self.resolve = resolve
            self.stylesheet = stylesheet
            self.link = link
        }

        private static let blockTags: Set<String> = [
            "html", "body", "p", "div", "li", "blockquote", "section", "article", "aside", "header", "footer", "nav", "main",
            "td", "th", "tr", "table", "thead", "tbody", "tfoot", "caption", "dl", "dd", "dt", "ul", "ol", "menu", "pre",
            "figure", "figcaption", "h1", "h2", "h3", "h4", "h5", "h6", "hr", "center", "address", "form", "fieldset",
            "details", "summary", "hgroup",
        ]
        private static let skipTags: Set<String> = ["script", "title", "template", "rt", "rp"]
        private static let headingLevels: [String: Int] = ["h1": 1, "h2": 2, "h3": 3, "h4": 4, "h5": 5, "h6": 6]
        private static let codeTags: Set<String> = ["code", "kbd", "samp", "tt"]
        /// `epub:type` and `role` words that make an element the body of a note, or a link a note reference.
        private static let noteWords: Set<Substring> = ["footnote", "endnote", "rearnote", "doc-footnote", "doc-endnote"]
        private static let noteRefWords: Set<Substring> = ["noteref", "doc-noteref"]
        /// A picture drawn in one colour on a transparent ground, as Standard Ebooks marks it (`epub:type` in its
        /// EPUB 3, the same word as a class in its compatible EPUB and Kindle books).
        private static let lineArtWords: Set<Substring> = [
            "se:image.color-depth.black-on-transparent", "epub-type-contains-word-se-image-color-depth-black-on-transparent",
            "se-image-color-depth-black-on-transparent",
        ]
        /// A picture inside a line is one this tall at most, in CSS pixels, when the file gives its size.
        private static let inlinePictureHeight = 48.0

        /// How elements look before any stylesheet is read.
        private static let defaults: [String: StyleDeclarations] = {
            func make(_ change: (inout StyleDeclarations) -> Void) -> StyleDeclarations {
                var declarations = StyleDeclarations()
                change(&declarations)
                return declarations
            }
            var table: [String: StyleDeclarations] = [:]
            for tag in ["b", "strong", "th"] { table[tag] = make { $0.bold = true } }
            for tag in ["i", "em", "cite", "dfn", "var", "address"] { table[tag] = make { $0.italic = true } }
            for tag in ["u", "ins"] { table[tag] = make { $0.underline = true } }
            for tag in ["s", "strike", "del"] { table[tag] = make { $0.strike = true } }
            for tag in ["code", "tt", "kbd", "samp", "pre"] { table[tag] = make { $0.family = ["monospace"] } }
            table["small"] = make { $0.size = .relative(0.8) }
            table["big"] = make { $0.size = .relative(1.2) }
            table["sup"] = make { $0.raised = 1; $0.size = .relative(0.75) }
            table["sub"] = make { $0.raised = -1; $0.size = .relative(0.75) }
            table["center"] = make { $0.align = .center }
            // A quotation's inset and bar are the reader's (`BlockRole.quote`), not a margin of the book's.
            table["dd"] = make { $0.marginLeft = Inset(em: 2) }
            return table
        }()

        /// Ends the document and returns its blocks.
        func finish() -> [Block] {
            flush()
            return HTMLBlocks.tidyBlanks(blocks)
        }

        // MARK: Elements

        func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?, attributes: [String: String]) {
            if skipDepth > 0 { skipDepth += 1; return }
            let tag = Self.localName(name)
            if tag == "style" {
                styleText = ""
                skipDepth = 1
                return
            }
            if tag == "link" {
                if let href = attributes["href"], !href.isEmpty,
                   attributes["rel"]?.lowercased().split(separator: " ").contains("stylesheet") == true,
                   StyleSheet.mediaApplies(attributes["media"] ?? ""),
                   let sheet = stylesheet(href), !sheet.isEmpty {
                    sheets.append(sheet)
                }
                skipDepth = 1
                return
            }
            if tag == "rt", rubyStart != nil { rubyText = "" }
            if Self.skipTags.contains(tag) { skipDepth = 1; return }

            var declarations = Self.defaults[tag] ?? StyleDeclarations()
            let ownAlign: TextAlign?
            switch attributes["align"]?.lowercased() {
            case "center", "middle": ownAlign = .center
            case "right": ownAlign = .right
            case "justify": ownAlign = .justify
            case "left": ownAlign = .left
            default: ownAlign = nil
            }
            if let ownAlign { declarations.align = ownAlign }
            let classes = attributes["class"].map { $0.split(whereSeparator: \.isWhitespace).map(String.init) } ?? []
            path.append(StyleSheet.Element(tag, id: attributes["id"], classes: classes))
            let verse = classes.contains { name in
                let lower = name.lowercased()
                return lower.contains("poem") || lower.contains("verse") || lower.contains("stanza") || lower.contains("poetry")
            }
            pathVerse.append(verse)
            if verse { verseDepth += 1 }
            if !sheets.isEmpty { StyleSheet.cascade(path, in: sheets, into: &declarations) }
            var inlineAlign: TextAlign?
            if let inline = attributes["style"], !inline.isEmpty {
                let parsed: StyleDeclarations
                if let known = inlineStyles[inline] {
                    parsed = known
                } else {
                    parsed = StyleDeclarations(css: inline)
                    inlineStyles[inline] = parsed
                }
                declarations.merge(parsed)
                inlineAlign = parsed.align
            }
            if declarations.display == StyleDeclarations.Display.none || declarations.hidden == true || attributes["hidden"] != nil {
                path.removeLast()
                if pathVerse.removeLast() { verseDepth -= 1 }
                skipDepth = 1
                return
            }

            let isBlock = declarations.display.map { $0 == .block } ?? Self.blockTags.contains(tag)
            if isBlock {
                endLine()
                breakIndex = nil
                lastImage = nil
            }
            if tag == "body" { inBody = true }
            let parent = frames.last
            // The page margins are the reader's, so the ones a book puts on the whole page are not taken.
            var style = (parent?.style ?? Computed()).applying(declarations, block: isBlock, insets: tag != "body" && tag != "html")
            let types = Self.words(attributes["epub:type"] ?? attributes["epub-type"]) + Self.words(attributes["role"])
            let isPre = tag == "pre" || parent?.isPre == true
            style.code = !isPre && (style.code || Self.codeTags.contains(tag))
            switch attributes["dir"]?.lowercased() {
            case "rtl": style.direction = .rtl
            case "ltr": style.direction = .ltr
            default: break
            }
            if let language = attributes["xml:lang"] ?? attributes["lang"] {
                let trimmed = language.trimmingCharacters(in: .whitespaces)
                style.language = trimmed.isEmpty ? nil : trimmed
            }
            switch attributes[HTMLBlocks.roleAttribute] {
            case "hidden": style.role = .hidden
            case "marker": style.role = .marker
            default: break
            }
            var linkRuns: Int?
            if tag == "a", let href = attributes["href"] {
                style.link = link(href)
                linkRuns = runs.count
                splitNext = true
            }
            let enclosing = isBlock ? style : (blockFrames.last.map { frames[$0].style } ?? style)
            var frame = Frame(style: style, run: style.run(in: enclosing), isBlock: isBlock)
            frame.emittedAtStart = emitted
            frame.heading = Self.headingLevels[tag] ?? parent?.heading ?? 0
            if Self.headingLevels[tag] != nil {
                frame.headingSized = declarations.size != nil
            } else if frame.heading > 0 {
                frame.headingSized = parent?.headingSized == true || (isBlock && declarations.size != nil)
            }
            frame.isPre = isPre
            frame.isParagraph = tag == "p"
            frame.quoteDepth = (parent?.quoteDepth ?? 0) + (tag == "blockquote" ? 1 : 0)
            frame.caption = parent?.caption == true || tag == "figcaption" || (tag == "caption" && !tables.isEmpty)
            frame.titlePage = parent?.titlePage == true || types.contains("titlepage")
            frame.cell = parent?.cell
            frame.isNote = types.contains { Self.noteWords.contains($0) }
            if frame.isNote { frame.noteID = attributes["id"].flatMap { $0.isEmpty ? nil : $0 } }
            frame.linkRuns = linkRuns
            frame.linkLine = line
            frame.noteRef = types.contains { Self.noteRefWords.contains($0) }

            switch tag {
            case "ul", "ol", "menu":
                frame.isList = true
                lists.append((ordered: tag == "ol", next: attributes["start"].flatMap { Int($0) } ?? 1))
            case "li":
                frame.isItem = true
                if !style.marker {
                    frame.marker = nil
                } else if let list = lists.last, list.ordered {
                    let number = attributes["value"].flatMap { Int($0) } ?? list.next
                    lists[lists.count - 1].next = number + 1
                    frame.marker = "\(number).\u{A0}"
                } else {
                    frame.marker = "•\u{A0}"
                }
                if frame.marker != nil, let task = attributes[HTMLBlocks.taskAttribute] {
                    let box = task == "done" ? "☑\u{A0}" : "☐\u{A0}"
                    frame.marker = lists.last?.ordered == true ? (frame.marker ?? "") + box : box
                }
            case "pre":
                if parent?.isPre != true {
                    preLine = nil
                    preGap = false
                    preGroup = codeGroups
                    codeGroups += 1
                    preLanguage = Self.codeLanguage(classes: classes, attributes: attributes)
                }
            case "table":
                frame.isTable = true
                tables.append(TableState(number: tableCount))
                tableCount += 1
            case "thead":
                if !tables.isEmpty {
                    frame.isTableHead = true
                    tables[tables.count - 1].head = true
                }
            case "tr":
                if !tables.isEmpty {
                    tables[tables.count - 1].row += 1
                    tables[tables.count - 1].column = 0
                }
            case "td", "th":
                if !tables.isEmpty { frame.cell = placeCell(header: tag == "th", attributes: attributes, align: inlineAlign ?? ownAlign) }
            case "ruby":
                frame.isRuby = true
                rubyStart = runs.count
                rubyLine = line
                splitNext = true
            default:
                if isPre, preLanguage == nil { preLanguage = Self.codeLanguage(classes: classes, attributes: attributes) }
            }

            // An id names the place where the element starts: the next block, or the next text of the line.
            if let id = attributes["id"] ?? (tag == "a" ? attributes["name"] : nil), !id.isEmpty {
                if isBlock || !lineHasText { blockAnchors.append(id) } else { runAnchors.append(id) }
            }

            if isBlock { blockFrames.append(frames.count) }
            if frame.isItem { itemFrames.append(frames.count) }
            frames.append(frame)

            switch tag {
            case "br":
                lineBreak()
            case "hr":
                emit(.separator)
            case "img", "image":
                let source = attributes["src"] ?? attributes["xlink:href"] ?? attributes["href"]
                if let source, !source.isEmpty {
                    let before = lineHasText
                    endLine()
                    breakIndex = nil
                    var picture = Picture(path: resolve(source), alt: attributes["alt"] ?? "",
                                          size: Self.size(attributes["width"], attributes["height"]))
                    if types.contains(where: { Self.lineArtWords.contains($0) })
                        || classes.contains(where: { Self.lineArtWords.contains(Substring($0.lowercased())) }) {
                        picture.tone = .lineArt
                    }
                    if frame.titlePage {
                        picture.role = .titlePage
                    } else if types.contains("presentation") || types.contains("none") || attributes["aria-hidden"] == "true" {
                        picture.role = .decoration
                    }
                    emit(.image(picture))
                    lastImage = (blocks.count - 1, blockFrames.last ?? -1)
                    if before { markInline() }
                }
            default:
                break
            }
        }

        func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
            if skipDepth > 0 {
                skipDepth -= 1
                if skipDepth == 0, let css = styleText {
                    let sheet = StyleSheet(css: css)
                    if !sheet.isEmpty { sheets.append(sheet) }
                    styleText = nil
                }
                if skipDepth == 0, let text = rubyText {
                    rubyText = nil
                    attachRuby(text)
                }
                return
            }
            guard let frame = frames.last else { return }
            let depth = frames.count - 1
            if frame.linkRuns != nil { endLink(frame) }
            if frame.isBlock {
                endLine()
                breakIndex = nil
                if frame.isParagraph, emitted == frame.emittedAtStart { emit(.blank) }
                if let bottom = frame.style.bottom, emitted > frame.emittedAtStart, let last = blocks.indices.last {
                    if lastOwner == depth {
                        setSpace(at: last, bottom: bottom)
                    } else if bottom > 0 {
                        setSpace(at: last, bottom: max(bottom, space(at: last).bottom ?? 0))
                    }
                }
                blockFrames.removeLast()
                if lastImage?.owner == depth { lastImage = nil }
            }
            if frame.isList { lists.removeLast() }
            if frame.isItem { itemFrames.removeLast() }
            if frame.isPre, !(depth > 0 && frames[depth - 1].isPre) { preLine = nil; preGap = false; preLanguage = nil }
            if frame.isTable, !tables.isEmpty { tables.removeLast() }
            if frame.isTableHead, !tables.isEmpty { tables[tables.count - 1].head = false }
            if frame.isRuby {
                rubyStart = nil
                splitNext = true
            }
            frames.removeLast()
            path.removeLast()
            if pathVerse.removeLast() { verseDepth -= 1 }
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) {
            if styleText != nil { styleText? += string; return }
            if skipDepth > 0, rubyText != nil { rubyText? += string; return }
            guard skipDepth == 0, inBody, let frame = frames.last else { return }
            guard frame.isPre else { append(string, as: frame.run); return }
            var first = true
            for line in string.split(separator: "\n", omittingEmptySubsequences: false) {
                if !first { endPreLine() }
                first = false
                if !line.isEmpty { append(String(line), as: frame.run) }
            }
        }

        func parser(_ parser: XMLParser, foundCDATA CDATABlock: Data) {
            self.parser(parser, foundCharacters: String(decoding: CDATABlock, as: UTF8.self))
        }

        private static func localName(_ name: String) -> String {
            guard let colon = name.lastIndex(of: ":") else { return name.lowercased() }
            return name[name.index(after: colon)...].lowercased()
        }

        private static func words(_ value: String?) -> [Substring] {
            guard let value else { return [] }
            return value.lowercased().split(whereSeparator: \.isWhitespace)
        }

        /// The language a code block's class names: "language-swift", "lang-swift", Pandoc's "sourceCode swift".
        private static func codeLanguage(classes: [String], attributes: [String: String]) -> String? {
            if let named = attributes["data-lang"] ?? attributes["data-language"], !named.isEmpty { return named }
            for (index, name) in classes.enumerated() {
                for prefix in ["language-", "lang-"] where name.lowercased().hasPrefix(prefix) && name.count > prefix.count {
                    return String(name.dropFirst(prefix.count))
                }
                if name == "sourceCode", index + 1 < classes.count { return classes[index + 1] }
            }
            return nil
        }

        /// The size an `<img>` states in CSS pixels; nil unless both sides are plain numbers.
        private static func size(_ width: String?, _ height: String?) -> CGSize? {
            func pixels(_ text: String?) -> Double? {
                guard var text = text?.trimmingCharacters(in: .whitespaces).lowercased() else { return nil }
                if text.hasSuffix("px") { text.removeLast(2) }
                guard let value = Double(text), value.isFinite, value > 0 else { return nil }
                return value
            }
            guard let width = pixels(width), let height = pixels(height) else { return nil }
            return CGSize(width: width, height: height)
        }

        // MARK: Structure

        /// The place of a `<td>` or `<th>` in the open table: the next column of the row no cell above still takes up.
        private func placeCell(header: Bool, attributes: [String: String], align: TextAlign?) -> TableCell {
            var table = tables[tables.count - 1]
            if table.row < 0 { table.row = 0 }
            while (table.taken[table.column] ?? -1) >= table.row { table.column += 1 }
            let rowSpan = max(1, attributes["rowspan"].flatMap { Int($0.trimmingCharacters(in: .whitespaces)) } ?? 1)
            let columnSpan = max(1, attributes["colspan"].flatMap { Int($0.trimmingCharacters(in: .whitespaces)) } ?? 1)
            let cell = TableCell(table: table.number, row: table.row, column: table.column, rowSpan: rowSpan, columnSpan: columnSpan,
                                 header: header || table.head, align: align)
            if rowSpan > 1 {
                for column in table.column..<(table.column + columnSpan) { table.taken[column] = table.row + rowSpan - 1 }
            }
            table.column += columnSpan
            tables[tables.count - 1] = table
            return cell
        }

        /// At the end of an `<a>`: a link the book calls a note reference, or whose text is a note mark, opens the note.
        private func endLink(_ frame: Frame) {
            splitNext = true
            guard let start = frame.linkRuns, frame.linkLine == line, start < runs.count,
                  case .inside(let path, let fragment?)? = frame.style.link else { return }
            let text = runs[start...].map(\.text).joined()
            let raised = frame.style.raised > 0 || runs[start...].contains { $0.raised > 0 }
            guard !text.allSatisfy(\.isWhitespace), frame.noteRef || HTMLBlocks.isNoteMark(text, raised: raised) else { return }
            let note = Link.note(id: path.isEmpty ? "#\(fragment)" : "\(path)#\(fragment)")
            for index in start..<runs.count {
                runs[index].link = note
                runs[index].role = .noteRef
            }
        }

        /// The text of an `<rt>` set over the base read since the ruby or its previous `<rt>`.
        private func attachRuby(_ text: String) {
            let annotation = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let start = rubyStart else { return }
            defer {
                rubyStart = runs.count
                rubyLine = line
                splitNext = true
            }
            guard !annotation.isEmpty, rubyLine == line, start < runs.count,
                  let base = runs[start...].firstIndex(where: { $0.text.unicodeScalars.contains { !Self.isSpace($0) } }) else { return }
            runs[base].ruby = (runs[base].ruby ?? "") + annotation
        }

        /// The roles, cell, language, direction and anchors of a block made inside `owner`.
        private func decorate(_ style: inout BlockStyle, owner: Int) {
            let frame = frames[owner]
            if !blockAnchors.isEmpty {
                style.anchors = blockAnchors
                blockAnchors = []
            }
            if let cell = frame.cell { style.table = cell }
            if let note = frames[...owner].lastIndex(where: \.isNote) {
                if frames[note].noteID == nil { frames[note].noteID = style.anchors.first }
                if let id = frames[note].noteID {
                    style.role = .noteBody(id: id)
                    return
                }
            }
            if frame.isPre {
                style.role = .code(group: preGroup, language: preLanguage)
            } else if frame.caption {
                style.role = .caption
            } else if frame.quoteDepth > 0 {
                style.role = .quote(depth: frame.quoteDepth)
            }
        }

        /// The latest picture stands inside a line of text: say so, unless the file makes it too tall for a line.
        private func markInline() {
            guard let image = lastImage else { return }
            lastImage = nil
            guard blocks.indices.contains(image.block), case .image(var picture) = blocks[image.block] else { return }
            if let size = picture.size, size.height > Self.inlinePictureHeight { return }
            picture.inline = true
            blocks[image.block] = .image(picture)
        }

        // MARK: Text

        /// True when the line being collected has some text that is not space.
        private var lineHasText: Bool {
            runs.contains { $0.role != .hidden && $0.text.unicodeScalars.contains { !Self.isSpace($0) } }
        }

        private func append(_ text: String, as style: TextRun) {
            var style = style
            let visible = text.unicodeScalars.contains { !Self.isSpace($0) }
            if visible, !runAnchors.isEmpty {
                if lineHasText {
                    style.anchor = runAnchors.removeFirst()
                } else {
                    blockAnchors += runAnchors
                    runAnchors = []
                }
            }
            if visible, style.role != .hidden, let image = lastImage, image.owner == (blockFrames.last ?? -1) { markInline() }
            if !splitNext, let last = runs.indices.last, runs[last].sameStyle(as: style) {
                runs[last].text += text
            } else {
                var run = style
                run.text = text
                runs.append(run)
            }
            splitNext = false
        }

        /// Ends the line being collected, whatever kind of element it is in.
        private func endLine() {
            if frames.last?.isPre == true { endPreLine(last: true) } else { flush() }
        }

        /// Turns the collected runs into a paragraph or a heading.
        private func flush() {
            line += 1
            // Ids still waiting for text of this line point at what comes next.
            if !runAnchors.isEmpty {
                blockAnchors += runAnchors
                runAnchors = []
            }
            guard !runs.isEmpty else { return }
            let collected = runs
            runs.removeAll(keepingCapacity: true)
            guard let owner = blockFrames.last else { return }
            let clean = Self.tidy(collected)
            if clean.isEmpty {
                // A line of nothing but no-break or wide spaces is an empty line made on purpose.
                if Self.holdsHardSpace(collected) { emit(.blank) }
                return
            }
            emitText(clean, owner: owner)
        }

        /// `<br>`: ends the line; on a line that is already empty it leaves a blank one.
        private func lineBreak() {
            lastImage = nil
            if frames.last?.isPre == true { endPreLine(); return }
            if runs.contains(where: { $0.text.unicodeScalars.contains { !Self.isSpace($0) } }) {
                let before = emitted
                flush()
                if emitted > before { breakIndex = blocks.count - 1 }
            } else {
                runs.removeAll(keepingCapacity: true)
                line += 1
                emit(.blank)
            }
        }

        /// One line of preformatted text: spaces are kept, and the lines stand tight together.
        private func endPreLine(last: Bool = false) {
            let collected = runs
            runs.removeAll(keepingCapacity: true)
            line += 1
            if !runAnchors.isEmpty {
                blockAnchors += runAnchors
                runAnchors = []
            }
            guard let owner = blockFrames.last else { return }
            var line: [TextRun] = []
            var leading = true
            for run in collected {
                var text = ""
                for scalar in run.text.unicodeScalars {
                    if scalar == "\r" { continue }
                    if leading, scalar == " " {
                        text.unicodeScalars.append("\u{A0}")
                    } else if leading, scalar == "\t" {
                        text += "\u{A0}\u{A0}\u{A0}\u{A0}"
                    } else {
                        leading = false
                        text.unicodeScalars.append(scalar)
                    }
                }
                guard !text.isEmpty else { continue }
                var copy = run
                copy.text = text
                line.append(copy)
            }
            Self.trimEnd(&line)
            if line.isEmpty {
                // Empty lines count only between lines of text.
                preGap = preLine != nil && !last
                return
            }
            if preGap { emit(.blank) }
            preGap = false
            breakIndex = preLine
            emitText(line, owner: owner)
            preLine = blocks.count - 1
            breakIndex = nil
        }

        private func emitText(_ text: [TextRun], owner: Int) {
            let frame = frames[owner]
            var style = frame.style.blockStyle
            style.top = spendTop(owner: owner)
            if let previous = breakIndex {
                // The line continues a block: no gap between the two and no first-line indent of its own.
                setSpace(at: previous, bottom: 0)
                style.top = 0
                style.continues = true
                if style.indent != nil { style.indent = 0 }
            }
            decorate(&style, owner: owner)
            let heading = frames.last?.heading ?? 0
            if heading > 0 {
                // A size the heading only inherits says nothing about headings: the reader's own sizes stand.
                if frames.last?.headingSized != true { style.scale = 1 }
                emit(.heading(text, level: heading, style: style))
                return
            }
            var runs = text
            // Books mark poetry by class name; its lines are never indented.
            style.verse = verseDepth > 0
            if let item = itemFrames.last {
                style.listLevel = max(1, lists.count)
                if let marker = frames[item].marker {
                    frames[item].marker = nil
                    var run = TextRun(marker)
                    run.role = .marker
                    runs.insert(run, at: 0)
                }
            }
            emit(.paragraph(runs, style: style))
        }

        private func emit(_ block: Block) {
            if case .paragraph = block {} else if case .heading = block {} else { _ = spendTop(owner: -1) }
            blocks.append(block)
            emitted += 1
            lastOwner = blockFrames.last ?? -1
        }

        /// The space above the first thing inside the open elements: the owner's own, or a larger one of an
        /// element around it that starts here too.
        private func spendTop(owner: Int) -> Double? {
            var top: Double?
            var index = frames.count - 1
            while index >= 0, !frames[index].started {
                if let space = frames[index].style.top, index == owner || space > 0 {
                    top = max(top ?? 0, space)
                }
                frames[index].started = true
                index -= 1
            }
            return top
        }

        private func space(at index: Int) -> (top: Double?, bottom: Double?) {
            switch blocks[index] {
            case .paragraph(_, let style), .heading(_, _, let style): (style.top, style.bottom)
            default: (nil, nil)
            }
        }

        private func setSpace(at index: Int, bottom: Double) {
            switch blocks[index] {
            case .paragraph(let runs, var style):
                style.bottom = bottom
                blocks[index] = .paragraph(runs, style: style)
            case .heading(let runs, let level, var style):
                style.bottom = bottom
                blocks[index] = .heading(runs, level: level, style: style)
            default:
                break
            }
        }

        // MARK: Whitespace

        private static func isSpace(_ scalar: Unicode.Scalar) -> Bool {
            scalar.properties.isWhitespace || scalar == "\u{200B}" || scalar == "\u{FEFF}"
        }

        private static func holdsHardSpace(_ runs: [TextRun]) -> Bool {
            runs.contains { $0.text.unicodeScalars.contains { !$0.isASCII && $0.properties.isWhitespace } }
        }

        /// Collapses ordinary whitespace to single spaces, joins runs that look the same and drops every
        /// kind of space at the two ends of the line.
        static func tidy(_ runs: [TextRun]) -> [TextRun] {
            var result: [TextRun] = []
            var afterSpace = true
            for run in runs {
                var text = ""
                text.reserveCapacity(run.text.utf8.count)
                for scalar in run.text.unicodeScalars {
                    switch scalar {
                    case " ", "\t", "\n", "\r", "\u{0C}":
                        if !afterSpace { text.unicodeScalars.append(" ") }
                        afterSpace = true
                    default:
                        text.unicodeScalars.append(scalar)
                        afterSpace = false
                    }
                }
                guard !text.isEmpty else { continue }
                if let last = result.indices.last, result[last].sameStyle(as: run) {
                    result[last].text += text
                } else {
                    var copy = run
                    copy.text = text
                    result.append(copy)
                }
            }
            while let first = result.first {
                let kept = String(first.text.unicodeScalars.drop(while: isSpace))
                if kept.isEmpty { result.removeFirst(); continue }
                result[0].text = kept
                break
            }
            trimEnd(&result)
            return result
        }

        private static func trimEnd(_ runs: inout [TextRun]) {
            while let last = runs.last {
                var scalars = last.text.unicodeScalars
                while let scalar = scalars.last, isSpace(scalar) { scalars.removeLast() }
                if scalars.isEmpty { runs.removeLast(); continue }
                runs[runs.count - 1].text = String(scalars)
                break
            }
        }
    }
}
