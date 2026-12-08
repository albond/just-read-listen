import CoreGraphics
import Foundation

/// One line of text found on the picture of a page, before lines are put together into the regions a
/// translation replaces. `box` is a share of the page, origin at the top left, as page regions are everywhere in
/// the reader.
public struct FoundLine: Hashable, Sendable {
    public var text: String
    public var box: CGRect
    /// How sure the recognizer is of the text, 0...1.
    public var confidence: Double

    public init(text: String, box: CGRect, confidence: Double = 1) {
        self.text = text
        self.box = box
        self.confidence = confidence
    }

    /// A column of text read from top to bottom, as Japanese and Chinese are often lettered: a narrow, tall box
    /// with more than one character.
    public var vertical: Bool { box.height > box.width * 1.5 && text.count > 1 }

    /// The size of the letters: the line's height, or a column's width.
    public var thickness: CGFloat { vertical ? box.width : box.height }
}

/// A block of text on a page, such as the words of one speech balloon: the lines that belong together, in their
/// reading order, and the part of the page they cover.
public struct TextRegion: Hashable, Sendable {
    public var box: CGRect
    public var text: String
    public var vertical: Bool
    /// The size of the letters as a share of the page's height, for sizing the translation like the original.
    public var letterSize: CGFloat
    /// How sure the recognizer is of the text, 0...1: its lines' confidence weighed by their letters.
    public var confidence: Double
    /// The boxes of its lines, inside `box`.
    public var lines: [CGRect]

    public init(box: CGRect, text: String, vertical: Bool, letterSize: CGFloat, confidence: Double = 1, lines: [CGRect] = []) {
        self.box = box
        self.text = text
        self.vertical = vertical
        self.letterSize = letterSize
        self.confidence = confidence
        self.lines = lines.isEmpty ? [box] : lines
    }
}

/// Puts the lines found on a page together into regions and orders them as the page is read.
public enum TextRegions {
    /// Lines less sure than this are dropped: they are mostly lines of a drawing taken for letters.
    public static let minimumConfidence = 0.3
    /// Lines with letters smaller than this share of the page are dropped: page numbers, small print, noise.
    public static let minimumThickness: CGFloat = 0.006

    /// Regions less sure than this keep their original: a translation of misread letters is gibberish. The
    /// recognizer gives 1 to text its language model reads as words and 0.5 or less to guesses.
    public static let minimumRegionConfidence = 0.75

    /// The regions of a page from its lines: lines close together, of a similar size and lettered the same way,
    /// are one region. Regions run in reading order: top to bottom, and across a row from the right in a book
    /// read from right to left. `joinsWithoutSpaces` joins lines of Japanese, Chinese and Thai with nothing between.
    /// With the page's `pixels`, lines on paper of another colour, or with a line drawn between them (a panel's
    /// border, a balloon's outline), are never one region.
    public static func regions(from lines: [FoundLine], rightToLeft: Bool, joinsWithoutSpaces: Bool,
                               pixels: PagePixels? = nil) -> [TextRegion] {
        let kept = lines.filter { line in
            line.confidence >= minimumConfidence && line.thickness >= minimumThickness
                && line.text.contains(where: { $0.isLetter || $0.isNumber })
                && line.box.width > 0 && line.box.height > 0
        }
        guard !kept.isEmpty else { return [] }
        // Lines that belong together, found pair by pair; a page has a few dozen lines at most.
        var parent = Array(kept.indices)
        func root(_ i: Int) -> Int {
            var i = i
            while parent[i] != i {
                parent[i] = parent[parent[i]]
                i = parent[i]
            }
            return i
        }
        let papers = pixels.map { pixels in kept.map { pixels.paper(behind: $0.box) } }
        for a in kept.indices {
            for b in kept.indices where b > a && together(kept[a], kept[b]) {
                if let pixels, let papers, pixels.separated(kept[a].box, kept[b].box, papers: (papers[a], papers[b])) { continue }
                parent[root(b)] = root(a)
            }
        }
        var groups: [Int: [FoundLine]] = [:]
        for i in kept.indices { groups[root(i), default: []].append(kept[i]) }
        let regions = groups.values.map { region(of: $0, joinsWithoutSpaces: joinsWithoutSpaces) }
        return readingOrder(regions, rightToLeft: rightToLeft)
    }

    /// Two lines are of one block: lettered the same way and of a similar size, and either pieces of one row
    /// close together along it, or rows next to each other with no more than a line's room between them that
    /// share a good part of their length and line up, as the lines of a balloon or a caption do. Lines that only touch at a
    /// corner are of two blocks: a balloon drawn over the corner of a caption.
    static func together(_ a: FoundLine, _ b: FoundLine) -> Bool {
        guard a.vertical == b.vertical else { return false }
        let small = min(a.thickness, b.thickness), large = max(a.thickness, b.thickness)
        guard small > 0, large / small <= 1.8 else { return false }
        // Along the lines (x for rows, y for columns) and across them.
        func along(_ box: CGRect) -> (CGFloat, CGFloat) { a.vertical ? (box.minY, box.maxY) : (box.minX, box.maxX) }
        func across(_ box: CGRect) -> (CGFloat, CGFloat) { a.vertical ? (box.minX, box.maxX) : (box.minY, box.maxY) }
        let (a0, a1) = along(a.box), (b0, b1) = along(b.box)
        let (c0, c1) = across(a.box), (d0, d1) = across(b.box)
        let sharedAcross = min(c1, d1) - max(c0, d0)
        let sharedAlong = min(a1, b1) - max(a0, b0)
        if sharedAcross >= small * 0.5 {
            // Pieces of one row (or column): no more than a letter apart.
            return -sharedAlong <= small * 0.8
        }
        // Rows one under the other: close, sharing a third of the shorter one, and lined up at the start, the
        // middle or the end, as a block is lettered; a few letters off at most, for hand lettering.
        let offset = min(abs(a0 - b0), abs((a0 + a1) - (b0 + b1)) / 2, abs(a1 - b1))
        return -sharedAcross <= small * 0.9 && sharedAlong >= min(a1 - a0, b1 - b0) * 0.3 && offset <= small * 2
    }

