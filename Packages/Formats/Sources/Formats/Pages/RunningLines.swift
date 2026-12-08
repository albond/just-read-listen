import CoreGraphics
import Foundation
import ReaderCore

/// Finds the running heads, running feet and page numbers of a book of pages, so the voice can skip them.
public final class RunningLines: @unchecked Sendable {
    // Unchecked: `bands` is a thread-safe cache; `pages` is Sendable.
    public let pages: any PageBook
    private let bands = CostCache<Int, [BandLine]?>(limit: 256 << 10)

    /// How many pages either way a page is compared with; near the start or end of the book, twice as many on the
    /// other side.
    public static let window = 6
    /// The share of the page's height below the page's first line and above its last where running lines are
    /// looked for.
    static let band: CGFloat = 0.15
    /// How far apart, as a share of the page's height, two running lines may stand and still be in the same place.
    /// Two copies of the same line are never further apart than a line's height, so a line in the margin's next row
    /// is not one.
    static let heightTolerance: CGFloat = 0.03
    /// Pages near it that must carry the same line, or the same run of page numbers.
    static let repeats = 2
    /// How much further than the body's lines are from each other a running line stands from the body. Printers set
    /// a running head about 1.3 to 2.5 lines' spacing off; a body line is one spacing from the next.
    static let apartSpacing: CGFloat = 1.2
    /// Further than this from the body a line is clearly in the margin; between `apartSpacing` and this it may be the
    /// body's own heading with a little room below it, and counts only with the page's number in or beside it.
    static let clearSpacing: CGFloat = 1.6
    /// A line at most this much of the body's height is set in smaller type than the body: the printer's, not the
    /// author's. A heading, a label or a speaker's name is set in the body's size or larger.
    static let smallType: CGFloat = 0.9
    /// Words of a line further apart than this many times the line's height stand in columns of their own ("abacus
    /// 101 abbey": guide words with the page number between them).
    static let columnGap: CGFloat = 2

    public init(pages: any PageBook) {
        self.pages = pages
    }

