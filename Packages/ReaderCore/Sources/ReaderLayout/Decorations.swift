import CoreGraphics
import CoreText
import Foundation
import ReaderCore

/// What a paragraph draws around its text, beyond the glyphs: the bars of a quotation, the box of a code
/// listing, the place of a table cell and the rule above its row. It travels with the paragraph's shape to every line
/// set from it, so a line drawn on a page or in the scrolling column draws its part of the decoration by itself.
public struct LineDecor: Hashable, Sendable {
    /// How deep in quotations the paragraph stands: one bar per level, on the start side.
    public var quoteDepth = 0
    /// Distance between two quotation bars, and the inset each level adds.
    public var quoteStep: CGFloat = 0
    /// The code box the paragraph is part of.
    public var code: CodeBox?
    /// The table cell the paragraph is in.
    public var cell: CellSlot?
    /// The gap below the paragraph that the next one's bar or box spans too: a quotation or a listing of several
    /// paragraphs is drawn as one.
    public var extendBelow: CGFloat = 0

    public struct CodeBox: Hashable, Sendable {
        /// Room between the box and the text.
        public var pad: CGFloat
        /// The paragraph opens or closes its listing: the box has rounded corners there and a margin of `pad`.
        public var opens: Bool
        public var closes: Bool
    }

    public var isEmpty: Bool { quoteDepth == 0 && code == nil && cell == nil }
}

/// What a typeset line draws besides its glyphs, and where its paragraph's room is: nil for most lines. A class, so a
/// line of a plain paragraph carries one empty pointer and no more.
public final class LinePaint: Hashable, Sendable {
    public let decor: LineDecor?
    /// The line opens or closes its paragraph.
    public let opensParagraph: Bool
    public let closesParagraph: Bool
    /// The paragraph's room at the line's width, from the left of the column: where a box or a rule spans.
    public let left: CGFloat
    public let right: CGFloat
    public let rtl: Bool
    /// Some of the paragraph's text is struck through, set as code, or is a picture.
    public let marked: Bool

    public init(decor: LineDecor?, opensParagraph: Bool, closesParagraph: Bool, left: CGFloat, right: CGFloat, rtl: Bool, marked: Bool) {
        self.decor = decor
        self.opensParagraph = opensParagraph
        self.closesParagraph = closesParagraph
        self.left = left
        self.right = right
        self.rtl = rtl
        self.marked = marked
    }

    public static func == (a: LinePaint, b: LinePaint) -> Bool {
        a.decor == b.decor && a.opensParagraph == b.opensParagraph && a.closesParagraph == b.closesParagraph && a.left == b.left
            && a.right == b.right && a.rtl == b.rtl && a.marked == b.marked
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(decor)
        hasher.combine(opensParagraph)
        hasher.combine(closesParagraph)
        hasher.combine(left)
        hasher.combine(right)
    }
}

/// A paragraph's decoration kept out of line, so the shape of a plain paragraph stays small.
final class DecorBox: Hashable, @unchecked Sendable {
    let value: LineDecor

    init(_ value: LineDecor) { self.value = value }

    static func == (a: DecorBox, b: DecorBox) -> Bool { a.value == b.value }
    func hash(into hasher: inout Hasher) { hasher.combine(value) }
}

/// Where a table cell stands in its row, in shares of the column width on the physical sides, and the narrowest
/// column the table is set side by side in. Narrower, its cells stand one under another, each row ruled off.
public struct CellSlot: Hashable, Sendable {
    public var left: CGFloat
    public var right: CGFloat
    /// The column width under which the table's cells are stacked.
    public var minWidth: CGFloat
    /// Room between a cell's text and its neighbours.
    public var pad: CGFloat
    /// The first paragraph of a row: the row starts below everything before it.
    public var opensRow: Bool
    /// The first paragraph of a cell: it starts at the top of its row.
    public var opensCell: Bool
    public var header: Bool

    /// Cells stand side by side at this width.
    func sideBySide(_ width: CGFloat) -> Bool { width >= minWidth }
}

/// The rows of tables as lines are stacked down a stretch: a cell after the first of its row starts again at the row's
/// top, and whatever follows the row starts below its tallest cell. The search for breaks and lines at known breaks
/// stack in the same way through this.
struct RowStack {
    private var top: CGFloat = 0
    private var bottom: CGFloat = 0
    private var active = false