    /// The region is read well enough to translate: sure letters, mostly letters, more than one of them. A region
    /// that is not keeps its original on the page.
    public static func readable(_ region: TextRegion) -> Bool {
        let marks = region.text.filter { !$0.isWhitespace }
        let letters = marks.filter(\.isLetter).count
        return region.confidence >= minimumRegionConfidence && letters >= 2 && Double(letters) >= Double(marks.count) * 0.6
    }

    /// The text reads as words of its language, by `isWord` (a spell checker's): a recognizer sure of letters cut
    /// at a panel's edge ("BOVE THE MOLTEN METAL H OISES FOR THE PLINGF") gives words that are none, and their
    /// translation is gibberish. Two unknown words or more, a third of them or more, and the text keeps its
    /// original; one odd word (a name, a sound) is fine.
    public static func looksLikeWords(_ text: String, isWord: (String) -> Bool) -> Bool {
        let words = text.split(whereSeparator: { !$0.isLetter }).map { $0.lowercased() }
        guard !words.isEmpty else { return false }
        let unknown = words.count { !isWord($0) }
        return !(unknown >= 2 && Double(unknown) >= Double(words.count) * 0.3)
    }

    /// The words of `text` that `isWord` (a spell checker's) does not know.
    public static func unknownWords(_ text: String, isWord: (String) -> Bool) -> Int {
        text.split(whereSeparator: { !$0.isLetter }).count { !isWord($0.lowercased()) }
    }

    /// One region from its lines, in their reading order: rows from the top, columns from the right.
    static func region(of lines: [FoundLine], joinsWithoutSpaces: Bool) -> TextRegion {
        let vertical = lines.first?.vertical ?? false
        // Pieces of one row found apart go along the row from the left.
        let ordered = vertical ? lines.sorted { $0.box.maxX > $1.box.maxX }
            : rows(of: lines, box: \.box, byMiddles: true).flatMap { $0.sorted { $0.box.minX < $1.box.minX } }
        var text = ""
        for line in ordered {
            let piece = line.text.trimmingCharacters(in: .whitespaces)
            guard !piece.isEmpty else { continue }
            if text.isEmpty {
                text = piece
            } else if joinsWithoutSpaces {
                text += piece
            } else if text.hasSuffix("-"), text.dropLast().last?.isLetter == true, piece.first?.isLetter == true {
                // A word broken over two lines with a hyphen is one word again.
                text = String(text.dropLast()) + piece
            } else {
                text += " " + piece
            }
        }
        let box = ordered.dropFirst().reduce(ordered[0].box) { $0.union($1.box) }
        let sizes = ordered.map(\.thickness).sorted()
        // Each line counts by its letters, so a short unsure line does not outweigh a long sure one.
        let weights = ordered.map { Double(max($0.text.filter(\.isLetter).count, 1)) }
        let confidence = zip(ordered, weights).reduce(0) { $0 + $1.0.confidence * $1.1 } / weights.reduce(0, +)
        return TextRegion(box: box, text: text, vertical: vertical, letterSize: sizes[sizes.count / 2], confidence: confidence,
                          lines: ordered.map(\.box))
    }

    /// Regions in the order a page is read: in rows from the top, and along a row from the left, or from the
    /// right in a book read that way. Regions are in one row when they overlap along the height by half the
    /// smaller one.
    static func readingOrder(_ regions: [TextRegion], rightToLeft: Bool) -> [TextRegion] {
        rows(of: regions, box: \.box).flatMap { row in
            row.sorted { rightToLeft ? $0.box.maxX > $1.box.maxX : $0.box.minX < $1.box.minX }
        }
    }

    /// Items in rows from the top: an item is in the row of the one before when they overlap along the height
    /// by half the smaller one; or, `byMiddles`, when their middles are less than half the smaller one apart, as
    /// lines lettered so tight that their boxes overlap are rows of their own.
    static func rows<Item>(of items: [Item], box: (Item) -> CGRect, byMiddles: Bool = false) -> [[Item]] {
        var rows: [[Item]] = []
        for item in items.sorted(by: { box($0).minY < box($1).minY }) {
            let here = box(item)
            if let first = rows.last?.first.map(box),
               byMiddles ? abs(first.midY - here.midY) <= min(first.height, here.height) * 0.5
                   : min(first.maxY, here.maxY) - max(first.minY, here.minY) >= min(first.height, here.height) * 0.5 {
                rows[rows.count - 1].append(item)
            } else {
                rows.append([item])
            }
        }
        return rows
    }

