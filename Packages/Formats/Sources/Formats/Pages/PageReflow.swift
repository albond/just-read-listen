import CoreGraphics
import Foundation
import ReaderCore

/// A block of a page in the adapted view: a slice of the page string cut into runs with roles, or a picture of a part
/// of the page.
public struct PageReflowBlock: Hashable, Sendable {
    public enum Kind: Hashable, Sendable {
        case paragraph
        /// `level` is 1 for the largest heading, as in `Block.heading`.
        case heading(level: Int)
        /// A figure or a page without text; it holds no characters of the page string.
        case picture(PageRegion)
    }

    public var kind: Kind
    /// The block's slice of the page string, in order, each run with its role (`.wrap`, `.wrapHyphen`, `.hidden`, or
    /// nil for words a reader sees); empty for a picture.
    public var runs: [TextRun]
    /// The sentence goes on in the next page with text.
    public var flowsOn: Bool

    public init(kind: Kind, runs: [TextRun], flowsOn: Bool = false) {
        self.kind = kind
        self.runs = runs
        self.flowsOn = flowsOn
    }

    /// Every character of the block's slice of the page string, hidden and wrap runs included.
    public var plainText: String { runs.map(\.text).joined() }

    /// The text as it is set and spoken (`PageReflowJoin.setText`).
    public var setText: String { PageReflowJoin.setText(runs) }

    /// The block has text a reader sees.
    public var isVisible: Bool { runs.contains { $0.role == nil && $0.text.contains { !$0.isWhitespace } } }

    public var isHeading: Bool {
        if case .heading = kind { return true }
        return false
    }

    /// The block in the reader's model: the runs keep their roles and every character, so `plainText` is the same;
    /// a flowing paragraph carries `BlockStyle.flowsOn`; a figure is a picture of its region of the page.
    public var block: Block {
        var style = BlockStyle.plain
        style.flowsOn = flowsOn
        switch kind {
        case .paragraph:
            return .paragraph(runs, style: style)
        case .heading(let level):
            return .heading(runs, level: level, style: style)
        case .picture(let region):
            return .image(Picture(path: region.path, size: region.rect.size, role: .pageRegion))
        }
    }
}

public extension TextRun {
    /// A plain run of text with a role.
    init(_ text: String, role: RunRole?) {
        self.init(text)
        self.role = role
    }
}

/// One page of a book of pages in the adapted view: its blocks, and where each starts in the page string. The page
/// string stays the anchor: `blocks` joined (`plainText`, nothing between them) is exactly `PageText.string`, so a
/// place `(page, 0, offset)` of Original is `(page, k, offset - starts[k])` here and back again.
public struct PageReflowPage: Hashable, Sendable {
    public let page: Int
    public let blocks: [PageReflowBlock]
    /// The UTF-16 offset in the page string where each block starts; a picture starts where the block after it does.
    public let starts: [Int]
    /// The UTF-16 length of the page string.
    public let length: Int

    public init(page: Int, blocks: [PageReflowBlock]) {
        self.page = page
        self.blocks = blocks
        var starts: [Int] = []
        var offset = 0
        for block in blocks {
            starts.append(offset)
            offset += block.runs.reduce(0) { $0 + $1.text.utf16.count }
        }
        self.starts = starts
        self.length = offset
    }

    /// The UTF-16 length of each block.
    public func length(ofBlock index: Int) -> Int {
        (index + 1 < starts.count ? starts[index + 1] : length) - starts[index]
    }

    /// The block that flows on to the next page, if any.
    public var flowingBlock: Int? { blocks.lastIndex { $0.flowsOn } }

    /// The block and offset in it of a place in the page string. An offset at a block's end is the start of the next
    /// block with text; the end of the page is the end of its last block with text. Nil only for a page without text.
    public func adapted(offset: Int) -> (block: Int, offset: Int)? {
        let texts = blocks.indices.filter { length(ofBlock: $0) > 0 }
        guard let last = texts.last else { return nil }
        let clamped = min(max(offset, 0), length)
        if clamped >= length { return (last, length(ofBlock: last)) }
        // The last block with text starting at or before the offset.
        var low = 0, high = texts.count - 1
        while low < high {
            let middle = (low + high + 1) / 2
            if starts[texts[middle]] <= clamped { low = middle } else { high = middle - 1 }
        }
        let block = texts[low]
        return (block, clamped - starts[block])
    }

