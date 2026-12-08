import CoreGraphics
import CoreText
import Foundation
import ImageIO
import ReaderCore

/// A chapter set as one column at one width: every line and every picture from the top down, each with the canonical
/// place it starts at. Made by a full line search or from a stored line table.
public final class ChapterLines: @unchecked Sendable {
    /// One line of text or one picture of the column.
    public struct Entry: Sendable {
        public enum Kind: Sendable, Hashable {
            /// Line `index` of the segment's lines.
            case line(segment: Int, index: Int)
            case picture(segment: Int)
        }

        public let kind: Kind
        /// Top of the line or picture, measured down from the top of the column.
        public let top: CGFloat
        /// The lowest point drawn: the baseline plus the descent of a line, the foot of a picture. A page holds
        /// what fits down to here.
        public let foot: CGFloat
        public let heading: Bool
        /// The canonical place the line or picture starts at.
        public let block: Int
        public let offset: Int

        public init(kind: Kind, top: CGFloat, foot: CGFloat, heading: Bool, block: Int, offset: Int) {
            self.kind = kind
            self.top = top
            self.foot = foot
            self.heading = heading
            self.block = block
            self.offset = offset
        }

        public var isPicture: Bool {
            if case .picture = kind { true } else { false }
        }

        public var segment: Int {
            switch kind {
            case .line(let segment, _), .picture(let segment): segment
            }
        }
    }

    public let width: CGFloat
    public let typography: Typography
    public let segments: [Paginator.Segment]
    /// Where each picture stands in the column, by segment.
    public let pictureFrames: [Int: CGRect]
    public let entries: [Entry]
    /// Height of the column, the space after its last paragraph included.
    public let height: CGFloat
    /// Every segment was set: no cancellation cut the layout short. Only a complete column may be kept for later.
    public let isComplete: Bool
    /// The heights and marks of every entry, in whole 1/32 pt: what pages are cut from. Made once with the lines,
    /// so a page height that changes (a window resized, a status line shown) cuts again without setting a line.
    public let table: LineTable
    /// The column stands on a stored table: its lines are shaped one by one from their known breaks.
    public let isGiven: Bool
    /// The lines of every text segment as the search set them, tops counted from the segment's top; empty in a column
    /// made from a table.
    let lines: [[TypesetLine]]
    /// The first entry of each segment, nil for a picture that could not be read.
    private let firstEntry: [Int?]
    /// The entry after the last one of each segment.
    private let endEntry: [Int]
    /// The segment each block is set in; blocks that set nothing (empty lines) are missing.
    private let segmentOfBlock: [Int: Int]
    /// Top of each segment in the column.
    private let segmentTops: [CGFloat]
    /// Lines shaped from the table, by entry, and the shapers that made them.
    private let lock = NSLock()
    private var shaped: [Int: TypesetLine] = [:]
    private var shapers: [Int: Typesetter.Shaper] = [:]
    private var _checkFailed = false
    private var _shapedCount = 0

    // MARK: Searched

    public init(segments: [Paginator.Segment], width: CGFloat, typography: Typography) {
        self.width = width
        self.typography = typography
        self.segments = segments
        isGiven = false
        let metrics = typography.metrics
        var entries: [Entry] = []
        var lines: [[TypesetLine]] = []
        var frames: [Int: CGRect] = [:]
        var firsts: [Int?] = []
        var ends: [Int] = []
        var tops: [CGFloat] = []
        var owner: [Int: Int] = [:]
        var y: CGFloat = 0
        for (number, segment) in segments.enumerated() {
            tops.append(y)
            // A cancelled layout stops early: the caller checks for the cancellation and drops the column. Every
            // segment still gets its slot, so the column stays consistent, only shorter.
            if Task.isCancelled {
                lines.append([])
                firsts.append(nil)
                ends.append(entries.count)
                continue
            }
            switch segment {
            case .image(let picture, let block):
                lines.append([])
                owner[block] = number
                guard let frame = Self.frame(of: picture, width: width, top: y) else {
                    firsts.append(nil)
                    ends.append(entries.count)
                    continue
                }
                frames[number] = frame
                firsts.append(entries.count)
                entries.append(Entry(kind: .picture(segment: number), top: y, foot: frame.maxY, heading: false, block: block, offset: 0))
                ends.append(entries.count)
                y += frame.height + metrics.gap
            case .text(let stretch):
                let set = Typesetter.lines(stretch, width: width, metrics: metrics)
                lines.append(set.lines)
                for start in stretch.starts { owner[start.block] = number }
                firsts.append(set.lines.isEmpty ? nil : entries.count)
                entries.reserveCapacity(entries.count + set.lines.count)
                for (index, line) in set.lines.enumerated() {
                    let place = stretch.source(of: line.range.location)
                    entries.append(Entry(kind: .line(segment: number, index: index), top: y + line.top,
                                         foot: y + line.baseline + line.descent, heading: line.heading, block: place.block,
                                         offset: place.offset))
                }
                ends.append(entries.count)
                y += set.height
            }
        }
        self.lines = lines
        pictureFrames = frames
        self.entries = entries
        height = y
        firstEntry = firsts
        endEntry = ends
        segmentTops = tops
        segmentOfBlock = owner
        // Cancellation is sticky: a layout cancelled anywhere above reads as cancelled here.
        isComplete = !Task.isCancelled
        table = LineTable(entries: entries, lines: lines, height: y)
    }

