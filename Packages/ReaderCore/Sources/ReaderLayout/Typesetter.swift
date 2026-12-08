import CoreText
import Foundation
import ReaderCore

/// How one paragraph is set. Distances are in points; the parts that depend on the column are kept as shares
/// of its width and resolved when the lines are made. Sides are logical: the start is where the paragraph's lines
/// begin to be read, the left in left-to-right text and the right in right-to-left text.
struct ParagraphShape: Hashable, Sendable {
    /// `start` is the natural alignment: left in left-to-right text, right in right-to-left text.
    enum Align: Sendable { case start, center, end, justify }

    /// Characters of the paragraph in its stretch, the closing line break included.
    var range: NSRange
    var align: Align = .start
    var direction: TextDirection = .ltr
    /// The language the paragraph is set in (BCP 47), where it changes how letters look; nil leaves it to the text.
    var language: String?
    /// Offset of the first line from the start inset; negative hangs the first line out beyond the rest.
    var first: CGFloat = 0
    var start: CGFloat = 0
    var startPart: CGFloat = 0
    var end: CGFloat = 0
    var endPart: CGFloat = 0
    /// Space above and below. The space above the first paragraph of a stretch is not used.
    var before: CGFloat = 0
    var after: CGFloat = 0
    /// Words may be broken at the end of a line.
    var hyphenate = false
    /// The chapter's hyphenation dictionary fits the paragraph's alphabet; when false only the book's own soft
    /// hyphens break its words.
    var dictionary = true
    var heading = false
    /// Some of the text is raised or lowered (a note mark, an index). It must not push the lines apart.
    var raised = false
    /// What the paragraph draws around its text: quotation bars, a code box, a table cell.
    var decor: LineDecor? {
        get { decorBox?.value }
        set { decorBox = newValue.map(DecorBox.init) }
    }
    private var decorBox: DecorBox?
    var hasDecor: Bool { decorBox != nil }
    /// Some of its text is struck through, set as code, or is a picture: its lines are looked at when drawn.
    var marked = false
}

/// A stretch of chapter text with no pictures in it, ready to be broken into lines.
/// `source(of:)` and `layout(block:offset:)` translate between layout and canonical places.
public struct TextStretch: @unchecked Sendable {
    /// Where the set text stands for the chapter's own text: from `layout` on, each character of the set text is
    /// the next character of `block` from `offset`, until the next point. Points come in the order of the text.
    public struct SourcePoint: Hashable, Sendable {
        public let layout: Int
        public let block: Int
        public let offset: Int
    }

    public let text: NSAttributedString
    /// Where each block begins in the set text, in order.
    public let starts: [(offset: Int, block: Int)]
    let paragraphs: [ParagraphShape]
    /// Language to hyphenate in; nil when words are not to be broken by dictionary.
    let hyphenation: Locale?
    /// Honour the soft hyphens the text already has.
    let softHyphens: Bool
    public let points: [SourcePoint]
    /// Length of each block's own text, in UTF-16 units, by block.
    let lengths: [Int: Int]
    /// Where the lines of paragraphs set before are kept, when the book keeps them: a search takes a paragraph's lines
    /// from here when it has them, and keeps those it sets.
    let lineCache: ParagraphLineCache?

    init(text: NSAttributedString, starts: [(offset: Int, block: Int)], paragraphs: [ParagraphShape], hyphenation: Locale?,
         softHyphens: Bool, points: [SourcePoint] = [], lengths: [Int: Int] = [:], lineCache: ParagraphLineCache? = nil) {
        self.text = text
        self.starts = starts
        self.paragraphs = paragraphs
        self.hyphenation = hyphenation
        self.softHyphens = softHyphens
        self.points = points
        self.lengths = lengths
        self.lineCache = lineCache
    }

    /// The block a character of the set text belongs to, and how far into the *set* text of that block it is.
    /// For finding words in the set text only; places that are kept come from `source(of:)`.
    public func place(of location: Int) -> (block: Int, offset: Int) {
        var low = 0, high = starts.count - 1
        guard high >= 0 else { return (0, 0) }
        while low < high {
            let middle = (low + high + 1) / 2
            if starts[middle].offset <= location { low = middle } else { high = middle - 1 }
        }
        return (starts[low].block, max(location - starts[low].offset, 0))
    }

    /// The canonical place of a character of the set text: its block and the offset into the block's own text.
    /// A character the setting added (a closing line break, a joining space) stands at the end of its block.
    public func source(of location: Int) -> (block: Int, offset: Int) {
        guard !points.isEmpty else { return place(of: location) }
        var low = 0, high = points.count - 1
        while low < high {
            let middle = (low + high + 1) / 2
            if points[middle].layout <= location { low = middle } else { high = middle - 1 }
        }
        let point = points[low]
        let offset = point.offset + max(location - point.layout, 0)
        return (point.block, min(offset, lengths[point.block] ?? offset))
    }

    /// The set character that shows a canonical place. A character the setting dropped (a collapsed space, a
    /// leading space in place of which the indent stands) is shown by the next character that is set. Nil when
    /// the block is not in this stretch.
    public func layout(block: Int, offset: Int) -> Int? {
        guard !points.isEmpty else {
            guard let start = starts.first(where: { $0.block == block }) else { return nil }
            return min(start.offset + min(max(offset, 0), text.length), max(text.length - 1, 0))
        }
        // The last point of the block at or before the offset; points of a block stand together.
        var low = 0, high = points.count
        while low < high {
            let middle = (low + high) / 2
            let point = points[middle]
            if point.block < block || (point.block == block && point.offset <= offset) { low = middle + 1 } else { high = middle }
        }
        var index = low - 1
        if index < 0 || points[index].block != block {
            // Before the first point of the block (dropped leading spaces), or the block is not here.
            guard low < points.count, points[low].block == block else { return nil }
            index = low
        }
        let point = points[index]
        // A place past the block's text (`Int.max`, saved on the closing page) stops at the end of the text.
        var location = point.layout + min(max(offset - point.offset, 0), text.length)
        if index + 1 < points.count { location = min(location, points[index + 1].layout) }
        return min(location, max(text.length - 1, 0))
    }
}

/// One line of set text.
public struct TypesetLine: @unchecked Sendable {
    public let line: CTLine
    public let x: CGFloat
    /// Top of the line and its baseline, measured down from the top of the stretch.
    public let top: CGFloat
    public let baseline: CGFloat
    public let ascent: CGFloat
    public let descent: CGFloat
    /// Where the next line of the same paragraph starts.
    public let bottom: CGFloat
    /// The characters of the stretch the line shows. A line that ends in an added hyphen draws one glyph more
    /// than this range holds.
    public let range: NSRange
    public let heading: Bool
    /// The line ends in a hyphen the setting added: a word broken across two lines.
    public let hyphenated: Bool
    /// The typographic width of what the line shows, before it was justified; 0 for a line of nothing but a break.
    public let width: CGFloat
    /// From the line's top to where the next line of its paragraph starts: ascent, descent, leading and the extra
    /// line spacing, added up as the lines are stacked.
    public let advance: CGFloat
    /// The leading of the line's fonts, part of `advance`; kept so the line can be stacked again elsewhere the same.
    public let leading: CGFloat
    /// What the line draws besides its glyphs; nil for a line of a plain paragraph.
    public var paint: LinePaint? = nil
}