    /// Where the translations of regions whose boxes overlap (a balloon drawn over the corner of a caption) are
    /// written so they never overlap: the region with none of its own lines in the shared part gives it up, and
    /// its box shrinks to the largest part left; that region is drawn beneath (`beneath`), so the other's paper
    /// lies over it. Boxes that do not overlap stay as they are.
    public static func apart(_ regions: [TextRegion]) -> [(box: CGRect, beneath: Bool)] {
        regions.indices.map { index in
            var box = regions[index].box
            var beneath = false
            for other in regions.indices where other != index {
                let shared = box.intersection(regions[other].box)
                guard !shared.isNull, shared.width > 0, shared.height > 0 else { continue }
                // The region with none of its lines in the shared part gives it up. When both have lines there (a
                // balloon drawn over the corner of a lettered box), the larger one does, as the smaller is drawn
                // over it on the page.
                let mine = hasLines(regions[index], in: shared), theirs = hasLines(regions[other], in: shared)
                let gives = !mine || (theirs && area(regions[index].box) > area(regions[other].box))
                guard gives else { continue }
                let other = regions[other].box
                let parts = [CGRect(x: box.minX, y: box.minY, width: other.minX - box.minX, height: box.height),
                             CGRect(x: other.maxX, y: box.minY, width: box.maxX - other.maxX, height: box.height),
                             CGRect(x: box.minX, y: box.minY, width: box.width, height: other.minY - box.minY),
                             CGRect(x: box.minX, y: other.maxY, width: box.width, height: box.maxY - other.maxY)]
                    .filter { $0.width > 0 && $0.height > 0 }
                // The part that keeps most of its letters, then the largest.
                let lines = regions[index].lines
                func kept(_ part: CGRect) -> CGFloat { lines.reduce(0) { $0 + area($1.intersection(part)) } }
                if let best = parts.max(by: { (kept($0), area($0)) < (kept($1), area($1)) }) {
                    box = best
                    beneath = true
                }
            }
            return (box, beneath)
        }
    }

    private static func area(_ rect: CGRect) -> CGFloat { rect.isNull ? 0 : max(rect.width, 0) * max(rect.height, 0) }

    private static func hasLines(_ region: TextRegion, in part: CGRect) -> Bool {
        region.lines.contains { area($0.intersection(part)) > 0 }
    }

    /// The blocks a page's translation is written in, in reading order, their translations still empty: one for
    /// each readable region (an unreadable one keeps its original), with where it is written, the paper laid over
    /// the original and the empty paper it may spread into, checked against the page's `pixels` when there are
    /// any. No block's cover or room reaches over another region or another block's room.
    public static func blocks(of regions: [TextRegion], pixels: PagePixels?, pageAspect: CGFloat) -> [TranslatedRegion] {
        let apart = apart(regions)
        var rooms: [CGRect] = []
        var made: [TranslatedRegion] = []
        for index in regions.indices where readable(regions[index]) {
            let region = regions[index]
            let paper = pixels?.paper(behind: region.box) ?? .white
            var block = TranslatedRegion(box: region.vertical ? writingBox(of: region, pageAspect: pageAspect) : apart[index].box,
                                         original: region.text, translation: "", letterSize: Double(region.letterSize), paper: paper,
                                         beneath: apart[index].beneath ? true : nil)
            if let pixels, !region.vertical {
                let others = regions.indices.filter { $0 != index }.map { regions[$0].box } + rooms
                let space = pixels.space(around: region.box, paper: paper, margin: region.letterSize * 0.35,
                                         reach: region.letterSize * 1.5, avoiding: others)
                block.cover = space.cover
                // A block that gave part of its box to another one stays in what is left.
                block.room = apart[index].beneath ? space.cover : space.room
                rooms.append(block.room ?? space.cover)
            }
            made.append(block)
        }
        return made
    }

    /// The part of the page a translation is written in: the region's own box, but a column of vertical text is
    /// widened, as a translation is written across, never down, and a narrow column would leave a word per line.
    public static func writingBox(of region: TextRegion, pageAspect: CGFloat) -> CGRect {
        guard region.vertical else { return region.box }
        // As wide as the column is tall on the page, up to its height, at the same centre and within the page.
        let tall = region.box.height * pageAspect
        let width = min(max(region.box.width, tall * 0.75), 1)
        var box = CGRect(x: region.box.midX - width / 2, y: region.box.minY, width: width, height: region.box.height)
        if box.minX < 0 { box.origin.x = 0 }
        if box.maxX > 1 { box.origin.x = 1 - box.width }
        return box
    }

    /// Languages whose lines are joined with nothing between them: they do not put spaces between words.
    public static func joinsWithoutSpaces(_ language: String) -> Bool {
        let code = language.lowercased().split(whereSeparator: { $0 == "-" || $0 == "_" }).first.map(String.init) ?? ""
        return ["ja", "zh", "yue", "th", "lo", "km", "my"].contains(code)
    }
}

/// The language of a book of pages that names none, from the languages found on the pages read so far.
public enum PageBookLanguage {
    /// The book's language once the pages seen settle it, else nil: the language found on two pages with text and on
    /// two more than any other, never what one page says (a cover lettered in another script). Once every page of the
    /// book has been read the language found on most pages is it, so a book with one page of text settles too; a tie
    /// is left to the reader.
    public static func settled(_ sightings: [String: Int], everyPageRead: Bool) -> String? {
        let ranked = sightings.filter { $0.value > 0 }.sorted { $0.value > $1.value }
        guard let leader = ranked.first else { return nil }
        let other = ranked.dropFirst().first?.value ?? 0
        if leader.value >= 2, leader.value >= other + 2 { return leader.key }
        return everyPageRead && leader.value > other ? leader.key : nil
    }
}

