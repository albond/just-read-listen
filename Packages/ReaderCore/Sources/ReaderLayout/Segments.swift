import CoreText
import Foundation
import NaturalLanguage
import ReaderCore

/// Turns the blocks of a chapter into styled text and cuts it into pages.
public enum Paginator {
    /// A stretch of chapter text with no pictures in it, or one picture.
    public enum Segment: @unchecked Sendable {
        case text(TextStretch)
        /// A picture, by where the book keeps it; its pixels are decoded only when it is drawn.
        case image(BookPicture.Ref, block: Int)
    }

    private static let strokeWidthKey = NSAttributedString.Key(kCTStrokeWidthAttributeName as String)
    private static let underlineStyleKey = NSAttributedString.Key(kCTUnderlineStyleAttributeName as String)
    private static let baselineOffsetKey = NSAttributedString.Key(kCTBaselineOffsetAttributeName as String)
    private static let languageKey = NSAttributedString.Key(kCTLanguageAttributeName as String)
    private static let writingDirectionKey = NSAttributedString.Key(kCTWritingDirectionAttributeName as String)

    /// Styled text of a chapter, cut at pictures. The page view, the scrolling view and the picture shown while
    /// a book opens are all laid out from this.
    ///
    /// `range` limits the result to some of the blocks; they are still set as part of the whole chapter, so the
    /// same block comes out the same whether its neighbours are asked for or not.
    public static func segments(blocks: [Block], range: Range<Int>? = nil, typography: Typography, fonts: FontBook) -> [Segment] {
        let t = typography, metrics = t.metrics, size = t.size
        let upper = min(range?.upperBound ?? blocks.count, blocks.count)
        var lower = min(max(range?.lowerBound ?? 0, 0), upper)
        // The length the lines of a hard-wrapped plain text file were cut at, when its lines say so.
        let wrap = t.joinLines == .never ? nil : wrapColumns(blocks)
        // A line joined to the one before it is set together with it.
        while lower > 0, joins(blocks, lower - 1, typography: t, wrap: wrap) { lower -= 1 }
        let sample = sampleText(blocks)
        let locale = hyphenationLocale(sample: sample, typography: t)
        // The alphabet a dictionary hyphenates; a paragraph in another alphabet is not broken by its rules.
        let dictionaryAlphabet = locale.flatMap { Alphabet(script: Locale.Language(identifier: $0.identifier).script?.identifier) }
        // The direction of a paragraph that has no letter to say it: the chapter's, then the book language's.
        let chapterDirection = Script.direction(of: sample)
            ?? (t.language.map { Locale.Language(identifier: $0).characterDirection == .rightToLeft } == true ? .rtl : .ltr)

        // Cells of tables with columns, set side by side where the width allows.
        let slots = TableSlots.make(blocks, size: size) { index in
            blocks[index].style?.direction ?? Script.direction(of: blocks[index].plainText.prefix(400)) ?? chapterDirection
        }
        // The book keeps the lines of paragraphs set before (`ParagraphLineCache`): the stretches set from here use them.
        let lineCache = fonts.paragraphLines
        var linkInk: CGColor?
        var smallCapsFaces: [ObjectIdentifier: CTFont] = [:]

        var result: [Segment] = []
        var buffer = NSMutableAttributedString()
        buffer.beginEditing()
        var starts: [(offset: Int, block: Int)] = []
        var shapes: [ParagraphShape] = []
        var points: [TextStretch.SourcePoint] = []
        var lengths: [Int: Int] = [:]
        /// Height of blank lines waiting for the next paragraph.
        var blank: CGFloat = 0
        /// Space the previous paragraph of the stretch asked for below itself, in ordinary gaps; nil is "said nothing".
        var above: Double??
        /// The paragraph still open because the next line joins it.
        var open = false
        var lastWasSpace = false
        /// A run of the open paragraph names its own language.
        var runLanguages = false
        var seenText = blocks[..<lower].contains { if case .blank = $0 { false } else { true } }

        let bodyAttributes: [NSAttributedString.Key: Any] = [Typesetter.fontKey: metrics.body, Typesetter.colorKey: t.ink]

        func appendString(_ string: String, attributes: [NSAttributedString.Key: Any]) {
            let start = buffer.length
            buffer.mutableString.append(string)
            let added = buffer.length - start
            if added > 0 {
                buffer.setAttributes(attributes, range: NSRange(location: start, length: added))
            }
        }

        func utf16Length(of block: Block) -> Int {
            switch block {
            case .heading(let runs, _, _), .paragraph(let runs, _):
                var sum = 0
                for run in runs { sum += (run.text as NSString).length }
                return sum
            case .image, .separator, .blank:
                return 0
            }
        }

        /// From here on the set text shows `block` from `offset` on.
        func mark(_ block: Int, _ offset: Int) {
            let layout = buffer.length
            if let last = points.last, last.block == block, last.offset + (layout - last.layout) == offset { return }
            points.append(TextStretch.SourcePoint(layout: layout, block: block, offset: offset))
        }

        /// Starts a block in the set text.
        func enter(block index: Int) {
            starts.append((buffer.length, index))
            lengths[index] = utf16Length(of: blocks[index])
            mark(index, 0)
        }

        /// Appends a piece of a block's text as it is set, and where it stands in the block.
        func append(_ piece: SetPiece, block: Int, from source: Int, attributes: [NSAttributedString.Key: Any]) {
            for pair in piece.pairs {
                // A point stands at the set character it starts from, so it is made as the buffer reaches it.
                let layout = buffer.length + pair.out
                if let last = points.last, last.block == block, last.offset + (layout - last.layout) == source + pair.src { continue }
                points.append(TextStretch.SourcePoint(layout: layout, block: block, offset: source + pair.src))
            }
            appendString(piece.text, attributes: attributes)
        }

        func flush() {
            buffer.endEditing()
            if buffer.length > 0 {
                result.append(.text(TextStretch(text: buffer, starts: starts, paragraphs: shapes, hyphenation: locale, softHyphens: t.hyphenate,
                                                points: points, lengths: lengths, lineCache: lineCache)))
            }
            buffer = NSMutableAttributedString()
            buffer.beginEditing()
            starts = []
            shapes = []
            points = []
            lengths = [:]
            blank = 0
            above = nil
            open = false
        }

        /// The book's vertical space in ordinary gaps; "Remove blank lines" keeps it small. Lines of preformatted
        /// text stand tight whatever the switch says: that is how the text is built, not how it is dressed.
        func gap(_ em: Double?, always: Bool = false) -> Double? {
            guard t.bookStyles || always, let em else { return nil }
            return t.trim ? min(max(em, 0), 0.3) : max(em, 0)
        }

        /// Space above a paragraph: what the larger of the two wishes leaves after the space already below the
        /// previous paragraph.
        func before(top: Double?) -> CGFloat {
            guard let below = above else { return 0 }
            return CGFloat(max((top ?? 1) - (below ?? 1), 0)) * metrics.gap
        }

        func begin(_ shape: ParagraphShape, bottom: Double?) {
            var shape = shape
            shape.range = NSRange(location: buffer.length, length: 0)
            shape.before += blank
            shape.after = CGFloat(bottom ?? 1) * metrics.gap
            blank = 0
            above = .some(bottom)
            shapes.append(shape)
        }

        func close() {
            appendString("\n", attributes: bodyAttributes)
            let last = shapes.count - 1
            shapes[last].range.length = buffer.length - shapes[last].range.location
            // The whole paragraph, its closing break included, carries its direction and language, so a line made of
            // any part of it is read the same way.
            if let style = Typesetter.paragraphStyles[shapes[last].direction] {
                buffer.addAttribute(Typesetter.paragraphStyleKey, value: style, range: shapes[last].range)
            }
            if let language = shapes[last].language {
                if runLanguages {
                    // A run that names its own language keeps it.
                    var bare: [NSRange] = []
                    buffer.enumerateAttribute(languageKey, in: shapes[last].range) { value, range, _ in
                        if value == nil { bare.append(range) }
                    }
                    for range in bare { buffer.addAttribute(languageKey, value: language, range: range) }
                } else {
                    buffer.addAttribute(languageKey, value: language, range: shapes[last].range)
                }
            }
            runLanguages = false
            open = false
            lastWasSpace = false
        }

        /// The direction, language and hyphenation of a paragraph that opens with `text`: the direction and language
        /// the file gives the block, else those its letters and the book's language say.
        func script(_ text: String, style: BlockStyle, into shape: inout ParagraphShape) {
            let head = text.prefix(400)
            shape.direction = style.direction ?? Script.direction(of: head) ?? chapterDirection
            // The block's own language only where it is a right-to-left one: a book-wide `lang="en"` of a Persian
            // book's template must not take the Persian letter forms from its paragraphs.
            shape.language = style.language.flatMap { paragraphLanguage(head, direction: shape.direction, book: $0) }
                ?? paragraphLanguage(head, direction: shape.direction, book: t.language)
            if let dictionaryAlphabet, let own = Alphabet.dominant(in: head), own != dictionaryAlphabet { shape.dictionary = false }
        }

        /// Insets on the start and end sides. The book's own margins are physical (CSS `margin-left` is left in a
        /// right-to-left paragraph too); list depth is on the start side.
        func insets(_ style: BlockStyle, into shape: inout ParagraphShape) {
            shape.start = CGFloat(style.listLevel) * size * 1.2
            guard t.bookStyles else { return }
            let (startInset, endInset) = shape.direction == .rtl ? (style.right, style.left) : (style.left, style.right)
            shape.start += CGFloat(startInset.em) * size
            shape.startPart = CGFloat(startInset.part)
            shape.end = CGFloat(endInset.em) * size
            shape.endPart = CGFloat(endInset.part)
        }

        /// The alignment the book asks for, in the paragraph's own terms: left and right are physical sides.
        func bookAlign(_ align: TextAlign?, _ direction: TextDirection) -> ParagraphShape.Align? {
            guard t.bookStyles, let align else { return nil }
            switch align {
            case .center: return .center
            case .justify: return .justify
            case .left: return direction == .rtl ? .end : .start
            case .right: return direction == .rtl ? .start : .end
            case .start: return .start
            case .end: return .end
            }
        }

        /// Wrapped lines of a list item start under the text after the marker; a later paragraph of the item
        /// lines up with that text too, taking the width of a bullet as the marker's.
        func hang(_ runs: [TextRun], _ style: BlockStyle, _ blockScale: Double, into shape: inout ParagraphShape) {
            let text = runs.map(\.text).joined()
            let face = fonts.face(families: style.family, bold: false, italic: false,
                                  size: size * CGFloat(min(max(blockScale, 0.5), 4)), typography: t)
            func width(_ marker: String) -> CGFloat {
                let line = CTLineCreateWithAttributedString(NSAttributedString(string: marker, attributes: [.font: face.font]))
                return CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
            }
            if let first = runs.first, first.role == .marker, !first.text.isEmpty {
                // The reader of the book marked the marker: the text after it lines up the wrapped lines.
                let marker = width(first.text)
                shape.start += marker
                shape.first = -marker
                return
            }
            if let space = text.prefix(12).firstIndex(of: "\u{A0}") {
                let head = text[..<space]
                if head == "•" || (head.hasSuffix(".") && head.dropLast().allSatisfy(\.isNumber) && head.count > 1) {
                    let marker = width(String(text[...space]))
                    shape.start += marker
                    shape.first = -marker
                    return
                }
            }
            shape.start += width("•\u{A0}")
        }

        /// The attributes of a run. A face without a bold of its own is made bold by stroking its outline, but never
        /// for letters that join or combine (`shaped`): a stroke thickens them unevenly and breaks the joins, so such a
        /// run stays in the regular weight of the same face.
        func attributes(_ face: FontBook.Face, underline: Bool = false, lift: CGFloat = 0, ink: CGColor? = nil, shaped: Bool = false,
                        noHyphen: Bool = false) -> [NSAttributedString.Key: Any] {
            var made: [NSAttributedString.Key: Any] = [Typesetter.fontKey: face.font, Typesetter.colorKey: ink ?? t.ink]
            if face.fakeBold, !shaped { made[strokeWidthKey] = -3.0 }
            if underline { made[underlineStyleKey] = CTUnderlineStyle.single.rawValue }
            if lift != 0 { made[baselineOffsetKey] = lift }
            if noHyphen { made[Typesetter.noHyphenKey] = true }
            return made
        }

        /// The structure a run carries, on top of its face: a strike-through, code, small capitals, a link, a note
        /// mark, ruby. Marks the paragraph as one whose lines are looked at when drawn.
        func dress(_ made: inout [NSAttributedString.Key: Any], run: TextRun) {
            if run.isPlainStructure { return }
            if let language = run.language, let own = runLanguage(language) {
                made[languageKey] = own
                runLanguages = true
            }
            if let direction = run.direction {
                // An embedding: the run reads in its own direction inside the paragraph's.
                let value = (direction == .rtl ? CTWritingDirection.rightToLeft : .leftToRight).rawValue
                made[writingDirectionKey] = [NSNumber(value: Int(value) | kCTWritingDirectionEmbedding)]
            }
            if run.strike {
                made[InlineMarks.strikeKey] = true
                shapes[shapes.count - 1].marked = true
            }
            if run.code {
                made[InlineMarks.codeKey] = true
                made[Typesetter.noHyphenKey] = true
                shapes[shapes.count - 1].marked = true
            }
            if run.smallCaps, let font = made[Typesetter.fontKey] {
                let face = font as! CTFont
                let id = ObjectIdentifier(face)
                if let known = smallCapsFaces[id] {
                    made[Typesetter.fontKey] = known
                } else {
                    let made2 = InlineMarks.smallCaps(face)
                    smallCapsFaces[id] = made2
                    made[Typesetter.fontKey] = made2
                }
            }
            if run.link != nil || run.role == .noteRef {
                if linkInk == nil { linkInk = InlineMarks.linkInk(for: t.ink) }
                made[Typesetter.colorKey] = linkInk
                if run.link != nil, run.role != .noteRef, run.raised == 0 { made[underlineStyleKey] = CTUnderlineStyle.single.rawValue }
            }
            if run.role == .cellBreak || run.role == .marker && run.text.trimmingCharacters(in: .whitespaces).isEmpty {
                made[Typesetter.colorKey] = t.ink.copy(alpha: 0.45)
            }
            if let ruby = run.ruby, !ruby.isEmpty, let font = made[Typesetter.fontKey] {
                made[InlineMarks.rubyKey] = InlineMarks.ruby(ruby, font: font as! CTFont)
            }
        }

        /// The text a run of a role the reader does not show stands for, as it is set: nothing for a hidden run or the
        /// hyphen of a joined wrap, a space for a joined wrap; nil for a run that is set as it is.
        func stand(in run: TextRun) -> String? {
            switch run.role {
            case .hidden?, .wrapHyphen?: ""
            case .wrap?: " "
            default: nil
            }
        }

        /// The size a picture is set at inside a line: its own size, no taller than the letters around it; nil when the
        /// book has no such picture or it is too big to stand in a line (it is then set as a picture of its own).
        func inlineSize(_ picture: Picture, around: CGFloat) -> CGSize? {
            let header = fonts.pictureHeader(at: picture.path)
            guard header.exists, let pixels = picture.size ?? header.size, pixels.width > 0, pixels.height > 0,
                  pixels.height <= around * 3, pixels.width <= around * 12 else { return nil }
            let height = min(pixels.height, around * 1.2)
            return CGSize(width: pixels.width * height / pixels.height, height: height)
        }

        for index in lower..<upper {
            switch blocks[index] {
            case .heading(let runs, let level, let style):
                let text = runs.plainText
                if open { close() }
                enter(block: index)
                var shape = ParagraphShape(range: NSRange(), heading: true)
                script(text, style: style, into: &shape)
                if let align = bookAlign(style.align, shape.direction), align != .justify { shape.align = align }
                insets(style, into: &shape)
                let top = gap(style.top)
                shape.before = top == nil ? size * 0.9 : before(top: top)
                // A heading in a table cell stands in its row, as a paragraph of the cell does.
                let cell = slots[index]
                if let cell {
                    var decor = LineDecor()
                    decor.cell = cell
                    shape.decor = decor
                    shape.first = 0
                }
                begin(shape, bottom: gap(style.bottom))
                if let cell {
                    shapes[shapes.count - 1].before = cell.opensRow ? cell.pad * 1.6 : (cell.opensCell ? cell.pad : metrics.gap * 0.5)
                    shapes[shapes.count - 1].after = cell.pad * 0.6
                }
                // A size the book gives a heading takes the place of the reader's size for its level.
                let own = t.bookStyles && style.scale != 1
                let headingSize = own ? size * CGFloat(min(max(style.scale, 0.5), 4)) : t.headingSize(level: level)
                let shapedHeading = Script.hasShapedScript(text)
                var space = false
                if runs.count == 1, runs[0].sameStyle(as: TextRun("")) {
                    let face = fonts.face(families: style.family, bold: true, size: headingSize, typography: t)
                    append(set(text, collapse: t.trim, space: &space, dropLeading: false), block: index, from: 0,
                           attributes: attributes(face, shaped: shapedHeading))
                } else {
                    // A heading of styled runs: each run in the heading's face, with its own italics, links and marks.
                    var source = 0
                    for run in runs {
                        let from = source
                        source += (run.text as NSString).length
                        let piece: SetPiece
                        if let standIn = stand(in: run) {
                            // The wrap after a line-end hyphen joins the word: no space is set for it, as in a paragraph.
                            if run.role == .wrapHyphen { space = true }
                            guard !standIn.isEmpty, !space else { continue }
                            piece = SetPiece(text: standIn, pairs: [(0, 0)])
                            space = standIn == " "
                        } else {
                            piece = set(run.text, collapse: t.trim, space: &space, dropLeading: false)
                        }
                        guard !piece.text.isEmpty else { continue }
                        if run.raised != 0 { shapes[shapes.count - 1].raised = true }
                        let ownScale = t.bookStyles ? run.scale : 1
                        let runSize = headingSize * CGFloat(min(max(ownScale * (run.raised != 0 ? 0.75 : 1), 0.5), 4))
                        let lift: CGFloat = run.raised > 0 ? headingSize * 0.33 : (run.raised < 0 ? -headingSize * 0.15 : 0)
                        let family = run.code && !isMonospace(run.family) ? ["monospace"] : (run.family.isEmpty ? style.family : run.family)
                        let face = fonts.face(families: family, bold: true, italic: run.italic, size: runSize, typography: t)
                        var made = attributes(face, underline: t.bookStyles && run.underline, lift: lift, shaped: shapedHeading)
                        dress(&made, run: run)
                        append(piece, block: index, from: from, attributes: made)
                    }
                }
                close()
                seenText = true

            case .paragraph(let runs, let style):
                if !open, !runs.isEmpty, runs.allSatisfy({ stand(in: $0) == "" || $0.text.isEmpty }),
                   runs.contains(where: { stand(in: $0) == "" }) {
                    // Nothing in it is shown (a hard break's lone backslash, the alt text of a missing picture): it
                    // takes no room, and a place in it is found at what follows.
                    enter(block: index)
                    continue
                }
                let role = style.role
                let cell = slots[index]
                var codeGroup: Int?
                if case .code(let group, _) = role { codeGroup = group }
                let monospaced = codeGroup != nil || isMonospace(style.family) || (!runs.isEmpty && runs.allSatisfy { isMonospace($0.family) })
                if !open, !monospaced, isSceneBreak(runs) {
                    // A row of dots or stars marks a break in the story: set as the book's own separator, centred,
                    // not as a line of text that justification stretches across the page. The mark stands for
                    // the whole paragraph, so every place in it is found at the mark.
                    enter(block: index)
                    var shape = ParagraphShape(range: NSRange(), align: .center)
                    shape.before = before(top: gap(style.top))
                    begin(shape, bottom: gap(style.bottom))
                    append(SetPiece(text: "⁂", pairs: [(0, 0), (1, utf16Length(of: blocks[index]))]), block: index, from: 0,
                           attributes: attributes(FontBook.Face(font: metrics.body), ink: t.ink.copy(alpha: 0.5)))
                    close()
                    seenText = true
                    continue
                }
                var blockScale = t.bookStyles ? style.scale : 1
                if role == .caption { blockScale *= 0.9 }
                enter(block: index)
                var atStart = false
                let blockText = runs.count == 1 ? runs[0].text : runs.map(\.text).joined()
                let shaped = Script.hasShapedScript(blockText)
                // A lone space a wrapped source line left between two characters of an unspaced script is not set.
                // Only a paragraph longer than such a line can hold one; a short one keeps its spaces ("第一回 靈根").
                let closesGaps = t.joinLines != .never && (blockText as NSString).length >= 30
                if !open {
                    var shape = ParagraphShape(range: NSRange())
                    script(blockText, style: style, into: &shape)
                    let own = bookAlign(style.align, shape.direction)
                    if let own, own == .center || own == .end {
                        shape.align = own
                    } else if !monospaced, t.justify || own == .justify {
                        shape.align = .justify
                    }
                    insets(style, into: &shape)
                    switch role {
                    case .caption?: shape.align = .center
                    case .signature?: shape.align = .end
                    default: break
                    }
                    if cell != nil, shape.align == .justify { shape.align = .start }
                    let flowing = (shape.align == .start || shape.align == .justify) && !monospaced
                    let indentable = flowing && style.listLevel == 0 && !style.verse && cell == nil
                    if t.indent {
                        // As in a printed book, the paragraph under a heading and the first of a chapter start flush.
                        var afterHeading = false
                        if let previous = blocks[..<index].last(where: { $0 != .blank }), case .heading = previous { afterHeading = true }
                        if indentable, seenText, !afterHeading { shape.first = metrics.indent }
                        // Spaces the book used as an indent would double ours.
                        atStart = !monospaced
                    } else if t.bookStyles, indentable, let indent = style.indent {
                        shape.first = CGFloat(indent) * size
                    }
                    shape.hyphenate = flowing
                    if style.continues {
                        // After a forced line break: no first-line indent, no gap to the line before.
                        shape.first = 0
                        if !shapes.isEmpty { shapes[shapes.count - 1].after = 0 }
                        shape.before = 0
                    } else {
                        shape.before = before(top: gap(style.top, always: monospaced))
                    }
                    if style.listLevel > 0 { hang(runs, style, blockScale, into: &shape) }
                    var decor = LineDecor()
                    if case .quote(let depth) = role, depth > 0 {
                        decor.quoteDepth = min(depth, 8)
                        decor.quoteStep = size * 1.1
                        shape.start += CGFloat(decor.quoteDepth) * decor.quoteStep
                    }
                    if let codeGroup {
                        func sameGroup(_ other: Int) -> Bool {
                            guard other >= 0, other < blocks.count, case .code(let group, _)? = blocks[other].style?.role else { return false }
                            return group == codeGroup
                        }
                        let pad = size * 0.5
                        decor.code = LineDecor.CodeBox(pad: pad, opens: !sameGroup(index - 1), closes: !sameGroup(index + 1))
                        // Wrapped lines of a long line of code hang under its start, so its own lines stay apart.
                        let hangBy = size * 1.2
                        shape.start += pad + hangBy
                        shape.first = -hangBy
                        shape.end += pad
                        if decor.code?.opens == true { shape.before += pad * 0.6 }
                    }
                    if let cell {
                        decor.cell = cell
                        shape.first = 0
                    }
                    if !decor.isEmpty { shape.decor = decor }
                    begin(shape, bottom: gap(style.bottom, always: monospaced))
                    let last = shapes.count - 1
                    if let cell {
                        shapes[last].before = cell.opensRow ? cell.pad * 1.6 : (cell.opensCell ? cell.pad : metrics.gap * 0.5)
                        shapes[last].after = cell.pad * 0.6
                    }
                    if decor.code?.closes == true { shapes[last].after += size * 0.3 }
                    // A quotation or a listing of several paragraphs is drawn as one: the bar or box spans the gap.
                    if last > 0, let previous = shapes[last - 1].decor,
                       (previous.quoteDepth > 0 && decor.quoteDepth > 0) || (previous.code != nil && decor.code != nil && decor.code?.opens == false) {
                        let span = shapes[last - 1].after + shapes[last].before
                        shapes[last - 1].decor?.extendBelow = span
                    }
                }
                var source = 0
                for run in runs {
                    let from = source
                    source += (run.text as NSString).length
                    let fixed = codeGroup != nil || run.code || isMonospace(run.family) || (run.family.isEmpty && isMonospace(style.family))
                    let piece: SetPiece
                    if let standIn = stand(in: run) {
                        // The wrap after a line-end hyphen joins the word: no space is set for it.
                        if run.role == .wrapHyphen { lastWasSpace = true }
                        guard !standIn.isEmpty, !lastWasSpace else { continue }
                        piece = SetPiece(text: standIn, pairs: [(0, 0)])
                        lastWasSpace = standIn == " "
                    } else {
                        piece = set(run.text, collapse: t.trim && !fixed, space: &lastWasSpace, dropLeading: atStart,
                                    closeGaps: closesGaps && !fixed)
                    }
                    if atStart {
                        if piece.text.isEmpty { continue }
                        atStart = false
                    }
                    guard !piece.text.isEmpty else { continue }
                    if run.raised != 0 { shapes[shapes.count - 1].raised = true }
                    let ownScale = t.bookStyles ? run.scale : 1
                    var scale = blockScale * ownScale
                    if run.raised != 0, ownScale == 1 { scale *= 0.75 }
                    scale = min(max(scale, 0.5), 4)
                    let around = size * CGFloat(min(max(blockScale, 0.5), 4))
                    let lift: CGFloat = run.raised > 0 ? around * 0.33 : (run.raised < 0 ? -around * 0.15 : 0)
                    let family = (run.code || codeGroup != nil) && !isMonospace(run.family) && !isMonospace(style.family)
                        ? ["monospace"] : (run.family.isEmpty ? style.family : run.family)
                    let face = fonts.face(families: family, bold: run.bold, italic: run.italic || role == .signature,
                                          size: size * CGFloat(scale), typography: t)
                    var made = attributes(face, underline: t.bookStyles && run.underline, lift: lift, shaped: shaped, noHyphen: fixed)
                    dress(&made, run: run)
                    append(piece, block: index, from: from, attributes: made)
                }
                seenText = true
                if index + 1 < upper, case .image(let next) = blocks[index + 1], next.inline,
                   inlineSize(next, around: size * CGFloat(min(max(blockScale, 0.5), 4))) != nil {
                    // A small picture in the running text: set in the paragraph's line, which goes on after it.
                    open = true
                } else if index + 1 < upper, joins(blocks, index, typography: t, wrap: wrap) {
                    // A soft wrap of a plain text file: the next line carries the paragraph on, after a space unless
                    // the wrap fell next to a character of a script written without spaces.
                    let next = blocks[index + 1].plainText.utf16.first(where: { $0 != 0x20 && $0 != 0x09 })
                    if buffer.length > 0, !Script.isUnspaced(unit: buffer.mutableString.character(at: buffer.length - 1)),
                       !(next.map { Script.isUnspaced(unit: $0) } ?? false), !lastWasSpace {
                        appendString(" ", attributes: bodyAttributes)
                        lastWasSpace = true
                    }
                    open = true
                } else {
                    close()
                }

            case .separator:
                if open { close() }
                enter(block: index)
                var shape = ParagraphShape(range: NSRange(), align: .center)
                shape.before = before(top: nil)
                begin(shape, bottom: nil)
                appendString("⁂", attributes: attributes(FontBook.Face(font: metrics.body), ink: t.ink.copy(alpha: 0.5)))
                close()
                seenText = true

            case .blank:
                if open { close() }
                // Drawn as part of the space above the next paragraph, so it never ends up at the top of a page.
                if !t.trim { blank += metrics.gap }

            case .image(let picture):
                let path = picture.path
                if picture.inline, let shown = inlineSize(picture, around: size) {
                    // A picture in a line of text: it takes the room the delegate gives it, a character of the set
                    // text that stands for the picture block.
                    if !open {
                        enter(block: index)
                        var shape = ParagraphShape(range: NSRange())
                        shape.direction = chapterDirection
                        shape.before = before(top: nil)
                        begin(shape, bottom: nil)
                    } else {
                        enter(block: index)
                    }
                    let inline = InlinePicture(ref: BookPicture.Ref(path: path, size: shown, book: fonts, lineArt: picture.tone == .lineArt),
                                               size: shown, lineArt: picture.tone == .lineArt)
                    var made = bodyAttributes
                    if let delegate = inline.delegate() { made[InlineMarks.delegateKey] = delegate }
                    made[InlineMarks.pictureKey] = inline
                    shapes[shapes.count - 1].marked = true
                    append(SetPiece(text: "\u{FFFC}", pairs: [(0, 0)]), block: index, from: 0, attributes: made)
                    lastWasSpace = false
                    seenText = true
                    // The paragraph goes on when the text after the picture flows on from it.
                    if index + 1 < upper, case .paragraph(_, let next) = blocks[index + 1], next.continues {
                        open = true
                    } else {
                        close()
                    }
                    continue
                }
                if open { close() }
                flush()
                // Only the header is read, once per book; the picture is decoded when it comes near the screen. A part of
                // a page in the adapted view is drawn at a size known from its path: nothing is drawn to learn it.
                let header: PictureCache.Header
                if picture.role == .pageRegion, let points = picture.size, points.width > 0, points.height > 0 {
                    header = PictureCache.Header(exists: true, size: BookPicture.size(pixels: Picture.regionPixels(points: points)))
                } else {
                    header = fonts.pictureHeader(at: path)
                }
                if header.exists {
                    result.append(.image(BookPicture.Ref(path: path, size: header.size, book: fonts, lineArt: picture.tone == .lineArt),
                                         block: index))
                }
                seenText = true
            }
        }
        if open { close() }
        buffer.endEditing()
        if buffer.length > 0 {
            result.append(.text(TextStretch(text: buffer, starts: starts, paragraphs: shapes, hyphenation: locale, softHyphens: t.hyphenate,
                                            points: points, lengths: lengths, lineCache: lineCache)))
        }
        return result
    }