/// Breaks text into lines. The scrolling column, the pages and the picture shown while a book opens all come
/// from here, so the same text and width always give the same lines in the same places.
public enum Typesetter {
    public struct Result: Sendable {
        public var lines: [TypesetLine] = []
        /// Height of the stretch, the space after its last paragraph included.
        public var height: CGFloat = 0
    }

    static let softHyphen: UniChar = 0x00AD
    public static let fontKey = NSAttributedString.Key(kCTFontAttributeName as String)
    public static let colorKey = NSAttributedString.Key(kCTForegroundColorAttributeName as String)
    static let kernKey = NSAttributedString.Key(kCTKernAttributeName as String)
    /// Marks a run whose words are never hyphenated: monospaced text such as code, which is copied as it is.
    static let noHyphenKey = NSAttributedString.Key("JRLNoHyphen")

    /// Where a stretch's lines break: searched for (the usual way), or known already: the
    /// layout location every line starts at and whether it ends in an added hyphen, as a stored line table holds
    /// them. Known breaks make the same lines without asking Core Text for a break or searching for a hyphen.
    public enum Breaks: Sendable {
        case search
        case given(starts: [Int], hyphenated: [Bool])
    }

    public static func lines(_ stretch: TextStretch, width: CGFloat, metrics: Typography.Metrics, breaks: Breaks = .search) -> Result {
        guard stretch.text.length > 0, width > 1 else { return Result() }
        let shaper = Shaper(stretch)
        switch breaks {
        case .search: return search(shaper, width: width, metrics: metrics)
        case .given(let starts, let hyphenated): return given(shaper, starts: starts, hyphenated: hyphenated, width: width, metrics: metrics)
        }
    }

    /// Where the lines of a paragraph may run, from its start side: the first line's start, the other lines' start,
    /// and the room left free at the end side.
    static func extent(of shape: ParagraphShape, width: CGFloat) -> (firstX: CGFloat, restX: CGFloat, right: CGFloat) {
        if let cell = shape.decor?.cell, cell.sideBySide(width) {
            // A cell set beside its neighbours: its share of the width, on the sides of its paragraph's direction.
            let (startShare, endShare) = shape.direction == .rtl ? (cell.right, cell.left) : (cell.left, cell.right)
            let start = startShare * width + cell.pad + shape.start
            let end = endShare * width + cell.pad + shape.end
            return (max(start + shape.first, 0), start, end)
        }
        let start = min(max(shape.start + shape.startPart * width, 0), width * 0.65)
        let end = min(max(shape.end + shape.endPart * width, 0), max(width * 0.7375 - start, 0))
        // A negative first offset hangs the first line out beyond the rest, never past the column edge.
        return (max(start + shape.first, 0), start, end)
    }

    /// The left edge of the room a line has, measured from the left of the column: the start inset in left-to-right
    /// text, what is left of the column after the room in right-to-left text.
    static func leftEdge(of shape: ParagraphShape, startInset: CGFloat, room: CGFloat, width: CGFloat) -> CGFloat {
        shape.direction == .rtl ? max(width - startInset - room, 0) : startInset
    }