    /// Where a paragraph starts, given where the one before it ended (`y`), and the space it asks for above.
    mutating func enter(_ shape: ParagraphShape, y: CGFloat, first: Bool, width: CGFloat) -> CGFloat {
        let before = first ? 0 : shape.before
        guard let cell = shape.decor?.cell, cell.sideBySide(width) else {
            if active {
                active = false
                return max(y, bottom) + before
            }
            return y + before
        }
        if cell.opensRow || !active {
            let start = (active ? max(y, bottom) : y) + before
            top = start
            bottom = start
            active = true
            return start
        }
        if cell.opensCell { return top }
        return y + before
    }

    /// Notes where a paragraph ended (`y`, its space below included).
    mutating func leave(_ y: CGFloat) {
        if active { bottom = max(bottom, y) }
    }

    /// Where the stretch ends: below the last row.
    func end(_ y: CGFloat) -> CGFloat { active ? max(y, bottom) : y }
}

/// Table cells set side by side: the share of the width each column gets, worked out once per chapter from the
/// text of its cells, so the same blocks get the same columns at every width.
enum TableSlots {
    /// How large a block's text is set against the reader's size: its own size, its largest run, a heading's size.
    static func textScale(_ block: Block) -> CGFloat {
        let own = CGFloat(min(max(block.style?.scale ?? 1, 0.5), 8))
        let runs = CGFloat(min(max(block.runs.map(\.scale).max() ?? 1, 1), 8))
        var heading: CGFloat = 1
        if case .heading(_, let level, _) = block { heading = Typography.headingScale(level: level) }
        return own * runs * heading
    }

    /// The slot of every block that is a cell of a table with columns, by block.
    static func make(_ blocks: [Block], size: CGFloat, direction: (Int) -> TextDirection) -> [Int: CellSlot] {
        var cellsByTable: [Int: [(block: Int, cell: TableCell)]] = [:]
        var order: [Int] = []
        for (index, block) in blocks.enumerated() {
            guard let cell = block.style?.table, cell.column >= 0 else { continue }
            if cellsByTable[cell.table] == nil { order.append(cell.table) }
            cellsByTable[cell.table, default: []].append((index, cell))
        }
        guard !order.isEmpty else { return [:] }
        // The block of text before a block, past pictures set in a line and blank lines, which belong to the cell.
        func textBefore(_ block: Int) -> Int? {
            var index = block - 1
            while index >= 0 {
                if case .image(let picture) = blocks[index], picture.inline { index -= 1; continue }
                if blocks[index] == .blank { index -= 1; continue }
                return index
            }
            return nil
        }
        var slots: [Int: CellSlot] = [:]
        let pad = size * 0.4
        for table in order {
            let cells = cellsByTable[table] ?? []
            let columns = cells.map { $0.cell.column + max($0.cell.columnSpan, 1) }.max() ?? 0
            guard columns > 0 else { continue }
            // What each column holds: its longest cell and its longest word, in characters; and the room that word
            // takes, in ems of the reader's size (a cell set large, a heading, takes more).
            var natural = [Int](repeating: 0, count: columns)
            var word = [Int](repeating: 0, count: columns)
            var wordRoom = [CGFloat](repeating: 0, count: columns)
            var cellLength: [Int: Int] = [:]
            var cellWord: [Int: Int] = [:]
            var cellRoom: [Int: CGFloat] = [:]
            for (block, cell) in cells {
                let text = blocks[block].plainText
                let key = cell.row << 16 | cell.column
                let longest = longestWord(text)
                cellLength[key, default: 0] += text.count
                cellWord[key] = max(cellWord[key] ?? 0, longest)
                cellRoom[key] = max(cellRoom[key] ?? 0, CGFloat(max(min(longest, 12), 3)) * textScale(blocks[block]))
            }
            for (_, cell) in cells where max(cell.columnSpan, 1) == 1 {
                let key = cell.row << 16 | cell.column
                natural[cell.column] = max(natural[cell.column], cellLength[key] ?? 0)
                word[cell.column] = max(word[cell.column], cellWord[key] ?? 0)
                wordRoom[cell.column] = max(wordRoom[cell.column], cellRoom[key] ?? 0)
            }
            // A short column gets room for its longest word with some to spare: letters of a header are bold and wide.
            let weights = (0..<columns).map { CGFloat(min(max(natural[$0], word[$0] * 13 / 10 + 1, 3), 40)) }
            let total = weights.reduce(0, +)
            let shares = weights.map { $0 / total }
            // A column needs room for its longest word (up to a dozen letters) and for its longest cell in a dozen lines;
            // the table is set side by side only where every column gets that.
            var minWidth: CGFloat = 0
            for column in 0..<columns {
                let letters = max(wordRoom[column], 3) * size * 0.65
                let lines = CGFloat(natural[column]) * size * 0.55 / 12
                let need = max(letters, lines, size * 2) + 2 * pad
                minWidth = max(minWidth, need / max(shares[column], 0.01))
            }
            let rtl = cells.first.map { direction($0.block) == .rtl } ?? false
            var previous: (row: Int, column: Int)?
            var started: Set<Int> = []
            for (block, cell) in cells {
                let from = min(cell.column, columns - 1)
                let to = min(from + max(cell.columnSpan, 1), columns)
                let before = shares[..<from].reduce(0, +)
                let after = shares[to...].reduce(0, +)
                let sameRow = previous?.row == cell.row && textBefore(block).map { blocks[$0].style?.table?.table == table } == true
                var opensRow = !sameRow
                let opensCell = !sameRow || previous?.column != cell.column
                if opensRow { started = [] }
                if opensCell, !opensRow, started.contains(cell.column) { opensRow = true; started = [] }
                if opensCell { started.insert(cell.column) }
                slots[block] = CellSlot(left: rtl ? after : before, right: rtl ? before : after, minWidth: minWidth, pad: pad,
                                        opensRow: opensRow, opensCell: opensCell || opensRow, header: cell.header)
                previous = (cell.row, cell.column)
            }
        }
        return slots
    }