    /// The running lines of a page, as ranges of UTF-16 units of its `PageText.string`, in order.
    public func ranges(onPage page: Int) throws -> [Range<Int>] {
        guard page >= 0, page < pages.pageCount else { return [] }
        guard let own = try lines(onPage: page), !own.isEmpty else { return [] }
        // As many pages as in the middle of the book near its start and end too: a footnote on a few pages near the
        // start is not on most of a window cut short there.
        let low = max(0, min(page - Self.window, pages.pageCount - 1 - 2 * Self.window))
        let high = min(pages.pageCount - 1, low + 2 * Self.window)
        // The pages near it with text on them, those with no line in their bands too. A page that cannot be read
        // is left out: it spoils only itself, not the pages around it.
        var near: [(page: Int, lines: [BandLine])] = []
        for other in low...high where other != page {
            try Task.checkCancellation()
            let found: [BandLine]?
            do { found = try lines(onPage: other) } catch is CancellationError { throw CancellationError() } catch { continue }
            if let found { near.append((other, found)) }
        }
        let label = pages.label(ofPage: page)
        let run = Self.numberRun(page: page, own: own, near: near)
        var running = Set<Int>(), close: [Int] = []
        // The page's lone numbers in a run of the pages near it. A page has one number: lone numbers in two runs (a
        // poem's number above it, the page's number at its foot) leave it unknown which is the page's, and both are
        // read, unless the page's own label says.
        var folios: [Int: Int] = [:]
        for (index, line) in own.enumerated() {
            switch pageNumber(line, page: page, label: label, near: near) {
            case .label: running.insert(index)
            case .run(let offset): folios[index] = offset
            case nil: break
            }
        }
        // The lines found by the page's number in them or beside them.
        var numbered = Set<Int>()
        if Set(folios.values).count == 1 { numbered.formUnion(folios.keys) }
        let folioRows = Set(folios.keys.map { own[$0].row })
        // A line of words with the page's number in it, where the page shows its number again in a row of its own
        // ("Exercise 5" over a foot's "5"), counts only when it follows the spread as a running head does (the
        // number moving from one edge to the other, another title on the other side): a label numbered as the pages
        // are reads the same on every page.
        func numberHolds(_ line: BandLine) -> Bool {
            !folioRows.contains { $0 != line.row } || Self.followsSpread(line, page: page, near: near)
        }
        for (index, line) in own.enumerated() where !running.contains(index) && folios[index] == nil {
            switch repetition(of: line, page: page, run: run, near: near) {
            case .numbered?:
                if numberHolds(line) { numbered.insert(index) }
            case .printers?:
                running.insert(index)
            case .plain?:
                // A line without the page's number counts when it is set apart from the body in its type (smaller,
                // or sideways in the margin) or follows the spread. One in the body's size or larger, the same on
                // both sides ("Dear Anna,", "Ingredients", a table's header, a speaker), may be the body's own, and
                // counts only with the page's number beside it.
                if line.clear, line.scale <= Self.smallType || line.sideways || Self.followsSpread(line, page: page, near: near) {
                    running.insert(index)
                } else {
                    close.append(index)
                }
            case nil:
                break
            }
        }
        // A running line set close to the body, or in the body's type, counts where it carries the page's number, in
        // it or beside it, on two pages near it at least: its copies whose number the text layer lost count with them.
        numbered.formUnion(close.filter {
            Self.numberedNearby(own[$0], page: page, own: own, near: near, run: run) && numberHolds(own[$0])
        })
        // A page has one number, and the printer sets it in smaller type than the body: where a line in smaller type
        // carries it, another row in the body's type or larger that carries it too is the body's own (a sonnet's
        // "VIII" over a foot's "8", a letter dated "May 8" under the head "8 LETTERS"), unless it follows the spread
        // as a running head does ("5 THE HISTORY OF ROME" on left pages, "THE HISTORY OF ROME 5" on right ones, over
        // a foot's small "5"): the body's own lines read the same on both sides.
        let smallRows = Set(numbered.filter { own[$0].scale <= Self.smallType }.map { own[$0].row })
        if !smallRows.isEmpty {
            numbered = numbered.filter {
                own[$0].scale <= Self.smallType || smallRows.contains(own[$0].row)
                    || Self.followsSpread(own[$0], page: page, near: near)
            }
        }
        running.formUnion(numbered)
        // A heading carried on from page to page under the running head ("INDEX TO THE CONSTITUTION—" over
        // "Continued") says so: the repeated line that ends in "continued", with the repeated lines between it and
        // the edge of the page. The print below it (a table's header) is read.
        let carriedOn = close.first { index in
            own[index].top && own[index].words.split(separator: " ").last.map { Self.continuedWords.contains(String($0)) } == true
        }
        if let marker = carriedOn {
            running.insert(marker)
            running.formUnion(close.filter { own[$0].top && own[$0].row < own[marker].row })
        }
        return running.sorted().map { own[$0].range }
    }

    /// The page's text as the voice reads it: the running lines made blanks of the same length, so every place in
    /// it is the same place in the page's text. Nil when the page has no text.
    public func spokenText(ofPage page: Int) throws -> String? {
        guard let text = try pages.text(ofPage: page) else { return nil }
        let found = try ranges(onPage: page)
        return Self.blanking(text.string, found)
    }

    /// `string` with the UTF-16 units of `ranges` made spaces.
    public static func blanking(_ string: String, _ ranges: [Range<Int>]) -> String {
        guard !ranges.isEmpty else { return string }
        var units = Array(string.utf16)
        for range in ranges {
            let clamped = range.clamped(to: 0..<units.count)
            for index in clamped { units[index] = 0x20 }
        }
        return String(decoding: units, as: UTF16.self)
    }

    /// Forgets what was learnt of the pages.
    public func releaseCaches() { bands.removeAll() }

    // MARK: Lines