    /// Marks that make up a scene break when a paragraph holds nothing else: full stops, stars, dots in the middle.
    private static let breakMarks: Set<Character> = [".", "*", "\u{2217}", "\u{00B7}", "\u{2022}", "\u{2026}", "\u{2042}", "\u{203B}", "\u{2735}"]

    /// True for a paragraph of three or more dots or stars and nothing but spaces between them: ". . . . .",
    /// "* * *", "***". A lone ellipsis is a pause in the text, not a break.
    public static func isSceneBreak(_ runs: [TextRun]) -> Bool {
        var marks = 0
        for run in runs {
            for character in run.text {
                if breakMarks.contains(character) { marks += 1 } else if !character.isWhitespace { return false }
            }
        }
        return marks >= 3
    }

    // MARK: Plain text lines

    private static let lineEnders: Set<Character> = [" ", "-", ".", ",", ";", ":", "?", "!", "\"", "'", ")", "»", "”", "…", "。", "；", "：", "？", "！", "）"]

    /// True when block `index` is a line of a plain text file that only wraps, so it is set as one paragraph
    /// with the line after it, as `Typography.joinLines` decides.
    public static func joins(_ blocks: [Block], _ index: Int, typography: Typography) -> Bool {
        joins(blocks, index, typography: typography, wrap: typography.joinLines == .never ? nil : wrapColumns(blocks))
    }