    /// The place in the page string of an offset in a block. Offsets past the block's end are clamped to it.
    public func original(block: Int, offset: Int) -> Int {
        guard blocks.indices.contains(block) else { return block < 0 ? 0 : length }
        return starts[block] + min(max(offset, 0), length(ofBlock: block))
    }

    /// A span of the page string (a search hit, a highlight) as pieces of the blocks it crosses, in order. Pictures
    /// hold no text and are never in it.
    public func adapted(range: Range<Int>) -> [(block: Int, range: Range<Int>)] {
        let lower = min(max(range.lowerBound, 0), length), upper = min(max(range.upperBound, lower), length)
        guard let first = adapted(offset: lower) else { return [] }
        if lower == upper { return [(first.block, first.offset..<first.offset)] }
        var pieces: [(block: Int, range: Range<Int>)] = []
        for index in first.block..<blocks.count {
            let start = starts[index], end = start + length(ofBlock: index)
            guard end > start else { continue }
            if start >= upper { break }
            let from = max(lower, start), to = min(upper, end)
            if from < to { pieces.append((index, (from - start)..<(to - start))) }
        }
        return pieces
    }

    /// Where the page's reading starts: the first character a reader sees, past running heads. Nil for a page whose
    /// only block is a picture or that has no text.
    public var firstVisible: (block: Int, offset: Int)? {
        for (index, block) in blocks.enumerated() {
            var offset = 0
            for run in block.runs {
                if run.role == nil, let found = run.text.utf16.firstIndex(where: { !Self.isSpace($0) }) {
                    return (index, offset + run.text.utf16.distance(from: run.text.utf16.startIndex, to: found))
                }
                offset += run.text.utf16.count
            }
        }
        return nil
    }

    /// The first visible text of the page, for a join from the page before.
    public var firstVisibleText: String? {
        for block in blocks where block.isVisible {
            return block.runs.first { $0.role == nil && $0.text.contains { !$0.isWhitespace } }?.text
        }
        return nil
    }

    static func isSpace(_ unit: UInt16) -> Bool {
        unit == 0x20 || unit == 0x0A || unit == 0x09 || unit == 0x0D || unit == 0xA0 || unit == 0x3000
    }
}

/// Turns the text of one page into blocks of the adapted view, using the geometry of its lines.
public enum PageReflow {
    /// What the page is cut from.
    public struct Input {
        public var page: Int
        public var text: PageText?
        public var size: CGSize
        /// Running heads, feet and page numbers, as UTF-16 ranges of the page string (`RunningLines.ranges`).
        public var hidden: [Range<Int>]
        /// The first visible text of the next page with text, to decide a page-end hyphen; nil when not known.
        public var next: String?
        /// Heading patterns of the book's languages.
        public var headings: HeadingFinder?
        /// Says which parts of the page have print on them (one answer per rectangle, all asked at once so the page
        /// is drawn once); nil leaves figures out, unless `betweenLines`.
        public var inked: (([CGRect]) -> [Bool])?
        /// Without `inked`, a tall gap between two lines of text is taken for a figure without looking; gaps above the
        /// first line and below the last, which may be blank paper, are left out.
        public var betweenLines = false
        /// Words scattered over a drawing (a scan's text layer read off a picture) are set as text. Off, the owner's
        /// default, such a page stays its picture and its text is kept hidden for the places in it.
        public var scatteredText = false

        public init(page: Int, text: PageText?, size: CGSize, hidden: [Range<Int>] = [], next: String? = nil,
                    headings: HeadingFinder? = nil, inked: (([CGRect]) -> [Bool])? = nil, betweenLines: Bool = false,
                    scatteredText: Bool = false) {
            self.betweenLines = betweenLines
            self.scatteredText = scatteredText
            self.page = page
            self.text = text
            self.size = size
            self.hidden = hidden
            self.next = next
            self.headings = headings
            self.inked = inked
        }
    }