    /// A line in the top or bottom band of a page.
    struct BandLine: Sendable, Hashable {
        var range: Range<Int>
        var top: Bool
        /// How far the middle of the line is from the middle of the print's first line (at the top) or last line (at
        /// the bottom), and its height, as shares of the page's height: a scan's pages, set a little higher or lower
        /// on each sheet, still have their running heads in one place.
        var middle: CGFloat
        var height: CGFloat
        /// The text in lower case, numbers made "#", marks and extra spaces left out.
        var key: String
        /// The line is a page number alone: its value.
        var number: Int?
        /// The number the line starts or ends with, written in figures ("14 The Old House").
        var edgeNumber: Int?
        /// The numbers in the line, in figures or Roman numerals, in order.
        var figures: [Int] = []
        /// For each of `figures`, it is written in figures with leading zeros to a fixed width ("00021").
        var padded: [Bool] = []
        /// The line is in the page's margin, between its edge and the body's first paragraph, set apart from it.
        var apart = true
        /// The line is in the margin further than `clearSpacing` from the body.
        var clear = true
        /// The row of lines side by side at one height it is in, counted on its page.
        var row = 0
        /// More of its characters are letters than figures: words with a number, not a row of numbers.
        var wordy = true
        /// The line is in the margin's first row, at the edge of the page's print.
        var outer = true
        /// `key` without its numbers.
        var words = ""
        /// The line's height against the body lines' height.
        var scale: CGFloat = 1
        /// The line is set sideways, up or down the page: taller than it is wide, with a few letters at least.
        var sideways = false
        /// The line begins with a letter: not with a mark or a figure, as a footnote begins ("* As in …", "1 Ibid.").
        var leadsWithWord = true

        func isPadded(_ slot: Int) -> Bool { padded.indices.contains(slot) && padded[slot] }
    }

    /// The lines of a page in its bands, read once and kept; nil for a page with no text placed on it.
    func lines(onPage page: Int) throws -> [BandLine]? {
        if let known = bands.value(for: page) { return known }
        let found = Self.bandLines(of: try pages.text(ofPage: page), size: pages.pageSize(page))
        bands.set(found, for: page, cost: 64 + (found ?? []).reduce(0) { $0 + 128 + $1.key.utf8.count + $1.words.utf8.count })
        return found
    }