    /// `joins` as the translated layer asks it (`TranslatedContent`'s `joinsLine`): the lines the reader sets as
    /// one paragraph go to the translator as one. The width the file was wrapped at is found once per chapter, not
    /// once per line.
    public static func lineJoin(typography: Typography) -> TranslationLineJoin {
        let memo = WrapMemo()
        return { blocks, index in
            guard typography.joinLines != .never else { return false }
            return joins(blocks, index, typography: typography, wrap: memo.wrap(of: blocks))
        }
    }

    /// The wrap width of the last chapter asked about: the same chapter is asked about line after line.
    private final class WrapMemo: @unchecked Sendable {
        private let lock = NSLock()
        private var last: (blocks: [Block], wrap: Int?)?

        func wrap(of blocks: [Block]) -> Int? {
            if let known = lock.withLock({ last }), known.blocks == blocks { return known.wrap }
            let wrap = Paginator.wrapColumns(blocks)
            lock.withLock { last = (blocks, wrap) }
            return wrap
        }
    }

    static func joins(_ blocks: [Block], _ index: Int, typography: Typography, wrap: Int?) -> Bool {
        guard typography.joinLines != .never, index >= 0, index + 1 < blocks.count,
              case .paragraph(let runs, let style) = blocks[index], style.hardLine,
              case .paragraph(let following, _) = blocks[index + 1],
              let last = runs.last(where: { !$0.text.isEmpty })?.text.last,
              let first = following.first(where: { !$0.text.isEmpty })?.text.first, !first.isWhitespace,
              // A line of a poem with no mark at its end is not carried on into the row of dots after it.
              !isSceneBreak(following)
        else { return false }
        if typography.joinLines == .always { return true }
        let closed = lineEnders.contains(last)
        if typography.trim, !closed { return true }
        guard let wrap else { return false }
        var length = 0
        for run in runs { length += (run.text as NSString).length }
        guard Double(length) >= Double(wrap) * 0.9 else { return false }
        guard closed else { return true }
        return last.unicodeScalars.first.map { Script.isUnspaced($0.value) } ?? false
    }