    // MARK: From a stored table

    /// The column a stored table describes, for these segments: the entries, the pictures and the height come from
    /// the table, no line is broken or shaped. Nil when the table does not fit the segments (it was made from other
    /// text): its runs must name text and picture segments in order, its starts must lie in their stretches.
    public init?(segments: [Paginator.Segment], width: CGFloat, typography: Typography, table: LineTable) {
        self.width = width
        self.typography = typography
        self.segments = segments
        self.table = table
        isGiven = true
        lines = segments.map { _ in [] }
        let scale = CGFloat(LineTable.scale)
        var entries: [Entry] = []
        entries.reserveCapacity(table.count)
        var frames: [Int: CGRect] = [:]
        var firsts = [Int?](repeating: nil, count: segments.count)
        var ends = [Int](repeating: 0, count: segments.count)
        var owner: [Int: Int] = [:]
        for (number, segment) in segments.enumerated() {
            switch segment {
            case .image(_, let block): owner[block] = number
            case .text(let stretch): for start in stretch.starts { owner[start.block] = number }
            }
        }
        var run = -1, segment = -1, index = 0
        for entry in 0..<table.count {
            if table.startsRun(entry) {
                run += 1
                let next = table.segment(ofRun: run)
                guard next > segment, next < segments.count else { return nil }
                segment = next
                firsts[segment] = entry
                index = 0
            } else {
                index += 1
            }
            guard segment >= 0 else { return nil }
            ends[segment] = entry + 1
            let top = CGFloat(table.qTop(entry)) / scale, foot = CGFloat(table.qFoot(entry)) / scale
            switch segments[segment] {
            case .image(let picture, let block):
                guard table.isPicture(entry), table.location(entry) == block, index == 0,
                      let frame = Self.frame(of: picture, width: width, top: top) else { return nil }
                frames[segment] = frame
                entries.append(Entry(kind: .picture(segment: segment), top: top, foot: foot, heading: false, block: block, offset: 0))
            case .text(let stretch):
                let location = table.location(entry)
                guard !table.isPicture(entry), location < stretch.text.length else { return nil }
                let place = stretch.source(of: location)
                entries.append(Entry(kind: .line(segment: segment, index: index), top: top, foot: foot, heading: table.isHeading(entry),
                                     block: place.block, offset: place.offset))
            }
        }
        // Segments that set nothing end where the entries before them end.
        var last = 0
        for number in segments.indices {
            if firsts[number] != nil { last = ends[number] } else { ends[number] = last }
        }
        self.entries = entries
        pictureFrames = frames
        firstEntry = firsts
        endEntry = ends
        segmentOfBlock = owner
        // Only line tops are known: a segment's own top is where its first entry stands.
        segmentTops = segments.indices.map { firsts[$0].map { entries[$0].top } ?? 0 }
        height = CGFloat(table.heightQ) / scale
        isComplete = true
    }

    /// Where a picture of the column stands: as wide as it is, never wider than the column, centred. Nil when it
    /// could not be read.
    static func frame(of picture: BookPicture.Ref, width: CGFloat, top: CGFloat) -> CGRect? {
        guard let pixels = picture.size else { return nil }
        let scale = min(1, width / pixels.width)
        let size = CGSize(width: pixels.width * scale, height: pixels.height * scale)
        return CGRect(x: (width - size.width) / 2, y: top, width: size.width, height: size.height)
    }

    // MARK: Lines

    /// A line of a table's column was not what its table says (another range or height, or wider than the column):
    /// the table must be dropped and the chapter set by a search.
    public var checkFailed: Bool { lock.withLock { _checkFailed } }
    /// How many lines shaped from the table the column holds.
    public var shapedCount: Int { lock.withLock { _shapedCount } }

    /// Marks a column made from a table as failing its check, as a line that is not what the table says does: for test
    /// runs that check what the reader does then. A searched column has nothing to fail.
    public func failCheck() {
        guard isGiven else { return }
        lock.withLock { _checkFailed = true }
    }