/// A page is read in two overlapping halves along its longer side, not whole: the recognizer works on a smaller
/// copy of what it is given, and on a whole comic page it missed captions of two tight rows at the page's top and
/// bottom ("ABOVE THE MOLTEN METAL HE / POISES FOR THE PLUNGE!") that it reads well in a half. A line longer than
/// the overlap that crosses the middle (a column of Japanese down the middle of a page, a caption across the middle
/// of a spread) is cut in both halves: the page's middle is then read too, and the line is taken whole from there.
public enum PageTiles {
    /// How far the halves reach past the middle, as a share of the page: a line on the middle is whole in both.
    public static let overlap: CGFloat = 0.05
    /// A line that comes this close to a cut through the page (a tile's edge that is not the page's), as a share of
    /// the page, may go on past it: it is taken as cut.
    public static let cutMargin: CGFloat = 0.01

    /// The halves of a page `width` by `height`, as shares of it: `tile` is read, and a line found in it is kept
    /// when its middle is in `own`.
    public static func halves(width: CGFloat, height: CGFloat) -> [(tile: CGRect, own: CGRect)] {
        if height >= width {
            return [(CGRect(x: 0, y: 0, width: 1, height: 0.5 + overlap), CGRect(x: 0, y: 0, width: 1, height: 0.5)),
                    (CGRect(x: 0, y: 0.5 - overlap, width: 1, height: 0.5 + overlap), CGRect(x: 0, y: 0.5, width: 1, height: 0.5))]
        }
        return [(CGRect(x: 0, y: 0, width: 0.5 + overlap, height: 1), CGRect(x: 0, y: 0, width: 0.5, height: 1)),
                (CGRect(x: 0.5 - overlap, y: 0, width: 0.5 + overlap, height: 1), CGRect(x: 0.5, y: 0, width: 0.5, height: 1))]
    }

    /// The middle of the page, half of it across the cut between the halves, read when a line was cut in them.
    public static func middle(width: CGFloat, height: CGFloat) -> CGRect {
        height >= width ? CGRect(x: 0, y: 0.25, width: 1, height: 0.5) : CGRect(x: 0.25, y: 0, width: 0.5, height: 1)
    }

    /// Some line found in the halves runs into the cut between them: the page's middle is to be read as well.
    public static func cutInHalves(_ found: [(tile: CGRect, own: CGRect, lines: [FoundLine])]) -> Bool {
        found.contains { half in
            half.lines.contains { line in
                let box = onPage(line, half.tile)
                return half.own.contains(CGPoint(x: box.midX, y: box.midY)) && cut(box, by: half.tile)
            }
        }
    }

    /// The page's lines from the lines found in each half (boxes as shares of the half): each line once, whole.
    /// A line found whole in a half is kept from the half its middle is in. A line cut in the halves is taken
    /// from `middle`, the lines found in the page's middle, when it is whole there; if it is not, the pieces of it
    /// in the halves are kept, as better than nothing.
    public static func merged(_ found: [(tile: CGRect, own: CGRect, lines: [FoundLine])],
                              middle: (tile: CGRect, lines: [FoundLine])? = nil) -> [FoundLine] {
        var kept: [FoundLine] = [], pieces: [FoundLine] = []
        for half in found {
            for line in half.lines {
                let box = onPage(line, half.tile)
                guard half.own.contains(CGPoint(x: box.midX, y: box.midY)) else { continue }
                let placed = FoundLine(text: line.text, box: box, confidence: line.confidence)
                if cut(box, by: half.tile) { pieces.append(placed) } else { kept.append(placed) }
            }
        }
        guard !pieces.isEmpty else { return kept }
        var whole: [FoundLine] = []
        if let middle {
            for line in middle.lines {
                let box = onPage(line, middle.tile)
                // Only what the halves did not have whole, and not itself cut by the middle's edges.
                guard !cut(box, by: middle.tile), !kept.contains(where: { overlapping($0.box, box) }) else { continue }
                whole.append(FoundLine(text: line.text, box: box, confidence: line.confidence))
            }
        }
        let left = pieces.filter { piece in !whole.contains { overlapping($0.box, piece.box) } }
        return kept + whole + left
    }

    /// A line's box, found in `tile`, as a share of the page.
    static func onPage(_ line: FoundLine, _ tile: CGRect) -> CGRect {
        CGRect(x: tile.minX + line.box.minX * tile.width, y: tile.minY + line.box.minY * tile.height,
               width: line.box.width * tile.width, height: line.box.height * tile.height)
    }

    /// The box (a share of the page) comes up to an edge of `tile` that cuts through the page.
    static func cut(_ box: CGRect, by tile: CGRect) -> Bool {
        (tile.minX > 0 && box.minX - tile.minX < cutMargin) || (tile.maxX < 1 && tile.maxX - box.maxX < cutMargin)
            || (tile.minY > 0 && box.minY - tile.minY < cutMargin) || (tile.maxY < 1 && tile.maxY - box.maxY < cutMargin)
    }

    /// Two boxes are of the same line: they share most of the smaller.
    static func overlapping(_ a: CGRect, _ b: CGRect) -> Bool {
        let shared = a.intersection(b)
        guard !shared.isNull else { return false }
        return shared.width * shared.height > 0.3 * min(a.width * a.height, b.width * b.height)
    }
}

/// A second, closer look at the lines the recognizer read badly on the whole page: a caption of two tight rows read
/// as one unsure line ("SENE STUMPS REMAINE" for "SECONDS LATER / ONLY THE STUMPS REMAIN"), or a sure line with a
/// word that is none ("TOMN STERLING" for "JOHN STERLING", its first letter left out of its box). Read again from
/// a crop around the line, the same letters come out right, each row on its own, and the box holds every letter.
public enum SecondLook {
    /// The most lines a page is read again for: each is one more recognition, of a small picture.
    public static let mostLines = 6

