import CoreText
import NaturalLanguage
import ReaderCore
import ReaderLayout
import SwiftUI

/// Where the characters of a set line come from, so passages can be drawn on it and found under a finger.
nonisolated struct LineSource: @unchecked Sendable {
    /// The text of the stretch the line belongs to.
    let string: NSString
    /// Where each block begins in that text.
    let starts: [(offset: Int, block: Int)]
    /// The characters of the stretch the line shows.
    let range: NSRange
    /// The index the line gives its own first character: a line made from a piece of the text counts from zero.
    let base: Int
    let ascent: CGFloat
    let descent: CGFloat
    let firstBlock: Int
    let lastBlock: Int
    /// The blocks whose passages may show on the line: its own, and as many on each side as a passage's words are
    /// looked for in (`nearbyReach`).
    var nearbyBlocks: ClosedRange<Int> { max(firstBlock - Self.nearbyReach, 0)...(lastBlock + Self.nearbyReach) }
    /// The stretch itself, for turning its characters into canonical places and back.
    private let stretch: TextStretch

    init(_ line: TypesetLine, in stretch: TextStretch, string: NSString) {
        self.string = string
        self.stretch = stretch
        starts = stretch.starts
        range = line.range
        base = CTLineGetStringRange(line.line).location
        ascent = line.ascent
        descent = line.descent
        firstBlock = Self.block(at: line.range.location, in: stretch.starts)
        lastBlock = Self.block(at: max(NSMaxRange(line.range) - 1, line.range.location), in: stretch.starts)
    }

    private static func block(at index: Int, in starts: [(offset: Int, block: Int)]) -> Int {
        var low = 0, high = starts.count - 1
        guard high >= 0 else { return 0 }
        while low < high {
            let middle = (low + high + 1) / 2
            if starts[middle].offset <= index { low = middle } else { high = middle - 1 }
        }
        return starts[low].block
    }

    /// The block a character of the stretch belongs to, and how far into that block it is.
    func place(of index: Int) -> (block: Int, offset: Int) {
        var low = 0, high = starts.count - 1
        guard high >= 0 else { return (0, 0) }
        while low < high {
            let middle = (low + high + 1) / 2
            if starts[middle].offset <= index { low = middle } else { high = middle - 1 }
        }
        return (starts[low].block, max(index - starts[low].offset, 0))
    }

    /// The canonical place of a character of the stretch: its block and the offset into the block's own text
    /// (`Block.plainText`), whatever spaces the setting collapsed or dropped. What places and highlights keep.
    func canonical(of index: Int) -> (block: Int, offset: Int) { stretch.source(of: index) }

    /// The character of the stretch that shows a canonical place; nil when the block is not in this stretch.
    func location(ofBlock block: Int, offset: Int) -> Int? { stretch.layout(block: block, offset: offset) }

    /// The characters of a block in the stretch, without the line break that closes it; nil when the block is
    /// not in this stretch.
    func range(ofBlock block: Int) -> NSRange? {
        var low = 0, high = starts.count - 1
        while low <= high {
            let middle = (low + high) / 2
            if starts[middle].block == block {
                let from = starts[middle].offset
                var to = middle + 1 < starts.count ? starts[middle + 1].offset : string.length
                while to > from, Self.isClosing(string.character(at: to - 1)) { to -= 1 }
                return NSRange(location: from, length: to - from)
            }
            if starts[middle].block < block { low = middle + 1 } else { high = middle - 1 }
        }
        return nil
    }

    /// How many blocks on each side of its own a passage's words are looked for in, when they are not in its block:
    /// a parser that now splits or joins paragraphs moves text into a neighbour, and the passage is still shown there
    /// (the safety net). Nothing stored changes.
    static let nearbyReach = 8

    /// Where a passage stands in the stretch. Its words are looked for when the text at the kept place differs,
    /// so a passage marked with other settings (spaces kept or trimmed, a first-line indent) is found again; when
    /// they are not in its block at all, in the blocks around it (`nearbyReach`), the nearest first. A passage whose
    /// block is in another stretch is left to that stretch.
    func range(of mark: Highlight) -> NSRange? {
        guard mark.length > 0, let own = range(ofBlock: mark.block) else { return nil }
        if let found = range(of: mark, inOwn: own) { return found }
        guard !mark.text.isEmpty, let wanted = Self.wanted(mark.text) else { return nil }
        for distance in 1...Self.nearbyReach {
            for neighbour in [mark.block - distance, mark.block + distance] where neighbour >= 0 {
                guard let block = range(ofBlock: neighbour) else { continue }
                if let found = search(wanted, in: block, near: block.location) { return found }
            }
        }
        return nil
    }

    /// A passage in its own block: at its kept place, or by its words anywhere in the block.
    private func range(of mark: Highlight, inOwn block: NSRange) -> NSRange? {
        // The passage as kept: in canonical units, as highlights are made now.
        if let from = location(ofBlock: mark.block, offset: mark.start) {
            let to = location(ofBlock: mark.block, offset: mark.start + mark.length - 1).map { $0 + 1 } ?? from + mark.length
            let exact = NSRange(location: from, length: max(to - from, 0))
            if exact.length > 0, NSMaxRange(exact) <= NSMaxRange(block),
               Self.matchesIgnoringSoftHyphens(string, range: exact, target: mark.text) { return exact }
            // A passage a newer reading of the file cut at the end of its paragraph keeps its full words: those shown
            // begin them and run to the end of the block (`LibraryStore.switchGeneration`).
            if exact.length > 0, NSMaxRange(exact) <= NSMaxRange(block), Self.onlySpaces(string, from: NSMaxRange(exact), to: NSMaxRange(block)),
               Self.matchesIgnoringSoftHyphens(string, range: exact, target: mark.text, prefix: true) { return exact }
        }
        // As highlights made by earlier builds kept it: counted in the text as it was set.
        let kept = NSRange(location: block.location + mark.start, length: mark.length)
        if kept.location >= block.location, NSMaxRange(kept) <= NSMaxRange(block),
           Self.matchesIgnoringSoftHyphens(string, range: kept, target: mark.text) { return kept }
        guard !mark.text.isEmpty, let wanted = Self.wanted(mark.text) else { return nil }
        return search(wanted, in: block, near: kept.location)
    }

    /// A passage's words as they are compared: spaces squeezed (see `squeezed`), none at either end.
    private static func wanted(_ text: String) -> String? {
        let wanted = squeezed(text as NSString, in: NSRange(location: 0, length: (text as NSString).length)).text
            .trimmingCharacters(in: .whitespaces)
        return wanted.isEmpty ? nil : wanted
    }

    /// Where `wanted` stands in a block, compared loosely: a run of spaces, tabs or no-break spaces counts as one
    /// space, and the spaces that open the block do not count, so the words are found whatever the spacing settings
    /// were. Of several, the one nearest `near`.
    private func search(_ wanted: String, in block: NSRange, near: Int) -> NSRange? {
        let (text, map) = Self.squeezed(string, in: block)
        let flat = text as NSString
        var best: NSRange?
        var search = NSRange(location: 0, length: flat.length)
        while search.length > 0 {
            let found = flat.range(of: wanted, options: [], range: search)
            guard found.location != NSNotFound else { break }
            let start = map[found.location], end = map[NSMaxRange(found) - 1] + 1
            let candidate = NSRange(location: start, length: end - start)
            if best == nil || abs(candidate.location - near) < abs(best!.location - near) { best = candidate }
            search = NSRange(location: found.location + 1, length: flat.length - found.location - 1)
        }
        return best
    }

    /// Whether the characters from `from` to `to` are all spaces or none.
    private static func onlySpaces(_ string: NSString, from: Int, to: Int) -> Bool {
        (from..<max(from, to)).allSatisfy { index in
            let unit = string.character(at: index)
            return unit == 0x20 || unit == 0x09 || unit == 0xA0
        }
    }

    /// Compares a slice of `string` with `target` in UTF-16 without allocating, passing over soft hyphens (`0x00AD`).
    /// With `prefix`, the slice need only begin `target`.
    private static func matchesIgnoringSoftHyphens(_ string: NSString, range: NSRange, target: String, prefix: Bool = false) -> Bool {
        let utf16 = target.utf16
        var i = range.location
        let end = NSMaxRange(range)
        var j = utf16.startIndex
        let targetEnd = utf16.endIndex
        while true {
            while i < end, string.character(at: i) == 0x00AD { i += 1 }
            while j < targetEnd, utf16[j] == 0x00AD { utf16.formIndex(after: &j) }
            if i == end || j == targetEnd { return i == end && (prefix || j == targetEnd) }
            if string.character(at: i) != utf16[j] { return false }
            i += 1
            utf16.formIndex(after: &j)
        }
    }

    /// The text of a range without invisible hyphens and with every run of spaces made one plain space, and for
    /// each of its characters the index in `string` it came from.
    private static func squeezed(_ string: NSString, in range: NSRange) -> (text: String, map: [Int]) {
        var units: [UniChar] = []
        var map: [Int] = []
        units.reserveCapacity(range.length)
        map.reserveCapacity(range.length)
        var lastWasSpace = true
        for index in range.location..<NSMaxRange(range) {
            let unit = string.character(at: index)
            // Invisible hyphens inside words are passed over, so words found without them are found here too.
            if unit == 0xAD { continue }
            if isBlank(unit) {
                if !lastWasSpace { units.append(0x20); map.append(index) }
                lastWasSpace = true
            } else {
                units.append(unit)
                map.append(index)
                lastWasSpace = false
            }
        }
        return (String(utf16CodeUnits: units, count: units.count), map)
    }

    /// Whether a point `x` falls on the typeset run of a line starting at `lineX`, give or take `slack` points, and
    /// not in the margin beside it.
    static func covers(_ x: CGFloat, line: CTLine, lineX: CGFloat, slack: CGFloat = 8) -> Bool {
        let width = CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
        return x >= lineX - slack && x <= lineX + width + slack
    }

    /// The character under a point `x` along the line, the line starting at `lineX`: the glyph the point is on,
    /// in either direction (`GlyphRects`).
    func index(at x: CGFloat, line: CTLine, lineX: CGFloat) -> Int {
        guard let index = GlyphRects.index(at: x - lineX, on: line) else { return range.location }
        return min(max(range.location + index - base, range.location), max(NSMaxRange(range) - 1, range.location))
    }

    /// The sentence around a character, trimmed of the spaces at its ends: block, offset into it, length and text.
    func sentence(at index: Int) -> (block: Int, start: Int, length: Int, text: String)? {
        guard let found = setSentence(at: index) else { return nil }
        // Kept in canonical units: the block's own text, with the spaces the setting dropped counted back in.
        let start = canonical(of: found.location)
        let end = canonical(of: found.location + found.length - 1)
        let length = end.block == start.block ? end.offset + 1 - start.offset : found.length
        return (start.block, start.offset, max(length, 1), found.text)
    }

    /// The sentence around a character in the set text: where it starts in the stretch, its length and its text.
    private func setSentence(at index: Int) -> (location: Int, length: Int, text: String)? {
        let place = place(of: index)
        guard let block = range(ofBlock: place.block), block.length > 0 else { return nil }
        // Lines of a plain text file joined into one paragraph are separate blocks; the sentence is found in the
        // whole paragraph, then kept to the block, which is what a highlight can hold.
        var paragraph = block
        while paragraph.location > 0, !Self.isClosing(string.character(at: paragraph.location - 1)) {
            paragraph.location -= 1; paragraph.length += 1
        }
        while NSMaxRange(paragraph) < string.length, !Self.isClosing(string.character(at: NSMaxRange(paragraph))) { paragraph.length += 1 }
        let text = string.substring(with: paragraph)
        let tokenizer = NLTokenizer(unit: .sentence)
        tokenizer.string = text
        let local = text as NSString
        let at = local.rangeOfComposedCharacterSequence(at: min(max(index - paragraph.location, 0), paragraph.length - 1)).location
        var found = tokenizer.tokenRange(at: String.Index(utf16Offset: at, in: text))
        if found.isEmpty { found = text.startIndex..<text.endIndex }
        var sentence = NSIntersectionRange(NSRange(found, in: text), NSRange(location: block.location - paragraph.location, length: block.length))
        while sentence.length > 0, Self.isBlank(local.character(at: sentence.location)) { sentence.location += 1; sentence.length -= 1 }
        while sentence.length > 0, Self.isBlank(local.character(at: NSMaxRange(sentence) - 1)) { sentence.length -= 1 }
        guard sentence.length > 0 else { return nil }
        return (sentence.location + paragraph.location, sentence.length, local.substring(with: sentence))
    }

    private static func isClosing(_ unit: UniChar) -> Bool { unit == 0x0A || unit == 0x0D || unit == 0x2028 || unit == 0x2029 }
    private static func isBlank(_ unit: UniChar) -> Bool {
        isClosing(unit) || unit == 0x20 || unit == 0x09 || unit == 0xA0 || unit == 0x3000 || (unit >= 0x2000 && unit <= 0x200A)
    }
}