    /// The longest run of characters without a space.
    static func longestWord(_ text: String) -> Int {
        var longest = 0, current = 0
        for character in text {
            if character.isWhitespace { current = 0 } else { current += 1; longest = max(longest, current) }
        }
        return longest
    }
}

/// A picture set inside a line of text, as large as the letters around it.
final class InlinePicture: @unchecked Sendable {
    let ref: BookPicture.Ref
    let size: CGSize
    let lineArt: Bool

    init(ref: BookPicture.Ref, size: CGSize, lineArt: Bool) {
        self.ref = ref
        self.size = size
        self.lineArt = lineArt
    }

    /// The run delegate that gives the picture its room in the line: its height above the baseline, its width.
    func delegate() -> CTRunDelegate? {
        var callbacks = CTRunDelegateCallbacks(version: kCTRunDelegateVersion1, dealloc: { pointer in
            Unmanaged<InlinePicture>.fromOpaque(pointer).release()
        }, getAscent: { pointer in
            Unmanaged<InlinePicture>.fromOpaque(pointer).takeUnretainedValue().size.height
        }, getDescent: { _ in 0 }, getWidth: { pointer in
            Unmanaged<InlinePicture>.fromOpaque(pointer).takeUnretainedValue().size.width
        })
        return CTRunDelegateCreate(&callbacks, Unmanaged.passRetained(self).toOpaque())
    }
}

/// The inline styles drawn by the reader rather than by Core Text, and their keys in the set text.
enum InlineMarks {
    /// A struck-through run.
    static let strikeKey = NSAttributedString.Key("JRLStrike")
    /// A run of code: drawn on a light box.
    static let codeKey = NSAttributedString.Key("JRLCode")
    /// A picture in the line (`InlinePicture`).
    static let pictureKey = NSAttributedString.Key("JRLPicture")
    static let rubyKey = NSAttributedString.Key(kCTRubyAnnotationAttributeName as String)
    static let delegateKey = NSAttributedString.Key(kCTRunDelegateAttributeName as String)
    static let featuresKey = NSAttributedString.Key(kCTFontFeatureSettingsAttribute as String)

    /// The colour of a link: a blue that reads on the page, darker on light paper and lighter on dark.
    static func linkInk(for ink: CGColor) -> CGColor {
        let components = ink.converted(to: CGColorSpace(name: CGColorSpace.sRGB)!, intent: .defaultIntent, options: nil)?.components ?? [0, 0, 0, 1]
        let luminance = components.count >= 3 ? 0.2126 * components[0] + 0.7152 * components[1] + 0.0722 * components[2] : components[0]
        return luminance < 0.5 ? CGColor(srgbRed: 0.10, green: 0.36, blue: 0.78, alpha: 1) : CGColor(srgbRed: 0.52, green: 0.72, blue: 1, alpha: 1)
    }