    /// The lines worth a second look, worst first: kept lines (see `TextRegions.regions`) the recognizer was unsure
    /// of, or with a word `unknown` counts as none.
    public static func wanted(_ lines: [FoundLine], unknown: (String) -> Int) -> [Int] {
        let candidates = lines.indices.filter { index in
            let line = lines[index]
            guard line.confidence >= TextRegions.minimumConfidence, line.thickness >= TextRegions.minimumThickness,
                  line.text.contains(where: \.isLetter), !line.vertical else { return false }
            return line.confidence < TextRegions.minimumRegionConfidence || unknown(line.text) > 0
        }
        return Array(candidates.sorted { (lines[$0].confidence, -unknown(lines[$0].text)) < (lines[$1].confidence, -unknown(lines[$1].text)) }
            .prefix(mostLines))
    }

    /// The part of the page read again for a line, as a share of it: the line with a margin of most of its height
    /// above and below and a few letters at each end, where a letter it left out may be. `pageAspect` is the page's
    /// height over its width.
    public static func crop(around box: CGRect, pageAspect: CGFloat) -> CGRect {
        let dy = box.height * 0.6, dx = box.height * 1.5 * pageAspect
        return box.insetBy(dx: -dx, dy: -dy).intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
    }

    /// The page's lines with each line read again replaced by what the second look found in its place, when that
    /// reads better: surer, and with no more words `unknown` counts as none. `found` are the lines in the crop, their
    /// boxes shares of the crop, origin at the top left.
    public static func improved(_ lines: [FoundLine], looks: [(index: Int, crop: CGRect, found: [FoundLine])],
                                unknown: (String) -> Int) -> [FoundLine] {
        var replaced: [Int: [FoundLine]] = [:]
        for look in looks where lines.indices.contains(look.index) {
            let old = lines[look.index]
            // A line the crop takes in around this one is that line again, not a part of this one.
            let others = lines.indices.filter { $0 != look.index }.map { lines[$0].box }
            let new = replacement(for: old, found: look.found, in: look.crop).filter { piece in
                !others.contains { $0.contains(CGPoint(x: piece.box.midX, y: piece.box.midY)) }
            }
            guard !new.isEmpty else { continue }
            let letters = new.map { Double(max($0.text.filter(\.isLetter).count, 1)) }
            let confidence = zip(new, letters).reduce(0) { $0 + $1.0.confidence * $1.1 } / letters.reduce(0, +)
            let oldUnknown = unknown(old.text), newUnknown = new.reduce(0) { $0 + unknown($1.text) }
            // Letters found past either end of the line's box: the first reading left some out.
            let box = new.dropFirst().reduce(new[0].box) { $0.union($1.box) }
            let wider = old.box.minX - box.minX > old.box.height * 0.3 || box.maxX - old.box.maxX > old.box.height * 0.3
            guard confidence >= old.confidence, newUnknown <= oldUnknown,
                  confidence > old.confidence || newUnknown < oldUnknown || wider else { continue }
            replaced[look.index] = new
        }
        return lines.indices.flatMap { replaced[$0] ?? [lines[$0]] }
    }

    /// The lines found in a crop that stand where `line` stood, in the page's shares: those whose middle is within
    /// the line's box, grown along it by its height and across it by a quarter of that.
    static func replacement(for line: FoundLine, found: [FoundLine], in crop: CGRect) -> [FoundLine] {
        let area = line.box.insetBy(dx: -line.box.height, dy: -line.box.height * 0.25)
        return found.compactMap { piece in
            let box = CGRect(x: crop.minX + piece.box.minX * crop.width, y: crop.minY + piece.box.minY * crop.height,
                             width: piece.box.width * crop.width, height: piece.box.height * crop.height)
            guard area.contains(CGPoint(x: box.midX, y: box.midY)) else { return nil }
            return FoundLine(text: piece.text, box: box, confidence: piece.confidence)
        }
    }
}

/// The colour of the paper behind a region of text, to cover the original with: a white balloon gives white and
/// a tinted caption box its tint.
public struct PaperColour: Codable, Hashable, Sendable {
    public var red: Double
    public var green: Double
    public var blue: Double

    public init(red: Double, green: Double, blue: Double) {
        self.red = red
        self.green = green
        self.blue = blue
    }

    public static let white = PaperColour(red: 1, green: 1, blue: 1)

    /// How light the colour looks, 0...1.
    public var luminance: Double { 0.2126 * red + 0.7152 * green + 0.0722 * blue }

    /// How far apart two colours are: the largest difference of a channel, 0...1.
    public func difference(from other: PaperColour) -> Double {
        max(abs(red - other.red), abs(green - other.green), abs(blue - other.blue))
    }

    /// Light print reads better on this paper than dark.
    public var wantsLightInk: Bool { luminance < 0.5 }