    static func bandLines(of text: PageText?, size: CGSize) -> [BandLine]? {
        guard let text, size.height > 0, !text.words.isEmpty else { return nil }
        let units = Array(text.string.utf16)
        // Every line with a place on the page: its words and its middle and height, as shares of the page's height.
        var placed: [(words: ArraySlice<PageWord>, middle: CGFloat, height: CGFloat, rect: CGRect)] = []
        var start = 0
        while start < text.words.count {
            var end = start + 1
            while end < text.words.count, text.words[end].line == text.words[start].line { end += 1 }
            let words = text.words[start..<end]
            start = end
            let rect = words.map(\.rect).filter { $0.width > 0 || $0.height > 0 }.reduce(CGRect.null) { $0.union($1) }
            // A line with no place on the page cannot be told from the body.
            guard !rect.isNull else { continue }
            placed.append((words, rect.midY / size.height, rect.height / size.height, rect))
        }
        guard let highest = placed.map(\.middle).min(), let lowest = placed.map(\.middle).max() else { return nil }
        // The bands are measured from the print, not from the page's edge: a page with a wide top margin has its
        // running head lower down.
        func side(_ middle: CGFloat) -> Bool? {
            let top = middle - highest <= band, bottom = lowest - middle <= band
            guard top || bottom else { return nil }
            return top && bottom ? middle - highest <= lowest - middle : top
        }
        // The body: the lines between the bands, or every line on a page that has none there.
        let between = placed.filter { side($0.middle) == nil }
        let body = between.isEmpty ? placed : between
        let bodyHeight = median(body.map(\.height)) ?? 0
        let steps = zip(between, between.dropFirst()).map { abs($1.middle - $0.middle) }.filter { $0 > bodyHeight / 4 }
        // Too few lines between the bands to tell (a short page, the end of a chapter, its lines in the bands with the
        // running head, a slide): the gaps between rows of print about as small as the smallest, the body's lines,
        // and never more than one and a half lines' height, so a slide's few lines far apart are not taken for its
        // spacing.
        let spacing: CGFloat
        if steps.count >= 3 {
            spacing = median(steps) ?? 0
        } else {
            let middles = placed.map(\.middle).sorted()
            let gaps = zip(middles, middles.dropFirst()).map { $1 - $0 }.filter { $0 > bodyHeight / 4 }
            let smallest = gaps.min() ?? .infinity
            let lines = gaps.filter { $0 <= smallest * 1.15 }
            spacing = min(lines.count >= 2 ? median(lines) ?? 0 : smallest, bodyHeight * 1.5)
        }

        // The margin's print: the rows of print from the page's edge inwards up to the body, which begins with the
        // first two rows at the body's spacing or closer (a paragraph), or past the band. Lines side by side at one
        // height (a page number beside its running head) are one row. A page whose print runs on from the edge at
        // the body's spacing has no margin, nor does a heading lower down with body lines above it.
        let order = placed.indices.sorted { placed[$0].middle < placed[$1].middle }
        var rows: [[Int]] = []
        for index in order {
            if let row = rows.last, let previous = row.last,
               placed[index].middle - placed[previous].middle < max(placed[index].height, placed[previous].height) / 2 {
                rows[rows.count - 1].append(index)
            } else {
                rows.append([index])
            }
        }
        let close = spacing * apartSpacing
        var rowOf: [Int: Int] = [:]
        for (number, row) in rows.enumerated() { for index in row { rowOf[index] = number } }
        // Each margin line and how far its row stands from the body's first row.
        var margin: [Int: CGFloat] = [:]
        var edge = Set<Int>()
        for top in [true, false] {
            let walk = top ? rows : rows.reversed()
            for (step, row) in walk.enumerated() {
                // The body begins at a row past the band (after a wide gap, or the walk would have stopped) or at a
                // row with the next one close by; print that runs out before it is no margin.
                let next = walk.indices.contains(step + 1) ? walk[step + 1] : nil
                if side(placed[row[0]].middle) != top
                    || next.map({ abs(placed[$0[0]].middle - placed[row[0]].middle) <= close }) == true {
                    for outer in walk[..<step] {
                        for index in outer { margin[index] = abs(placed[row[0]].middle - placed[outer[0]].middle) }
                    }
                    if step > 0 { edge.formUnion(walk[0]) }
                    break
                }
                if next == nil { break }
            }
        }

        var result: [BandLine] = []
        for (index, line) in placed.enumerated() {
            guard let top = side(line.middle) else { continue }
            func bandLine(_ words: ArraySlice<PageWord>) -> BandLine? {
                guard let first = words.first?.range.lowerBound, let last = words.last?.range.upperBound,
                      first < last, last <= units.count else { return nil }
                let text = String(decoding: units[first..<last], as: UTF16.self)
                let tokens = Self.tokens(of: text)
                guard !tokens.isEmpty else { return nil }
                let characters = tokens.joined()
                let digits = characters.filter { $0.isASCII && $0.isNumber }.count
                // A line set sideways stands in the side margin beside the body, not above or below it: it is apart
                // from the body however high it stands.
                let sideways = characters.count >= 4 && line.rect.height > line.rect.width * 1.5
                return BandLine(range: first..<last, top: top, middle: top ? line.middle - highest : lowest - line.middle,
                                height: line.height,
                                key: key(of: tokens), number: pageNumber(in: tokens), edgeNumber: edgeNumber(in: tokens),
                                figures: tokens.compactMap(number),
                                padded: tokens.filter { number($0) != nil }
                                    .map { $0.count > 1 && $0.hasPrefix("0") && figures($0) != nil },
                                apart: sideways || margin[index] != nil,
                                clear: sideways || (margin[index] ?? 0) > spacing * clearSpacing, row: rowOf[index] ?? 0,
                                wordy: characters.count - digits > digits, outer: edge.contains(index),
                                words: tokens.filter { number($0) == nil }.joined(separator: " "),
                                scale: bodyHeight > 0 ? line.height / bodyHeight : 1, sideways: sideways,
                                leadsWithWord: text.first { !$0.isWhitespace }?.isLetter == true)
            }
            guard let whole = bandLine(line.words) else { continue }
            result.append(whole)
            // A page number in a column of its own between other print at the edge of the page's print ("abacus
            // 101 abbey", guide words with the page's number between them) is a line of its own too, in the same row.
            // A number in the first or last column is not: a line's number beside it, or a figure ending a row.
            guard whole.outer else { continue }
            let words = Array(line.words)
            var cuts = [0]
            for index in words.indices.dropFirst()
            where words[index].rect.minX - words[index - 1].rect.maxX > line.rect.height * columnGap {
                cuts.append(index)
            }
            let columns = zip(cuts, cuts.dropFirst() + [words.count]).map { line.words.startIndex + $0..<line.words.startIndex + $1 }
            for column in columns.dropFirst().dropLast() {
                if let found = bandLine(line.words[column]), found.number != nil { result.append(found) }
            }
        }
        return result
    }