    /// The width, in UTF-16 units, the lines of a hard-wrapped plain text file were cut at: the length most of its
    /// wrapped lines share, give or take one, when few lines are longer. Nil when the lines do not show one width
    /// (Latin text wrapped at word ends, a file with one paragraph per line).
    static func wrapColumns(_ blocks: [Block]) -> Int? {
        var counts: [Int: Int] = [:]
        var total = 0
        for block in blocks.prefix(4000) {
            guard case .paragraph(let runs, let style) = block, style.hardLine else { continue }
            var length = 0
            for run in runs { length += (run.text as NSString).length }
            guard length > 0 else { continue }
            counts[length, default: 0] += 1
            total += 1
        }
        guard total >= 8 else { return nil }
        var best = 0, bestCount = 0
        for (length, _) in counts {
            let around = (counts[length - 1] ?? 0) + (counts[length] ?? 0) + (counts[length + 1] ?? 0)
            if around > bestCount || (around == bestCount && length > best) { best = length; bestCount = around }
        }
        let longer = counts.filter { $0.key > best + 2 }.values.reduce(0, +)
        guard best >= 8, bestCount * 10 >= total * 3, longer * 10 <= total else { return nil }
        return counts[best + 1] != nil ? best + 1 : best
    }

    /// Text that is monospaced by nature: every font it names stands for the generic one at the end.
    public static func isMonospace(_ family: [String]) -> Bool {
        family.last?.caseInsensitiveCompare("monospace") == .orderedSame
    }