    /// The text segment a line entry belongs to.
    public func stretch(of entry: Entry) -> TextStretch? {
        guard case .line(let segment, _) = entry.kind, case .text(let stretch) = segments[segment] else { return nil }
        return stretch
    }

    /// The typeset line of a line entry, placed in the column: its top, baseline and bottom are measured from the top
    /// of the column.
    public func line(of entry: Entry) -> TypesetLine? {
        guard case .line(let segment, let index) = entry.kind, let first = firstEntry[segment] else { return nil }
        return placed(first + index)
    }

    /// The line of an entry placed in the column, nil for a picture. A column from a table shapes it now from its known
    /// break, once.
    public func placed(_ entry: Int) -> TypesetLine? {
        guard entries.indices.contains(entry), case .line(let segment, let index) = entries[entry].kind else { return nil }
        guard isGiven else { return lines[segment][index].moved(by: segmentTops[segment]) }
        return lock.withLock { shape(entry, segment: segment) }
    }

    /// The lines of a range of entries, placed in the column; pictures are left out.
    public func lines(_ range: Range<Int>) -> [TypesetLine] {
        range.compactMap { placed($0) }
    }

    /// Lets go of the lines of a range of entries shaped from the table: a page that left the reader's window of pages
    /// holds no lines. Asked for again, they are shaped again from their breaks, the same. A searched column keeps its
    /// lines, which it made all at once.
    public func forget(_ range: Range<Int>) {
        guard isGiven else { return }
        lock.withLock {
            for entry in range where shaped.removeValue(forKey: entry) != nil { _shapedCount -= 1 }
        }
    }

    /// The canonical place an entry starts at.
    public func place(ofEntry entry: Int) -> (block: Int, offset: Int) {
        (entries[entry].block, entries[entry].offset)
    }

    /// The characters of the set text a range of line entries of one segment shows: from the first line's start to
    /// where the line after the last starts, or the end of the stretch.
    public func characters(of range: Range<Int>) -> NSRange? {
        guard let first = range.first, case .line(let segment, _) = entries[first].kind,
              case .text(let stretch) = segments[segment] else { return nil }
        let from = table.location(first)
        let to = range.upperBound < endEntry[segment] ? table.location(range.upperBound) : stretch.text.length
        return NSRange(location: from, length: max(to - from, 0))
    }

    /// Called with the lock held.
    private func shape(_ entry: Int, segment: Int) -> TypesetLine? {
        if let known = shaped[entry] { return known }
        guard case .text(let stretch) = segments[segment] else { return nil }
        let shaper: Typesetter.Shaper
        if let known = shapers[segment] {
            shaper = known
        } else {
            shaper = Typesetter.Shaper(stretch)
            shapers[segment] = shaper
        }
        let start = table.location(entry)
        guard let paragraph = shaper.paragraph(holding: start) else {
            _checkFailed = true
            return nil
        }
        let next = entry + 1 < endEntry[segment] ? table.location(entry + 1) : stretch.text.length
        let paragraphEnd = shaper.paragraphEnd(paragraph)
        let metrics = typography.metrics
        let top = entries[entry].top
        let line = shaper.line(start: start, end: min(next, paragraphEnd), paragraph: paragraph, hyphenated: table.isHyphenated(entry),
                               width: width, metrics: metrics, top: top)
        // The runtime self-check: the line ends where the table says, its foot is the table's foot, the
        // next line of its paragraph starts where the table says, and it fits the column.
        var sound = NSMaxRange(line.range) == min(next, paragraphEnd) && line.width <= width + 0.5
        sound = sound && abs(LineTable.quantise(line.baseline + line.descent) - table.qFoot(entry)) <= 1
        if entry + 1 < endEntry[segment], next < paragraphEnd {
            sound = sound && abs(LineTable.quantise(line.advance) - (table.qTop(entry + 1) - table.qTop(entry))) <= 1
        }
        if !sound { _checkFailed = true }
        shaped[entry] = line
        _shapedCount += 1
        return line
    }

    // MARK: Places

    /// The line or picture that shows a canonical place: the line whose set characters hold it. A place the
    /// setting does not draw (a collapsed space, an empty line, a picture that could not be read) is shown by
    /// the next thing that is drawn. Nil only for an empty column; a place past the end is the last line.
    public func entry(holding block: Int, offset: Int) -> Int? {
        guard !entries.isEmpty else { return nil }
        var index = max(block, 0), within = max(offset, 0)
        let last = entries[entries.count - 1].block
        while index <= last {
            if let number = segmentOfBlock[index], let first = firstEntry[number] {
                switch segments[number] {
                case .image:
                    return first
                case .text(let stretch):
                    if let location = stretch.layout(block: index, offset: within) {
                        // The last line that starts at or before the character, by the starts the table keeps.
                        var low = first, high = endEntry[number] - 1
                        while low < high {
                            let middle = (low + high + 1) / 2
                            if table.location(middle) <= location { low = middle } else { high = middle - 1 }
                        }
                        return low
                    }
                }
            }
            index += 1
            within = 0
        }
        return entries.count - 1
    }