    private static func median(_ values: [CGFloat]) -> CGFloat? {
        values.isEmpty ? nil : values.sorted()[values.count / 2]
    }

    /// How far the page numbers of the pages near a page are from their pages' indices, when most pages that carry a
    /// page number, two at least, agree on it: a number alone, or one that starts or ends a line at the edge of the
    /// print ("14 The Old House"), so a heading below it numbered on in a run of its own (a letter's date) is not
    /// taken for the page's number.
    static func numberRun(page: Int, own: [BandLine], near: [(page: Int, lines: [BandLine])]) -> Int? {
        var pagesAt: [Int: Int] = [:]
        for (other, lines) in [(page, own)] + near {
            let numbers = lines.compactMap { $0.number ?? ($0.apart && $0.outer ? $0.edgeNumber : nil) }
            for offset in Set(numbers.map { $0 - other }) { pagesAt[offset, default: 0] += 1 }
        }
        guard let best = pagesAt.max(by: { $0.value < $1.value || ($0.value == $1.value && $0.key > $1.key) }),
              best.value >= repeats else { return nil }
        return best.key
    }

    /// How a line repeats as a running line does: `printers`, a line at the foot found to be the printer's own,
    /// counts as it is.
    enum Repetition { case plain, numbered, printers }

    /// The line is a running line repeated on the pages near it: `.numbered` when its figures are the page's number,
    /// `.plain` when it has none or they stay the same, `.printers` for the printer's line at the foot; nil when it is
    /// not one.
    private func repetition(of line: BandLine, page: Int, run: Int?, near: [(page: Int, lines: [BandLine])]) -> Repetition? {
        guard line.apart else { return nil }
        // The line on the pages near it, and the pages with a line in the margin in its place: of all of them, and of
        // those on the same side of the spread (left or right) as its page.
        var copies: [(page: Int, line: BandLine)] = [(page, line)]
        var filled = 0, sidePages = 0, sideFilled = 0
        for other in near {
            if let copy = other.lines.first(where: { Self.alike(line, $0) }) { copies.append((other.page, copy)) }
            let taken = other.lines.contains(where: { $0.apart && Self.samePlace(line, $0) })
            if taken { filled += 1 }
            if (other.page - page) % 2 == 0 {
                sidePages += 1
                if taken { sideFilled += 1 }
            }
        }
        // A running line in its place on most pages near it, or on most of its own side: a running head runs through
        // the book page after page, or right page after right page, while a heading or a refrain opens or ends a few
        // pages only.
        guard filled * 2 > near.count || sideFilled * 2 > sidePages else { return nil }
        // With the page's number in it, on two pages at least (a chapter's head on its two right pages); without, the
        // same line on two pages near it besides this one.
        if !line.figures.isEmpty, Self.carriesPageNumbers(copies, run: run) { return .numbered }
        guard copies.count > Self.repeats else { return nil }
        guard !line.figures.isEmpty else { return .plain }
        let fixed = copies.allSatisfy { $0.line.figures == line.figures }
        // Figures that stay the same on every copy of a running head, at the edge of the print, are words of its title
        // ("Chapter 3", "Vol. 12 (2024)"). Further in such a line is a table's header; a line mostly of figures is a
        // row of a table.
        if line.top { return line.outer && line.wordy && fixed ? .plain : nil }
        // At the foot, separates a printer's line from a footnote or a table row.
        let small = copies.filter { $0.line.scale <= Self.smallType }.count * 2 > copies.count
        guard line.outer, line.clear, line.leadsWithWord, small, (copies.count - 1) * 2 > near.count else { return nil }
        if line.wordy, fixed { return .printers }
        return run != nil && Self.isCode(copies) && Self.countsSheets(copies) ? .printers : nil
    }