    /// Why a block starts where it does; kept for the proof dumps and tests.
    enum Cut: Hashable {
        case gap, size, indent, short, column, blank, figure, pattern
    }

    struct Line {
        var range: Range<Int>
        /// Where the next line starts: past the line break.
        var next: Int
        var text: String
        var rect = CGRect.null
        var height: CGFloat = 0
        var hidden = false
        var blank = false
        var rtl = false
        var columnLeft: CGFloat = 0
        var columnRight: CGFloat = 0
        /// The width of the line's first word, to tell a line broken because the next word did not fit.
        var firstWord: CGFloat = 0
        /// The whole line is a heading by the patterns of the book's languages.
        var pattern = false
        var placed: Bool { !rect.isNull }
    }

    /// A share of the body's line height.
    static let indentShare: CGFloat = 0.7
    static let shortShare: CGFloat = 3.5
    static let sizeChange: CGFloat = 0.18
    static let gapFactor: CGFloat = 1.5
    static let headingScale: CGFloat = 1.25
    static let titleScale: CGFloat = 1.7
    static let longestHeading = 150

    public static func adapt(_ input: Input) -> PageReflowPage {
        guard let text = input.text, !text.string.isEmpty else {
            // A page without text is its picture.
            let size = input.size
            let blocks = size.width > 0 && size.height > 0
                ? [PageReflowBlock(kind: .picture(PageRegion(page: input.page, rect: CGRect(origin: .zero, size: size))), runs: [])]
                : []
            return PageReflowPage(page: input.page, blocks: blocks)
        }
        var lines = Self.lines(of: text, hidden: input.hidden)
        let visible = lines.indices.filter { !lines[$0].hidden && !lines[$0].blank }
        guard !visible.isEmpty else {
            // Only running lines (a blank page with its number): one block, all hidden.
            let units = Array(text.string.utf16)
            return PageReflowPage(page: input.page, blocks: [PageReflowBlock(kind: .paragraph, runs: runs(of: lines, 0..<lines.count, hyphens: [:],
                                                                                                     from: 0, to: units.count, in: units))])
        }
        let body = bodyMetrics(lines, visible)
        if !input.scatteredText, isScattered(lines, visible), input.size.width > 0, input.size.height > 0 {
            // Words scattered over a picture (a scan's text layer read off drawings, a table of figures): the page is
            // shown as its picture, and its text is kept, hidden, for the places in it.
            for index in lines.indices { lines[index].hidden = true }
            let units = Array(text.string.utf16)
            let region = PageRegion(page: input.page, rect: CGRect(origin: .zero, size: input.size))
            return PageReflowPage(page: input.page, blocks: [
                PageReflowBlock(kind: .picture(region), runs: []),
                PageReflowBlock(kind: .paragraph, runs: runs(of: lines, 0..<lines.count, hyphens: [:], from: 0, to: units.count, in: units)),
            ])
        }
        placeColumns(&lines, visible, body: body, width: input.size.width)
        if let finder = input.headings {
            for index in visible where lines[index].text.count <= 60 {
                lines[index].pattern = finder.match(lines[index].text.trimmingCharacters(in: .whitespaces)) != nil
            }
        }

        // Where blocks start, by the line they start with, and why.
        var cuts: [Int: Cut] = [:]
        for (a, b) in zip(visible, visible.dropFirst()) {
            if let cut = cut(lines, a, b, body: body) { cuts[b] = cut }
        }
        // Figures between lines: a picture block before the line under it.
        var figures: [Int: [PageRegion]] = [:]
        var trailing: [PageRegion] = []
        let gaps = input.inked == nil && !input.betweenLines ? [] : figureGaps(lines, visible, body: body, size: input.size)
        if !gaps.isEmpty {
            let printed = input.inked?(gaps.map(\.rect)) ?? gaps.map(\.interior)
            for (gap, has) in zip(gaps, printed) where has {
                let (rect, before) = (gap.rect, gap.before)
                let region = PageRegion(page: input.page, rect: rect)
                if let before {
                    figures[before, default: []].append(region)
                    if before != visible.first { cuts[before] = .figure }
                } else {
                    trailing.append(region)
                }
            }
        }

        // Groups of visible lines.
        var groups: [[Int]] = []
        for index in visible {
            if groups.isEmpty || cuts[index] != nil { groups.append([index]) } else { groups[groups.count - 1].append(index) }
        }
        // Group bounds in the page string: a group runs from the line after the previous group's last line (hidden
        // lines between go with the block after them) to its own last line's break; the first starts at 0 and the
        // last ends at the end of the string.
        let units = Array(text.string.utf16)
        var bounds: [Range<Int>] = []
        for (number, group) in groups.enumerated() {
            let start = number == 0 ? 0 : lines[groups[number - 1].last!].next
            let end = number == groups.count - 1 ? units.count : lines[group.last!].next
            bounds.append(start..<end)
        }
        let lineStarts = lines.map(\.range.lowerBound)
        func lineRange(_ bound: Range<Int>) -> Range<Int> {
            let first = lineStarts.firstIndex { $0 >= bound.lowerBound } ?? lines.count
            let last = lineStarts.lastIndex { $0 < bound.upperBound } ?? -1
            return first..<max(first, last + 1)
        }

        // Kinds, then flowsOn on the last body block, then the page-end hyphen.
        let kinds: [PageReflowBlock.Kind] = groups.enumerated().map { number, group in
            kind(of: group, lines, body: body, cutBefore: number == 0 ? .gap : cuts[group[0]],
                 cutAfter: number + 1 < groups.count ? cuts[groups[number + 1][0]] : .gap, headings: input.headings)
        }
        let flowing = flowingGroup(groups, kinds, lines, body: body)
        var hyphens: [Int: Bool] = [:]
        for group in groups {
            for (a, b) in zip(group, group.dropFirst()) where PageReflowJoin.dropsHyphen(lines[a].text, before: lines[b].text) {
                hyphens[a] = true
            }
        }
        var flowsOn = false
        if let flowing {
            let last = groups[flowing].last!
            let ends = PageReflowJoin.endsSentence(lines[last].text)
            flowsOn = !ends
            if let next = input.next, PageReflowJoin.dropsHyphen(lines[last].text, before: next) { hyphens[last] = true }
            if case .heading = kinds[flowing] { flowsOn = false }
        }

        var blocks: [PageReflowBlock] = []
        for (number, group) in groups.enumerated() {
            for region in figures[group[0]] ?? [] { blocks.append(PageReflowBlock(kind: .picture(region), runs: [])) }
            let range = lineRange(bounds[number])
            let made = runs(of: lines, range, hyphens: hyphens, from: bounds[number].lowerBound, to: bounds[number].upperBound, in: units)
            blocks.append(PageReflowBlock(kind: kinds[number], runs: made, flowsOn: number == flowing && flowsOn))
        }
        for region in trailing { blocks.append(PageReflowBlock(kind: .picture(region), runs: [])) }
        return PageReflowPage(page: input.page, blocks: blocks)
    }