/// A character of the text under a point: the chapter and the line it is in.
struct TextSpot {
    let chapter: Int
    let source: LineSource
    let index: Int

    /// The character in canonical units (`Block.plainText`), as places are kept.
    var block: Int { source.canonical(of: index).block }
    var offset: Int { source.canonical(of: index).offset }
}

/// The passages to draw over some text, and the one picked out.
nonisolated struct MarkPaint: Equatable, @unchecked Sendable {
    var marks: [Highlight] {
        didSet {
            marksByChapterBlock = Self.indexByChapterBlock(marks)
            allMarksByBlock = Self.indexByBlock(marks)
        }
    }
    var selected: UUID?
    var colours: [CGColor]
    /// Words found by a search, and the find the reader is on.
    var found: [Highlight] {
        didSet {
            foundByChapterBlock = Self.indexByChapterBlock(found)
            allFoundByBlock = Self.indexByBlock(found)
        }
    }
    var current: UUID?
    /// The sentence being read aloud, and the colour it is marked in.
    var spoken: Highlight?
    var spokenColour: CGColor?
    /// True: the sentence being read is underlined rather than washed in colour.
    var spokenUnderline: Bool
    /// The part of the sentence the voice has said, through the word it is on; drawn stronger, so the mark moves
    /// with the voice.
    var spokenSaid: Highlight?

    private(set) var marksByChapterBlock: [Int: [Int: [Highlight]]]
    private(set) var allMarksByBlock: [Int: [Highlight]]
    private(set) var foundByChapterBlock: [Int: [Int: [Highlight]]]
    private(set) var allFoundByBlock: [Int: [Highlight]]

    init(marks: [Highlight] = [], selected: UUID? = nil, colours: [CGColor] = [], found: [Highlight] = [],
         current: UUID? = nil, spoken: Highlight? = nil, spokenColour: CGColor? = nil, spokenUnderline: Bool = false,
         spokenSaid: Highlight? = nil) {
        self.marks = marks
        self.selected = selected
        self.colours = colours
        self.found = found
        self.current = current
        self.spoken = spoken
        self.spokenColour = spokenColour
        self.spokenUnderline = spokenUnderline
        self.spokenSaid = spokenSaid
        marksByChapterBlock = Self.indexByChapterBlock(marks)
        allMarksByBlock = Self.indexByBlock(marks)
        foundByChapterBlock = Self.indexByChapterBlock(found)
        allFoundByBlock = Self.indexByBlock(found)
    }

    static func == (lhs: MarkPaint, rhs: MarkPaint) -> Bool {
        lhs.marks == rhs.marks && lhs.selected == rhs.selected && lhs.colours == rhs.colours
            && lhs.found == rhs.found && lhs.current == rhs.current && lhs.spoken == rhs.spoken
            && lhs.spokenColour == rhs.spokenColour && lhs.spokenUnderline == rhs.spokenUnderline
            && lhs.spokenSaid == rhs.spokenSaid
    }

    private static func indexByChapterBlock(_ items: [Highlight]) -> [Int: [Int: [Highlight]]] {
        guard !items.isEmpty else { return [:] }
        var out: [Int: [Int: [Highlight]]] = [:]
        for item in items {
            out[item.chapter, default: [:]][item.block, default: []].append(item)
        }
        return out
    }

    private static func indexByBlock(_ items: [Highlight]) -> [Int: [Highlight]] {
        guard !items.isEmpty else { return [:] }
        var out: [Int: [Highlight]] = [:]
        for item in items {
            out[item.block, default: []].append(item)
        }
        return out
    }

    static let none = MarkPaint()

    func marksByBlock(in chapter: Int) -> [Int: [Highlight]] { marksByChapterBlock[chapter] ?? [:] }
    func foundByBlock(in chapter: Int) -> [Int: [Highlight]] { foundByChapterBlock[chapter] ?? [:] }
    func spoken(in chapter: Int) -> Highlight? { spoken?.chapter == chapter ? spoken : nil }

    /// Draws the sentence being read aloud on a line: a soft wash of the accent colour, stronger over the words the
    /// voice has said, so the mark moves on with the voice word by word.
    func paintSpoken(_ spoken: Highlight?, line: CTLine, x: CGFloat, baseline: CGFloat, source: LineSource, in context: CGContext) {
        guard let spoken, let part = span(of: spoken, line: line, source: source) else { return }
        let colour = spokenColour ?? CGColor(red: 0.95, green: 0.6, blue: 0.45, alpha: 1)
        let said = spokenSaid.flatMap { said in
            said.id == spoken.id && said.block == spoken.block ? span(of: said, line: line, source: source) : nil
        }
        if spokenUnderline {
            // A line under the words, a little below the baseline, like a pencil mark: faint ahead of the voice.
            let y = baseline - max(source.descent * 0.55, 2)
            context.setFillColor(colour.copy(alpha: spokenSaid == nil ? 1 : 0.4) ?? colour)
            for piece in part.pieces { context.fill(CGRect(x: x + piece.from, y: y, width: piece.to - piece.from, height: 2)) }
            if let said {
                context.setFillColor(colour)
                for piece in said.pieces { context.fill(CGRect(x: x + piece.from, y: y, width: piece.to - piece.from, height: 2)) }
            }
            return
        }
        context.setFillColor(colour.copy(alpha: spokenSaid == nil ? 0.22 : 0.14) ?? colour)
        for piece in part.pieces {
            context.addPath(CGPath(roundedRect: rect(piece, x: x, baseline: baseline, source: source), cornerWidth: 3, cornerHeight: 3, transform: nil))
        }
        context.fillPath()
        if let said {
            context.setFillColor(colour.copy(alpha: 0.18) ?? colour)
            for piece in said.pieces {
                context.addPath(CGPath(roundedRect: rect(piece, x: x, baseline: baseline, source: source), cornerWidth: 3, cornerHeight: 3,
                                       transform: nil))
            }
            context.fillPath()
        }
    }

    /// The box a piece of a passage is coloured in: a point wider on each side, from the descent to the ascent.
    private func rect(_ piece: GlyphRects.Span, x: CGFloat, baseline: CGFloat, source: LineSource) -> CGRect {
        CGRect(x: x + piece.from - 1, y: baseline - source.descent, width: piece.to - piece.from + 2, height: source.ascent + source.descent)
    }

    /// Draws the words a search found on a line: a soft background, the current find stronger and underlined.
    func paintFound(_ foundByBlock: [Int: [Highlight]], line: CTLine, x: CGFloat, baseline: CGFloat, source: LineSource,
                    in context: CGContext) {
        guard source.firstBlock <= source.lastBlock else { return }
        let colour = CGColor(red: 1, green: 0.62, blue: 0.1, alpha: 1)
        for block in source.nearbyBlocks {
            guard let bucket = foundByBlock[block] else { continue }
            for mark in bucket {
                guard let part = span(of: mark, line: line, source: source) else { continue }
                let now = mark.id == current
                for piece in part.pieces {
                    let rect = rect(piece, x: x, baseline: baseline, source: source)
                    context.setFillColor(colour.copy(alpha: now ? 0.55 : 0.25) ?? colour)
                    context.addPath(CGPath(roundedRect: rect, cornerWidth: 3, cornerHeight: 3, transform: nil))
                    context.fillPath()
                    if now { context.setFillColor(colour); context.fill(CGRect(x: rect.minX, y: rect.minY, width: rect.width, height: 2)) }
                }
            }
        }
    }

    /// Draws the backgrounds of the passages on a line, in a context whose y axis points up; `baseline` is the
    /// line's baseline in it.
    func paint(_ marksByBlock: [Int: [Highlight]], line: CTLine, x: CGFloat, baseline: CGFloat, source: LineSource,
               in context: CGContext) {
        guard source.firstBlock <= source.lastBlock else { return }
        for block in source.nearbyBlocks {
            guard let bucket = marksByBlock[block] else { continue }
            for mark in bucket {
                guard let part = span(of: mark, line: line, source: source) else { continue }
                let picked = mark.id == selected
                let colour = colours.isEmpty ? CGColor(gray: 0.5, alpha: 1) : colours[min(max(mark.colour, 0), colours.count - 1)]
                for piece in part.pieces {
                    let rect = rect(piece, x: x, baseline: baseline, source: source)
                    context.setFillColor(colour.copy(alpha: picked ? 0.7 : 0.5) ?? colour)
                    context.addPath(CGPath(roundedRect: rect, cornerWidth: 3, cornerHeight: 3, transform: nil))
                    context.fillPath()
                    if picked {
                        context.setStrokeColor(colour)
                        context.setLineWidth(1.5)
                        context.addPath(CGPath(roundedRect: rect.insetBy(dx: -0.75, dy: -0.75), cornerWidth: 3.5, cornerHeight: 3.5, transform: nil))
                        context.strokePath()
                    }
                }
            }
        }
    }

    /// Draws the dot that tells a passage has a note, at its end, over the text.
    func paintNotes(_ marksByBlock: [Int: [Highlight]], line: CTLine, x: CGFloat, baseline: CGFloat, source: LineSource, ink: CGColor,
                    in context: CGContext) {
        guard source.firstBlock <= source.lastBlock else { return }
        for block in source.nearbyBlocks {
            guard let bucket = marksByBlock[block] else { continue }
            for mark in bucket where mark.hasNote {
                guard let part = span(of: mark, line: line, source: source), let end = part.end else { continue }
                let colour = colours.isEmpty ? ink : colours[min(max(mark.colour, 0), colours.count - 1)]
                // At the passage's logical end: beyond its last character, the left of it in right-to-left text.
                let centre = CGPoint(x: x + end.edge + (end.rightToLeft ? -1 : 1), y: baseline + source.ascent - 1)
                let dot = CGRect(x: centre.x - 3.5, y: centre.y - 3.5, width: 7, height: 7)
                context.setFillColor(colour)
                context.fillEllipse(in: dot)
                context.setStrokeColor(ink.copy(alpha: 0.55) ?? ink)
                context.setLineWidth(1)
                context.strokeEllipse(in: dot)
            }
        }
    }

    /// Where a passage lies along a line: the stretches of the glyphs that draw it, one per visual piece in text of
    /// both directions (`GlyphRects`), and, when the line holds the passage's end, the edge it ends at.
    private func span(of mark: Highlight, line: CTLine, source: LineSource)
        -> (pieces: [GlyphRects.Span], end: (edge: CGFloat, rightToLeft: Bool)?)? {
        // Passages of blocks far from the line's are passed over before any text is compared.
        guard source.nearbyBlocks.contains(mark.block), let whole = source.range(of: mark) else { return nil }
        // Spaces and the line break at the end of a line are not coloured.
        var end = NSMaxRange(source.range)
        while end > source.range.location, Self.isBreak(source.string.character(at: end - 1)) { end -= 1 }
        let from = max(whole.location, source.range.location), to = min(NSMaxRange(whole), end)
        guard to > from else { return nil }
        let shift = source.base - source.range.location
        // A passage that runs to the end of the line covers the hyphen drawn there, if there is one.
        var pieces = GlyphRects.spans(of: (from + shift)..<(to + shift), on: line, toLineEnd: to >= end)
        guard !pieces.isEmpty else { return nil }
        for index in pieces.indices where pieces[index].to - pieces[index].from < 2 { pieces[index].to = pieces[index].from + 2 }
        guard NSMaxRange(whole) <= end, let edge = GlyphRects.endEdge(of: to - 1 + shift, on: line) else { return (pieces, nil) }
        return (pieces, (edge.x, edge.rightToLeft))
    }

    private static func isBreak(_ unit: UniChar) -> Bool {
        unit == 0x0A || unit == 0x0D || unit == 0x2028 || unit == 0x2029 || unit == 0x20 || unit == 0x09
    }
}