    /// A piece of a block's text as it is set, and where its characters come from: from `out` on, the set
    /// characters continue the block's own text from `src`, both in UTF-16 units from the start of the piece.
    struct SetPiece {
        var text: String
        var pairs: [(out: Int, src: Int)]
    }

    /// Spaces a setting may collapse or drop: spaces, tabs, no-break and full-width spaces.
    private static func isLoose(_ scalar: Unicode.Scalar) -> Bool {
        scalar == " " || scalar == "\t" || scalar == "\u{A0}" || scalar == "\u{3000}"
    }

    /// Sets a piece of text: with `collapse` a run of loose spaces becomes one space (`space` carries on from the
    /// text before), with `dropLeading` the loose spaces that open it are left out. With `closeGaps` a single plain
    /// space between two characters of a script written without spaces is left out: it is what is left of a line
    /// break in the source (HTML turns the break of a hard-wrapped line into a space), and it would show as a gap
    /// in the middle of a word. The block's own text keeps it; only the set text loses it.
    static func set(_ text: String, collapse: Bool, space: inout Bool, dropLeading: Bool, closeGaps: Bool = false) -> SetPiece {
        let gaps = closeGaps && hasUnspacedGap(text)
        if !collapse, !dropLeading, !gaps {
            // `space` still says what the set text now ends with: a stand-in space after it (a joined wrap) is set
            // only after a word.
            if let last = text.unicodeScalars.last { space = isLoose(last) }
            return SetPiece(text: text, pairs: text.isEmpty ? [] : [(0, 0)])
        }
        var out = String.UnicodeScalarView()
        out.reserveCapacity(text.unicodeScalars.count)
        var pairs: [(out: Int, src: Int)] = []
        var source = 0, written = 0
        var leading = dropLeading
        var skipped = true
        var previous: Unicode.Scalar?

        func take(_ scalar: Unicode.Scalar, at position: Int) {
            var kept: Unicode.Scalar? = scalar
            if collapse, isLoose(scalar) {
                kept = space ? nil : " "
                space = true
            } else if collapse {
                space = false
            }
            if leading, let shown = kept {
                if isLoose(shown) { kept = nil } else { leading = false }
            }
            guard let shown = kept else {
                skipped = true
                return
            }
            if skipped { pairs.append((written, position)) }
            skipped = false
            out.append(shown)
            written += shown.utf16.count
        }

        let scalars = text.unicodeScalars
        var index = scalars.startIndex
        while index != scalars.endIndex {
            let scalar = scalars[index]
            let position = source
            source += scalar.utf16.count
            scalars.formIndex(after: &index)
            if gaps, scalar == " ", let before = previous, Script.isUnspaced(before.value),
               index != scalars.endIndex, Script.isUnspaced(scalars[index].value) {
                // One space with unspaced letters on both sides: not set.
                skipped = true
                continue
            }
            take(scalar, at: position)
            previous = scalar
        }
        return SetPiece(text: String(out), pairs: pairs)
    }