    /// The copies of a line are a printer's code line ("VerDate Aug 31 2005 … Frm 00010 Fmt 7601 Sfmt 7601"): mostly
    /// figures, not words, and three figures at least stand the same in their places on every copy, its first figure
    /// among them. A footnote begins with its own number, and one citing a source by its numbers ("Laws of 1999, ch.
    /// 12, sec. 3, item 24.") is words with a few figures.
    static func isCode(_ copies: [(page: Int, line: BandLine)]) -> Bool {
        guard let first = copies.first?.line.figures, !first.isEmpty,
              copies.allSatisfy({ !$0.line.wordy && $0.line.figures.count == first.count }) else { return false }
        let same = first.indices.filter { slot in copies.allSatisfy { $0.line.figures[slot] == first[slot] } }
        return same.count >= 3 && same.first == 0
    }

    /// Most copies of a line carry their own page's number in one run of its own, written to a fixed width with leading
    /// zeros ("Frm 00021"): a printer's line counts every sheet. Figures that move unevenly (a footnote's cite, a
    /// timetable's times) fall in one run with the pages on a few copies only, by chance. The line's other figures may
    /// change at a book's edges ("Fmt 5904" in the front matter, "Fmt 7601" after it).
    static func countsSheets(_ copies: [(page: Int, line: BandLine)]) -> Bool {
        var counts: [Int: Int] = [:]
        for copy in copies {
            let figures = copy.line.figures
            for offset in Set(figures.indices.filter { copy.line.isPadded($0) }.map { figures[$0] - copy.page }) {
                counts[offset, default: 0] += 1
            }
        }
        return counts.values.contains { $0 * 2 > copies.count }
    }

    /// The line's words stand in its place on pages near it with their page's number, in the line or beside it in
    /// its row, on two pages at least: the line is that running head, its own number lost or never printed there.
    static func numberedNearby(_ line: BandLine, page: Int, own: [BandLine], near: [(page: Int, lines: [BandLine])],
                               run: Int?) -> Bool {
        guard !line.words.isEmpty else { return false }
        var copies: [(page: Int, line: BandLine)] = []
        for (other, lines) in [(page, own)] + near {
            guard var copy = lines.first(where: { $0.apart && $0.words == line.words && samePlace(line, $0, exactly: true) }) else { continue }
            copy.figures += lines.filter { $0.row == copy.row && $0.range != copy.range }.compactMap(\.number)
            copies.append((other, copy))
        }
        return carriesPageNumbers(copies, run: run)
    }