/// The four highlight colours: yellow, green, blue and pink.
enum HighlightColour {
    static let names = [String(localized: "Yellow"), String(localized: "Green"), String(localized: "Blue"), String(localized: "Pink")]
    static let values: [(r: Double, g: Double, b: Double)] = [(0.96, 0.84, 0.28), (0.56, 0.84, 0.58), (0.56, 0.77, 1.0), (0.97, 0.66, 0.77)]

    static func color(_ index: Int) -> Color {
        let v = values[min(max(index, 0), values.count - 1)]
        return Color(red: v.r, green: v.g, blue: v.b)
    }

    static var cgColors: [CGColor] { values.map { CGColor(red: $0.r, green: $0.g, blue: $0.b, alpha: 1) } }
}

/// A finger held still on the page, reported as soon as it is recognised, with the point it rests on. The
/// system recogniser is used so the place is known at once, before the finger lifts, and scrolling and page
/// turns are not slowed down by waiting for it.
#if os(iOS)
struct HoldGesture: UIGestureRecognizerRepresentable {
    let action: (CGPoint) -> Void

    func makeUIGestureRecognizer(context: Context) -> UILongPressGestureRecognizer {
        let recognizer = UILongPressGestureRecognizer()
        recognizer.minimumPressDuration = 0.45
        recognizer.allowableMovement = 10
        return recognizer
    }