    /// True when the text may hold a space between two unspaced characters, a quick check before the slow path.
    private static func hasUnspacedGap(_ text: String) -> Bool {
        var sawUnspaced = false, sawSpace = false
        for unit in text.utf16 {
            if unit == 0x20 { sawSpace = true } else if Script.isUnspaced(unit: unit) { sawUnspaced = true }
            if sawSpace, sawUnspaced { return true }
        }
        return false
    }

    // MARK: Language

    /// The language to hyphenate a chapter in. Nil when hyphenation is off or the system cannot hyphenate that language.
    public static func hyphenationLocale(blocks: [Block], typography: Typography) -> Locale? {
        hyphenationLocale(sample: sampleText(blocks), typography: typography)
    }

    /// A few thousand letters from the start of a chapter, more than the language detector samples, so headings and
    /// numbers do not leave it short.
    static func sampleText(_ blocks: [Block]) -> String {
        var sample = ""
        for block in blocks {
            sample += block.plainText
            sample += " "
            if sample.utf16.count > 8000 { break }
        }
        return sample
    }

    static func hyphenationLocale(sample: String, typography: Typography) -> Locale? {
        guard typography.hyphenate else { return nil }
        let metadata = typography.language.map { $0.trimmingCharacters(in: .whitespaces) }.flatMap { $0.isEmpty ? nil : $0 }
        // A tag and its bare language, when the bare language is written in the same script (`sr-Latn` is not `sr`).
        func withBase(_ tag: String) -> [String] {
            let language = Locale.Language(identifier: tag)
            guard let base = language.languageCode?.identifier, base != tag,
                  Locale.Language(identifier: base).script == language.script else { return [tag] }
            return [tag, base]
        }
        func hyphenatable(_ tags: [String]) -> Locale? {
            tags.lazy.map { Locale(identifier: $0) }.first { CFStringIsHyphenationAvailableForLocale($0 as CFLocale) }
        }
        // With the book's language, the text overrides it only on a clear signal (`LetterLanguage.Options.forBook`).
        if let found = LetterLanguage.detect(sample, metadata: metadata, options: .forBook(metadata: metadata)) {
            var tags: [String] = []
            let text = Locale.Language(identifier: found.language)
            if let metadata {
                let book = Locale.Language(identifier: metadata)
                if book.languageCode == text.languageCode && book.script == text.script { tags += withBase(metadata) }
            }
            // A language the system cannot hyphenate is not hyphenated by the rules of the one the book names.
            return hyphenatable(tags + withBase(found.language))
        }
        if let metadata, let locale = hyphenatable(withBase(metadata)) { return locale }
        let recognizer = NLLanguageRecognizer()
        recognizer.processString(sample)
        return recognizer.dominantLanguage.flatMap { hyphenatable(withBase($0.rawValue)) }
    }