    private static func search(_ shaper: Shaper, width: CGFloat, metrics: Typography.Metrics) -> Result {
        let stretch = shaper.stretch, text = stretch.text, units = shaper.units, string = shaper.string
        let length = text.length
        let locale = shaper.locale
        var hyphenWidths: [ObjectIdentifier: CGFloat] = [:]
        var result = Result()
        result.lines.reserveCapacity(length / 40 + 4)
        var y: CGFloat = 0
        var rows = RowStack()

        for (number, shape) in stretch.paragraphs.enumerated() {
            // A layout that was replaced by a newer one stops here; whoever asked drops what it got.
            if number % 16 == 15, Task.isCancelled { break }
            let paragraphEnd = min(shape.range.location + shape.range.length, length)
            var start = shape.range.location
            guard start < paragraphEnd else { continue }
            y = rows.enter(shape, y: y, first: number == 0, width: width)

            // A paragraph set before, at this width in this look, takes its lines as they were; only their heights are
            // added up again, here, in the order a search adds them.
            let key = stretch.lineCache.flatMap { _ in
                ParagraphLineCache.Key(stretch: stretch, paragraph: shape, end: paragraphEnd, width: width, metrics: metrics, kerned: shaper.kerned)
            }
            if let key, let kept = stretch.lineCache?.lines(for: key) {
                for line in kept {
                    let placed = line.placed(top: y, paragraphStart: start, heading: shape.heading, extra: metrics.extra)
                    result.lines.append(placed)
                    y += placed.advance
                }
                y += shape.after
                rows.leave(y)
                continue
            }
            let firstLine = result.lines.count

            let (firstX, restX, right) = extent(of: shape, width: width)
            var isFirst = true
            let setter = shaper.setter(paragraph: number)

            let paragraphLocale = shape.dictionary ? locale : nil
            while start < paragraphEnd {
                let inset = isFirst ? firstX : restX
                let room = max(width - inset - right, 24)
                let x = Typesetter.leftEdge(of: shape, startInset: inset, room: room, width: width)
                var count = setter.suggestLineBreak(start, width: room)
                count = min(max(count, 1), paragraphEnd - start)
                var end = start + count
                if end < paragraphEnd, splitsSurrogatePair(units, at: end) { end += 1 }
                end = keepKinsoku(units, start: start, end: end, paragraphEnd: paragraphEnd)
                var hyphenated: CTLine?

                // A break Core Text made at a soft hyphen or inside a word is looked at again: either the word
                // is broken properly, with a hyphen that is drawn and fits, or it goes to the next line whole.
                let atSoftHyphen = units[end - 1] == softHyphen && end < paragraphEnd
                // A word wider than the whole line is cut by Core Text anywhere; it gets the same look. Scripts
                // written without spaces break between any two characters and are never hyphenated.
                let insideWord = shape.hyphenate && end < paragraphEnd && !isWordEdge(units, end - 1) && !isWordEdge(units, end)
                // The line as Core Text broke it, made once: it measures the gap and is the line itself when
                // nothing is hyphenated.
                var plain: CTLine?
                var plainEnd = -1
                if end < paragraphEnd, atSoftHyphen || insideWord || (shape.hyphenate && isSpace(units[end - 1])) {
                    var wordStart = end
                    while wordStart > start, !isWordEdge(units, wordStart - 1) { wordStart -= 1 }
                    var broken = false
                    let tryWord = atSoftHyphen || !insideWord || wordStart == start
                    // Monospaced runs (code) are copied as they are: never broken by a hyphen.
                    let fixed = wordStart < length && text.attribute(noHyphenKey, at: wordStart, effectiveRange: nil) != nil
                    if shape.hyphenate, tryWord, !fixed, paragraphLocale != nil || stretch.softHyphens {
                        // Worth trying only when the gap the word would leave is wide enough to notice.
                        var worth = wordStart < end
                        if !worth {
                            var cut = end
                            while cut > start, isBreak(units[cut - 1]) { cut -= 1 }
                            let whole = setter.line(start, length: max(cut - start, 1))
                            plain = whole
                            plainEnd = end
                            let used = cut == start ? 0 : CGFloat(CTLineGetTypographicBounds(whole, nil, nil, nil))
                            worth = room - used >= metrics.space * 2
                        }
                        if worth {
                            // The word ends at the next space; the search stops well past the line's end, so a long run
                            // with no space in it costs no more than the line.
                            var wordEnd = wordStart
                            let reach = min(paragraphEnd, max(end, wordStart) + 64)
                            while wordEnd < reach, !isWordEdge(units, wordEnd) { wordEnd += 1 }
                            let font = text.attribute(fontKey, at: wordStart, effectiveRange: nil)
                            let hyphen = font.map { hyphenWidth(of: $0 as! CTFont, cache: &hyphenWidths) } ?? metrics.space
                            let fits = start + setter.suggestClusterBreak(start, width: max(room - hyphen, 1))
                            var limit = min(fits, wordEnd - 2)
                            if splitsSurrogatePair(units, at: limit) { limit -= 1 }
                            while limit > wordStart + 1,
                                  let at = breakPoint(in: string, units: units, word: wordStart..<wordEnd, upTo: limit, locale: paragraphLocale,
                                                      soft: stretch.softHyphens) {
                                let made = hyphenLine(text, from: start, to: at, direction: shape.direction)
                                if CGFloat(CTLineGetTypographicBounds(made, nil, nil, nil)) <= room + 0.5 {
                                    hyphenated = made
                                    end = at
                                    broken = true
                                    break
                                }
                                limit = at - 1
                                if splitsSurrogatePair(units, at: limit) { limit -= 1 }
                            }
                        }
                    }
                    // Not broken: a line must not end at a soft hyphen with nothing drawn there.
                    if !broken, atSoftHyphen, wordStart > start { end = wordStart }
                }
                // A run without spaces wider than the whole line ("[[تصنيف:كليلة", a long address) is cut where it
                // hurts least: after a colon, slash or the like in it, else after a letter that does not join the next
                // one, so no Arabic word is torn between two joined letters. Core Text cuts it anywhere.
                if hyphenated == nil, end < paragraphEnd, !isWordEdge(units, end - 1), !isWordEdge(units, end),
                   let better = gentlerCut(units, start: start, end: end) {
                    end = better
                    plainEnd = -1
                }

                let line = shaper.finish(setter, start: start, end: end, paragraphEnd: paragraphEnd,
                                         made: hyphenated ?? (plainEnd == end ? plain : nil), hyphenated: hyphenated != nil,
                                         shape: shape, x: x, room: room, width: width, metrics: metrics, top: y)
                result.lines.append(line)
                y += line.advance
                start = end
                isFirst = false
            }
            if let key, let cache = stretch.lineCache {
                cache.keep(result.lines[firstLine...].map { ParagraphLineCache.Line($0, paragraphStart: shape.range.location) }, for: key)
            }
            y += shape.after
            rows.leave(y)
        }
        result.height = rows.end(y)
        return result
    }

    /// The lines at known breaks, set one after another down the stretch the way `search` sets them.
    private static func given(_ shaper: Shaper, starts: [Int], hyphenated: [Bool], width: CGFloat, metrics: Typography.Metrics) -> Result {
        let stretch = shaper.stretch, length = stretch.text.length
        var result = Result()
        result.lines.reserveCapacity(starts.count)
        var y: CGFloat = 0
        var next = 0
        var rows = RowStack()
        for (number, shape) in stretch.paragraphs.enumerated() {
            if number % 16 == 15, Task.isCancelled { break }
            let paragraphEnd = min(shape.range.location + shape.range.length, length)
            guard shape.range.location < paragraphEnd else { continue }
            y = rows.enter(shape, y: y, first: number == 0, width: width)
            while next < starts.count, starts[next] < shape.range.location { next += 1 }
            while next < starts.count, starts[next] < paragraphEnd {
                let start = starts[next]
                let end = next + 1 < starts.count ? min(max(starts[next + 1], start + 1), paragraphEnd) : paragraphEnd
                let line = shaper.line(start: start, end: end, paragraph: number, hyphenated: hyphenated.indices.contains(next) && hyphenated[next],
                                       width: width, metrics: metrics, top: y)
                result.lines.append(line)
                y += line.advance
                next += 1
            }
            y += shape.after
            rows.leave(y)
        }
        result.height = rows.end(y)
        return result
    }

    /// A Core Text typesetter over a few whole paragraphs of a stretch, taking and giving places in the stretch's characters.
    struct PartSetter {
        let setter: CTTypesetter
        /// Where the part starts in the stretch.
        let start: Int

        func suggestLineBreak(_ from: Int, width: CGFloat) -> Int {
            CTTypesetterSuggestLineBreak(setter, from - start, Double(width))
        }

        func suggestClusterBreak(_ from: Int, width: CGFloat) -> Int {
            CTTypesetterSuggestClusterBreak(setter, from - start, Double(width))
        }

        /// The line of `length` characters from `from`; its string indexes are the part's.
        func line(_ from: Int, length: Int) -> CTLine {
            CTTypesetterCreateLine(setter, CFRange(location: from - start, length: length))
        }
    }

    /// One stretch made ready for setting lines in it: its characters, and a Core Text typesetter per part of a few
    /// whole paragraphs, made when a line of the part is first asked for. Lines at known breaks are made one at a time
    /// from here, any of them, in any order, and are the lines a search for the breaks makes:
    /// the same typesetters, the same tail.
    public final class Shaper: @unchecked Sendable {
        public let stretch: TextStretch
        let units: [UniChar]
        let string: NSString
        let locale: CFLocale?
        /// Some of the stretch's text has a kerning of its own, which justifying adds to.
        let kerned: Bool
        /// The part each paragraph is set in, and the first paragraph of each part.
        private let partOf: [Int]
        private let partStarts: [Int]
        /// The typesetters of the parts used last, the latest at the end: a page and the pages beside it are set from
        /// one or two parts, so turning back and forth makes none again.
        private var kept: [(part: Int, setter: PartSetter)] = []
        private let lock = NSLock()