    public func entry(holding anchor: TextAnchor) -> Int? { entry(holding: anchor.block, offset: anchor.offset) }

    /// Top of the line that shows a canonical place, in the column.
    public func top(holding block: Int, offset: Int) -> CGFloat {
        entry(holding: block, offset: offset).map { entries[$0].top } ?? 0
    }

    /// Puts entries (by index, in text order) in the order of their tops, for a search by height. Text order is top
    /// order except where cells of a table row stand side by side (`LineTable.hasOverlaps`): a later cell starts
    /// higher than the lines before it. Only then are they sorted, once per layout; entries at one height keep their
    /// text order.
    public func orderByTop(_ indices: inout [Int]) {
        guard table.hasOverlaps else { return }
        let entries = self.entries
        indices.sort { a, b in
            let ta = entries[a].top, tb = entries[b].top
            return ta < tb || (ta == tb && a < b)
        }
    }

    /// The line entry under a point of the column, from line entries in the order of their tops (`orderByTop`): the
    /// last one whose top is at or above the point, nil when the point is `slack` points or more below that line's
    /// bottom (the space between paragraphs). Where cells of a table row stand side by side (`LineTable.hasOverlaps`),
    /// the lines the height falls in are told apart across: the one nearest the point along the row, so a tap in a
    /// left cell finds that cell's line. `reach` bounds how far above the point the top of a line holding it stands.
    public func lineEntry(at point: CGPoint, in byTop: [Int], reach: CGFloat, slack: CGFloat = 4) -> Int? {
        var low = 0, high = byTop.count
        while low < high {
            let middle = (low + high) / 2
            if entries[byTop[middle]].top <= point.y { low = middle + 1 } else { high = middle }
        }
        guard low > 0 else { return nil }
        func holding(_ entry: Int) -> TypesetLine? {
            guard let line = placed(entry), point.y < line.bottom + slack else { return nil }
            return line
        }
        guard table.hasOverlaps else { return holding(byTop[low - 1]) == nil ? nil : byTop[low - 1] }
        var best: (entry: Int, distance: CGFloat)?
        // The spans of the lines found so far, lowest first: a line above one of them in the same cell is not the one
        // under the point, even when the point falls in its slack.
        var spans: [ClosedRange<CGFloat>] = []
        var index = low - 1
        while index >= 0, entries[byTop[index]].top >= point.y - reach {
            defer { index -= 1 }
            guard let line = holding(byTop[index]) else { continue }
            let width = CGFloat(CTLineGetTypographicBounds(line.line, nil, nil, nil))
            let span = line.x...(line.x + max(width, 0))
            guard !spans.contains(where: { $0.overlaps(span) }) else { continue }
            spans.append(span)
            let distance = max(span.lowerBound - point.x, point.x - span.upperBound, 0)
            if best.map({ distance < $0.distance }) ?? true { best = (byTop[index], distance) }
            if distance == 0 { break }
        }
        return best?.entry
    }

    /// The first entry whose top is at or below a height of the column, allowing `tolerance` points of it to
    /// be above: the first line a screen starting there shows whole. Nil below the last one.
    public func entry(below y: CGFloat, tolerance: CGFloat = 0.5) -> Int? {
        var low = 0, high = entries.count
        while low < high {
            let middle = (low + high) / 2
            if entries[middle].top >= y - tolerance { high = middle } else { low = middle + 1 }
        }
        return low < entries.count ? low : nil
    }

    /// Whether a canonical place lies in an entry: at or after its start and before the start of the next one.
    public func contains(_ entry: Int, block: Int, offset: Int) -> Bool {
        guard entries.indices.contains(entry) else { return false }
        let start = entries[entry]
        guard (start.block, start.offset) <= (block, offset) else { return false }
        guard entry + 1 < entries.count else { return true }
        let next = entries[entry + 1]
        return (block, offset) < (next.block, next.offset)
    }
}

extension TypesetLine {
    /// The same line with its top, baseline and bottom moved down by `y`.
    func moved(by y: CGFloat) -> TypesetLine {
        guard y != 0 else { return self }
        return TypesetLine(line: line, x: x, top: top + y, baseline: baseline + y, ascent: ascent, descent: descent, bottom: bottom + y,
                           range: range, heading: heading, hyphenated: hyphenated, width: width, advance: advance, leading: leading,
                           paint: paint)
    }
}
