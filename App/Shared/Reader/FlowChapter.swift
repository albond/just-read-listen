import CoreText
import ReaderCore
import ReaderLayout
import SwiftUI

/// A whole chapter laid out as one column of typeset lines, drawn in tiles.
/// `FlowScreen` draws a picture of any screenful from the same lines.
nonisolated final class FlowLayout: @unchecked Sendable {
    struct Line {
        let line: CTLine
        let x: CGFloat
        /// Baseline, measured from the top of the column.
        let baseline: CGFloat
        /// Top of the line and where the next one of its paragraph starts, for finding the line under a finger.
        let top: CGFloat
        let bottom: CGFloat
        let source: LineSource
        /// What the line draws besides its glyphs.
        var paint: LinePaint? = nil
    }

    /// A picture of the column: where it stands and where its pixels come from. They are decoded at the size it is
    /// shown at when it comes near the screen, and kept in the shared `PictureCache`, never in the layout.
    struct Picture {
        let ref: BookPicture.Ref
        let frame: CGRect
    }

    /// A place the text can stand at the top of the screen: the top of a line or of a picture, with the block
    /// it belongs to and how many characters into that block it starts.
    struct Stop {
        let top: CGFloat
        let block: Int
        let offset: Int
    }

    let width: CGFloat
    let typography: Typography
    /// The chapter set at this width: the lines and pictures with the canonical places they start at.
    let column: ChapterLines
    /// Height of the column by its line table, the space after its last paragraph included: the same whether the
    /// column was searched or made from a stored table, so chapters joined above move the text by known heights.
    let height: CGFloat
    private(set) var pictures: [Picture] = []
    /// Every line and picture from the top down, in the order of their tops.
    private(set) var stops: [Stop] = []
    /// Top of every block, to turn a scroll offset into a reading position and back.
    private(set) var blockTops: [CGFloat]
    /// The line and picture tops a scroll comes to rest on.
    let grid: LineGrid
    /// How far above and below its baseline a line may draw.
    private var reach: CGFloat
    /// Scale of the screen the pictures are decoded for.
    let scale: CGFloat
    /// True when the view decodes the pictures ahead of drawing them (`decodePictures`): drawing then takes only what
    /// is decoded and never stops to decode. False draws every picture, decoding it right there (a one-off picture).
    let lazyPictures: Bool
    /// The line entries of the column in the order of their tops (`ChapterLines.orderByTop`), and the lines of the
    /// tiles shaped so far.
    private let lineEntries: [Int]
    private let lock = NSLock()
    private var tiles: [Int: [Line]] = [:]
    private var strings: [Int: NSString] = [:]

    /// The scale pictures are decoded for when the screen's is not known.
    #if os(macOS)
    static let defaultScale: CGFloat = 2
    #else
    static let defaultScale: CGFloat = 3
    #endif

    /// Height of one drawn tile. Small enough to rasterise quickly, large enough that few are on screen.
    static let tileHeight: CGFloat = 640

    convenience init(segments: [Paginator.Segment], blockCount: Int, width: CGFloat, typography: Typography,
                     scale: CGFloat = FlowLayout.defaultScale, lazyPictures: Bool = false) {
        self.init(column: ChapterLines(segments: segments, width: width, typography: typography), blockCount: blockCount, scale: scale,
                  lazyPictures: lazyPictures)
    }

    init(column: ChapterLines, blockCount: Int, scale: CGFloat = FlowLayout.defaultScale, lazyPictures: Bool = false) {
        self.column = column
        self.scale = scale
        self.lazyPictures = lazyPictures
        grid = LineGrid(column: column)
        width = column.width
        typography = column.typography
        var reach = typography.size * 2.4 + 20
        blockTops = Array(repeating: 0, count: blockCount)
        var seen = Array(repeating: false, count: blockCount)
        var lineEntries: [Int] = []
        lineEntries.reserveCapacity(column.entries.count)
        stops.reserveCapacity(column.entries.count)
        for (index, entry) in column.entries.enumerated() {
            switch entry.kind {
            case .picture(let segment):
                guard case .image(let ref, _) = column.segments[segment], let frame = column.pictureFrames[segment] else { continue }
                pictures.append(Picture(ref: ref, frame: frame))
            case .line:
                lineEntries.append(index)
                // A tall line (a heading at the largest size) must not be cut at a tile seam: its height bounds how far
                // it draws from its baseline.
                reach = max(reach, entry.foot - entry.top + 8)
            }
            stops.append(Stop(top: entry.top, block: entry.block, offset: entry.offset))
            // A block starts where the line or picture that holds its first character starts.
            if blockTops.indices.contains(entry.block), !seen[entry.block] {
                blockTops[entry.block] = entry.top
                seen[entry.block] = true
            }
        }
        // Cells of a table row stand side by side: a later cell starts higher than the lines before it. The searches by
        // height below need the lines in the order of their tops, or a cell across a tile seam is never found.
        column.orderByTop(&lineEntries)
        self.lineEntries = lineEntries
        self.reach = reach
        // A block can start inside a line (a joined line of a plain text file): it stands where that line stands.
        for case .text(let stretch) in column.segments {
            for start in stretch.starts where blockTops.indices.contains(start.block) && !seen[start.block] {
                blockTops[start.block] = column.top(holding: start.block, offset: 0)
                seen[start.block] = true
            }
        }
        height = CGFloat(column.table.heightQ) / CGFloat(LineTable.scale)
        // Blocks that draw nothing, such as blank lines, stand where the next thing drawn stands.
        var below: CGFloat?
        for index in blockTops.indices.reversed() {
            if seen[index] { below = blockTops[index] } else if let below { blockTops[index] = below; seen[index] = true }
        }
        for index in blockTops.indices where !seen[index] { blockTops[index] = index > 0 ? blockTops[index - 1] : 0 }
        // The stops are searched by height too (the place at the top of the screen, the line above, the last screen):
        // with cells side by side they stand in the order of their tops, the ones at one height in text order.
        if column.table.hasOverlaps {
            stops = stops.enumerated().sorted { ($0.element.top, $0.offset) < ($1.element.top, $1.offset) }.map { $0.element }
        }
    }

    /// Roughly how many bytes the layout holds, to weigh it in a cache of layouts: the lines shaped so far hold their
    /// glyph runs, about a kilobyte each.
    var cost: Int {
        let shaped = lock.withLock { tiles.values.reduce(0) { $0 + $1.count } }
        return shaped * 1_024 + column.entries.count * 48 + blockTops.count * 16
    }

    /// The tile a line belongs to: the one its top stands in.
    private func tile(ofTop top: CGFloat) -> Int { max(Int(top / Self.tileHeight), 0) }

    /// The lines of one tile, shaped the first time they are asked for.
    private func lines(inTile tile: Int) -> [Line] {
        if let made = lock.withLock({ tiles[tile] }) { return made }
        let from = CGFloat(tile) * Self.tileHeight, to = from + Self.tileHeight
        var low = 0, high = lineEntries.count
        while low < high {
            let middle = (low + high) / 2
            if column.entries[lineEntries[middle]].top >= from { high = middle } else { low = middle + 1 }
        }
        var made: [Line] = []
        var index = low
        while index < lineEntries.count, column.entries[lineEntries[index]].top < to {
            if let line = line(ofEntry: lineEntries[index]) { made.append(line) }
            index += 1
        }
        lock.withLock { tiles[tile] = made }
        return made
    }

    #if DEBUG
    /// For a test run: lines shaped from a stored table this far down the chapter count as failing their check
    /// (`-uiTestIndexFailBelow <points>`, for the chapter the test opens, once).
    var failBelowForTests: CGFloat?
    #endif

    /// The line of a line entry, placed in the column.
    private func line(ofEntry index: Int) -> Line? {
        let entry = column.entries[index]
        guard let placed = column.placed(index), let stretch = column.stretch(of: entry) else { return nil }
        #if DEBUG
        if let below = failBelowForTests, entry.top > below { column.failCheck() }
        #endif
        let string = lock.withLock {
            if let known = strings[entry.segment] { return known }
            let made = stretch.text.string as NSString
            strings[entry.segment] = made
            return made
        }
        return Line(line: placed.line, x: placed.x, baseline: placed.baseline, top: entry.top, bottom: placed.bottom,
                    source: LineSource(placed, in: stretch, string: string), paint: placed.paint)
    }

    /// The lines whose tops stand from `top` down to `bottom`, in order, shaped as their tiles are first asked for.
    func lines(from top: CGFloat, to bottom: CGFloat) -> [Line] {
        guard bottom > top, height > 0 else { return [] }
        let first = tile(ofTop: max(top, 0)), last = tile(ofTop: min(bottom, height))
        guard first <= last else { return [] }
        return (first...last).flatMap { lines(inTile: $0) }.filter { $0.top >= top && $0.top < bottom }
    }

    /// The lines near a block, with the lines around them, for the band of a paragraph and the room beside it.
    func bandLines(around block: Int) -> [ParagraphBand.Line] {
        guard let first = column.entry(holding: block, offset: 0) else { return [] }
        var last = first
        while last + 1 < column.entries.count, column.entries[last + 1].block <= block { last += 1 }
        let window = max(first - 1, 0)...min(last + 1, column.entries.count - 1)
        return window.compactMap { index in
            guard let line = line(ofEntry: index) else { return nil }
            return ParagraphBand.Line(top: line.top, bottom: line.bottom, firstBlock: line.source.firstBlock, lastBlock: line.source.lastBlock)
        }
    }

    var tileCount: Int { max(1, Int(ceil(height / Self.tileHeight))) }

    /// The block at a height in the column.
    func block(at y: CGFloat) -> Int {
        var low = 0, high = blockTops.count - 1
        while low < high {
            let middle = (low + high + 1) / 2
            if blockTops[middle] <= y { low = middle } else { high = middle - 1 }
        }
        return max(low, 0)
    }

    /// The first line or picture that starts at or below a height; nil below the last one.
    func stop(below y: CGFloat) -> Stop? {
        var low = 0, high = stops.count
        while low < high {
            let middle = (low + high) / 2
            if stops[middle].top >= y { high = middle } else { low = middle + 1 }
        }
        return low < stops.count ? stops[low] : nil
    }

    /// The line or picture that starts at or above a height: the one the height falls in.
    func stop(above y: CGFloat) -> Stop? {
        var low = 0, high = stops.count
        while low < high {
            let middle = (low + high) / 2
            if stops[middle].top <= y { low = middle + 1 } else { high = middle }
        }
        return low > 0 ? stops[low - 1] : stops.first
    }

    /// Top of the line that holds a character of a block: the line the place is on.
    func top(block: Int, offset: Int) -> CGFloat {
        column.entry(holding: block, offset: offset).map { column.entries[$0].top } ?? 0
    }

    /// The line under a point of the column; nil in the space between paragraphs. Of cells of a table row standing
    /// side by side, the line of the cell under the point (`ChapterLines.lineEntry(at:in:reach:)`).
    func line(at point: CGPoint) -> Line? {
        column.lineEntry(at: point, in: lineEntries, reach: reach).flatMap { line(ofEntry: $0) }
    }

    /// Draws the part of the column from `top` down into a context with a top-left origin, with the passages
    /// of `marksByBlock` coloured.
    func draw(in context: CGContext, top: CGFloat, height: CGFloat, x: CGFloat, marksByBlock: [Int: [Highlight]] = [:],
              foundByBlock: [Int: [Highlight]] = [:], spoken: Highlight? = nil, paint: MarkPaint = .none) {
        var drawn: [PageDrawing.Picture] = []
        for picture in pictures where picture.frame.maxY > top && picture.frame.minY < top + height {
            let frame = picture.frame
            let image = lazyPictures ? picture.ref.cachedImage(frame: frame.size, scale: scale) : picture.ref.image(frame: frame.size, scale: scale)
            if let image { drawn.append(PageDrawing.Picture(image: image, frame: frame, tint: picture.ref.lineArt ? typography.ink : nil)) }
        }
        // The lines in reach, from the tiles that hold them: a line's top is at most `reach` above its baseline.
        let shown = lines(from: top - 2 * reach, to: top + height + reach).filter {
            $0.baseline > top - reach && $0.baseline < top + height + reach
        }
        var under: [PageDrawing.Pass] = []
        var over: [PageDrawing.Pass] = []
        if spoken != nil {
            under.append { i, x, baseline, cg in
                paint.paintSpoken(spoken, line: shown[i].line, x: x, baseline: baseline, source: shown[i].source, in: cg)
            }
        }
        if !foundByBlock.isEmpty {
            under.append { i, x, baseline, cg in
                paint.paintFound(foundByBlock, line: shown[i].line, x: x, baseline: baseline, source: shown[i].source, in: cg)
            }
        }
        if !marksByBlock.isEmpty {
            let ink = typography.ink
            under.append { i, x, baseline, cg in
                paint.paint(marksByBlock, line: shown[i].line, x: x, baseline: baseline, source: shown[i].source, in: cg)
            }
            over.append { i, x, baseline, cg in
                paint.paintNotes(marksByBlock, line: shown[i].line, x: x, baseline: baseline, source: shown[i].source, ink: ink, in: cg)
            }
        }
        PageDrawing.draw(in: context, x: x, top: top, height: height, width: width, ink: typography.ink,
                         lines: shown.map { PageDrawing.Line(line: $0.line, x: $0.x, baseline: $0.baseline, top: $0.top, bottom: $0.bottom, paint: $0.paint) },
                         pictures: drawn, under: under, over: over)
    }
}