    /// The language a paragraph is set in, for scripts where it changes how letters look or join. Nil for the rest.
    static func paragraphLanguage(_ text: Substring, direction: TextDirection, book: String?) -> String? {
        guard direction == .rtl, let book = book?.trimmingCharacters(in: .whitespaces), !book.isEmpty else { return nil }
        return Locale.Language(identifier: book).characterDirection == .rightToLeft ? book : nil
    }

    /// The language a run the file tags with its own (`TextRun.language`) is set in; nil for Chinese, Japanese and
    /// Korean, for the reason `paragraphLanguage` gives.
    static func runLanguage(_ tag: String) -> String? {
        let tag = tag.trimmingCharacters(in: .whitespaces)
        guard !tag.isEmpty else { return nil }
        let code = Locale.Language(identifier: tag).languageCode?.identifier ?? tag
        return ["zh", "ja", "ko", "yue"].contains(code) ? nil : tag
    }

    /// The alphabets a hyphenation dictionary is for. A paragraph in another alphabet than the chapter's dictionary
    /// (an English quotation in a Ukrainian book) is not broken by that dictionary.
    enum Alphabet {
        case latin, cyrillic, greek

        init?(script: String?) {
            switch script {
            case "Latn": self = .latin
            case "Cyrl": self = .cyrillic
            case "Grek": self = .greek
            default: return nil
            }
        }

        /// The alphabet most letters of the text are in, of these three; nil when the text has none of them.
        static func dominant(in text: Substring) -> Alphabet? {
            var latin = 0, cyrillic = 0, greek = 0
            for scalar in text.unicodeScalars {
                switch scalar.value {
                case 0x41...0x5A, 0x61...0x7A, 0xC0...0x24F, 0x1E00...0x1EFF: latin += 1
                case 0x400...0x52F, 0x1C80...0x1C8F, 0xA640...0xA69F: cyrillic += 1
                case 0x370...0x3FF, 0x1F00...0x1FFF: greek += 1
                default: continue
                }
                if latin + cyrillic + greek >= 200 { break }
            }
            let most = max(latin, cyrillic, greek)
            guard most > 0 else { return nil }
            return most == cyrillic ? .cyrillic : most == latin ? .latin : .greek
        }
    }
}