    func handleUIGestureRecognizerAction(_ recognizer: UILongPressGestureRecognizer, context: Context) {
        if recognizer.state == .began { action(context.converter.localLocation) }
    }
}
#elseif os(visionOS)
/// visionOS has no system recogniser to wrap: the hold is the system's long press, and the point comes with the
/// move that follows it, reported when the pinch or the finger lets go.
struct HoldGesture: Gesture {
    let action: (CGPoint) -> Void

    var body: some Gesture {
        LongPressGesture(minimumDuration: 0.45, maximumDistance: 10)
            .sequenced(before: DragGesture(minimumDistance: 0))
            .onEnded { value in
                if case .second(true, let drag?) = value { action(drag.startLocation) }
            }
    }
}
#elseif os(macOS)
struct HoldGesture: NSGestureRecognizerRepresentable {
    let action: (CGPoint) -> Void

    func makeNSGestureRecognizer(context: Context) -> NSPressGestureRecognizer {
        let recognizer = NSPressGestureRecognizer()
        recognizer.minimumPressDuration = 0.45
        recognizer.allowableMovement = 10
        return recognizer
    }

    func handleNSGestureRecognizerAction(_ recognizer: NSPressGestureRecognizer, context: Context) {
        if recognizer.state == .began { action(context.converter.localLocation) }
    }
}
#endif

extension View {
    /// Calls `action` with the point a finger, or the mouse button, rests on the view for a moment. `began` is
    /// called as soon as the press is long enough, even where the point is known only when it ends.
    func onHold(began: @escaping () -> Void = {}, _ action: @escaping (CGPoint) -> Void) -> some View {
        modifier(Hold(began: began, action: action))
    }
}

private struct Hold: ViewModifier {
    let began: () -> Void
    let action: (CGPoint) -> Void

    func body(content: Content) -> some View {
        #if os(tvOS)
        // The remote has no finger to rest on a sentence: Apple TV makes no highlights.
        content
        #else
        content.gesture(HoldGesture { began(); action($0) })
        #endif
    }
}