    /// The paper behind the letters in `rect` (in pixels, origin at the top left) of an RGBA picture with 8 bits a
    /// channel: the middle colour of the lighter half of the pixels there, as letters are darker than their paper
    /// and cover less of it. White when there is nothing to sample.
    public static func behind(_ rect: CGRect, pixels: UnsafeRawBufferPointer, width: Int, height: Int, bytesPerRow: Int) -> PaperColour {
        guard width > 0, height > 0, pixels.count >= bytesPerRow * height, rect.width > 0, rect.height > 0 else { return .white }
        let minX = max(Int(rect.minX), 0), maxX = min(Int(rect.maxX.rounded(.up)), width - 1)
        let minY = max(Int(rect.minY), 0), maxY = min(Int(rect.maxY.rounded(.up)), height - 1)
        guard minX <= maxX, minY <= maxY else { return .white }
        // A few thousand pixels at most, spread evenly over the region.
        let step = max(Int((Double((maxX - minX + 1) * (maxY - minY + 1)) / 4000).squareRoot()), 1)
        var samples: [(light: Double, red: UInt8, green: UInt8, blue: UInt8)] = []
        for y in stride(from: minY, through: maxY, by: step) {
            for x in stride(from: minX, through: maxX, by: step) {
                let at = y * bytesPerRow + x * 4
                let red = pixels[at], green = pixels[at + 1], blue = pixels[at + 2]
                samples.append((0.2126 * Double(red) + 0.7152 * Double(green) + 0.0722 * Double(blue), red, green, blue))
            }
        }
        let lighter = samples.sorted { $0.light < $1.light }.suffix(max(samples.count / 2, 1))
        func median(_ values: [UInt8]) -> Double {
            let sorted = values.sorted()
            return Double(sorted[sorted.count / 2]) / 255
        }
        return PaperColour(red: median(lighter.map(\.red)), green: median(lighter.map(\.green)), blue: median(lighter.map(\.blue)))
    }
}

/// A small copy of a page's picture, 8 bits a channel RGBA, origin at the top left, that the text found on it is
/// checked against: the paper behind the letters, the lines drawn between blocks of text, and the empty paper
/// around a block a translation may spread into.
public struct PagePixels: Sendable {
    public let width: Int
    public let height: Int
    public let bytesPerRow: Int
    public let bytes: [UInt8]

    public init(width: Int, height: Int, bytesPerRow: Int, bytes: [UInt8]) {
        self.width = width
        self.height = height
        self.bytesPerRow = bytesPerRow
        self.bytes = bytes.count >= bytesPerRow * height ? bytes : bytes + [UInt8](repeating: 255, count: bytesPerRow * height - bytes.count)
    }

    /// The paper behind the letters in `box`, a share of the page.
    public func paper(behind box: CGRect) -> PaperColour {
        bytes.withUnsafeBytes {
            PaperColour.behind(pixelRect(box), pixels: $0, width: width, height: height, bytesPerRow: bytesPerRow)
        }
    }

    private func pixelRect(_ box: CGRect) -> CGRect {
        CGRect(x: box.minX * CGFloat(width), y: box.minY * CGFloat(height), width: box.width * CGFloat(width),
               height: box.height * CGFloat(height))
    }

    private func colour(_ x: Int, _ y: Int) -> (Double, Double, Double) {
        let at = y * bytesPerRow + x * 4
        return (Double(bytes[at]) / 255, Double(bytes[at + 1]) / 255, Double(bytes[at + 2]) / 255)
    }

    private func light(_ x: Int, _ y: Int) -> Double {
        let (red, green, blue) = colour(x, y)
        return 0.2126 * red + 0.7152 * green + 0.0722 * blue
    }

    /// Two lines of text are in different blocks: the paper behind them differs (a yellow caption and a white
    /// balloon), or a dark line runs through the gap between them (a panel's border, a balloon's outline).
    /// `papers` are the lines' papers when already known.
    public func separated(_ a: CGRect, _ b: CGRect, papers: (PaperColour, PaperColour)? = nil) -> Bool {
        let (pa, pb) = papers ?? (paper(behind: a), paper(behind: b))
        if pa.difference(from: pb) > 0.1 { return true }
        // Ink is much darker than the lighter of the two papers.
        let ink = max(pa.luminance, pb.luminance) - 0.35
        let gapY = max(a.minY, b.minY) - min(a.maxY, b.maxY), gapX = max(a.minX, b.minX) - min(a.maxX, b.maxX)
        if gapY >= gapX {
            // One under the other: a row of ink across the gap, over the part both lines span.
            let rows = pixelSpan(min(a.maxY, b.maxY), max(a.minY, b.minY), height)
            let columns = sharedSpan(a.minX, a.maxX, b.minX, b.maxX, width)
            guard !rows.isEmpty, !columns.isEmpty else { return false }
            return rows.contains { y in inkShare(columns.lazy.map { (x: $0, y: y) }, below: ink) >= 0.6 }
        } else {
            let columns = pixelSpan(min(a.maxX, b.maxX), max(a.minX, b.minX), width)
            let rows = sharedSpan(a.minY, a.maxY, b.minY, b.maxY, height)
            guard !rows.isEmpty, !columns.isEmpty else { return false }
            return columns.contains { x in inkShare(rows.lazy.map { (x: x, y: $0) }, below: ink) >= 0.6 }
        }
    }

    /// Whole pixels from `low` to `high`, shares of `size` pixels, within the picture.
    private func pixelSpan(_ low: CGFloat, _ high: CGFloat, _ size: Int) -> [Int] {
        let first = max(Int((low * CGFloat(size)).rounded(.down)), 0), last = min(Int((high * CGFloat(size)).rounded(.up)), size - 1)
        return first <= last ? Array(first...last) : []
    }

    /// The pixels two spans share, or those between their middles when they share none.
    private func sharedSpan(_ a0: CGFloat, _ a1: CGFloat, _ b0: CGFloat, _ b1: CGFloat, _ size: Int) -> [Int] {
        let low = max(a0, b0), high = min(a1, b1)
        if high > low { return pixelSpan(low, high, size) }
        return pixelSpan(min((a0 + a1) / 2, (b0 + b1) / 2), max((a0 + a1) / 2, (b0 + b1) / 2), size)
    }