    // MARK: Lines

    /// The lines of the page string, split at `"\n"`, each with the box around its words.
    static func lines(of text: PageText, hidden: [Range<Int>]) -> [Line] {
        let units = Array(text.string.utf16)
        var lines: [Line] = []
        var start = 0
        for index in 0...units.count where index == units.count || units[index] == 0x0A {
            let range = start..<index
            let string = String(decoding: units[range], as: UTF16.self)
            var line = Line(range: range, next: min(index + 1, units.count), text: string)
            line.blank = !units[range].contains { !PageReflowPage.isSpace($0) }
            line.rtl = Script.direction(of: string) == .rtl
            lines.append(line)
            start = index + 1
        }
        if !hidden.isEmpty {
            var mask = [Bool](repeating: false, count: units.count)
            for range in hidden { for index in range.clamped(to: 0..<units.count) { mask[index] = true } }
            for index in lines.indices where !lines[index].blank {
                lines[index].hidden = lines[index].range.allSatisfy { mask[$0] || PageReflowPage.isSpace(units[$0]) }
            }
        }
        // Word boxes onto the lines that hold their first character.
        let starts = lines.map(\.range.lowerBound)
        var heights = [[CGFloat]](repeating: [], count: lines.count)
        for word in text.words where word.rect.width > 0 && word.rect.height > 0 {
            var low = 0, high = starts.count - 1
            while low < high {
                let middle = (low + high + 1) / 2
                if starts[middle] <= word.range.lowerBound { low = middle } else { high = middle - 1 }
            }
            if lines[low].rect.isNull { lines[low].firstWord = word.rect.width }
            lines[low].rect = lines[low].rect.union(word.rect)
            heights[low].append(word.rect.height)
        }
        // A line's size is its tallest word: a scan's word boxes are as tall as their letters reach ("well" shorter
        // than "deep"), and a raised note figure in a PDF is smaller, never taller.
        for index in lines.indices where !heights[index].isEmpty {
            lines[index].height = heights[index].max() ?? 0
        }
        return lines
    }