    /// The face with its small capitals, when the font has them; the face as it is otherwise. One font object per face
    /// and size for the whole run of the app: Core Text keeps what it learns of a font with the object, so a new one per
    /// chapter would be shaped cold every time.
    static func smallCaps(_ font: CTFont) -> CTFont {
        let key = "\(CTFontCopyPostScriptName(font))|\(CTFontGetSize(font))"
        if let known = smallCapsLock.withLock({ smallCapsFonts[key] }) { return known }
        let feature: [CFString: Any] = [kCTFontOpenTypeFeatureTag: "smcp", kCTFontOpenTypeFeatureValue: 1]
        let descriptor = CTFontDescriptorCreateWithAttributes([kCTFontFeatureSettingsAttribute: [feature]] as CFDictionary)
        let made = CTFontCreateCopyWithAttributes(font, 0, nil, descriptor)
        smallCapsLock.withLock { if smallCapsFonts.count < 256 { smallCapsFonts[key] = made } }
        return made
    }

    private static let smallCapsLock = NSLock()
    nonisolated(unsafe) private static var smallCapsFonts: [String: CTFont] = [:]

    /// The ruby over a run, in a font half the size of the run's.
    static func ruby(_ text: String, font: CTFont) -> CTRubyAnnotation {
        let small = CTFontCreateCopyWithAttributes(font, CTFontGetSize(font) * 0.5, nil, nil)
        let attributes = [kCTRubyAnnotationSizeFactorAttributeName: 0.5, kCTFontAttributeName: small] as [CFString: Any]
        return CTRubyAnnotationCreateWithAttributes(.auto, .auto, .before, text as CFString, attributes as CFDictionary)
    }
}

extension PageDrawing {
    /// Draws what a line's paragraph draws around it (bars, a box, a rule) in a flipped context: `y` is where the line's
    /// baseline lands, y up.
    static func drawDecor(_ line: Line, y: CGFloat, width: CGFloat, ink: CGColor, in context: CGContext) {
        guard let paint = line.paint, let decor = paint.decor else { return }
        // The line's band in the flipped context: from its top down to where the next line starts.
        let upper = y + (line.baseline - line.top)
        var lower = y - (line.bottom - line.baseline)
        if paint.closesParagraph { lower -= decor.extendBelow }
        if let code = decor.code {
            var boxTop = upper, boxBottom = lower
            if paint.opensParagraph, code.opens { boxTop += code.pad * 0.6 }
            if paint.closesParagraph, code.closes { boxBottom -= code.pad * 0.6 - decor.extendBelow }
            let rect = CGRect(x: paint.left - code.pad, y: boxBottom, width: paint.right - paint.left + 2 * code.pad, height: boxTop - boxBottom)
            let radius = min(code.pad, rect.height / 2)
            let path = CGMutablePath()
            let topRadius = paint.opensParagraph && code.opens ? radius : 0
            let bottomRadius = paint.closesParagraph && code.closes ? radius : 0
            path.move(to: CGPoint(x: rect.minX, y: rect.minY + bottomRadius))
            path.addLine(to: CGPoint(x: rect.minX, y: rect.maxY - topRadius))
            if topRadius > 0 { path.addArc(tangent1End: CGPoint(x: rect.minX, y: rect.maxY), tangent2End: CGPoint(x: rect.minX + topRadius, y: rect.maxY), radius: topRadius) }
            path.addLine(to: CGPoint(x: rect.maxX - topRadius, y: rect.maxY))
            if topRadius > 0 { path.addArc(tangent1End: CGPoint(x: rect.maxX, y: rect.maxY), tangent2End: CGPoint(x: rect.maxX, y: rect.maxY - topRadius), radius: topRadius) }
            path.addLine(to: CGPoint(x: rect.maxX, y: rect.minY + bottomRadius))
            if bottomRadius > 0 { path.addArc(tangent1End: CGPoint(x: rect.maxX, y: rect.minY), tangent2End: CGPoint(x: rect.maxX - bottomRadius, y: rect.minY), radius: bottomRadius) }
            path.addLine(to: CGPoint(x: rect.minX + bottomRadius, y: rect.minY))
            if bottomRadius > 0 { path.addArc(tangent1End: CGPoint(x: rect.minX, y: rect.minY), tangent2End: CGPoint(x: rect.minX, y: rect.minY + bottomRadius), radius: bottomRadius) }
            path.closeSubpath()
            context.addPath(path)
            context.setFillColor(ink.copy(alpha: 0.07) ?? ink)
            context.fillPath()
        }
        if decor.quoteDepth > 0, width > 0 {
            let bar = max(decor.quoteStep * 0.1, 1.5)
            context.setFillColor(ink.copy(alpha: 0.28) ?? ink)
            for level in 0..<decor.quoteDepth {
                let offset = CGFloat(level) * decor.quoteStep + decor.quoteStep * 0.25
                let x = paint.rtl ? width - offset - bar : offset
                context.fill(CGRect(x: x, y: lower, width: bar, height: upper - lower))
            }
        }
        if let cell = decor.cell, cell.opensCell, paint.opensParagraph {
            let side = cell.sideBySide(width)
            guard side || cell.opensRow else { return }
            let from = side ? paint.left - cell.pad : 0
            let to = side ? paint.right + cell.pad : width
            let ruleY = upper + cell.pad * 0.6
            context.setFillColor(ink.copy(alpha: cell.header ? 0.5 : 0.25) ?? ink)
            context.fill(CGRect(x: from, y: ruleY, width: max(to - from, 0), height: cell.header ? 1 : 0.5))
        }
    }