        /// Paragraphs are put together in a part up to this many characters; a longer paragraph is a part of its own.
        static let partLength = 4000
        /// How many parts' typesetters are kept.
        static let keptParts = 3

        public init(_ stretch: TextStretch) {
            self.stretch = stretch
            let text = stretch.text
            string = text.string as NSString
            var units = [UniChar](repeating: 0, count: text.length)
            string.getCharacters(&units, range: NSRange(location: 0, length: text.length))
            self.units = units
            locale = stretch.hyphenation.map { $0 as CFLocale }
            kerned = Self.isKerned(text)
            var partOf: [Int] = [], partStarts: [Int] = []
            partOf.reserveCapacity(stretch.paragraphs.count)
            var partStart = 0
            for (number, paragraph) in stretch.paragraphs.enumerated() {
                let end = min(paragraph.range.location + paragraph.range.length, text.length)
                if partStarts.isEmpty || end - partStart > Self.partLength {
                    partStarts.append(number)
                    partStart = paragraph.range.location
                }
                partOf.append(partStarts.count - 1)
            }
            self.partOf = partOf
            self.partStarts = partStarts
        }

        /// Whether some of a text has a kerning of its own.
        static func isKerned(_ text: NSAttributedString) -> Bool {
            var kerned = false
            text.enumerateAttribute(Typesetter.kernKey, in: NSRange(location: 0, length: text.length)) { value, _, stop in
                if value != nil {
                    kerned = true
                    stop.pointee = true
                }
            }
            return kerned
        }

        /// The typesetter of the part a paragraph is set in, over its characters from its first paragraph's start to its
        /// last one's closing line break, made the first time a line of the part is asked for.
        func setter(paragraph: Int) -> PartSetter {
            let part = partOf[paragraph]
            return lock.withLock {
                if let index = kept.firstIndex(where: { $0.part == part }) {
                    let found = kept.remove(at: index)
                    kept.append(found)
                    return found.setter
                }
                let made = makePart(part)
                kept.append((part, made))
                if kept.count > Self.keptParts { kept.removeFirst(kept.count - Self.keptParts) }
                return made
            }
        }

        /// The typesetter of a part, made now.
        private func makePart(_ part: Int) -> PartSetter {
            let first = partStarts[part]
            let after = part + 1 < partStarts.count ? partStarts[part + 1] : stretch.paragraphs.count
            let start = stretch.paragraphs[first].range.location
            let text = stretch.text.attributedSubstring(from: NSRange(location: start, length: paragraphEnd(after - 1) - start))
            return PartSetter(setter: Typesetter.makeSetter(text), start: start)
        }

        /// The paragraph a character of the stretch belongs to: the last one that starts at or before it.
        public func paragraph(holding location: Int) -> Int? {
            let paragraphs = stretch.paragraphs
            var low = 0, high = paragraphs.count - 1
            guard high >= 0, paragraphs[0].range.location <= location else { return nil }
            while low < high {
                let middle = (low + high + 1) / 2
                if paragraphs[middle].range.location <= location { low = middle } else { high = middle - 1 }
            }
            return low
        }

        /// Where the paragraph a line belongs to ends.
        public func paragraphEnd(_ paragraph: Int) -> Int {
            let range = stretch.paragraphs[paragraph].range
            return min(range.location + range.length, stretch.text.length)
        }

        /// The room a line of a paragraph has: the text width beside its insets.
        public func room(start: Int, paragraph: Int, width: CGFloat) -> CGFloat {
            let shape = stretch.paragraphs[paragraph]
            let (firstX, restX, right) = Typesetter.extent(of: shape, width: width)
            return max(width - (start == shape.range.location ? firstX : restX) - right, 24)
        }

        /// The line from `start` to `end` of its paragraph, ending in an added hyphen when `hyphenated`, with its top at
        /// `top`. The line a search for breaks makes when it breaks there.
        public func line(start: Int, end: Int, paragraph: Int, hyphenated: Bool, width: CGFloat, metrics: Typography.Metrics,
                         top: CGFloat) -> TypesetLine {
            let shape = stretch.paragraphs[paragraph]
            let (firstX, restX, right) = Typesetter.extent(of: shape, width: width)
            let inset = start == shape.range.location ? firstX : restX
            let room = max(width - inset - right, 24)
            let x = Typesetter.leftEdge(of: shape, startInset: inset, room: room, width: width)
            let paragraphEnd = paragraphEnd(paragraph)
            let end = min(max(end, start + 1), paragraphEnd)
            let made = hyphenated && end > start + 1 ? Typesetter.hyphenLine(stretch.text, from: start, to: end, direction: shape.direction) : nil
            return finish(setter(paragraph: paragraph), start: start, end: end, paragraphEnd: paragraphEnd, made: made,
                          hyphenated: made != nil, shape: shape, x: x, room: room, width: width, metrics: metrics, top: top)
        }

        /// The tail every line goes through, whether its break was searched for or known: the line made without the
        /// spaces that end it, measured, aligned, justified. `x` is the left edge of the room the line has.
        func finish(_ setter: PartSetter, start: Int, end: Int, paragraphEnd: Int, made: CTLine?, hyphenated: Bool,
                    shape: ParagraphShape, x: CGFloat, room: CGFloat, width: CGFloat, metrics: Typography.Metrics,
                    top y: CGFloat) -> TypesetLine {
            // The line is made without the spaces that end it, so centring, the right edge and justifying all work on
            // what is seen.
            var shown = end
            while shown > start, Typesetter.isBreak(units[shown - 1]) { shown -= 1 }
            // Nothing but a line break keeps its one character, so the line has the height of its font.
            var line = made ?? setter.line(start, length: max(shown - start, 1))
            var ascent: CGFloat = 0, descent: CGFloat = 0, leading: CGFloat = 0
            var lineWidth = CGFloat(CTLineGetTypographicBounds(line, &ascent, &descent, &leading))
            if shown == start { lineWidth = 0 }
            if shape.raised, ascent > metrics.ascent || descent > metrics.descent {
                (ascent, descent) = Typesetter.fontHeights(of: line)
            }

            // Where the line stands in its room: the start side is the left in left-to-right text, the right in
            // right-to-left text.
            let spare = max(room - lineWidth, 0)
            let startX = shape.direction == .rtl ? x + spare : x
            let endX = shape.direction == .rtl ? x : x + spare
            var lineX = startX
            switch shape.align {
            case .start: break
            case .center: lineX = x + spare / 2
            case .end: lineX = endX
            case .justify:
                // Every line but the last of its paragraph, and but a line cut by a forced break.
                let forced = end >= paragraphEnd || Typesetter.isNewline(units[end - 1])
                if !forced, lineWidth < room {
                    let to = hyphenated ? end : shown
                    var made: CTLine?
                    if Typesetter.isUnspacedLine(units, start, shown) {
                        made = Typesetter.justifiedUnspaced(stretch.text, units: units, from: start, to: to, hyphen: hyphenated,
                                                            extra: room - lineWidth, width: room, natural: hyphenated ? nil : lineWidth,
                                                            direction: shape.direction, shaped: line, kerned: kerned)
                    } else if Typesetter.hasGap(units, start, shown) {
                        made = Typesetter.justified(stretch.text, units: units, from: start, to: to, hyphen: hyphenated,
                                                    extra: room - lineWidth, direction: shape.direction, shaped: line, kerned: kerned)
                    }
                    if let made {
                        line = made
                        // A justified line fills its room, whichever side it starts on.
                        lineX = x
                    }
                }
            }
            var paint: LinePaint?
            if shape.hasDecor || shape.marked {
                // The paragraph's room at this width, from its widest line: a box or a rule spans it whole.
                let (firstX, restX, right) = Typesetter.extent(of: shape, width: width)
                let inset = min(firstX, restX)
                let rtl = shape.direction == .rtl
                paint = LinePaint(decor: shape.decor, opensParagraph: start == shape.range.location, closesParagraph: end >= paragraphEnd,
                                  left: rtl ? right : inset, right: rtl ? width - inset : width - right, rtl: rtl, marked: shape.marked)
            }
            return TypesetLine(line: line, x: lineX, top: y, baseline: y + ascent, ascent: ascent, descent: descent,
                               bottom: y + ascent + descent + leading + metrics.extra, range: NSRange(location: start, length: end - start),
                               heading: shape.heading, hyphenated: hyphenated, width: lineWidth,
                               advance: ascent + descent + leading + metrics.extra, leading: leading, paint: paint)
        }
    }