    struct Body {
        /// The height of a body line, and the distance from one body line to the next.
        var height: CGFloat
        var pitch: CGFloat
        /// The median length of a visible line, in characters, for pages without word boxes.
        var characters: Int
        var placed: Bool
    }

    static func bodyMetrics(_ lines: [Line], _ visible: [Int]) -> Body {
        let placed = visible.filter { lines[$0].placed && lines[$0].height > 0 }
        // The body's height is the height most of the page's characters are set in.
        var weighted: [(CGFloat, Int)] = placed.map { (lines[$0].height, lines[$0].text.count) }
        weighted.sort { $0.0 < $1.0 }
        let total = weighted.reduce(0) { $0 + $1.1 }
        var height: CGFloat = 0, seen = 0
        for (value, weight) in weighted {
            seen += weight
            if seen * 2 >= total { height = value; break }
        }
        var steps: [CGFloat] = []
        for (a, b) in zip(placed, placed.dropFirst()) {
            let step = lines[b].rect.midY - lines[a].rect.midY
            if step > 0, step < height * 3, abs(lines[a].height - height) < height * 0.15, abs(lines[b].height - height) < height * 0.15 {
                steps.append(step)
            }
        }
        let pitch = steps.isEmpty ? height * 1.2 : median(steps)
        let counts = visible.map { lines[$0].text.count }
        return Body(height: height, pitch: pitch, characters: counts.isEmpty ? 0 : Int(median(counts.map(CGFloat.init))),
                    placed: height > 0 && placed.count * 2 >= visible.count)
    }

    /// The left and right edges of each line's column: the furthest edges of the lines that share most of its width.
    ///
    /// A column where hardly any line reaches its far edge (verse, a list of short lines) is not measured by its
    /// widest line: on a page of one column the far edge is taken as far from the page's edge as the near one is.
    static func placeColumns(_ lines: inout [Line], _ visible: [Int], body: Body, width: CGFloat) {
        let placed = visible.filter { lines[$0].placed }
        var columns: [Int: [Int]] = [:]
        for index in placed {
            let rect = lines[index].rect
            var left = rect.minX, right = rect.maxX
            var members: [Int] = []
            for other in placed {
                let o = lines[other].rect
                let overlap = min(rect.maxX, o.maxX) - max(rect.minX, o.minX)
                if overlap > min(rect.width, o.width) * 0.5 {
                    left = min(left, o.minX)
                    right = max(right, o.maxX)
                    members.append(other)
                }
            }
            lines[index].columnLeft = left
            lines[index].columnRight = right
            columns[index] = members
        }
        guard body.placed, width > 0 else { return }
        let slack = body.height * 0.5
        for index in placed {
            let line = lines[index]
            let members = columns[index] ?? []
            let rtl = line.rtl
            // One column, starting in the near half of the page, with no other column beside it.
            guard rtl ? line.columnRight > width / 2 : line.columnLeft < width / 2 else { continue }
            let beside = placed.contains { rtl ? lines[$0].rect.maxX < line.columnLeft : lines[$0].rect.minX > line.columnRight }
            guard !beside else { continue }
            let reaching = members.filter {
                rtl ? lines[$0].rect.minX <= line.columnLeft + slack : lines[$0].rect.maxX >= line.columnRight - slack
            }.count
            guard reaching < 3, reaching * 5 < members.count * 2 else { continue }
            if rtl {
                lines[index].columnLeft = min(line.columnLeft, width - line.columnRight)
            } else {
                lines[index].columnRight = max(line.columnRight, width - line.columnLeft)
            }
        }
    }