    /// At least two copies of a line carry their own page's number, in the same run: the run of the pages' lone page
    /// numbers where there is one. A copy whose number the text layer misread by one digit counts, beside one read
    /// right; the line's other figures stay the same, so a footnote numbered on whose page reference moves is not one.
    static func carriesPageNumbers(_ copies: [(page: Int, line: BandLine)], run: Int?) -> Bool {
        let offsets = run.map { [$0] } ?? Array(Set(copies.flatMap { copy in copy.line.figures.map { $0 - copy.page } })).sorted()
        for offset in offsets {
            guard let reference = copies.first(where: { $0.line.figures.contains($0.page + offset) }) else { continue }
            // Each place in the line where the number stands: the same figure may stand elsewhere in it too ("Dec 10 …
            // Frm 00010").
            for slot in reference.line.figures.indices where reference.line.figures[slot] == reference.page + offset {
                var rest = reference.line.figures
                rest.remove(at: slot)
                var values = Set<Int>()
                for copy in copies {
                    // The page's number as printed first, then one misread: a fixed figure one digit away from it (a
                    // page range's "101" in a head beside its page's "102") is not taken for it.
                    let figures = copy.line.figures, number = copy.page + offset
                    let candidates = figures.indices.filter { figures[$0] == number }
                        + figures.indices.filter { figures[$0] != number && readsAs(figures[$0], number) }
                    for found in candidates {
                        var others = figures
                        others.remove(at: found)
                        if others == rest {
                            values.insert(figures[found])
                            break
                        }
                    }
                }
                // Different values, so a figure that stays the same (a total of 1000 beside a page 1001) is not taken.
                if values.count >= repeats { return true }
            }
        }
        return false
    }

    /// `figure` is `number`, or `number` with one digit misread, left out or added, in numbers of three digits or more.
    static func readsAs(_ figure: Int, _ number: Int) -> Bool {
        if figure == number { return true }
        let one = Array(String(figure)), other = Array(String(number))
        guard max(one.count, other.count) >= 3, abs(one.count - other.count) <= 1 else { return false }
        if one.count == other.count { return zip(one, other).filter { $0 != $1 }.count == 1 }
        let (long, short) = one.count > other.count ? (one, other) : (other, one)
        return long.indices.contains { var cut = long; cut.remove(at: $0); return cut == short }
    }

    /// Two lines stand in the same place on their pages, in the same size; `exactly`, within a line's height. Lines
    /// set sideways stand in the side margin beside the print, wherever its first and last lines are: on a page with
    /// little print on it they are measured from its other edge.
    static func samePlace(_ one: BandLine, _ other: BandLine, exactly: Bool = false) -> Bool {
        let tolerance = exactly ? min(heightTolerance, max(one.height, other.height)) : heightTolerance
        guard one.sideways && other.sideways || one.top == other.top && abs(one.middle - other.middle) <= tolerance else {
            return false
        }
        guard one.height > 0, other.height > 0 else { return true }
        let ratio = one.height / other.height
        return ratio > 0.6 && ratio < 1 / 0.6
    }

    /// Two lines say the same, with their numbers taken as alike, in the same place and size.
    static func alike(_ one: BandLine, _ other: BandLine) -> Bool {
        one.key == other.key && one.figures.count == other.figures.count && samePlace(one, other, exactly: true)
    }

    /// How a lone number is the page's number.
    enum PageNumber: Equatable {
        /// The page's own label.
        case label
        /// In a run of the pages near it: the number less the page's index.
        case run(Int)
    }

    private func pageNumber(_ line: BandLine, page: Int, label: String?, near: [(page: Int, lines: [BandLine])]) -> PageNumber? {
        guard line.apart, let number = line.number else { return nil }
        if let label, Self.number(label.lowercased()) == number { return .label }
        let offset = number - page
        // Two pages in the same run, so one number found by chance ("Chapter 3" two pages before a "5") is not enough.
        let needed = min(Self.repeats, near.count)
        guard needed > 0 else { return nil }
        var agreeing = 0
        for other in near where other.lines.contains(where: { ($0.number ?? $0.edgeNumber).map { $0 - other.page == offset } ?? false }) {
            agreeing += 1
            if agreeing >= needed { return .run(offset) }
        }
        return nil
    }

    /// The line stands in its place on pages near it on its own side of the spread (left or right pages) and never on
    /// the other side: a running head set on one side only, or with another title or its number at the other edge
    /// on the other side.
    static func followsSpread(_ line: BandLine, page: Int, near: [(page: Int, lines: [BandLine])]) -> Bool {
        var ownSide = false
        for other in near where other.lines.contains(where: { alike(line, $0) }) {
            if (other.page - page) % 2 != 0 { return false }
            ownSide = true
        }
        return ownSide
    }