    /// Ascent and descent of a line from its fonts alone, as if nothing in it were raised or lowered.
    static func fontHeights(of line: CTLine) -> (CGFloat, CGFloat) {
        var ascent: CGFloat = 0, descent: CGFloat = 0
        for run in CTLineGetGlyphRuns(line) as? [CTRun] ?? [] {
            guard let font = (CTRunGetAttributes(run) as NSDictionary)[kCTFontAttributeName] else { continue }
            ascent = max(ascent, CTFontGetAscent(font as! CTFont))
            descent = max(descent, CTFontGetDescent(font as! CTFont))
        }
        return (ascent, descent)
    }

    // MARK: Hyphenation

    /// The last place at or before `limit` where the word may be broken, with at least two letters on each side.
    /// Soft hyphens in the word are the book's own answer and are used instead of the dictionary.
    private static func breakPoint(in string: NSString, units: [UniChar], word: Range<Int>, upTo limit: Int, locale: CFLocale?,
                                   soft: Bool) -> Int? {
        // The letters of the word, without the quotes and punctuation that stick to it.
        var from = word.lowerBound, to = word.upperBound
        while from < to, !isLetter(units[from]) { from += 1 }
        while to > from, !isLetter(units[to - 1]) { to -= 1 }
        var letters = 0, hasSoft = false
        for index in from..<to {
            if units[index] == softHyphen { hasSoft = true } else if isLetter(units[index]) { letters += 1 } else { return nil }
        }
        guard letters > 3 else { return nil }
        if hasSoft {
            guard soft else { return nil }
            var at = min(limit, to - 1)
            if splitsSurrogatePair(units, at: at) { at -= 1 }
            while at > from {
                // The break comes after the soft hyphen, which stays at the end of the line unseen.
                if !splitsSurrogatePair(units, at: at), units[at - 1] == softHyphen,
                   lettersCount(units, from, at) >= 2, lettersCount(units, at, to) >= 2 { return at }
                at -= 1
            }
            return nil
        }
        guard let locale else { return nil }
        var before = min(limit + 1, to)
        if splitsSurrogatePair(units, at: before) { before -= 1 }
        while before > from + 2 {
            let at = CFStringGetHyphenationLocationBeforeIndex(string, before, CFRange(location: from, length: to - from), 0, locale, nil)
            guard at != kCFNotFound, at > from else { return nil }
            if !splitsSurrogatePair(units, at: at), at <= limit, at - from >= 2, to - at >= 2 { return at }
            before = at
            if splitsSurrogatePair(units, at: before) { before -= 1 }
        }
        return nil
    }

    private static func lettersCount(_ units: [UniChar], _ from: Int, _ to: Int) -> Int {
        var count = 0
        for index in from..<to where units[index] != softHyphen { count += 1 }
        return count
    }

    /// The start of a line up to a break inside a word, with a hyphen set in the style of its last letter.
    static func hyphenLine(_ text: NSAttributedString, from start: Int, to end: Int, direction: TextDirection = .ltr) -> CTLine {
        let piece = NSMutableAttributedString(attributedString: text.attributedSubstring(from: NSRange(location: start, length: end - start)))
        let hypStart = piece.length
        piece.beginEditing()
        piece.mutableString.append("-")
        piece.setAttributes(text.attributes(at: end - 1, effectiveRange: nil), range: NSRange(location: hypStart, length: 1))
        piece.endEditing()
        return line(of: piece, direction: direction)
    }

    // MARK: Typesetters

    /// A typesetter over set text. Unbounded, because a bounded one stops applying the bidi algorithm to a stretch
    /// longer than about 10,000 UTF-16 units: every run then comes out left to right and Arabic letters are neither
    /// ordered nor joined.
    static func makeSetter(_ text: NSAttributedString) -> CTTypesetter {
        // Far below that length the bounded one sets the same lines, and is the cheaper to make.
        guard text.length >= boundedLength else { return CTTypesetterCreateWithAttributedString(text) }
        let options = [kCTTypesetterOptionAllowUnboundedLayout: true] as CFDictionary
        return CTTypesetterCreateWithAttributedStringAndOptions(text, options) ?? CTTypesetterCreateWithAttributedString(text)
    }

    /// Text shorter than this is set by a bounded typesetter: well below the ~10,000 units past which it drops the
    /// bidi algorithm.
    static let boundedLength = 4096

    /// The paragraph styles the setter uses: they carry only the base direction, so a paragraph is read the way its
    /// own text says, whatever the characters that open a line.
    nonisolated(unsafe) static let paragraphStyles: [TextDirection: CTParagraphStyle] = {
        var made: [TextDirection: CTParagraphStyle] = [:]
        for (direction, value) in [(TextDirection.ltr, CTWritingDirection.leftToRight), (.rtl, .rightToLeft)] {
            var base = value
            made[direction] = withUnsafeBytes(of: &base) { bytes in
                var setting = CTParagraphStyleSetting(spec: .baseWritingDirection, valueSize: MemoryLayout<CTWritingDirection>.size,
                                                      value: bytes.baseAddress!)
                return CTParagraphStyleCreate(&setting, 1)
            }
        }
        return made
    }()

    static let paragraphStyleKey = NSAttributedString.Key(kCTParagraphStyleAttributeName as String)