    /// Lines this short, at the median, are words scattered over a page rather than lines of text.
    static let scatteredCharacters = 6
    static let scatteredLines = 8

    /// The page's visible lines are many and very short: words scattered over a picture, not running text.
    static func isScattered(_ lines: [Line], _ visible: [Int]) -> Bool {
        guard visible.count >= scatteredLines else { return false }
        let counts = visible.map { CGFloat(lines[$0].text.trimmingCharacters(in: .whitespaces).count) }
        return median(counts) < CGFloat(scatteredCharacters)
    }

    // MARK: Cuts

    /// Whether a new block starts with line `b`, which follows line `a`.
    static func cut(_ lines: [Line], _ a: Int, _ b: Int, body: Body) -> Cut? {
        if lines[(a + 1)..<b].contains(where: { $0.blank }) { return .blank }
        let la = lines[a], lb = lines[b]
        if la.pattern || lb.pattern { return .pattern }
        guard body.placed, la.placed, lb.placed else { return textCut(la, lb, body: body) }
        let h = body.height
        // A step back up the page, or across to the right: the next column. The paragraph goes on unless its
        // sentence ended.
        if lb.rect.midY < la.rect.minY - h * 0.5 || (lb.rect.minX >= la.rect.maxX && lb.rect.midY < la.rect.maxY) {
            return PageReflowJoin.endsSentence(la.text) ? .column : nil
        }
        // A change of size, unless the sentence goes on in lower case ("WE THE PEOPLE of the United States, in Order
        // to form a more" over "perfect Union").
        if abs(lb.height - la.height) > max(la.height, lb.height) * sizeChange,
           PageReflowJoin.endsSentence(la.text) || !PageReflowJoin.continuesWord(lb.text) { return .size }
        if lb.rect.midY - la.rect.midY > body.pitch * gapFactor + h * 0.1 { return .gap }
        // Indents and short lines, measured from the column's start edge (the right one in right-to-left text).
        func lead(_ line: Line) -> CGFloat { line.rtl ? line.columnRight - line.rect.maxX : line.rect.minX - line.columnLeft }
        func tail(_ line: Line) -> CGFloat { line.rtl ? line.rect.minX - line.columnLeft : line.columnRight - line.rect.maxX }
        let indent = lead(lb)
        if indent > h * indentShare, indent < h * 8, lead(la) < indent - h * 0.5 { return .indent }
        let width = la.columnRight - la.columnLeft
        // A line that stops short of the column's end, where the next line's first word would have fitted.
        let room = tail(la)
        if room > max(h * shortShare, width * 0.1), room > lb.firstWord + h, !PageReflowJoin.endsWithWordHyphen(la.text) { return .short }
        return nil
    }

    /// The same without word boxes: a short line that ends a sentence, or a line that starts a dialogue.
    static func textCut(_ la: Line, _ lb: Line, body: Body) -> Cut? {
        let first = lb.text.first { !$0.isWhitespace }
        if let first, first == "—" || first == "–", lb.text.drop(while: \.isWhitespace).dropFirst().first == " " { return .indent }
        if PageReflowJoin.endsSentence(la.text), la.text.count * 10 < body.characters * 7 { return .short }
        return nil
    }

    // MARK: Figures