    // MARK: Words

    /// The words and numbers of a line, in lower case, without marks.
    static func tokens(of line: String) -> [String] {
        line.lowercased().split { !($0.isLetter || $0.isNumber) }.map(String.init)
    }

    static func key(of tokens: [String]) -> String {
        tokens.map { number($0) != nil ? "#" : $0 }.joined(separator: " ")
    }

    /// Words that may stand before a page number: "Page 12", "p. 12", "Сторінка 12", "Seite 12".
    static let pageWords: Set<String> = ["page", "pages", "p", "pg", "pp", "стр", "страница", "с", "сторінка", "ст",
                                         "seite", "s", "página", "pagina", "pág", "pag", "strona", "str", "side", "sida", "sivu"]
    /// Words that end a heading carried on from an earlier page: "INDEX—Continued", "Table 3 (cont.)", "(продовження)".
    static let continuedWords: Set<String> = ["continued", "cont", "contd", "продолжение", "продовження", "fortsetzung",
                                              "fortgesetzt", "continuación", "continuação", "continua"]
    /// Words between a page number and the count of pages: "12 of 300", "12 з 300".
    static let ofWords: Set<String> = ["of", "из", "з", "із", "von", "de", "di", "sur", "z", "av", "af"]

    /// The value of a line that is a page number alone: "12", "- 12 -", "Page 12", "Page 12 of 300", "12 / 300", "xiv".
    static func pageNumber(in tokens: [String]) -> Int? {
        var rest = tokens
        while let first = rest.first, pageWords.contains(first) { rest.removeFirst() }
        guard let first = rest.first, let value = number(first) else { return nil }
        switch rest.count {
        case 1: return value
        case 2: return Int(rest[1]) != nil ? value : nil
        case 3: return ofWords.contains(rest[1]) && Int(rest[2]) != nil ? value : nil
        default: return nil
        }
    }

    /// The number in figures that starts or ends a line of words.
    static func edgeNumber(in tokens: [String]) -> Int? {
        guard tokens.count > 1 else { return nil }
        return Self.figures(tokens[0]) ?? Self.figures(tokens[tokens.count - 1])
    }

    /// A number in figures of up to five digits, or in Roman numerals.
    static func number(_ token: String) -> Int? {
        figures(token) ?? roman(token)
    }

    static func figures(_ token: String) -> Int? {
        guard !token.isEmpty, token.count <= 5, token.allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }
        return Int(token)
    }

    /// The value of a Roman numeral written as printers do ("xiv", "MCM"); nil for any other word.
    static func roman(_ token: String) -> Int? {
        let values: [Character: Int] = ["i": 1, "v": 5, "x": 10, "l": 50, "c": 100, "d": 500, "m": 1000]
        let token = token.lowercased()
        guard !token.isEmpty, token.count <= 12, token.allSatisfy({ values[$0] != nil }) else { return nil }
        var total = 0
        let digits = token.map { values[$0]! }
        for (index, value) in digits.enumerated() {
            if index + 1 < digits.count, value < digits[index + 1] { total -= value } else { total += value }
        }
        // Only the one way of writing each number: "iiii" and "ic" are words, not numerals.
        guard total > 0, total < 4000, canonicalRoman(total) == token else { return nil }
        return total
    }

    private static func canonicalRoman(_ value: Int) -> String {
        let table: [(Int, String)] = [(1000, "m"), (900, "cm"), (500, "d"), (400, "cd"), (100, "c"), (90, "xc"), (50, "l"),
                                      (40, "xl"), (10, "x"), (9, "ix"), (5, "v"), (4, "iv"), (1, "i")]
        var left = value, result = ""
        for (amount, letters) in table {
            while left >= amount { result += letters; left -= amount }
        }
        return result
    }
}