    /// One line of the whole of a piece of text, in the paragraph's direction. A line rebuilt from a piece of a
    /// paragraph keeps the paragraph's base direction (the piece carries its style, or is given one), so a
    /// right-to-left line that opens with a digit or a Latin word stays right to left. The bidi algorithm still runs
    /// inside the line: a forced embedding level would turn it off and set Arabic words left to right.
    static func line(of piece: NSAttributedString, direction: TextDirection) -> CTLine {
        var text = piece
        if piece.length > 0, piece.attribute(paragraphStyleKey, at: 0, effectiveRange: nil) == nil, let style = paragraphStyles[direction] {
            let styled = NSMutableAttributedString(attributedString: piece)
            styled.addAttribute(paragraphStyleKey, value: style, range: NSRange(location: 0, length: styled.length))
            text = styled
        }
        // One line is far below the length past which a bounded typesetter drops the bidi algorithm, and the bounded
        // one is the cheaper to make.
        return text.length < boundedLength ? CTLineCreateWithAttributedString(text)
                                  : CTTypesetterCreateLine(makeSetter(text), CFRange(location: 0, length: text.length))
    }

    // MARK: Kinsoku

    /// A break moved so that no line of CJK text starts with a closing mark (、。」）, small kana, ー) or ends with
    /// an opening one (「（): the break goes back one character at a time, at most a few, and never empties the line.
    /// Breaks in other text are left as Core Text made them.
    static func keepKinsoku(_ units: [UniChar], start: Int, end: Int, paragraphEnd: Int) -> Int {
        guard end < paragraphEnd, end - start > 1 else { return end }
        var at = end
        for _ in 0..<4 {
            let bad = Script.mustNotStartLine(units[at]) || Script.mustNotEndLine(units[at - 1])
            guard bad, at - 1 > start else { break }
            // Only between characters of unspaced text, where Core Text may break anywhere.
            guard Script.isUnspaced(unit: units[at]) || Script.isUnspaced(unit: units[at - 1]) else { break }
            at -= 1
            if splitsSurrogatePair(units, at: at) { at -= 1 }
            guard at > start else { return end }
        }
        return at
    }

    /// The line with the spare room shared out between its word spaces only, so letters are never spread
    /// apart. Spaces that open the line are left alone. Nil when the line has no space between words.
    static func justified(_ text: NSAttributedString, units: [UniChar], from start: Int, to end: Int,
                          hyphen: Bool, extra: CGFloat, direction: TextDirection = .ltr, shaped: CTLine? = nil,
                          kerned: Bool = true) -> CTLine? {
        guard extra > 0.05 else { return nil }
        var first = start
        while first < end, units[first] == 0x20 { first += 1 }
        var gapCount = 0
        var cursor = first
        while cursor < end {
            if units[cursor] == 0x20 { gapCount += 1 }
            cursor += 1
        }
        guard gapCount > 0 else { return nil }
        let piece = NSMutableAttributedString(attributedString: text.attributedSubstring(from: NSRange(location: start, length: end - start)))
        let share = extra / CGFloat(gapCount)
        let sharedKern = NSNumber(value: Double(share))
        piece.beginEditing()
        if hyphen {
            let hypStart = piece.length
            piece.mutableString.append("-")
            piece.setAttributes(text.attributes(at: end - 1, effectiveRange: nil), range: NSRange(location: hypStart, length: 1))
        }
        cursor = first
        while cursor < end {
            if units[cursor] == 0x20 {
                let location = cursor - start
                let at = NSRange(location: location, length: 1)
                if kerned, let own = piece.attribute(kernKey, at: location, effectiveRange: nil) as? CGFloat, own != 0 {
                    piece.addAttribute(kernKey, value: NSNumber(value: Double(own + share)), range: at)
                } else {
                    piece.addAttribute(kernKey, value: sharedKern, range: at)
                }
            }
            cursor += 1
        }
        piece.endEditing()
        if let shaped { pinFonts(piece, to: shaped) }
        return line(of: piece, direction: direction)
    }

    /// True when most characters of a line are of a script written without spaces: such a line is justified by
    /// spreading the room between all its characters, not only its spaces.
    static func isUnspacedLine(_ units: [UniChar], _ start: Int, _ end: Int) -> Bool {
        var unspaced = 0, other = 0
        for index in start..<end {
            let unit = units[index]
            if Script.isUnspaced(unit: unit) {
                unspaced += 1
            } else if !isReaderSpace(unit), !(unit >= 0xDC00 && unit <= 0xDFFF) {
                other += 1
            }
        }
        return unspaced > 0 && unspaced >= other
    }

    /// The line with the spare room shared out between its characters: after every character but the last, and
    /// never after a no-break space, so the right edge is straight without one gap growing. Nil when
    /// the line has fewer than two characters.
    static func justifiedUnspaced(_ text: NSAttributedString, units: [UniChar], from start: Int, to end: Int,
                                  hyphen: Bool, extra: CGFloat, width: CGFloat? = nil, natural: CGFloat? = nil,
                                  direction: TextDirection = .ltr, shaped: CTLine? = nil, kerned: Bool = true) -> CTLine? {
        guard extra > 0.05, end > start else { return nil }
        let piece = NSMutableAttributedString(attributedString: text.attributedSubstring(from: NSRange(location: start, length: end - start)))
        if hyphen {
            let hypStart = piece.length
            piece.mutableString.append("-")
            piece.setAttributes(text.attributes(at: end - 1, effectiveRange: nil), range: NSRange(location: hypStart, length: 1))
        }
        let string = piece.string as NSString
        // The clusters that take a share: every one but the last drawn one.
        var stops: [NSRange] = []
        stops.reserveCapacity(string.length)
        var location = 0
        while location < string.length {
            // Two characters that never join make a cluster of one (most of a line of CJK); any other is asked for.
            let cluster = location + 1 < string.length && isLoneCluster(string.character(at: location))
                && isLoneCluster(string.character(at: location + 1))
                ? NSRange(location: location, length: 1) : string.rangeOfComposedCharacterSequence(at: location)
            stops.append(cluster)
            location = NSMaxRange(cluster)
        }
        while let last = stops.last, isBreak(string.character(at: last.location)) { stops.removeLast() }
        guard stops.count > 1 else { return nil }
        stops.removeLast()
        stops.removeAll { string.character(at: $0.location) == 0xA0 }
        guard !stops.isEmpty else { return nil }
        // The room is shared out from the width of the piece as it is drawn: `natural`, the width of the same
        // characters already set as the line, when the caller has it (one typesetter less for every justified line),
        // else the piece set on its own.
        let whole = natural ?? CGFloat(CTLineGetTypographicBounds(line(of: piece, direction: direction), nil, nil, nil))
        let target = width ?? whole + extra
        let share = (target - whole) / CGFloat(stops.count)
        piece.beginEditing()
        // Units with a kerning of their own (`kerned`: the text has some) get their own value plus the share.
        let shared = NSNumber(value: Double(share))
        var run: NSRange?
        for cluster in stops {
            // The kern goes on the cluster's last unit: it widens the space after the whole cluster.
            let at = NSMaxRange(cluster) - 1
            if kerned, let own = piece.attribute(kernKey, at: at, effectiveRange: nil) as? CGFloat {
                piece.addAttribute(kernKey, value: NSNumber(value: Double(own + share)), range: NSRange(location: at, length: 1))
                continue
            }
            // Clusters of one unit side by side take the share in one go.
            if let open = run, NSMaxRange(open) == at, cluster.length == 1 {
                run = NSRange(location: open.location, length: open.length + 1)
            } else {
                if let open = run { piece.addAttribute(kernKey, value: shared, range: open) }
                run = NSRange(location: at, length: 1)
            }
        }
        if let open = run { piece.addAttribute(kernKey, value: shared, range: open) }
        piece.endEditing()
        if let shaped { pinFonts(piece, to: shaped) }
        return line(of: piece, direction: direction)
    }