    /// Draws the inline styles of a line Core Text does not: strike-through lines over the text and code boxes under
    /// it. `under` picks the boxes, otherwise the lines.
    static func drawMarks(_ line: Line, x: CGFloat, y: CGFloat, under: Bool, ink: CGColor, in context: CGContext) {
        guard line.paint?.marked == true else { return }
        for run in CTLineGetGlyphRuns(line.line) as? [CTRun] ?? [] {
            let attributes = CTRunGetAttributes(run) as NSDictionary
            let strike = attributes[InlineMarks.strikeKey.rawValue] != nil
            let code = attributes[InlineMarks.codeKey.rawValue] != nil
            let picture = attributes[InlineMarks.pictureKey.rawValue] as? InlinePicture
            guard strike || code || picture != nil else { continue }
            var ascent: CGFloat = 0, descent: CGFloat = 0
            let runWidth = CGFloat(CTRunGetTypographicBounds(run, CFRange(location: 0, length: 0), &ascent, &descent, nil))
            var position = CGPoint.zero
            CTRunGetPositions(run, CFRange(location: 0, length: 1), &position)
            let left = x + position.x
            if under, code, let font = attributes[kCTFontAttributeName] {
                let face = font as! CTFont
                let rect = CGRect(x: left - 1.5, y: y - CTFontGetDescent(face) * 0.7, width: runWidth + 3,
                                  height: CTFontGetAscent(face) * 0.95 + CTFontGetDescent(face) * 0.7)
                context.addPath(CGPath(roundedRect: rect, cornerWidth: 3, cornerHeight: 3, transform: nil))
                context.setFillColor(ink.copy(alpha: 0.08) ?? ink)
                context.fillPath()
            }
            if under, let picture {
                let rect = CGRect(x: left, y: y, width: picture.size.width, height: picture.size.height)
                if let image = picture.ref.image(frame: picture.size, scale: 3) {
                    drawPicture(image, in: rect, tint: picture.lineArt ? ink : nil, context: context)
                }
            }
            if !under, strike, let font = attributes[kCTFontAttributeName] {
                let face = font as! CTFont
                let color = attributes[kCTForegroundColorAttributeName].map { $0 as! CGColor } ?? ink
                let thickness = max(CTFontGetUnderlineThickness(face), 0.75)
                context.setFillColor(color)
                context.fill(CGRect(x: left, y: y + CTFontGetXHeight(face) * 0.5 - thickness / 2, width: runWidth, height: thickness))
            }
        }
    }

    /// Draws a picture in a rect of a flipped context; line art (`tint`) is drawn in the ink, its shape kept by its alpha.
    static func drawPicture(_ image: CGImage, in rect: CGRect, tint: CGColor?, context: CGContext) {
        guard let tint else { return context.draw(image, in: rect) }
        context.saveGState()
        context.beginTransparencyLayer(in: rect, auxiliaryInfo: nil)
        context.draw(image, in: rect)
        context.setBlendMode(.sourceIn)
        context.setFillColor(tint)
        context.fill(rect)
        context.endTransparencyLayer()
        context.restoreGState()
    }
}