    /// Gaps in the print tall enough for a figure, across the whole width of the print, with the visible line each
    /// sits above (nil at the foot of the page), and whether it lies between two lines.
    static func figureGaps(_ lines: [Line], _ visible: [Int], body: Body, size: CGSize) -> [(rect: CGRect, before: Int?, interior: Bool)] {
        guard body.placed, size.height > 0 else { return [] }
        let placed = lines.indices.filter { lines[$0].placed }.sorted { lines[$0].rect.minY < lines[$1].rect.minY }
        guard let firstLine = placed.first else { return [] }
        let left = placed.map { lines[$0].rect.minX }.min()!, right = placed.map { lines[$0].rect.maxX }.max()!
        let tall = max(body.pitch * 4, size.height * 0.08)
        let margin = body.height * 0.25
        var found: [(rect: CGRect, before: Int?, interior: Bool)] = []
        func below(_ y: CGFloat) -> Int? {
            visible.first { lines[$0].placed && lines[$0].rect.minY >= y - margin }
        }
        func add(_ top: CGFloat, _ bottom: CGFloat, interior: Bool = false) {
            guard bottom - top >= tall, right > left else { return }
            let rect = CGRect(x: left, y: top + margin, width: right - left, height: bottom - top - margin * 2)
            // Between lines of text, not between the body and a running head or a page number.
            // The text under it is in the body's type: a footnote far below the body leaves blank paper above it.
            let under = below(bottom)
            let shown = interior && under.map { lines[$0].height >= body.height * 0.85 } == true
                && visible.contains { lines[$0].placed && lines[$0].rect.maxY <= top + margin }
            found.append((rect, under, shown))
        }
        // Above the first line, between lines, and below the last, within the page less a thin edge.
        let edge = size.height * 0.04
        add(edge, lines[firstLine].rect.minY)
        var reach = lines[firstLine].rect.maxY
        for index in placed.dropFirst() {
            let rect = lines[index].rect
            if rect.minY > reach { add(reach, rect.minY, interior: true) }
            reach = max(reach, rect.maxY)
        }
        add(reach, size.height - edge)
        return found
    }

    // MARK: Kinds

    static func kind(of group: [Int], _ lines: [Line], body: Body, cutBefore: Cut?, cutAfter: Cut?, headings: HeadingFinder?)
        -> PageReflowBlock.Kind {
        let text = group.map { lines[$0].text.trimmingCharacters(in: .whitespaces) }.joined(separator: " ")
        guard group.count <= 3, text.count <= longestHeading else { return .paragraph }
        let pattern = headings?.match(text) != nil
        // Words, as a heading is: not specks misread off a scan, not a line that goes on ("house," "this : \"Fury").
        // A section number alone ("II", "IV.") stands apart in capitals, as headings do.
        let numeral = RunningLines.roman(text.trimmingCharacters(in: CharacterSet(charactersIn: ". "))).map { _ in text.contains { $0.isUppercase } } == true
        guard pattern || numeral || looksLikeWords(text), !text.hasSuffix(","), !PageReflowJoin.continuesWord(text) else { return .paragraph }
        let letters = text.filter(\.isLetter)
        let cased = letters.filter { $0.isUppercase || $0.isLowercase }
        let capitals = cased.count >= 3 && cased.allSatisfy(\.isUppercase)
        let separating: Set<Cut> = [.gap, .size, .blank, .figure, .pattern]
        let apart = cutBefore.map(separating.contains) == true && cutAfter.map(separating.contains) == true
        guard body.placed, group.allSatisfy({ lines[$0].placed }) else {
            if pattern, group.count == 1 { return .heading(level: 2) }
            if capitals, apart, text.count <= 60, !PageReflowJoin.endsSentence(text) { return .heading(level: 3) }
            return .paragraph
        }
        let scale = median(group.map { lines[$0].height }) / body.height
        if scale >= headingScale { return .heading(level: scale >= titleScale ? 1 : 2) }
        guard scale > 0.95 || pattern else { return .paragraph }
        let centred = group.allSatisfy { index in
            let line = lines[index]
            let left = line.rect.minX - line.columnLeft, right = line.columnRight - line.rect.maxX
            return left > body.height * 1.5 && right > body.height * 1.5 && abs(left - right) < body.height * 2
        }
        if pattern, apart || centred || capitals { return .heading(level: 2) }
        if capitals, centred || apart, text.count <= 80, !text.hasSuffix(",") { return .heading(level: 3) }
        if centred, apart, text.count <= 80, !PageReflowJoin.endsSentence(text), group.count <= 2 { return .heading(level: 3) }
        return .paragraph
    }