    /// Characters that are a cluster of their own beside each other: none of them extends, joins or is joined (no
    /// combining or voicing mark, joiner, surrogate, control or Hangul jamo): printable ASCII, CJK punctuation and
    /// kana but their combining marks, Han ideographs, full-width forms but the half-width voicing marks.
    @inline(__always)
    static func isLoneCluster(_ unit: UniChar) -> Bool {
        switch unit {
        case 0x20...0x7E, 0x3000...0x3029, 0x3030...0x3098, 0x309B...0x30FF, 0x3400...0x4DBF, 0x4E00...0x9FFF, 0xFF01...0xFF9D: true
        default: false
        }
    }

    /// Gives each character of `piece` the font it is drawn in on `shaped`, a line already made of the same characters,
    /// so that Core Text need not look for fonts again when setting the piece.
    static func pinFonts(_ piece: NSMutableAttributedString, to shaped: CTLine) {
        let lineStart = CTLineGetStringRange(shaped).location
        let length = piece.length
        // The font of each character on the shaped line, by run (the runs read without bridging the array), and the
        // runs Core Text set in another face than the piece's own: none in a line its fonts have every letter of.
        let runs = CTLineGetGlyphRuns(shaped)
        func font(ofRun index: Int) -> (range: Range<Int>, font: CTFont)? {
            let run = unsafeBitCast(CFArrayGetValueAtIndex(runs, index), to: CTRun.self)
            let range = CTRunGetStringRange(run)
            let from = max(range.location - lineStart, 0), to = min(range.location + range.length - lineStart, length)
            guard from < to, let font = value(CTRunGetAttributes(run), kCTFontAttributeName) else { return nil }
            return (from..<to, unsafeDowncast(font, to: CTFont.self))
        }
        let count = CFArrayGetCount(runs)
        var found: [(range: Range<Int>, font: CTFont)] = []
        for index in 0..<count {
            guard let (range, font) = font(ofRun: index) else { continue }
            let own = CFAttributedStringGetAttribute(piece, range.lowerBound, kCTFontAttributeName, nil).map { unsafeDowncast($0, to: CTFont.self) }
            if !sameFace(own, font) { found.append((range, font)) }
        }
        guard !found.isEmpty, keepsFonts(piece, shaped: (0..<count).compactMap(font(ofRun:))) else { return }
        piece.beginEditing()
        for (range, font) in found {
            piece.addAttribute(fontKey, value: font, range: NSRange(location: range.lowerBound, length: range.count))
        }
        piece.endEditing()
    }

    /// Whether every attribute run of the piece starts in the fonts the shaped line has there: its characters up to the
    /// first one its own font lacks are in that font, and that one, when it is not a letter or a mark, in the font Core
    /// Text finds for it at the start of a run (asked once per character and font, `runStartFont`). A letter's font
    /// follows from its script, wherever the run starts.
    private static func keepsFonts(_ piece: NSAttributedString, shaped fonts: [(range: Range<Int>, font: CTFont)]) -> Bool {
        let string = piece.string as NSString
        func shapedFont(at index: Int) -> CTFont? { fonts.first { $0.range.contains(index) }?.font }
        var location = 0
        var units: (UniChar, UniChar) = (0, 0), glyphs: (CGGlyph, CGGlyph) = (0, 0)
        while location < piece.length {
            var run = CFRange()
            let attributes = CFAttributedStringGetAttributes(piece, location, &run)!
            location = run.location + run.length
            guard let own = value(attributes, kCTFontAttributeName) else { continue }
            let font = unsafeDowncast(own, to: CTFont.self)
            var index = run.location
            while index < location {
                // One character: a single unit, or a pair of surrogates; a longer cluster is looked at by its start.
                let first = string.character(at: index)
                let count = index + 1 < location && (0xD800...0xDBFF).contains(first) ? 2 : 1
                units = (first, count == 2 ? string.character(at: index + 1) : 0)
                guard let drawn = shapedFont(at: index) else { return false }
                let covered = withUnsafeMutablePointer(to: &units) { unitsPointer in
                    withUnsafeMutablePointer(to: &glyphs) { glyphsPointer in
                        unitsPointer.withMemoryRebound(to: UniChar.self, capacity: 2) { u in
                            glyphsPointer.withMemoryRebound(to: CGGlyph.self, capacity: 2) { g in
                                CTFontGetGlyphsForCharacters(font, u, g, count)
                            }
                        }
                    }
                }
                if covered {
                    // Set in its own font in the piece: it must be on the line too.
                    guard sameFace(drawn, font) else { return false }
                    index += count
                    continue
                }
                // The first character the font lacks: a letter's font comes from its script; any other sign's from
                // where the run starts.
                let scalar = count == 2 ? Unicode.Scalar(0x10000 + ((UInt32(units.0) - 0xD800) << 10) + (UInt32(units.1) - 0xDC00))
                                        : Unicode.Scalar(units.0)
                switch scalar?.properties.generalCategory {
                case .uppercaseLetter?, .lowercaseLetter?, .titlecaseLetter?, .modifierLetter?, .otherLetter?,
                     .nonspacingMark?, .spacingMark?, .enclosingMark?:
                    break
                default:
                    let prefix = NSRange(location: run.location, length: index + count - run.location)
                    let language = value(attributes, kCTLanguageAttributeName).map { "\($0)" }
                    guard sameFace(runStartFont(piece, prefix: prefix, font: font, language: language), drawn) else { return false }
                }
                break
            }
        }
        return true
    }

    /// A value of a Core Foundation dictionary of attributes, read without bridging the dictionary.
    @inline(__always)
    private static func value(_ attributes: CFDictionary, _ key: CFString) -> AnyObject? {
        CFDictionaryGetValue(attributes, Unmanaged.passUnretained(key).toOpaque()).map { Unmanaged<AnyObject>.fromOpaque($0).takeUnretainedValue() }
    }