nonisolated extension FlowLayout {
    /// The pictures that stand in a stretch of the column.
    private func pictures(top: CGFloat, height: CGFloat) -> some Sequence<Picture> {
        pictures.lazy.filter { $0.frame.maxY > top && $0.frame.minY < top + height }
    }

    /// Whether a picture in a stretch of the column is not decoded yet.
    func missingPictures(top: CGFloat, height: CGFloat) -> Bool {
        pictures(top: top, height: height).contains { $0.ref.cachedImage(frame: $0.frame.size, scale: scale) == nil }
    }

    /// Decodes the pictures of a stretch of the column into the shared cache, for drawing it. Slow: never on the
    /// main thread.
    func decodePictures(top: CGFloat, height: CGFloat) {
        for picture in pictures(top: top, height: height) {
            if Task.isCancelled { return }
            _ = picture.ref.image(frame: picture.frame.size, scale: scale)
        }
    }
}

/// A chapter laid out for the screen, as `ReaderModel.layouts` keeps it: of use again only at the same width, in the
/// same look of the text and for the same screen scale.
nonisolated struct ChapterLayoutKey: Hashable, @unchecked Sendable {
    var chapter: Int
    var width: CGFloat
    var typography: Typography
    var scale: CGFloat
}

/// Anything that can draw a stretch of a column of text: one chapter, or several in a row.
protocol FlowDrawable: AnyObject, Sendable {
    var width: CGFloat { get }
    func draw(in context: CGContext, top: CGFloat, height: CGFloat, x: CGFloat, paint: MarkPaint)
}

extension FlowLayout: FlowDrawable {
    func draw(in context: CGContext, top: CGFloat, height: CGFloat, x: CGFloat, paint: MarkPaint) {
        draw(in: context, top: top, height: height, x: x, marksByBlock: paint.allMarksByBlock,
             foundByBlock: paint.allFoundByBlock, spoken: paint.spoken, paint: paint)
    }
}

/// Several chapters one after another in one column, the way a book reads on: the next chapter starts right
/// below the end of the previous one, after a clear break with a short rule in the middle.
nonisolated final class FlowColumn: FlowDrawable, @unchecked Sendable {
    struct Section {
        let chapter: Int
        let blocks: [Block]
        let layout: FlowLayout
        /// Top of the chapter in the column.
        let top: CGFloat
    }

    let sections: [Section]
    let width: CGFloat
    /// Space between two chapters.
    let gap: CGFloat
    let ink: CGColor
    let height: CGFloat
    /// The line tops of every chapter in the column, where a scroll comes to rest.
    let grid: LineGrid

    init(parts: [(chapter: Int, blocks: [Block], layout: FlowLayout)], width: CGFloat, gap: CGFloat, ink: CGColor) {
        // The book's column by the chapters' table heights: a chapter joined above moves the text by
        // a height known before its lines are shaped.
        let tops = BookColumn.tops(heights: parts.map(\.layout.height), gap: gap)
        sections = parts.enumerated().map { number, part in
            Section(chapter: part.chapter, blocks: part.blocks, layout: part.layout, top: tops[number])
        }
        self.width = width
        self.gap = gap
        self.ink = ink
        height = tops[tops.count - 1]
        grid = LineGrid.joined(sections.map { ($0.layout.grid, $0.top) })
    }

    var parts: [(chapter: Int, blocks: [Block], layout: FlowLayout)] { sections.map { ($0.chapter, $0.blocks, $0.layout) } }
    var tileCount: Int { max(1, Int(ceil(height / FlowLayout.tileHeight))) }

    func top(of chapter: Int) -> CGFloat? { sections.first { $0.chapter == chapter }?.top }

    /// The chapter and block at a height in the column.
    func place(at y: CGFloat) -> (chapter: Int, block: Int) {
        guard let section = sections.last(where: { $0.top <= y }) ?? sections.first else { return (0, 0) }
        return (section.chapter, section.layout.block(at: y - section.top))
    }

    /// The height in the column where a block of a chapter starts.
    func y(chapter: Int, block: Int) -> CGFloat? {
        guard let section = sections.first(where: { $0.chapter == chapter }) else { return nil }
        // A chapter's first block is its very top, the same place a chapter opens at.
        guard block > 0 else { return section.top }
        let tops = section.layout.blockTops
        return section.top + (tops.indices.contains(block) ? tops[block] : 0)
    }

    /// The first line that starts at or below a height: what the reader sees as the first line on screen.
    /// A line counts even when a sliver of it is above the height, so a place that was just restored is found again.
    func anchor(at y: CGFloat) -> (chapter: Int, block: Int, offset: Int) {
        guard let index = sections.lastIndex(where: { $0.top <= y }) ?? sections.indices.first else { return (0, 0, 0) }
        let section = sections[index]
        if let stop = section.layout.stop(below: y - section.top - 2) { return (section.chapter, stop.block, stop.offset) }
        // Past the last line of a chapter the next chapter's first line is the one in view.
        if index + 1 < sections.count { return (sections[index + 1].chapter, 0, 0) }
        let last = section.layout.stops.last
        return (section.chapter, last?.block ?? 0, last?.offset ?? 0)
    }

    /// The line a height falls in, with its chapter: the place the reader is at.
    func spot(at y: CGFloat) -> (chapter: Int, block: Int, offset: Int) {
        guard let section = sections.last(where: { $0.top <= y }) ?? sections.first else { return (0, 0, 0) }
        let block = section.layout.block(at: y - section.top)
        // The line is named by the block the height is in, so a block and its place always agree.
        if let stop = section.layout.stop(above: y - section.top), stop.block == block { return (section.chapter, block, stop.offset) }
        return (section.chapter, block, 0)
    }

    /// The height in the column of the top of the line that holds a character of a block.
    func y(chapter: Int, block: Int, offset: Int) -> CGFloat? {
        guard let section = sections.first(where: { $0.chapter == chapter }) else { return nil }
        guard block > 0 || offset > 0 else { return section.top }
        return section.top + section.layout.top(block: block, offset: offset)
    }

    /// The lines of a block of a chapter, from the top of the first to the bottom of the last, and the clear room
    /// around them up to the neighbouring paragraphs, in the column's heights; nil when the chapter is not in the
    /// column or the block has no lines (a picture).
    func band(chapter: Int, block: Int) -> (lines: ClosedRange<CGFloat>, room: ClosedRange<CGFloat>)? {
        guard let section = sections.first(where: { $0.chapter == chapter }) else { return nil }
        let lines = section.layout.bandLines(around: block)
        guard let band = ParagraphBand.band(of: block, in: lines) else { return nil }
        let room = ParagraphBand.room(of: block, in: lines)
        return ((section.top + band.lowerBound)...(section.top + band.upperBound),
                (section.top + room.lowerBound)...(section.top + room.upperBound))
    }

    /// Height of a block: from its top to the next block's top, or to the end of its chapter.
    func height(chapter: Int, block: Int) -> CGFloat {
        guard let section = sections.first(where: { $0.chapter == chapter }), let top = y(chapter: chapter, block: block) else { return 0 }
        let tops = section.layout.blockTops
        let next = tops.indices.contains(block + 1) ? section.top + tops[block + 1] : section.top + section.layout.height
        return max(next - top, 0)
    }

    /// Where a height lies within a block, from 0 at its top to 1 at the next block.
    func fraction(at y: CGFloat, chapter: Int, block: Int) -> CGFloat {
        guard let top = self.y(chapter: chapter, block: block) else { return 0 }
        let tall = height(chapter: chapter, block: block)
        return tall > 0 ? min(max((y - top) / tall, 0), 1) : 0
    }

    /// The character under a point of the column, measured from its top left corner.
    /// With `onText`, only a point on the typeset run of a line counts: one in the margin beside it gives nil.
    func spot(at point: CGPoint, onText: Bool = false) -> TextSpot? {
        guard let section = sections.last(where: { $0.top <= point.y }),
              let line = section.layout.line(at: CGPoint(x: point.x, y: point.y - section.top)) else { return nil }
        if onText, !LineSource.covers(point.x, line: line.line, lineX: line.x) { return nil }
        return TextSpot(chapter: section.chapter, source: line.source, index: line.source.index(at: point.x, line: line.line, lineX: line.x))
    }

    /// The chapters that stand in a stretch of the column, with the stretch in each one's own heights.
    private func stretches(top: CGFloat, height: CGFloat) -> [(layout: FlowLayout, top: CGFloat)] {
        sections.filter { $0.top + $0.layout.height > top && $0.top < top + height }.map { ($0.layout, top - $0.top) }
    }

    /// Whether a picture in a stretch of the column is not decoded yet.
    func missingPictures(top: CGFloat, height: CGFloat) -> Bool {
        stretches(top: top, height: height).contains { $0.layout.missingPictures(top: $0.top, height: height) }
    }

    /// Decodes the pictures of a stretch of the column; never on the main thread.
    func decodePictures(top: CGFloat, height: CGFloat) {
        for stretch in stretches(top: top, height: height) { stretch.layout.decodePictures(top: stretch.top, height: height) }
    }

    @concurrent
    nonisolated static func decodePictures(of column: FlowColumn, top: CGFloat, height: CGFloat) async {
        column.decodePictures(top: top, height: height)
    }

    func draw(in context: CGContext, top: CGFloat, height: CGFloat, x: CGFloat, paint: MarkPaint) {
        for (index, section) in sections.enumerated() {
            let end = section.top + section.layout.height
            if end + 60 > top, section.top - 60 < top + height {
                section.layout.draw(in: context, top: top - section.top, height: height, x: x,
                                    marksByBlock: paint.marksByBlock(in: section.chapter),
                                    foundByBlock: paint.foundByBlock(in: section.chapter),
                                    spoken: paint.spoken(in: section.chapter), paint: paint)
            }
            // The break after a chapter: a short, quiet rule in the middle of the gap.
            if index < sections.count - 1 {
                let rule = end + gap / 2 - top
                if rule > -2, rule < height + 2 {
                    context.saveGState()
                    context.setFillColor(ink.copy(alpha: 0.3) ?? ink)
                    context.fill(CGRect(x: x + width / 2 - 28, y: rule - 0.5, width: 56, height: 1))
                    context.restoreGState()
                }
            }
        }
    }
}