    private func inkShare<Points: Collection>(_ points: Points, below ink: Double) -> Double where Points.Element == (x: Int, y: Int) {
        guard !points.isEmpty else { return 0 }
        return Double(points.count { light($0.x, $0.y) < ink }) / Double(points.count)
    }

    /// Where a translation of the text in `box` may be written, as shares of the page: `cover`, the box with a
    /// margin of up to `margin` (a share of the page's height) that hides the edges of the letters, and `room`,
    /// the most it may spread into the empty paper around it, up to `reach` (a share of the page's height) further on each side, when its words
    /// need more room than the original's. Neither crosses a line drawn on the page (a balloon's outline, a
    /// panel's border), the page's edge, or any of `others`; the room covers nothing but paper of `paper`'s colour.
    public func space(around box: CGRect, paper: PaperColour, margin: CGFloat, reach: CGFloat,
                      avoiding others: [CGRect]) -> (cover: CGRect, room: CGRect) {
        let ink = paper.luminance - 0.35
        // Edges in pixels, growing outwards a pixel at a time.
        var edges = [box.minX * CGFloat(width), box.minY * CGFloat(height), box.maxX * CGFloat(width), box.maxY * CGFloat(height)]
            .map { Int($0.rounded()) }
        edges[0] = max(edges[0], 0); edges[1] = max(edges[1], 0)
        edges[2] = min(edges[2], width - 1); edges[3] = min(edges[3], height - 1)
        let blocked = others.map { pixelRect($0).insetBy(dx: -1, dy: -1) }
        func grown(_ side: Int) -> [Int] {
            var next = edges
            next[side] += side < 2 ? -1 : 1
            return next
        }
        // Only the row or column a step takes in is checked: a block whose box already overlaps another's (a
        // balloon over the corner of a caption) still grows on its other sides.
        func fits(_ side: Int, _ next: [Int]) -> Bool {
            guard next[0] >= 0, next[1] >= 0, next[2] < width, next[3] < height else { return false }
            let rect = switch side {
            case 0, 2: CGRect(x: next[side], y: next[1], width: 1, height: next[3] - next[1] + 1)
            default: CGRect(x: next[0], y: next[side], width: next[2] - next[0] + 1, height: 1)
            }
            return !blocked.contains { $0.intersects(rect) }
        }
        // The new row or column of pixels a step to `side` takes in.
        func strip(_ side: Int, _ next: [Int]) -> [(x: Int, y: Int)] {
            switch side {
            case 0, 2: (next[1]...next[3]).map { (x: next[side], y: $0) }
            default: (next[0]...next[2]).map { (x: $0, y: next[side]) }
            }
        }
        func grow(by pixels: [Int], accepts: ([(x: Int, y: Int)]) -> Bool) {
            var open = [true, true, true, true]
            var steps = [0, 0, 0, 0]
            while open.contains(true) {
                for side in 0..<4 where open[side] {
                    let next = grown(side)
                    if steps[side] < pixels[side], fits(side, next), accepts(strip(side, next)) {
                        edges = next
                        steps[side] += 1
                    } else {
                        open[side] = false
                    }
                }
            }
        }
        func share(_ edges: [Int]) -> CGRect {
            CGRect(x: CGFloat(edges[0]) / CGFloat(width), y: CGFloat(edges[1]) / CGFloat(height),
                   width: CGFloat(edges[2] - edges[0] + 1) / CGFloat(width), height: CGFloat(edges[3] - edges[1] + 1) / CGFloat(height))
        }
        guard width > 0, height > 0, edges[0] <= edges[2], edges[1] <= edges[3] else { return (box, box) }
        // Twice as far along the lines: a first or last letter the recognizer missed is hidden too.
        let marginY = Int((margin * CGFloat(height)).rounded()), marginX = marginY * 2
        // The margin takes in the edges of the letters, but stops at a line drawn across it.
        grow(by: [marginX, marginY, marginX, marginY]) { strip in inkShare(strip, below: ink) < 0.5 }
        let cover = share(edges)
        // The room takes in only paper.
        let reachY = Int((reach * CGFloat(height)).rounded()), reachX = reachY
        grow(by: [reachX, reachY, reachX, reachY]) { strip in
            strip.count { point in colourDistance(colour(point.x, point.y), paper) <= 0.14 } >= strip.count * 24 / 25
        }
        return (cover, share(edges))
    }

    private func colourDistance(_ colour: (Double, Double, Double), _ paper: PaperColour) -> Double {
        max(abs(colour.0 - paper.red), abs(colour.1 - paper.green), abs(colour.2 - paper.blue))
    }
}

/// A region of a page with its translation, as the reader draws it over the page.
public struct TranslatedRegion: Codable, Hashable, Sendable {
    /// Where the translation is written, as a share of the page, origin at the top left.
    public var box: CGRect
    public var original: String
    public var translation: String
    /// The size of the original's letters as a share of the page's height.
    public var letterSize: Double
    public var paper: PaperColour
    /// The paper laid over the original: `box` with a margin that hides the edges of the letters, stopping at
    /// lines drawn on the page and at other regions. Nil in translations made before it was known.
    public var cover: CGRect?
    /// The most the translation may spread into the empty paper around `cover` when its words need more room.
    public var room: CGRect?
    /// Drawn beneath the other regions: its box overlaps one drawn over it on the page.
    public var beneath: Bool?

    public init(box: CGRect, original: String, translation: String, letterSize: Double, paper: PaperColour,
                cover: CGRect? = nil, room: CGRect? = nil, beneath: Bool? = nil) {
        self.box = box
        self.original = original
        self.translation = translation
        self.letterSize = letterSize
        self.paper = paper
        self.cover = cover
        self.room = room
        self.beneath = beneath
    }
}