    private static func sameFace(_ a: CTFont?, _ b: CTFont) -> Bool {
        guard let a else { return false }
        if a === b { return true }
        return CTFontGetSize(a) == CTFontGetSize(b) && CFEqual(CTFontCopyPostScriptName(a), CTFontCopyPostScriptName(b))
    }

    /// The font Core Text sets the last character of `prefix` in when `prefix` opens an attribute run of `piece`: what it
    /// finds for a sign the run's font lacks. Kept per text, font and language; the signs that open runs are few.
    private static func runStartFont(_ piece: NSAttributedString, prefix: NSRange, font: CTFont, language: String?) -> CTFont? {
        let key = RunStart(text: (piece.string as NSString).substring(with: prefix), font: ObjectIdentifier(font), language: language)
        if let known = runStartFonts.font(key) { return known }
        let text = piece.attributedSubstring(from: prefix)
        let line = CTLineCreateWithAttributedString(text)
        var found: CTFont?
        for run in CTLineGetGlyphRuns(line) as? [CTRun] ?? [] {
            let range = CTRunGetStringRange(run)
            if range.location + range.length >= text.length, let drawn = value(CTRunGetAttributes(run), kCTFontAttributeName) {
                found = unsafeDowncast(drawn, to: CTFont.self)
            }
        }
        runStartFonts.set(key, font: font, found)
        return found
    }

    private struct RunStart: Hashable {
        let text: String
        /// The run's font, kept alive by the memo's entry so the identifier stays its own.
        let font: ObjectIdentifier
        let language: String?
    }

    private static let runStartFonts = FontMemo()

    /// What `runStartFont` found, for any thread; it starts afresh past a few thousand.
    private final class FontMemo: @unchecked Sendable {
        private let lock = NSLock()
        private var fonts: [RunStart: (owner: CTFont, found: CTFont?)] = [:]

        func font(_ key: RunStart) -> CTFont?? { lock.withLock { fonts[key].map { $0.found } } }

        func set(_ key: RunStart, font owner: CTFont, _ found: CTFont?) {
            lock.withLock {
                if fonts.count >= 4096 { fonts.removeAll(keepingCapacity: true) }
                fonts[key] = (owner, found)
            }
        }
    }

    private static func hyphenWidth(of font: CTFont, cache: inout [ObjectIdentifier: CGFloat]) -> CGFloat {
        let key = ObjectIdentifier(font)
        if let known = cache[key] { return known }
        var character: UniChar = 0x2D
        var glyph = CGGlyph()
        var width = CTFontGetSize(font) * 0.33
        if CTFontGetGlyphsForCharacters(font, &character, &glyph, 1) {
            width = CGFloat(CTFontGetAdvancesForGlyphs(font, .horizontal, &glyph, nil, 1))
        }
        cache[key] = width
        return width
    }

    // MARK: Characters

    @inline(__always)
    private static func isLeadSurrogate(_ unit: UniChar) -> Bool {
        unit >= 0xD800 && unit <= 0xDBFF
    }

    @inline(__always)
    private static func isTrailSurrogate(_ unit: UniChar) -> Bool {
        unit >= 0xDC00 && unit <= 0xDFFF
    }

    @inline(__always)
    private static func splitsSurrogatePair(_ units: [UniChar], at index: Int) -> Bool {
        index > 0 && index < units.count && isLeadSurrogate(units[index - 1]) && isTrailSurrogate(units[index])
    }

    static func isNewline(_ unit: UniChar) -> Bool {
        unit == 0x0A || unit == 0x0D || unit == 0x2028 || unit == 0x2029
    }

    private static func isSpace(_ unit: UniChar) -> Bool {
        isReaderSpace(unit) && unit != 0xA0 && !isNewline(unit)
    }

    /// Spaces and line breaks: what separates words and is not drawn at the end of a line.
    static func isBreak(_ unit: UniChar) -> Bool {
        isReaderSpace(unit) && unit != 0xA0
    }

    /// A better place than `end` to cut a line that is all one run without spaces, wider than the line: just after the
    /// last colon, slash, bar, dash, dot or comma in it; else just after the last letter that does not join the one after
    /// it (Arabic "ا", "د", "ر", "و", "ة"…), before a letter. Nil when there is none, or when the line holds a space.
    static func gentlerCut(_ units: [UniChar], start: Int, end: Int) -> Int? {
        guard end - start >= 2 else { return nil }
        for index in start..<end where isWordEdge(units, index) { return nil }
        var cut = end - 1
        while cut > start {
            if cutMarks.contains(units[cut - 1]), !isMark(units[cut]) { return cut }
            cut -= 1
        }
        cut = end - 1
        while cut > start {
            if Script.joinsOnlyBefore(units[cut - 1]), isLetter(units[cut]), !isMark(units[cut]) { return cut }
            cut -= 1
        }
        return nil
    }

    /// Characters after which a run without spaces may be cut.
    private static let cutMarks: Set<UniChar> = [0x3A, 0x2F, 0x7C, 0x2D, 0x2E, 0x2C, 0x3B, 0x5F, 0x060C, 0x061B, 0x2010, 0x2013, 0x2014]

    /// A combining mark, which belongs to the letter before it.
    private static func isMark(_ unit: UniChar) -> Bool {
        guard let scalar = Unicode.Scalar(unit) else { return true }
        switch scalar.properties.generalCategory {
        case .nonspacingMark, .spacingMark, .enclosingMark: return true
        default: return false
        }
    }

    /// Where a word may end for hyphenation: a space, or any character of a script written without spaces, whose
    /// words are not found by spaces and are never hyphenated.
    @inline(__always)
    static func isWordEdge(_ units: [UniChar], _ index: Int) -> Bool {
        let unit = units[index]
        if isBreak(unit) || Script.isUnspaced(unit: unit) { return true }
        return unit >= 0xDC00 && unit <= 0xDFFF && index > 0 && Script.isUnspaced(unit: units[index - 1])
    }

    nonisolated(unsafe) private static let letters = CharacterSet.letters as CFCharacterSet

    private static func isLetter(_ unit: UniChar) -> Bool {
        if unit < 0x80 { return (unit >= 0x41 && unit <= 0x5A) || (unit >= 0x61 && unit <= 0x7A) }
        // Combining marks belong to their letter; half of a pair outside the basic plane is not a letter here.
        return CFCharacterSetIsCharacterMember(letters, unit) || (unit >= 0x0300 && unit <= 0x036F)
    }

    /// True when something drawn is followed by a space and more text: the line has a gap to stretch.
    static func hasGap(_ units: [UniChar], _ start: Int, _ end: Int) -> Bool {
        var index = start
        while index < end, isReaderSpace(units[index]), !isNewline(units[index]) { index += 1 }
        while index < end {
            if isReaderSpace(units[index]), !isNewline(units[index]) { return true }
            index += 1
        }
        return false
    }
}