/// One tile of the scrolling column. Its pictures are decoded when the tile comes near the screen, away from the
/// main thread; the tile is drawn again once they are ready, and again after a memory warning let them go.
struct FlowTile: View {
    let column: FlowColumn
    let index: Int
    var paint: MarkPaint = .none
    /// Counts the pictures decoded for this tile, so it is drawn again with them.
    @State private var decoded = 0
    /// Counts the memory warnings seen, so pictures let go are decoded again.
    @State private var purges = 0

    private struct PictureTask: Hashable {
        var column: ObjectIdentifier
        var index: Int
        var purges: Int
    }

    var body: some View {
        let top = CGFloat(index) * FlowLayout.tileHeight
        let height = min(FlowLayout.tileHeight, max(column.height - top, 1))
        let _ = decoded
        Canvas { context, size in
            context.withCGContext { column.draw(in: $0, top: top, height: size.height, x: 0, paint: paint) }
        }
        // Always a full tile: see the column's stack in `FlowChapter`.
        .frame(width: column.width, height: FlowLayout.tileHeight)
        .task(id: PictureTask(column: ObjectIdentifier(column), index: index, purges: purges)) {
            guard column.missingPictures(top: top, height: height) else { return }
            await FlowColumn.decodePictures(of: column, top: top, height: height)
            if !Task.isCancelled { decoded += 1 }
        }
        .onReceive(NotificationCenter.default.publisher(for: MemoryPressure.purged)) { _ in purges += 1 }
        .modifier(ReaderTestLines { column.testMarks(top: top, height: FlowLayout.tileHeight) })
    }
}

/// A screenful of the column as it looks at a scroll offset, as a picture of the screen.
struct FlowScreen: View {
    let layout: any FlowDrawable
    /// Height in the column shown at the top edge of the screen.
    let top: CGFloat
    let size: CGSize
    let paper: Color
    /// Where the column's centre is, when it is not the centre of the screen (a scroll bar or a side panel moves it).
    var centerX: CGFloat?
    /// Bands of plain paper at the top and bottom, matching the reader's text border on screen.
    var blankTop: CGFloat = 0
    var blankBottom: CGFloat = 0
    var paint: MarkPaint = .none

    var body: some View {
        Canvas { context, size in
            context.withCGContext {
                layout.draw(in: $0, top: top, height: size.height, x: (centerX ?? size.width / 2) - layout.width / 2, paint: paint)
            }
            if blankTop > 0 { context.fill(Path(CGRect(x: 0, y: 0, width: size.width, height: blankTop)), with: .color(paper)) }
            if blankBottom > 0 {
                context.fill(Path(CGRect(x: 0, y: size.height - blankBottom, width: size.width, height: blankBottom)), with: .color(paper))
            }
        }
        .frame(width: size.width, height: size.height)
        .background(paper)
    }
}

/// The reading view: the book scrolls on from chapter to chapter like one long column; a tap on an edge or a key
/// moves it by a screen. The neighbouring chapters are read ahead and joined to the column as the reader gets near
/// them.
struct FlowChapter: View {
    let model: ReaderModel
    @Binding var chrome: Bool
    /// Carries out a tap action the page does not handle itself.
    let perform: (TapAction) -> Void
    let finish: () -> Void