    /// Four in five of the marks are letters, in a word of three letters at least: not a scan's misread specks
    /// ("t^.f\".", "m<jm", ".ASM"). Chapter numbers alone ("II") are found by their pattern instead.
    static func looksLikeWords(_ text: String) -> Bool {
        let marks = text.filter { !$0.isWhitespace }
        let letters = marks.filter(\.isLetter).count
        guard letters * 10 >= marks.count * 8 else { return false }
        return text.split(whereSeparator: { !$0.isLetter }).contains { $0.count >= 3 }
            || text.unicodeScalars.contains { Script.isUnspaced($0.value) }
    }

    /// The block whose sentence may flow on: the last block with visible text in the body's type, past footnotes in
    /// smaller type. Nil when it is a heading or there is none.
    static func flowingGroup(_ groups: [[Int]], _ kinds: [PageReflowBlock.Kind], _ lines: [Line], body: Body) -> Int? {
        for number in groups.indices.reversed() {
            if body.placed {
                let height = median(groups[number].compactMap { lines[$0].height > 0 ? lines[$0].height : nil })
                if height > 0, height < body.height * 0.85 { continue }
            }
            if case .heading = kinds[number] { return nil }
            return number
        }
        return nil
    }

    // MARK: Runs

    /// The runs of the page string from `from` to `to`, which covers `range` of lines: each line's text, hidden where
    /// it is a running line, its split-word hyphen apart, and each line break a wrap (hidden after a hidden line).
    static func runs(of lines: [Line], _ range: Range<Int>, hyphens: [Int: Bool], from: Int, to: Int, in units: [UInt16]) -> [TextRun] {
        var out: [TextRun] = []
        func add(_ start: Int, _ end: Int, _ role: RunRole?) {
            guard end > start else { return }
            let text = String(decoding: units[start..<end], as: UTF16.self)
            if let last = out.last, last.role == role {
                out[out.count - 1].text += text
            } else {
                out.append(TextRun(text, role: role))
            }
        }
        var cursor = from
        for index in range {
            let line = lines[index]
            let lower = max(line.range.lowerBound, from), upper = min(line.range.upperBound, to)
            if lower > cursor { add(cursor, lower, .wrap) }
            if line.hidden {
                add(lower, upper, .hidden)
            } else if hyphens[index] == true, let cut = hyphenStart(units, lower, upper) {
                add(lower, cut, nil)
                add(cut, upper, .wrapHyphen)
            } else {
                add(lower, upper, nil)
            }
            let breakEnd = min(line.next, to)
            if breakEnd > upper { add(upper, breakEnd, line.hidden ? .hidden : .wrap) }
            cursor = max(cursor, breakEnd)
        }
        if to > cursor { add(cursor, to, .wrap) }
        return out
    }

    /// Where the hyphen that ends a line starts (trailing spaces go with it).
    static func hyphenStart(_ units: [UInt16], _ lower: Int, _ upper: Int) -> Int? {
        var end = upper
        while end > lower, PageReflowPage.isSpace(units[end - 1]) { end -= 1 }
        guard end > lower else { return nil }
        let unit = units[end - 1]
        return unit == 0x2D || unit == 0x2010 || unit == 0xAD ? end - 1 : nil
    }

    static func median(_ values: [CGFloat]) -> CGFloat {
        guard !values.isEmpty else { return 0 }
        let sorted = values.sorted()
        return sorted[sorted.count / 2]
    }
}