/// Comics are lettered in capitals, and a translator reads capitals badly: words in them are taken for names and
/// abbreviations, and come out garbled. A text lettered in capitals is translated in sentence case, and its
/// translation lettered in capitals again.
public enum TranslationCase {
    /// The text to give the translator, and whether the original is lettered in capitals.
    public static func prepared(_ text: String) -> (text: String, capitals: Bool) {
        let cased = text.filter { $0.isUppercase || $0.isLowercase }
        guard cased.count >= 2, Double(cased.filter(\.isUppercase).count) >= Double(cased.count) * 0.8 else { return (text, false) }
        var result = ""
        var startsSentence = true
        // A "!" lettered with a slant is read as "/" ("AT LAST/ SAFE"): after a word, at a pause, it is a "!".
        let exclaimed = text.replacingOccurrences(of: #"(?<=\p{L})/(?=\s|$)"#, with: "!", options: .regularExpression)
        for character in exclaimed.lowercased() {
            if startsSentence, character.isLetter {
                result += character.uppercased()
                startsSentence = false
            } else {
                result.append(character)
                if ".!?…".contains(character) { startsSentence = true }
            }
        }
        // English "I" stays a capital.
        let words = result.split(separator: " ", omittingEmptySubsequences: false).map { word -> String in
            let bare = word.trimmingCharacters(in: .punctuationCharacters)
            return ["i", "i'm", "i’m", "i'll", "i’ll", "i've", "i’ve", "i'd", "i’d"].contains(bare) ? "I" + word.dropFirst() : String(word)
        }
        return (words.joined(separator: " "), true)
    }

    /// The translation lettered as its original.
    public static func lettered(_ translation: String, capitals: Bool) -> String {
        capitals ? translation.uppercased() : translation
    }
}

/// How a translation is written in its block: the largest letters, no larger than the original's, at which the words
/// fit the block's own cover; when they don't fit even at the smallest letters allowed, the largest at which they
/// fit the room around it (the empty paper it may spread into); else the smallest letters in the room.
public enum TranslationFit {
    /// The smallest letters a translation is shrunk to before it may spread into the room, as a share of the
    /// original's.
    public static let smallestShare: CGFloat = 0.6
    /// The largest letters a translation is written in, as a share of the original's: the original's size is the
    /// height of its lines, near the height of its capitals, and a font's capitals are smaller than its size, so
    /// at the original's size the translation would look smaller than the original where it has the room.
    public static let largestShare: CGFloat = 1.25
    /// Each step down is this share smaller than the one before.
    public static let step: CGFloat = 0.92

    /// The box and size to write in: the largest size that fits, from a little above the original's down to the
    /// smallest share of it, in the cover, else in the room. `letters` is the original's letter size, `minimum` the smallest size ever
    /// used; `measure` gives the height the text takes at a size when wrapped at a width. Sizes and boxes are in
    /// the same units (points on screen).
    public static func choose(cover: CGRect, room: CGRect?, letters: CGFloat, minimum: CGFloat,
                              measure: (_ size: CGFloat, _ width: CGFloat) -> CGFloat) -> (box: CGRect, size: CGFloat) {
        let largest = max(letters * largestShare, minimum), smallest = max(letters * smallestShare, minimum)
        var sizes: [CGFloat] = []
        var size = largest
        while size > smallest {
            sizes.append(size)
            size *= step
        }
        sizes.append(smallest)
        func fits(_ size: CGFloat, in box: CGRect) -> Bool {
            let padding = padding(for: size)
            let width = box.width - padding * 2, height = box.height - padding * 2
            return width > 0 && height > 0 && measure(size, width) <= height
        }
        if let size = sizes.first(where: { fits($0, in: cover) }) { return (cover, size) }
        guard let room, room != cover, room.contains(cover) else { return (cover, smallest) }
        if let size = sizes.first(where: { fits($0, in: room) }) { return (room, size) }
        return (room, smallest)
    }

    /// The paper left round the words, so they never touch the edge of their patch.
    public static func padding(for size: CGFloat) -> CGFloat { max(size * 0.12, 1) }
}

/// The translations of a book's pages for one pair of languages, as they are kept in the app's Caches folder so
/// a page read again shows its translation at once. Never synced and never needed: the system may delete the
/// file, and anything that does not match is translated again.
public struct PageTranslationStore: Codable, Sendable {
    /// Bumped when what is kept or how it is made changes: older files are translated again.
    public static let currentSchema = 2

    public var schema: Int
    /// The book's files, so a replaced file is translated again.
    public var files: String
    public var source: String
    public var target: String
    /// The system the text was recognized and translated on: a newer system translates again, likely better.
    public var system: String
    /// The translated pages by page number.
    public var pages: [Int: [TranslatedRegion]]

    public init(files: String, source: String, target: String, system: String, pages: [Int: [TranslatedRegion]] = [:]) {
        schema = Self.currentSchema
        self.files = files
        self.source = source
        self.target = target
        self.system = system
        self.pages = pages
    }

    /// The kept translations when they were made for these files, languages and system, else nil.
    public static func read(_ data: Data, files: String, source: String, target: String, system: String) -> PageTranslationStore? {
        guard let kept = try? JSONDecoder().decode(PageTranslationStore.self, from: data), kept.schema == currentSchema,
              kept.files == files, kept.source == source, kept.target == target, kept.system == system else { return nil }
        return kept
    }

    public func encoded() -> Data? { try? JSONEncoder().encode(self) }
}