    @Environment(AppSettings.self) private var settings
    @Environment(\.self) private var environment
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.displayScale) private var displayScale
    /// The strip kept clear at the top of this reader's window, from the window itself.
    @Environment(\.readerTopInset) private var topInset
    /// Where the bars stand while they are away: a tap there brings them back.
    @Environment(\.readerHiddenBars) private var hiddenBars
    @State private var column: FlowColumn?
    /// The text the column was laid out from (`ReaderModel.textEpoch`): once the text changed, nothing of it is kept.
    @State private var columnEpoch = 0
    @State private var position = ScrollPosition(idType: Int.self)
    @State private var metrics = ScrollMetrics()
    @State private var idle = true
    /// What the scroll view is doing: only the reader's own scrolling and its coasting move the place.
    @State private var phase: ScrollPhase = .idle
    /// True while the column is laid out again; the screen moves under the place meanwhile and is not read.
    @State private var building = false
    @State private var buildCount = 0
    /// Until when a change of the window keeps the screen from being read.
    @State private var quietUntil = Date.distantPast
    /// Chapters being read from the file right now.
    @State private var preparations: [Int: Task<Void, Never>] = [:]
    @State private var displayed = true
    /// True between laying out the column and moving to the saved place; the column is not changed meanwhile.
    @State private var settling = false
    /// False until the column stands at the place being read: it is not shown before, so the text never
    /// appears in one place and jumps to another.
    @State private var ready = false
    /// Neighbouring chapters laid out ahead, waiting to be joined to the column.
    @State private var prepared: [Int: (blocks: [Block], layout: FlowLayout)] = [:]
    /// The touch sequence on the text: whether a tap may act (not the touch that stopped the coasting text).
    @State private var referee = PanReferee()
    /// The short move that brings a whole line to the top once the text stopped with one cut.
    @State private var resting: Task<Void, Never>?
    /// When a finger last rested on the text to highlight it; the tap that ends that press is not a tap.
    @State private var heldAt = Date.distantPast
    /// True from the moment a press is long enough to highlight until the highlight is made or the tap is dropped.
    @State private var holding = false
    /// Where the pictures around the text were last decoded ahead.
    @State private var picturesNear = PicturesNear()
    @State private var picturePrefetch: Task<Void, Never>?

    struct PicturesNear {
        var column: ObjectIdentifier?
        var top: CGFloat = -.infinity
    }

    /// The window's settled geometry: while a resize settles the column keeps the width it was laid out for.
    @Environment(\.windowGeometry) private var geometry
    /// The width the column is laid out for; it follows the view's own width once the window's geometry is committed.
    @State private var heldWidth: CGFloat = 0
    /// The voice's following, held while the column is laid out.
    @State private var follows = FollowQueue<Int>()
    /// A jump within the chapter came while the column was laid out or settling: it is shown once that is over.
    @State private var jumpWaits = false
    @State private var liveWidth: CGFloat = 0
    /// Bumped when a line shaped from a stored table failed its check (`checkShapedLines`).
    @State private var relayout = 0
    /// The margins of this window's situation.
    private var margins: TextMargins { geometry?.profile(settings).margins ?? settings.margins }

    /// Space above the first line of the column: the top of the reader's text border.
    private var lead: CGFloat { margins.top }
    /// Horizontal offset of the column for an uneven left and right border.
    private var shift: CGFloat { (margins.left - margins.right) / 2 }

    private struct LayoutKey: Hashable {
        var width: CGFloat
        var fontSize: Double
        var text: TextStyle
        var theme: ReaderTheme
        var scheme: ColorScheme
        /// The window's first geometry is committed: until then nothing is laid out, so the first layout is final.
        var committed: Bool
        /// Bumped when a line shaped from a stored table failed its check: the column is laid out again by a search.
        var relayout: Int
        /// Bumped when translations came into the text (`ReaderModel.textToken`): laid out again in place.
        var translation: Int
    }

    /// Height in the column at the top of the text area, just under the top band (the clock strip and the top
    /// of the text border): the line the reader is on.
    private var screenTop: CGFloat { metrics.offset + metrics.topInset }

    /// The window's first geometry is in (or the view has no window geometry to wait for).
    private var committed: Bool { geometry == nil || geometry?.key != nil }

    var body: some View {
        let theme = settings.readerTheme
        GeometryReader { proxy in
            // The column runs across the whole window; the margins chosen for this situation limit it, widened
            // evenly where a line would run longer than the situation's line length, its width floored to the
            // step: the reader's one layout, the one the pictures of the open page are cut by too.
            let across = heldWidth > 0 ? heldWidth : proxy.size.width
            let width = ReaderGeometry.plan(settings.geometryInputs(size: CGSize(width: across, height: proxy.size.height),
                                                                    profile: geometry?.profile(settings) ?? settings.profile,
                                                                    columns: 1, fold: nil)).textSize.width
            ScrollView {
                VStack(spacing: 0) {
                    // Marks where the column starts on screen, whatever bars and insets the device has.
                    Color.clear.frame(height: 0)
                        .frame(maxWidth: .infinity)
                        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { frame in
                            metrics.columnY = frame.minY
                            model.viewTop = -frame.minY - (column?.top(of: model.chapter) ?? 0)
                            model.viewCenterX = frame.midX
                        }
                        .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(Self.space)) } action: { frame in
                            metrics.columnFrame = frame
                        }
                    if let column {
                        // Every tile is a full tile tall, the last one too: the lazy stack guesses where the tiles
                        // it has not measured stand from those it has, and keeps the sizes it measured for an index
                        // across columns. One shorter tile would put every tile above the screen a few points off
                        // from where the column says its lines are. The empty foot of the last tile is taken back,
                        // so the footer still follows the last line.
                        LazyVStack(spacing: 0) {
                            ForEach(0..<column.tileCount, id: \.self) { FlowTile(column: column, index: $0, paint: paint) }
                        }
                        // The column's height is known from its chapters' tables before a tile is drawn: the scroll
                        // view knows where every line stands at once, so the place is reached with one move, never by
                        // moving again until the lazy stack has measured itself.
                        .frame(height: CGFloat(column.tileCount) * FlowLayout.tileHeight, alignment: .top)
                        // Paragraphs whose translation is on its way show it.
                        .overlay(alignment: .topLeading) {
                            if model.translating, ready { TranslationWaitVeils(model: model, column: column) }
                        }
                        // The paragraph a jump landed on lifts once the column stands at the place.
                        .overlay(alignment: .topLeading) {
                            if ready, !building, !settling, let lift = model.lift { liftPlate(lift, in: column) }
                        }
                        .padding(.bottom, column.height - CGFloat(column.tileCount) * FlowLayout.tileHeight)
                        .frame(width: column.width)
                        .opacity(ready ? 1 : 0)
                        .modifier(ColumnAccessibility(text: model.chapterText))
                    }
                    footer.padding(.top, 28)
                }
                .padding(.vertical, lead)
                .frame(maxWidth: .infinity)
                .offset(x: shift)
                .contentShape(Rectangle())
            }
            .scrollPosition($position)
            .scrollTargetBehavior(lineRest)
            // While the voice holds the text only the voice moves it: a finger, a trackpad or a wheel do not.
            .scrollDisabled(model.voiceHoldsText(settings))
            // The system's bar would measure only the chapters laid out around the reader, and jump as they come
            // and go; the book's own bar shows the place in the whole book. Never, not hidden: with a mouse on the
            // Mac ("Show scroll bars: Always") a hidden bar still takes its room beside the text, and came and went
            // as the voice held the scroll, moving the centred column sideways.
            .scrollIndicators(.never)
            .overlay(alignment: .trailing) { BookScrollBar(model: model, moving: !idle, ink: theme.ink) }
            #if os(iOS) || os(visionOS)
            // The text keeps its place whether the controls are shown or not: the page ignores the navigation bar
            // and leaves room only for the status bar, so the glass controls appear over the text instead of pushing it.
            .contentMargins(.top, topInset, for: .scrollContent)
            .ignoresSafeArea(.container, edges: .top)
            #endif
            .coordinateSpace(.named(Self.space))
            .background(theme.paper)
            .clearTopEdge()
            .onScrollGeometryChange(for: [CGFloat].self) { geometry in
                [geometry.contentOffset.y, geometry.containerSize.height, geometry.containerSize.width,
                 geometry.contentSize.height - geometry.containerSize.height + geometry.contentInsets.bottom,
                 geometry.contentInsets.top, geometry.contentInsets.bottom]
            } action: { old, values in
                metrics.offset = values[0]
                metrics.container = CGSize(width: values[2], height: values[1])
                metrics.content = values[3]
                metrics.topInset = values[4]
                metrics.viewport = values[1] - values[4] - values[5]
                #if os(macOS)
                // A mouse wheel moves the text in notches without a scroll phase: once it stops, a whole line rests on top.
                // Not for the app's own moves: auto-scroll, a new layout or the column settling at a place.
                if old.count == values.count, abs(old[0] - values[0]) > 0.5, phase == .idle, model.autoSpeed == 0, !building,
                   !settling {
                    restSoon()
                }
                #endif
                // Another window shape (a rotation, a foldable opened or closed, a resized window) or another band at
                // the top: the place goes back to the top of the text. A new width also lays the column out again,
                // which keeps the place the same way.
                if old.count == values.count, abs(old[2] - values[2]) > 0.5 || abs(old[4] - values[4]) > 0.5 {
                    quietUntil = .now.addingTimeInterval(0.4)
                    realign()
                }
                track()
                extend()
            }
            .onScrollPhaseChange { old, new in
                idle = new == .idle
                phase = new
                // Translations that come in wait while the reader's hand moves the text.
                model.handHoldsText = new == .interacting || new == .decelerating
                // The column came to rest after the reader's own scroll: that is where the reader is. The lines the
                // scroll shaped from stored tables have been checked against them by now.
                if new == .idle, old != .idle {
                    track(moved: true)
                    checkShapedLines()
                }
                // The reader's own scroll ended: the flick was aimed at a line already; a stop the aim could not
                // reach (a bounce at an end, a wheel) is evened out by a few points.
                if new == .idle, old == .interacting || old == .decelerating { restSoon() }
                if new != .idle { resting?.cancel() }
                if new == .interacting, chrome { chrome = false }
                if new == .interacting {
                    model.select(nil)
                    model.readerMoved()
                }
                if idle { extend() }
            }
            .onChange(of: model.cacheToken) { extend() }
            // The voice's following waits while the column is laid out or settles at its place, then the newest
            // applies once.
            .onChange(of: model.followToken) { _, token in if follows.offer(token) != nil { followVoice() } }
            .onChange(of: building || settling || !ready, initial: true) { _, held in
                if !held, jumpWaits { showPlace() }
                if follows.setBusy(held) != nil { followVoice() }
            }
            // A jump within this chapter: the column stays, only the screen moves to the place.
            .onChange(of: model.placeToken) { showPlace() }
            .task(id: model.autoSpeed) { await scrollByItself() }
            // Auto-scroll stopped: the text it left rests on a whole line.
            .onChange(of: model.autoSpeed) { old, new in
                if new == 0, old > 0 {
                    restSoon()
                    checkShapedLines()
                }
            }
            #if os(iOS)
            // Only the touch sequence is followed (`PanReferee`): no page is ever taken, so the scroll view keeps every pull.
            .gesture(TurnPanGesture(referee: referee, enabled: !model.voiceHoldsText(settings)) { _, _ in })
            #endif
            // Apple TV has no touches on the screen: the remote moves the text and brings up the controls
            // (`readerFocus`).
            #if !os(tvOS)
            .simultaneousGesture(SpatialTapGesture().onEnded { tap in
                // While the controls are on screen, any tap just puts them away. A Mac window keeps its toolbar,
                // and visionOS hangs the controls outside the window, so there a click or a pinch always does what
                // its zone says.
                #if os(iOS)
                if chrome { chrome = false; return }
                #endif
                if model.listenLocked { return }
                #if os(iOS)
                // Where a bar stood before it stepped aside, a tap brings the controls back rather than moving the
                // text: the reader reached for a button there.
                if hiddenBars.holds(tap.location, from: proxy.frame(in: .global).origin) { chrome = true; return }
                #endif
                if model.voiceHoldsText(settings) {
                    voiceTapped(at: tap.location, in: proxy.size)
                    return
                }
                // A tap on the text stops auto-scroll and does nothing else.
                if model.autoSpeed > 0 { model.autoSpeed = 0; return }
                // The touch that stopped the coasting text only stops it.
                guard referee.allowsTap else { return }
                if textTapped(at: tap.location) { return }
                switch settings.tapZones.action(at: tap.location, in: proxy.size) {
                case .previous: model.readerMoved(); flip(-1)
                case .next: model.readerMoved(); flip(1)
                // On the Mac a click elsewhere does what its zone says, so the middle both shows and hides the
                // row of controls; on a touch screen the controls are away here, so it shows them.
                case .controls: chrome.toggle()
                case let other: perform(other)
                }
            })
            #endif
            .onHold(began: { holding = true }) { held(at: $0) }
            // The text border above and below: plain paper the text scrolls under. On iOS the top band also covers
            // the clock and the bar under it, shown or not; while the controls are shown a soft fade lies under
            // the clock.
            .overlay(alignment: .top) {
                ZStack(alignment: .top) {
                    // Always paper: the bar at the top floats over this strip, never over the text, and no text
                    // from above the place shows through its glass when the controls come up.
                    theme.paper.frame(height: topInset + margins.top)
                    LinearGradient(colors: [theme.paper, theme.paper.opacity(0)], startPoint: .top, endPoint: .bottom)
                        .frame(height: topInset)
                        .opacity(chrome ? 1 : 0)
                    #if os(tvOS)
                    // Apple TV's bar keeps no room of its own (no top inset): while it is shown, paper fades in
                    // under it, so the text scrolled up under the bar does not run through its title and buttons.
                    LinearGradient(stops: [.init(color: theme.paper, location: 0), .init(color: theme.paper, location: 0.75),
                                           .init(color: theme.paper.opacity(0), location: 1)],
                                   startPoint: .top, endPoint: .bottom)
                        .frame(height: Self.tvBarBand)
                        .opacity(chrome ? 1 : 0)
                    #endif
                }
                .ignoresSafeArea(edges: .top)
                .allowsHitTesting(false)
                .animation(.easeInOut(duration: 0.25), value: chrome)
            }
            .overlay(alignment: .bottom) {
                theme.paper.frame(height: margins.bottom).allowsHitTesting(false)
            }
            // For a test run: the part of the screen between the bands, with the lines the tiles draw in it.
            .modifier(FlowTestArea(band: band, bottom: margins.bottom,
                                   settled: ready && !building && !settling && idle, generation: buildCount))
            // The reading area up to the top of the screen, measured for the height of the text (`areaHeight`).
            .overlay {
                GeometryReader { sheet in
                    Color.clear
                        .onChange(of: sheet.frame(in: .global), initial: true) { _, frame in metrics.sheet = frame }
                }
                .ignoresSafeArea(edges: .top)
                .allowsHitTesting(false)
            }
            .task(id: LayoutKey(width: width, fontSize: settings.shownFontSize, text: settings.text, theme: theme, scheme: environment.colorScheme,
                                committed: committed, relayout: relayout, translation: model.textToken)) {
                // Nothing is laid out before the window's geometry is committed: a layout for a situation the window
                // is about to leave would be laid out again at once.
                guard committed else { return }
                await build(width: width)
            }
            // While the window's size is settling the column keeps its width; the commit lays it out once, the
            // place unchanged.
            .onChange(of: proxy.size.width, initial: true) { _, new in
                liveWidth = new
                followWidth(settled: heldWidth == 0)
            }
            .onChange(of: geometry?.generation) { followWidth(settled: true) }
            // The window's provisional commit turned final with nothing to lay out again: the chapter on screen goes to
            // the page index now, to be stored and pinned for this window.
            .onChange(of: geometry?.settledWithoutChange) { tellIndex() }
            .onChange(of: geometry?.isPending) { followWidth(settled: false) }
        }
        .readerFocus(model: model) { carryOut($0) }
        .onAppear {
            displayed = true
            referee.columnMoving = { [self] in columnMoving }
        }
        .onDisappear {
            displayed = false
            referee.columnMoving = { false }
            resting?.cancel()
            picturePrefetch?.cancel()
            for task in preparations.values { task.cancel() }
            preparations.removeAll()
            model.handHoldsText = false
        }
        .onChange(of: column.map(ObjectIdentifier.init), initial: true) { _, _ in
            model.currentFlowColumn = column
        }
        // While the voice holds the text (or the lock is closed) only the voice moves it.
        .accessibilityAction(named: "Next page") { if !model.voiceHoldsText(settings) { flip(1) } }
        .accessibilityAction(named: "Previous page") { if !model.voiceHoldsText(settings) { flip(-1) } }
    }

    /// Name of the scrolling view's space, in which taps and the column's place are both measured.
    private nonisolated static let space = "flowPage"

    private var paint: MarkPaint {
        model.markPaint(settings: settings, in: environment)
    }

    /// The paragraph a jump landed on, lifted where it stands in the column: the part of it in sight.
    @ViewBuilder
    private func liftPlate(_ lift: ParagraphLift, in column: FlowColumn) -> some View {
        let inset = ParagraphLift.inset(fontSize: settings.shownFontSize)
        // What is in sight between the bands of paper above and below, in the column's own heights; across, the
        // screen beside the column. The plate stays inside it, so its rounded edges are never under the paper bands
        // or off the screen.
        let frame = metrics.columnFrame
        let top = band - frame.minY, bottom = areaHeight - CGFloat(margins.bottom) - frame.minY
        // The marker the frame is read from runs the width of the screen; the column stands in its middle.
        let left = frame.minX + max((frame.width - column.width) / 2, 0)
        if bottom > top, let found = column.band(chapter: lift.chapter, block: lift.block), found.lines.overlaps(top...bottom) {
            let room = found.room.clamped(to: top...bottom)
            ParagraphLiftPlate(lift: lift,
                               band: CGRect(x: 0, y: found.lines.lowerBound, width: column.width,
                                            height: found.lines.upperBound - found.lines.lowerBound),
                               inset: inset,
                               bounds: CGRect(x: -left, y: room.lowerBound, width: frame.width,
                                              height: room.upperBound - room.lowerBound),
                               paper: settings.readerTheme.paper, tint: settings.accent.tint, model: model) { plate in
                Canvas { context, size in
                    context.withCGContext { column.draw(in: $0, top: plate.minY, height: size.height, x: -plate.minX, paint: paint) }
                }
            }
        }
    }

    /// Moves the column to where the voice is: a scroll within it, or a new chapter when it is not joined yet.
    private func followVoice() {
        let place = model.followPlace
        guard let column, ready else { return }
        if let y = column.y(chapter: place.chapter, block: place.block, offset: place.offset) {
            // The line stays where it is while all of it is in sight between the bands of paper above and below.
            let frame = metrics.columnFrame
            // The strip of the voice lies over the foot of the text while it reads.
            let strip: CGFloat = model.narrator.speaking ? 64 : 0
            let top = band - frame.minY, bottom = areaHeight - margins.bottom - strip - frame.minY
            let pitch = CGFloat(settings.shownFontSize * settings.text.lineHeight)
            let line = pitch * 1.1
            // When the text moves, the lines of text kept above the voice's line: the eyes that follow the voice
            // keep what came just before. The screen's new top is the top of the line that many lines up.
            let kept = Self.top(ofLines: settings.listenLinesAbove, above: y, in: column, pitch: pitch)
            // The last line of the sentence the voice has just started; none for a word within it.
            let last = place.end.map {
                column.y(chapter: place.chapter, block: place.block, offset: max($0 - 1, place.offset)) ?? y
            }
            // When to move and where to: VoiceFollow, the same on every device.
            guard let aim = VoiceFollow.newTop(top: top, bottom: bottom, line: y, lineHeight: line, kept: kept,
                                               sentenceLast: last.map(Double.init)) else { return }
            withAnimation(.easeInOut(duration: 0.4)) { position.scrollTo(y: aim) }
        } else {
            Task { await model.show(place.chapter, at: .saved(ReadingPosition(chapter: place.chapter, block: place.block,
                                                                              fractionInChapter: 0, offset: place.offset))) }
        }
    }

    /// The top of the line `count` lines of text above the line at `y`, in the column's heights. Where the line above
    /// cannot be told (the gap between two paragraphs), a line's height is taken for it.
    static func top(ofLines count: Int, above y: CGFloat, in column: FlowColumn, pitch: CGFloat) -> CGFloat {
        var top = y
        for _ in 0..<max(count, 0) {
            let up = column.spot(at: top - 1)
            if let t = column.y(chapter: up.chapter, block: up.block, offset: up.offset), t < top - 1 {
                top = t
            } else {
                top -= pitch
            }
        }
        return top
    }

    /// Moves the column to the place after a jump within this chapter: the column laid out
    /// for this window stays, the screen only moves. A jump that comes while the column is laid out or settles waits
    /// for it, then moves the screen: a settle under way still aims at the place it read before the jump.
    private func showPlace() {
        guard let column, ready, !building, !settling else {
            jumpWaits = true
            return
        }
        jumpWaits = false
        guard let y = placeY(in: column) else { return }
        resting?.cancel()
        scrollAtOnce(to: y)
        // Already there: no scroll follows to tell the model what the screen shows, so it is told now.
        if abs(screenTop - y) <= 0.5 { noteScreen() }
    }

    /// Where the place stands in the column: the top of the line that holds it, or for a place past the chapter's
    /// text the chapter's last screen (`ColumnStart`), never pulled back above it.
    private func placeY(in column: FlowColumn) -> CGFloat? {
        guard model.placeIsPastText, let section = column.sections.first(where: { $0.chapter == model.chapter }) else {
            return column.y(chapter: model.chapter, block: model.currentBlock, offset: model.currentOffset)
        }
        return section.top + ColumnStart.pastText(height: section.layout.height, tops: section.layout.stops.map(\.top),
                                                  textHeight: textHeight)
    }

    /// Auto-scroll in the column: the text moves up steadily at the chosen speed. The reader's own scroll or a
    /// press to highlight holds it; it goes on from wherever the text was left, and ends below the last
    /// chapter of the book.
    private func scrollByItself() async {
        var last = ContinuousClock.now
        var target: CGFloat?
        // How long the text has stood still although it was pushed: the scroll view stops it at its true end,
        // which can come a little before the end the geometry reports.
        var stuck: Double = 0
        var lastOffset = metrics.offset
        // How long the text has waited at the foot of the column for the next chapter to be joined.
        var waiting: Double = 0
        var lastContent = metrics.content
        while model.autoSpeed > 0, !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(16))
            guard !Task.isCancelled, model.autoSpeed > 0 else { return }
            let now = ContinuousClock.now
            let elapsed = min((now - last) / .seconds(1), 0.1)
            last = now
            guard ready, idle, !holding, !settling else {
                target = nil
                stuck = 0
                waiting = 0
                lastOffset = metrics.offset
                lastContent = metrics.content
                continue
            }
            // Standing still counts only near the foot of the column; elsewhere a stall is a hitch, not the end.
            let nearEnd = metrics.offset >= metrics.content - max(textHeight, 200)
            let moved = abs(metrics.offset - lastOffset) >= 0.01
            // A chapter joined below gives the text somewhere to go again.
            let grew = abs(metrics.content - lastContent) > 0.5
            if moved || grew { waiting = 0 }
            stuck = nearEnd && !grew && target != nil && !moved ? stuck + elapsed : 0
            lastOffset = metrics.offset
            lastContent = metrics.content
            if metrics.offset >= metrics.content - 0.5 || stuck > 0.5 {
                // Nothing more to join below: the end of the book. A next chapter that never comes ends it too.
                waiting += elapsed
                let bookEnds = column?.sections.last.map { $0.chapter == model.chapters.count - 1 } ?? false
                if bookEnds || waiting > 5 {
                    model.autoSpeed = 0
                    return
                }
                // The count and the stall are kept, so the wait adds up until the column grows.
                continue
            }
            // Its own count of where the text should be, so steps smaller than a point add up; it starts again
            // from the text whenever the reader or a chapter joined above moved it.
            var next = target ?? metrics.offset
            if abs(next - metrics.offset) > 24 { next = metrics.offset }
            next = min(next + CGFloat(elapsed * ReaderModel.autoPointsPerSecond * Double(model.autoSpeed)), metrics.content)
            target = next
            scroll(toOffset: next)
        }
    }

    /// The character under a point of the scrolling view.
    private func spot(at point: CGPoint, onText: Bool = false) -> TextSpot? {
        guard let column, ready else { return nil }
        // The bands of paper above and below cover the text that scrolls under them; it cannot be touched there.
        guard point.y >= band, point.y <= areaHeight - margins.bottom else { return nil }
        let frame = metrics.columnFrame
        return column.spot(at: CGPoint(x: point.x - (frame.midX - column.width / 2), y: point.y - frame.minY), onText: onText)
    }

    /// A tap on a highlight picks it out; with one picked out, a tap anywhere else lets it go. True when the
    /// tap was used up so.
    private func textTapped(at point: CGPoint) -> Bool {
        if holding || Date.now.timeIntervalSince(heldAt) < 0.8 {
            holding = false
            return true
        }
        if let spot = spot(at: point), let mark = model.highlight(at: spot) {
            model.select(mark.id)
            return true
        }
        // A link or a note mark is followed.
        if model.selectedHighlight == nil, let spot = spot(at: point, onText: true), model.followLink(at: spot) { return true }
        if model.selectedHighlight != nil {
            model.select(nil)
            return true
        }
        return false
    }

    /// A tap while the voice holds the text: on a sentence the voice reads from there, and the column follows it
    /// by itself; elsewhere the tap zone's action, but never a scroll.
    private func voiceTapped(at point: CGPoint, in size: CGSize) {
        if holding || Date.now.timeIntervalSince(heldAt) < 0.8 {
            holding = false
            return
        }
        // The controls come up while the voice reads too, even over a sentence (on the Mac a second click puts the
        // row away again); a sentence elsewhere is read from (`VoiceTap`).
        let zone = settings.tapZones.action(at: point, in: size)
        let spot = zone == .controls ? nil : spot(at: point, onText: true)
        switch VoiceTap(zoneShowsControls: zone == .controls, zoneTurns: zone == .previous || zone == .next, onSentence: spot != nil) {
        case .controls: chrome.toggle()
        case .readFrom: if let spot { model.listen(from: spot) }
        case .zone: perform(zone)
        case .nothing: break
        }
    }

    /// A finger resting on a sentence highlights it.
    private func held(at point: CGPoint) {
        holding = false
        heldAt = .now
        guard !model.listenLocked, let spot = spot(at: point) else { return }
        if chrome { chrome = false }
        model.highlightSentence(at: spot, colour: settings.highlightColour)
    }

    /// Below the last chapter of the book.
    @ViewBuilder
    private var footer: some View {
        if let last = column?.sections.last, last.chapter == model.chapters.count - 1 {
            VStack(spacing: 14) {
                Text("The end").font(.system(.title3, design: .serif)).foregroundStyle(.secondary)
                Button("Mark as finished", action: finish).primaryActionStyle()
            }
            .frame(maxWidth: .infinity)
            // A quarter of the screen under the last line, whatever the screen.
            .containerRelativeFrame(.vertical) { height, _ in height / 4 }
        } else {
            Color.clear.containerRelativeFrame(.vertical) { height, _ in height / 6 }
        }
    }

    private var ink: CGColor { settings.readerTheme.ink.resolve(in: environment).cgColor }

    /// How the text is set right now: the reader's choices, the theme's ink and the book's language.
    private var typography: Typography {
        settings.typography(ink: ink, language: model.content?.metadata.language)
    }

    /// Lays out a chapter away from the main thread, so opening a book and scrolling on never stutter. It runs in
    /// the task that asks for it, so a layout replaced by a newer one (another width, another size of the text)
    /// stops early instead of running on beside it; the caller drops what a cancelled layout returns.
    private func layOut(_ chapter: Int, _ blocks: [Block], width: CGFloat, typography: Typography) async -> FlowLayout {
        // The background index waits while the open book lays out.
        LineIndex.shared.layoutBegan()
        defer { LineIndex.shared.layoutEnded() }
        // A table the page index keeps for this chapter at this width: the column stands on it at once and only the
        // tiles in sight are shaped. Asked for only when nothing kept in memory serves.
        let columnKey = ChapterColumnKey(chapter: chapter, width: width, typography: typography)
        let tableKey = ChapterTableKey(chapter: chapter, width: width, typography: typography)
        // Taken with the blocks: when the text changes meanwhile, this layout keeps to the old text's.
        let columns = model.columns, shelf = model.shelf
        let stored = columns.contains(columnKey) || shelf.tables.contains(tableKey) ? nil
            : await LineIndex.shared.storedTable(model, chapter: chapter, blocks: blocks, width: width, typography: typography)
        var layout = await Self.layOut(chapter, blocks, width: width, typography: typography, fonts: model.fonts, scale: displayScale,
                                       columns: columns, stored: stored, shelf: shelf)
        if layout.column.isGiven, !Task.isCancelled {
            // The tiles around the place are shaped now, away from the main thread, each line checked against the table;
            // one that fails drops the table and the chapter is set by a search.
            let y = chapter == model.chapter ? layout.column.top(holding: model.currentBlock, offset: model.currentOffset) : 0
            await Self.preshape(layout, around: y)
            #if DEBUG
            if UITestMode.isOn { model.fromIndexForTests += 1 }
            #endif
            if layout.column.checkFailed {
                LineIndex.shared.checkFailed(model, width: width, typography: typography)
                columns.remove(columnKey)
                shelf.tables.remove(tableKey)
                layout = await Self.layOut(chapter, blocks, width: width, typography: typography, fonts: model.fonts, scale: displayScale,
                                           columns: columns, shelf: shelf)
            }
        }
        // The column's lines go to the page index: stored for a settled window, checked against what is stored. The
        // scrolling column and one page share their width, so they share one stored table.
        if !Task.isCancelled {
            LineIndex.shared.shown(model, chapter: chapter, column: layout.column, blocks: blocks, final: geometry?.isFinal ?? true,
                                   situation: geometry?.situation(columns: 1) ?? "scroll")
        }
        return layout
    }

    /// The chapter set at this width in this look is the one the pages keep too (`ReaderModel.columns`): going from
    /// pages to scrolling, or back, at the same width sets no line again.
    @concurrent
    nonisolated private static func layOut(_ chapter: Int, _ blocks: [Block], width: CGFloat, typography: Typography, fonts: FontBook,
                                           scale: CGFloat, columns: ChapterColumns, stored: LineTable? = nil,
                                           shelf: LayoutShelf? = nil) async -> FlowLayout {
        let column = Task.isCancelled
            ? ChapterLines(segments: [], width: width, typography: typography)
            : Paginator.column(chapter: chapter, blocks: blocks, width: width, typography: typography, fonts: fonts, columns: columns,
                               stored: stored, shelf: shelf)
        // The pictures are decoded by the tiles as they come near the screen, never here.
        let layout = FlowLayout(column: column, blockCount: blocks.count, scale: scale, lazyPictures: true)
        #if DEBUG
        if column.isGiven, UITestMode.isOn, chapter == CommandLine.value(after: "-uiTestChapter").flatMap({ Int($0) }),
           let below = CommandLine.value(after: "-uiTestIndexFailBelow").flatMap({ Double($0) }), FailOnce.take() {
            layout.failBelowForTests = CGFloat(below)
        }
        #endif
        return layout
    }

    /// Shapes the lines of the tiles around a height of a chapter, from a screen above to two below.
    @concurrent
    nonisolated private static func preshape(_ layout: FlowLayout, around y: CGFloat) async {
        _ = layout.lines(from: y - FlowLayout.tileHeight, to: y + 2 * FlowLayout.tileHeight)
    }

    private var chapterGap: CGFloat { BookColumn.gap(fontSize: settings.shownFontSize) }

    #if os(tvOS)
    /// The height of Apple TV's bar at the top of the screen with the paper fading out below it.
    private static let tvBarBand: CGFloat = 200
    #endif

    /// Takes the view's own width as the column's: at once when `settled` (a commit, the first width), otherwise
    /// only when the window has no change waiting, looked at once the window's own report of the same pass is in.
    private func followWidth(settled: Bool) {
        let apply = { if heldWidth != liveWidth { heldWidth = liveWidth } }
        if settled || geometry == nil { apply(); return }
        Task { @MainActor in
            if geometry?.isPending != true { apply() }
        }
    }

    /// Lays out the column, keeping the place being read: the line that is first on screen is first on screen
    /// again, whatever changed. The chapter being read is laid out first and shown on its own; its neighbours are
    /// laid out after it and joined as the reader nears them, so a long book never waits for chapters not in sight.
    private func build(width: CGFloat) async {
        guard width > 40 else { return }
        buildCount += 1
        let mine = buildCount
        building = true
        defer { if buildCount == mine { building = false } }
        let typography = typography
        if column != nil, ready {
            // A control being dragged sends many values; only the one it rests on is laid out.
            try? await Task.sleep(for: .milliseconds(40))
            guard !Task.isCancelled else { return }
        }
        // The chapters of the old column go to the model's shelf of layouts: rotating back or returning to the old
        // size finds them there.
        if let column { for section in column.sections { shelve(section.layout, chapter: section.chapter) } }
        prepared = [:]
        // The place is the reader's, taken at the last moment: never read from the screen, which a rotation or a
        // new inset has already moved. The line holding it is put at the top of the text.
        let relaid = column != nil && ready
        var keep: (chapter: Int, block: Int, offset: Int) = (model.chapter, model.currentBlock, model.currentOffset)
        var blocks = model.blocks
        let epoch = model.textEpoch
        var layout = shelved(keep.chapter, width: width, typography: typography)
        if layout == nil { layout = await layOut(keep.chapter, blocks, width: width, typography: typography) }
        guard !Task.isCancelled else { return }
        if model.chapter != keep.chapter {
            // The reader scrolled on into a chapter the old column joined while this one was laid out: that one is
            // laid out instead, so the place is never lost.
            blocks = model.blocks
            layout = shelved(model.chapter, width: width, typography: typography)
            if layout == nil { layout = await layOut(model.chapter, blocks, width: width, typography: typography) }
            guard !Task.isCancelled else { return }
        }
        keep = (model.chapter, model.currentBlock, model.currentOffset)
        guard let layout else { return }
        let parts = [(chapter: keep.chapter, blocks: blocks, layout: layout)]
        let built = FlowColumn(parts: parts, width: width, gap: chapterGap, ink: ink)
        // The top of that line sits right under the top of the text border, where a chapter's first line sits.
        // A place past the chapter's text opens on the chapter's last screen (`ColumnStart`).
        let target = placeY(in: built) ?? 0
        // When no line of the chapter has moved (another ink, or the same breaks spread to both edges) the text stays
        // exactly where it is, even with a line cut by the top of the screen; only the chapters above, let go of,
        // move the scroll by their height.
        var aim = target
        if relaid, let column, let chapterTop = column.top(of: keep.chapter),
           let section = column.sections.first(where: { $0.chapter == keep.chapter }),
           let was = placeY(in: column),
           abs((was - chapterTop) - target) < 0.01, abs(section.layout.height - layout.height) < 0.01 {
            aim = screenTop - chapterTop
        }
        prepared = [:]
        settling = true
        column = built
        columnEpoch = epoch
        model.noteFirstFrame()
        // New text and its place arrive in one update, so the old place is never seen under the new text. The column's
        // height is its tables', so the place is reached with one move as soon as the scroll
        // view can take it: at once when the column replaces another; for the first column once the scroll view has
        // measured itself (a move made before that is dropped, and the book would open at the chapter's start).
        if relaid {
            if abs(aim - screenTop) > 0.01 { scrollAtOnce(to: aim) }
        } else {
            for _ in 0..<30 where metrics.viewport <= 0 || maxColumnY + 0.5 < min(aim, built.height) {
                try? await Task.sleep(for: .milliseconds(16))
                guard !Task.isCancelled else { return }
            }
            scrollAtOnce(to: aim)
        }
        // The move lands with the next frame. A move the scroll view stopped short (its content or inset still
        // changing right after opening) is made again until the text stands at the place, or as near as the end of
        // the book lets it; a newer build took over if this one was cancelled meanwhile.
        for _ in 0..<12 {
            try? await Task.sleep(for: .milliseconds(30))
            guard !Task.isCancelled else { return }
            if abs(screenTop - aim) <= 0.5 { break }
            scrollAtOnce(to: aim)
        }
        // The last screen of a chapter opened past its text starts with a line before the place: the book learns
        // where the screen starts, so a bookmark set now takes the words the reader sees. The place stays.
        if model.placeIsPastText {
            let first = built.anchor(at: target)
            if first.chapter == keep.chapter { model.noteScreenStart(block: first.block, offset: first.offset) }
        }
        ready = true
        settling = false
        // The column stands at the place: the model learns where the screen ends without waiting for a scroll.
        noteScreen()
        // The neighbours now, after the chapter being read.
        for neighbour in [keep.chapter + 1, keep.chapter - 1] where model.chapters.indices.contains(neighbour) {
            prepare(neighbour, width: width)
        }
        // Still counted as building: chapters may be joined below the new column, but nothing is joined above it
        // until the scroll view has reported where the new column stands.
        extend(fromBuild: true)
    }

    /// Joins the neighbouring chapters to the column as the reader nears either end, and lets go of chapters
    /// far behind. Adding below never moves the text; adding or removing above waits until the column is still
    /// and moves the scroll by the same height in the same moment, so nothing on screen shifts.
    private func extend(fromBuild: Bool = false) {
        guard displayed, model.drawsSpeech else { return }
        if let column { prefetchPictures(in: column) }
        // A build in flight replaces the column: nothing is joined to the old one under it.
        guard let column, !settling, !building || fromBuild, metrics.viewport > 0 else { return }
        let top = screenTop, screen = textHeight
        let count = model.chapters.count
        if let last = column.sections.last, last.chapter + 1 < count, top + screen > column.height - 3 * screen {
            if let ready = prepared[last.chapter + 1] {
                prepared[last.chapter + 1] = nil
                self.column = FlowColumn(parts: column.parts + [(last.chapter + 1, ready.blocks, ready.layout)],
                                         width: column.width, gap: chapterGap, ink: ink)
                return
            }
            prepare(last.chapter + 1, width: column.width)
        }
        // Joining or letting go above moves the scroll by the height joined, from the offset on screen now: never
        // while a new layout or a change of the window is still moving the column.
        let still = idle && !building && Date.now >= quietUntil
        if let first = column.sections.first, first.chapter > 0, top < 2 * screen {
            if still, let ready = prepared[first.chapter - 1] {
                prepared[first.chapter - 1] = nil
                let joined = FlowColumn(parts: [(first.chapter - 1, ready.blocks, ready.layout)] + column.parts,
                                        width: column.width, gap: chapterGap, ink: ink)
                let shift = joined.top(of: first.chapter) ?? 0
                self.column = joined
                keepPlace(from: column, in: joined, shift: shift)
                return
            }
            prepare(first.chapter - 1, width: column.width)
        }
        guard still, column.sections.count > 3 else { return }
        // Keep the chapter being read and its neighbours; one let go goes to the model's shelf of layouts.
        // Measure from the same chapter end as the append check, with room between the thresholds.
        if let last = column.sections.last, last.top - column.gap > top + 5 * screen {
            shelve(last.layout, chapter: last.chapter)
            self.column = FlowColumn(parts: Array(column.parts.dropLast()), width: column.width, gap: chapterGap, ink: ink)
        } else if column.sections[1].top < top - 3 * screen {
            shelve(column.sections[0].layout, chapter: column.sections[0].chapter)
            let shift = column.sections[1].top
            let kept = FlowColumn(parts: Array(column.parts.dropFirst()), width: column.width, gap: chapterGap, ink: ink)
            self.column = kept
            keepPlace(from: column, in: kept, shift: -shift)
        }
    }

    /// Moves the scroll by what was joined or let go above the text, so nothing on screen shifts. The reader's
    /// place decides where the text stands: its line in the new column, with the few points the screen stood off
    /// that line kept. A scroll offset that is not reported yet (a layout or a move that has just landed) can never
    /// throw the text a screen away so.
    private func keepPlace(from old: FlowColumn, in new: FlowColumn, shift: CGFloat) {
        // The place by the same rule a layout uses: a place past the text stands on the chapter's last screen.
        guard let was = placeY(in: old),
              let now = placeY(in: new) else {
            scrollAtOnce(to: metrics.offset + shift + metrics.topInset)
            return
        }
        let off = screenTop - was
        // More than a line or two off means the offset on hand is stale: the place alone decides.
        let line = CGFloat(settings.shownFontSize * settings.text.lineHeight) * 2
        scrollAtOnce(to: now + (abs(off) <= line ? off : 0))
    }

    /// Puts the reader's place back at the top of the text after the window or the band above the text changed.
    private func realign() {
        guard let column, ready, !settling, idle,
              let target = placeY(in: column),
              abs(screenTop - target) > 0.5 else { return }
        scrollAtOnce(to: target)
    }

    /// Tells the model where the reader is: the first line whole at the top of the text, the same line a new
    /// layout puts there. Only the reader's own moves count — a scroll, its coasting, auto-scroll, a move by a
    /// screen, the voice followed (`moved`); a change of the window, an inset or a chapter joined above moves the
    /// column under the place and must not move the place.
    private func track(moved: Bool = false) {
        guard displayed, model.drawsSpeech, let column, ready, !settling else { return }
        // A finger on the text, or the text coasting after it, is always the reader.
        if phase != .interacting, phase != .decelerating {
            guard moved || !idle || model.autoSpeed > 0 else {
                // The column moved under a resting place (opened, a jump landed): the place stays, but how much of
                // the text the screen shows is known now.
                if !building { noteScreen() }
                return
            }
            // While the column is laid out again or the window has just changed, the column moves under the place.
            guard !building, Date.now >= quietUntil else { return }
        }
        let place = column.anchor(at: screenTop)
        // The chapter first: entering one forgets what the screen showed of the chapter before.
        if place.chapter != model.chapter {
            model.enter(place.chapter, blocks: column.sections.first { $0.chapter == place.chapter }?.blocks, topBlock: place.block,
                        offset: place.offset)
        } else {
            model.note(topBlock: place.block, offset: place.offset)
        }
        noteScreen()
    }

    /// Tells the model where the screen ends and whether the end of the book is on it. It never moves the place, so
    /// it is told after the app's own moves too (the book opened, a jump), not only after the reader's.
    private func noteScreen() {
        guard let column, ready, !settling else { return }
        let place = column.anchor(at: screenTop)
        // The screen's end is counted in the chapter the model holds; the column under another one tells nothing.
        guard place.chapter == model.chapter else { return }
        let below = column.spot(at: screenTop + textHeight - 1)
        // Scrolled down to "The end": the last line of the book is on the screen.
        let bookEnd = column.sections.last?.chapter == model.chapters.count - 1 && metrics.offset >= metrics.content - 120
        if below.chapter == place.chapter, !bookEnd {
            model.noteScreenEnd(block: below.block, offset: below.offset)
        } else {
            model.noteScreenEnd(block: .max, offset: 0)
        }
        model.noteBookEnd(bookEnd)
    }

    /// Moves the column at once, whatever else changes in the same update. The reader animates its whole view when
    /// the controls come or go (`ReaderView`, `chrome`): a move made in that update would be animated too, and an
    /// animated move to where the text already stands is reported as animating and never as idle again, so the column
    /// would never count as resting (no place tracked from it, no lines checked, no auto-scroll).
    private func scrollAtOnce(to y: CGFloat) {
        withTransaction(\.disablesAnimations, true) { position.scrollTo(y: y) }
    }

    /// Scrolls to a content offset as the scroll geometry reports it. The geometry counts from the top of the
    /// content including the inset under the clock, while a scroll position counts from where the content rests,
    /// so the inset is added back; without it the text would land off by the height of that inset.
    private func scroll(toOffset offset: CGFloat) {
        position.scrollTo(y: offset + metrics.topInset)
    }

    /// Decodes the pictures from a screen above to a few screens below the text on screen, away from the main
    /// thread, so a picture is ready before its tile is drawn. Asked again only after the text moved half a screen.
    private func prefetchPictures(in column: FlowColumn) {
        let top = screenTop, screen = textHeight
        let id = ObjectIdentifier(column)
        guard picturesNear.column != id || abs(top - picturesNear.top) > screen / 2 else { return }
        picturesNear = PicturesNear(column: id, top: top)
        let from = top - screen, height = screen * 4
        guard column.missingPictures(top: from, height: height) else { return }
        picturePrefetch?.cancel()
        picturePrefetch = Task { await FlowColumn.decodePictures(of: column, top: from, height: height) }
    }

    /// Puts a chapter's layout on the model's shelf, for coming back to it at the same width and look. One whose lines
    /// failed their check against a stored table is not kept.
    private func shelve(_ layout: FlowLayout, chapter: Int) {
        guard !layout.column.checkFailed, columnEpoch == model.textEpoch else { return }
        let key = ChapterLayoutKey(chapter: chapter, width: layout.width, typography: layout.typography, scale: layout.scale)
        model.layouts.set(layout, for: key, cost: layout.cost)
    }

    /// Hands the chapter on screen to the page index (`LineIndex.shown`): stored and pinned when the window's last
    /// commit is final.
    private func tellIndex() {
        guard let column, let section = column.sections.first(where: { $0.chapter == model.chapter }) else { return }
        LineIndex.shared.shown(model, chapter: section.chapter, column: section.layout.column, blocks: section.blocks,
                               final: geometry?.isFinal ?? true, situation: geometry?.situation(columns: 1) ?? "scroll")
    }

    /// Lines are shaped from stored tables a tile at a time as the text scrolls, each checked against its table (a
    /// runtime self-check). Once the column rests, a chapter with a line that failed drops its table and the
    /// column is laid out again by a search, the place unchanged.
    private func checkShapedLines() {
        guard let column, !building, !settling else { return }
        let failed = column.sections.filter { $0.layout.column.checkFailed }
        guard !failed.isEmpty else { return }
        for section in failed {
            let lines = section.layout.column
            LineIndex.shared.checkFailed(model, width: lines.width, typography: lines.typography)
            model.columns.remove(ChapterColumnKey(chapter: section.chapter, width: lines.width, typography: lines.typography))
            model.shelf.tables.remove(ChapterTableKey(chapter: section.chapter, width: lines.width, typography: lines.typography))
            model.layouts.remove(ChapterLayoutKey(chapter: section.chapter, width: lines.width, typography: lines.typography,
                                                  scale: section.layout.scale))
        }
        prepared = prepared.filter { !$0.value.layout.column.checkFailed }
        relayout += 1
    }

    /// A chapter's layout from the model's shelf, when one was made for this width and look.
    private func shelved(_ chapter: Int, width: CGFloat, typography: Typography) -> FlowLayout? {
        let key = ChapterLayoutKey(chapter: chapter, width: width, typography: typography, scale: displayScale)
        return model.layouts[key] as? FlowLayout
    }

    /// Reads and lays out a neighbouring chapter in the background.
    private func prepare(_ chapter: Int, width: CGFloat) {
        guard prepared[chapter] == nil, preparations[chapter] == nil else { return }
        let typography = typography
        preparations[chapter] = Task {
            let blocks = await model.blocks(of: chapter)
            guard !Task.isCancelled else { return }
            let layout: FlowLayout
            if let cached = shelved(chapter, width: width, typography: typography) {
                layout = cached
            } else {
                layout = await layOut(chapter, blocks, width: width, typography: typography)
            }
            guard !Task.isCancelled else { return }
            preparations[chapter] = nil
            // A chapter set for another width or another look of the text must not be joined to this column.
            if column?.width == width, column?.sections.first?.layout.typography == typography { prepared[chapter] = (blocks, layout) }
            extend()
        }
    }

    // MARK: Resting on a whole line

    /// The column height at the top of the text when the scroll is at its end.
    private var maxColumnY: CGFloat { metrics.content + metrics.topInset }

    /// Height of the text area between the band of paper at the top and the one at the bottom.
    private var textHeight: CGFloat {
        max(areaHeight - band - margins.bottom, 1)
    }

    /// Height of the scrolling view on screen, from the top of the screen (the view runs under the clock on iOS)
    /// to its foot. Measured from the view itself: the scroll geometry's container leaves out the content insets
    /// at both ends, so it is shorter than what the reader sees.
    private var areaHeight: CGFloat {
        metrics.sheet.height > 0 ? metrics.sheet.height : metrics.container.height + metrics.topInset
    }

    /// Height of the band of paper at the top: the clock strip on iOS and the top of the text border.
    private var band: CGFloat {
        #if os(iOS) || os(visionOS)
        topInset + margins.top
        #else
        margins.top
        #endif
    }

    /// The text is moving in a way a touch only stops: coasting after a flick, or scrolling by itself. The app's own
    /// short moves (a line settling, a screen turned by a tap) are not, so a tap during one still acts.
    private var columnMoving: Bool {
        PanSequence.columnMoving(coasting: phase == .decelerating, appAnimating: phase == .animating, autoScrolling: model.autoSpeed > 0)
    }

    /// Aims the reader's flicks at whole lines. Only the reader's own scrolling is aimed: never auto-scroll, a new
    /// layout or a move to a place.
    private var lineRest: LineRestBehavior {
        let user = phase == .interacting || phase == .decelerating
        return LineRestBehavior(grid: column?.grid ?? .empty, maxY: maxColumnY, viewport: textHeight,
                                enabled: user && ready && !settling && !building && model.autoSpeed == 0)
    }

    /// Once the text stopped, makes sure a whole line is on top: a short, soft move of a few points at most.
    private func restSoon() {
        resting?.cancel()
        resting = Task {
            try? await Task.sleep(for: .milliseconds(90))
            guard !Task.isCancelled else { return }
            restOnLine()
        }
    }

    private func restOnLine() {
        // Never while a finger is down, the text is laid out or it scrolls by itself.
        guard let column, ready, !settling, !building, !holding, phase == .idle, model.autoSpeed == 0 else { return }
        let y = screenTop
        let rested = LineSnap.settle(at: y, grid: column.grid, maxY: maxColumnY, viewport: textHeight)
        guard abs(rested - y) > 0.5 else { return }
        if reduceMotion {
            scrollAtOnce(to: rested)
            Task { try? await Task.sleep(for: .milliseconds(60)); track(moved: true) }
        } else {
            withAnimation(.spring(duration: 0.18, bounce: 0)) { position.scrollTo(y: rested) }
        }
    }

    // MARK: A screen at a time

    /// Where a move by a screen in a direction would land, as a scroll offset, or nil at the edge of what is
    /// loaded. The move lands on whole lines: forward the last whole line on screen comes to the top, so one line
    /// of the screen before stays in sight; back, the first line becomes the last whole one.
    private func destination(_ direction: Int) -> CGFloat? {
        guard let column else { return nil }
        let y = screenTop
        let to = direction > 0 ? TurnStep.forward(from: y, viewport: textHeight, grid: column.grid, maxY: maxColumnY)
                               : TurnStep.backward(from: y, viewport: textHeight, grid: column.grid)
        guard let to, abs(to - y) >= 4 else { return nil }
        return to - metrics.topInset
    }

    /// The column as the shared input rules see it.
    private func columnState(_ column: FlowColumn) -> ColumnState {
        let section = column.sections.first { $0.chapter == model.chapter }
        return ColumnState(y: screenTop, viewport: textHeight, grid: column.grid, maxY: maxColumnY,
                           chapterTop: section?.top ?? 0,
                           chapterBottom: section.map { $0.top + $0.layout.height } ?? column.height)
    }

    /// A step from a key or a menu item, by the shared rules: a page step scrolls a screen as a tap on the edge
    /// does, a line step and the chapter's start and end land on whole lines.
    private func carryOut(_ step: ReaderStep) {
        guard let column, ready, !settling, !building else { return }
        switch ReaderMotion.column(step, in: columnState(column), turns: false) {
        case .scroll(let to):
            glide(to: to, quick: step == .lineDown || step == .lineUp)
        case .edge(let direction):
            // The neighbouring chapter is joined; a page step goes on into it as a tap on the edge does.
            if step == .nextPage || step == .previousPage { flip(direction) } else { extend() }
        case .none, .turn, .turnColumn, .chapterPage:
            break
        }
    }

    /// Scrolls the column to a height at the top of the text, a whole line's top.
    private func glide(to y: CGFloat, quick: Bool) {
        resting?.cancel()
        if chrome { chrome = false }
        model.select(nil)
        if reduceMotion {
            scrollAtOnce(to: y)
            Task { try? await Task.sleep(for: .milliseconds(60)); track(moved: true) }
        } else {
            withAnimation(.easeInOut(duration: quick ? 0.14 : 0.3)) { position.scrollTo(y: y) }
        }
    }

    /// Moves the column by a screen: a tap on the edge, a key, an accessibility action.
    private func flip(_ direction: Int) {
        guard let to = destination(direction) else { extend(); return }
        if chrome { chrome = false }
        if reduceMotion {
            scrollAtOnce(to: to + metrics.topInset)
        } else {
            withAnimation(.easeInOut(duration: 0.3)) { scroll(toOffset: to) }
        }
        // Without the animation the scroll view stays idle: the new place is taken once the column has moved.
        if reduceMotion { Task { try? await Task.sleep(for: .milliseconds(60)); track(moved: true) } }
    }
}

private extension View {
    /// The controls float over the text as clear glass: no frosted edge is laid under them.
    func clearTopEdge() -> some View {
        #if os(visionOS)
        self
        #else
        scrollEdgeEffectHidden(true, for: .top)
        #endif
    }
}

#if DEBUG
/// For a test run: the stored table made to fail its check is the first one laid out for the chapter, only.
nonisolated private enum FailOnce {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var taken = false

    static func take() -> Bool {
        lock.withLock {
            defer { taken = true }
            return !taken
        }
    }
}
#endif
