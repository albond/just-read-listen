import Formats
import Foundation
import ReaderCore

// MARK: Text alignment

/// Where each character of one text stands in another that differs from it in a few places: the text of a file read by
/// one parser generation and by the next. The equal stretches of the two are found by walking both and,
/// at a difference, looking ahead in both for the nearest place they agree again for `grain` characters.
public struct TextAlignment: Sendable {
    /// A stretch equal in both texts: where it starts in each, and its length.
    struct Run: Sendable, Equatable {
        var old: Int
        var new: Int
        var length: Int
    }

    let runs: [Run]
    public let oldLength: Int
    public let newLength: Int
    /// Some of the old text could not be matched at all (a change longer than the look-ahead); it maps nowhere.
    public let complete: Bool

    /// How many characters in a row must agree to take up the two texts again.
    static let grain = 12
    /// How far ahead a difference is looked past, in each text; a second, wider look follows a miss.
    static let reach = 4096
    static let wideReach = 65536
    /// How many characters on, in the two texts together, a difference is first looked past pair by pair.
    static let nearReach = 96

    public init(old: [UInt16], new: [UInt16]) {
        oldLength = old.count
        newLength = new.count
        var runs: [Run] = []
        var i = 0, j = 0
        var complete = true
        while i < old.count, j < new.count {
            let fromI = i, fromJ = j
            while i < old.count, j < new.count, old[i] == new[j] { i += 1; j += 1 }
            if i > fromI { runs.append(Run(old: fromI, new: fromJ, length: i - fromI)) }
            guard i < old.count, j < new.count else { break }
            if let step = Self.resync(old, new, i, j, reach: Self.reach) ?? Self.resync(old, new, i, j, reach: Self.wideReach) {
                i += step.old
                j += step.new
                continue
            }
            // The rest agrees, if at all, only at its very end.
            var tail = 0
            while tail < old.count - i, tail < new.count - j, old[old.count - 1 - tail] == new[new.count - 1 - tail] { tail += 1 }
            if tail > 0 { runs.append(Run(old: old.count - tail, new: new.count - tail, length: tail)) }
            complete = tail == old.count - i
            break
        }
        self.runs = runs
        self.complete = complete
    }

    /// The nearest place past `i` and `j` where the texts agree for `grain` characters (or to the end of both), by
    /// the fewest characters passed over in the two together.
    private static func resync(_ a: [UInt16], _ b: [UInt16], _ i: Int, _ j: Int, reach: Int) -> (old: Int, new: Int)? {
        let grain = min(Self.grain, a.count - i, b.count - j)
        // Close to the end: the shortest stretch that ends both texts.
        if grain < Self.grain {
            var tail = 0
            while tail < a.count - i, tail < b.count - j, a[a.count - 1 - tail] == b[b.count - 1 - tail] { tail += 1 }
            return tail > 0 ? (a.count - tail - i, b.count - tail - j) : nil
        }
        func agree(_ x: Int, _ y: Int) -> Bool {
            guard a[x] == b[y] else { return false }
            for step in 1..<grain where a[x + step] != b[y + step] { return false }
            return true
        }
        // Most changes are a few characters ("[^12]" for "12"): the pairs a few characters on, fewest first.
        let near = min(Self.nearReach, reach)
        for total in 1...near {
            for passed in 0...total {
                let x = i + passed, y = j + total - passed
                if x + grain <= a.count, y + grain <= b.count, agree(x, y) { return (passed, total - passed) }
            }
        }
        func key(_ text: [UInt16], _ at: Int) -> UInt64 {
            var hash: UInt64 = 1469598103934665603
            for index in at..<(at + grain) { hash = (hash ^ UInt64(text[index])) &* 1099511628211 }
            return hash
        }
        let newEnd = min(b.count - grain, j + reach)
        guard newEnd >= j else { return nil }
        var first: [UInt64: [Int]] = [:]
        first.reserveCapacity(newEnd - j + 1)
        for at in j...newEnd { first[key(b, at), default: []].append(at) }
        var best: (old: Int, new: Int)?
        let oldEnd = min(a.count - grain, i + reach)
        guard oldEnd >= i else { return nil }
        for at in i...oldEnd {
            let passed = at - i
            if let best, passed >= best.old + best.new { break }
            guard let candidates = first[key(a, at)] else { continue }
            for candidate in candidates {
                let total = passed + candidate - j
                if let best, total >= best.old + best.new { break }
                guard a[at..<(at + grain)] == b[candidate..<(candidate + grain)] else { continue }
                best = (passed, candidate - j)
                break
            }
        }
        return best
    }

    /// The run that holds an old offset, or the last run before it.
    private func runIndex(_ offset: Int) -> Int? {
        var low = 0, high = runs.count - 1, found: Int?
        while low <= high {
            let middle = (low + high) / 2
            if runs[middle].old <= offset { found = middle; low = middle + 1 } else { high = middle - 1 }
        }
        return found
    }

    /// The new offset of an old character, when it is still there.
    public func kept(_ offset: Int) -> Int? {
        guard let index = runIndex(offset) else { return nil }
        let run = runs[index]
        return offset < run.old + run.length ? run.new + offset - run.old : nil
    }

    /// Where the new text stands at an old offset: the character itself when kept; else the start of what replaced
    /// the changed stretch it is in (`before: true`) or its end (`before: false`). Nil past a part that was not matched.
    public func place(_ offset: Int, before: Bool) -> Int? {
        if let kept = kept(offset) { return kept }
        let index = runIndex(offset)
        let previousEnd = index.map { runs[$0].new + runs[$0].length } ?? 0
        let nextIndex = (index ?? -1) + 1
        if nextIndex < runs.count { return before ? previousEnd : runs[nextIndex].new }
        // After the last run: the change runs to the end of both texts, unless part of the old text was not matched.
        guard complete || offset >= oldLength else { return nil }
        return before ? previousEnd : newLength
    }
}

// MARK: A book's text

/// The text of a file as one run of UTF-16 units, chapter after chapter and block after block, and where each chapter
/// and block starts in it.
public struct FileText: Sendable {
    /// One block: its chapter, its number there, where it starts in `units` and its length (0 for a picture).
    struct Piece: Sendable {
        var chapter: Int
        var block: Int
        var start: Int
        var length: Int
    }

    public private(set) var units: [UInt16] = []
    /// Where each chapter starts in `units`.
    public private(set) var chapterStarts: [Int] = []
    /// Every block of the book in order.
    private(set) var pieces: [Piece] = []
    /// Where each chapter's blocks start in `pieces`.
    private(set) var firstPiece: [Int] = []

    public init(_ content: any BookContent) {
        for chapter in content.chapters.indices {
            let blocks = (try? content.blocks(inChapter: chapter)) ?? []
            chapterStarts.append(units.count)
            firstPiece.append(pieces.count)
            for (index, block) in blocks.enumerated() {
                let text = Array(block.plainText.utf16)
                pieces.append(Piece(chapter: chapter, block: index, start: units.count, length: text.count))
                units += text
            }
        }
    }

    public var chapterCount: Int { chapterStarts.count }

    func blockCount(_ chapter: Int) -> Int {
        guard firstPiece.indices.contains(chapter) else { return 0 }
        return (chapter + 1 < firstPiece.count ? firstPiece[chapter + 1] : pieces.count) - firstPiece[chapter]
    }

    func piece(_ chapter: Int, _ block: Int) -> Piece? {
        guard block >= 0, block < blockCount(chapter) else { return nil }
        return pieces[firstPiece[chapter] + block]
    }

    /// The offset in the whole text of a place in a chapter; a block that is not there counts by the place's share of
    /// the chapter.
    func offset(of place: ReadingPosition) -> Int {
        guard !chapterStarts.isEmpty else { return 0 }
        let chapter = min(max(place.chapter, 0), chapterStarts.count - 1)
        if let piece = piece(chapter, place.block) { return piece.start + min(max(place.offset ?? 0, 0), piece.length) }
        let end = chapter + 1 < chapterStarts.count ? chapterStarts[chapter + 1] : units.count
        return chapterStarts[chapter] + Int(min(max(place.fractionInChapter, 0), 1) * Double(end - chapterStarts[chapter]))
    }

    /// For a place at the start of a block: which of the blocks starting at that offset it is (pictures and chapters
    /// without text take no room, so several blocks may start at one offset). Nil for a place inside a block's text.
    func rank(of place: ReadingPosition) -> Int? {
        guard !chapterStarts.isEmpty, (place.offset ?? 0) == 0 else { return nil }
        let chapter = min(max(place.chapter, 0), chapterStarts.count - 1)
        guard let piece = piece(chapter, place.block) else { return nil }
        let index = firstPiece[chapter] + place.block
        var rank = 0
        while index - rank - 1 >= 0, pieces[index - rank - 1].start == piece.start { rank += 1 }
        return rank
    }

    /// The chapter, block and offset a character of the whole text stands in: the block with text that holds it, the
    /// end of the last block with text for the very end. With `rank`, the block of that rank among those starting at
    /// the offset (the last of them when there are fewer).
    func place(of offset: Int, rank: Int? = nil) -> (chapter: Int, block: Int, offset: Int) {
        guard !pieces.isEmpty else { return (0, 0, 0) }
        // The first piece starting past the offset; the ones before it start at or before it.
        var low = 0, high = pieces.count
        while low < high {
            let middle = (low + high) / 2
            if pieces[middle].start > offset { high = middle } else { low = middle + 1 }
        }
        if let rank {
            var first = low
            while first > 0, pieces[first - 1].start == offset { first -= 1 }
            if first < low {
                let piece = pieces[min(first + rank, low - 1)]
                return (piece.chapter, piece.block, 0)
            }
        }
        // Blocks with text follow each other without a gap: the last one starting at or before the offset holds it.
        var index = max(low - 1, 0)
        while index > 0, pieces[index].length == 0 { index -= 1 }
        let piece = pieces[index]
        return (piece.chapter, piece.block, min(max(offset - piece.start, 0), piece.length))
    }

    /// The chapter of the given rank among those starting at `offset`.
    func chapter(startingAt offset: Int, rank: Int) -> Int? {
        var low = 0, high = chapterStarts.count
        while low < high {
            let middle = (low + high) / 2
            if chapterStarts[middle] < offset { low = middle + 1 } else { high = middle }
        }
        guard low < chapterStarts.count, chapterStarts[low] == offset else { return nil }
        var last = low
        while last + 1 < chapterStarts.count, chapterStarts[last + 1] == offset { last += 1 }
        return min(low + rank, last)
    }

    /// Of the chapters starting where chapter `index` does, which one it is.
    func chapterRank(_ index: Int) -> Int {
        var rank = 0
        while index - rank - 1 >= 0, chapterStarts[index - rank - 1] == chapterStarts[index] { rank += 1 }
        return rank
    }

    /// Where the block of a place starts, when the file has that block.
    func blockStart(of place: ReadingPosition) -> Int? {
        guard chapterStarts.indices.contains(place.chapter) else { return nil }
        return piece(place.chapter, place.block)?.start
    }

    /// The text from `from` to `to`.
    func text(_ from: Int, _ to: Int) -> String {
        guard from < to, from >= 0, to <= units.count else { return "" }
        return String(utf16CodeUnits: Array(units[from..<to]), count: to - from)
    }

    /// The end of the block with text that holds the character at `offset`.
    func blockEnd(at offset: Int) -> Int {
        let place = place(of: offset)
        guard let piece = piece(place.chapter, place.block) else { return offset }
        return piece.start + piece.length
    }
}

// MARK: The generation switch

/// What moving a file to another parser generation does to what is stored with it, worked out before anything changes.
public struct GenerationPlan: Sendable {
    /// The places (reading place and bookmarks), in the file's own chapter numbers, in the order given.
    public var places: [ReadingPosition]
    public var highlights: [Highlight]
    public var titles: [Int: String]
    public var hiddenLeading: Int
    public var hiddenTrailing: Int
    public var chapterCount: Int
    public var automatic: Bool
    /// What was found again, for the report.
    public var report: Report

    public struct Report: Sendable, Equatable {
        /// Highlights on the same words; on words the generation writes otherwise ("[^1]" is "1" now); cut at the end
        /// of a paragraph the new reading splits; not found at all.
        public var same = 0
        public var changed = 0
        public var clipped = 0
        public var lost = 0
        /// Places that stand on the same character, and those moved to the nearest one kept.
        public var placesExact = 0
        public var placesNear = 0
        /// Chapter titles and hidden chapter ranges that could not be moved exactly.
        public var titlesLost = 0
        public var hiddenLost = 0
        /// The whole old text was matched with the new.
        public var aligned = true

        public init() {}

        /// Nothing of the file is lost: it may move.
        public var safe: Bool { lost == 0 && titlesLost == 0 && hiddenLost == 0 }
    }
}

/// How `LibraryStore.switchGeneration` ended.
public enum GenerationSwitchResult: Equatable, Sendable {
    /// The file reads with the new generation now, and everything stored with it moved along.
    case switched
    /// The release writes generation 0 (`ParserGeneration.writtenByThisRelease`): nothing was done.
    case off
    /// The file is read with that generation already, or it is a book of pages, which no generation changes.
    case nothingToDo
    /// Something stored with the file could not be found again; the file stays as it was.
    case stayed(GenerationPlan.Report)
    /// The file could not be read, or no confirmed copy of the library could be kept first; nothing changed.
    case failed
}

extension LibraryStore {
    /// Moves places, bookmarks, highlights, chapter titles and hidden chapters of a file from the way `old` reads it to
    /// the way `new` does, by the text the two have in common. The plan's report says whether anything was lost; a
    /// caller that finds it not `safe` leaves the file as it is.
    public nonisolated static func generationPlan(old: any BookContent, new: any BookContent, places: [ReadingPosition],
                                                  highlights: [Highlight], titles: [Int: String], hiddenLeading: Int,
                                                  hiddenTrailing: Int) -> GenerationPlan {
        let before = FileText(old), after = FileText(new)
        let alignment = TextAlignment(old: before.units, new: after.units)
        var report = GenerationPlan.Report()
        report.aligned = alignment.complete
        let moved = places.map { relocate($0, from: before, to: after, alignment: alignment, in: new, report: &report) }
        var marks: [Highlight] = []
        for highlight in highlights {
            if let found = relocate(highlight, from: before, to: after, alignment: alignment, in: new, report: &report) {
                marks.append(found)
            } else {
                report.lost += 1
                marks.append(highlight)
            }
        }
        // Chapter titles the reader gave, and hidden chapters, by the character their chapter starts with.
        func newChapter(_ old: Int) -> Int? {
            if old >= before.chapterCount { return old == before.chapterCount ? after.chapterCount : nil }
            let start = before.chapterStarts[old]
            guard let at = start == before.units.count ? after.units.count : alignment.kept(start) else { return nil }
            return after.chapter(startingAt: at, rank: before.chapterRank(old))
        }
        var newTitles: [Int: String] = [:]
        for (chapter, title) in titles {
            if let found = newChapter(chapter), newTitles[found] == nil { newTitles[found] = title } else { report.titlesLost += 1 }
        }
        var leading = 0, trailing = 0
        if hiddenLeading > 0 {
            if let found = newChapter(min(hiddenLeading, before.chapterCount)) { leading = found } else { report.hiddenLost += 1 }
        }
        if hiddenTrailing > 0 {
            if let found = newChapter(max(before.chapterCount - hiddenTrailing, 0)) { trailing = after.chapterCount - found } else { report.hiddenLost += 1 }
        }
        return GenerationPlan(places: moved, highlights: marks, titles: newTitles, hiddenLeading: leading, hiddenTrailing: trailing,
                              chapterCount: new.chapters.count, automatic: new.chapters.contains { $0.automatic }, report: report)
    }

    /// Highlights of a file moved from the way `old` reads it to the way `new` does: the start and the
    /// end are carried by the text the two have in common, so the length follows the new text; a passage the new
    /// reading splits across paragraphs is cut at the end of its first one and keeps its full words. Nil when any
    /// highlight is not found again: the file must then stay as it is read.
    public nonisolated static func relocate(highlights: [Highlight], from old: any BookContent, to new: any BookContent) -> [Highlight]? {
        let plan = generationPlan(old: old, new: new, places: [], highlights: highlights, titles: [:], hiddenLeading: 0, hiddenTrailing: 0)
        return plan.report.lost == 0 ? plan.highlights : nil
    }

    private nonisolated static func relocate(_ place: ReadingPosition, from before: FileText, to after: FileText,
                                             alignment: TextAlignment, in new: any BookContent,
                                             report: inout GenerationPlan.Report) -> ReadingPosition {
        guard !after.units.isEmpty || after.chapterCount > 0 else { return place }
        var offset = before.offset(of: place)
        // A place whose block no longer begins with its words (the file changed since): where the old reading has
        // them, nearest its place, as the reader would find it.
        if !place.snippet.isEmpty, let start = before.blockStart(of: place),
           !before.text(start, min(start + place.snippet.utf16.count, before.units.count)).elementsEqual(place.snippet),
           let found = search(place.snippet, in: before, near: start) {
            offset = min(found.lowerBound + max(place.offset ?? 0, 0), before.blockEnd(at: found.lowerBound))
        }
        let target: Int
        if let kept = offset == before.units.count ? after.units.count : alignment.kept(offset) {
            target = kept
            report.placesExact += 1
        } else {
            target = alignment.place(offset, before: false)
                ?? Int(Double(offset) / Double(max(before.units.count, 1)) * Double(after.units.count))
            report.placesNear += 1
        }
        let at = after.place(of: min(target, after.units.count), rank: before.rank(of: place))
        // Where the reading did not change, the place stays exactly as saved.
        if at.chapter == place.chapter, at.block == place.block, at.offset == (place.offset ?? 0),
           new.chapters.indices.contains(at.chapter), new.chapters[at.chapter].title == place.chapterTitle || place.chapterTitle.isEmpty {
            return place
        }
        var result = place
        result.chapter = at.chapter
        result.block = at.block
        result.offset = place.offset == nil && at.offset == 0 ? nil : at.offset
        result.char = nil
        if let blocks = try? new.blocks(inChapter: at.chapter), blocks.indices.contains(at.block) {
            let words = blocks[at.block].plainText
            if !place.snippet.isEmpty, !words.hasPrefix(place.snippet) { result.snippet = String(words.prefix(place.snippet.count)) }
            if place.char != nil {
                result.char = ChapterText.anchor(chapter: at.chapter, block: at.block, offset: at.offset, in: blocks).char
            }
            result.fractionInChapter = Double(at.block) / Double(blocks.count)
        }
        if new.chapters.indices.contains(at.chapter) { result.chapterTitle = new.chapters[at.chapter].title }
        return result
    }

    private nonisolated static func relocate(_ highlight: Highlight, from before: FileText, to after: FileText, alignment: TextAlignment,
                                             in new: any BookContent, report: inout GenerationPlan.Report) -> Highlight? {
        guard highlight.length > 0 else { return nil }
        var start = before.offset(of: highlight.position)
        var end = min(start + highlight.length, before.units.count)
        // The passage's words not at its place in the old reading (the file changed since it was marked, or it was
        // counted with other text settings): where the old reading has them, nearest its place; else the new one.
        if !highlight.text.isEmpty, squeezed(before.text(start, end)) != squeezed(highlight.text) {
            if let found = search(highlight.text, in: before, near: start) {
                start = found.lowerBound
                end = found.upperBound
            } else if let found = search(highlight.text, in: after, near: alignment.place(start, before: true) ?? start) {
                return moved(highlight, to: found, in: after, new: new, clipped: false, report: &report)
            } else {
                return nil
            }
        }
        guard end > start else { return nil }
        var from = alignment.place(start, before: true)
        var to = alignment.place(end - 1, before: false).map { alignment.kept(end - 1) != nil ? $0 + 1 : $0 }
        if from == nil || to == nil || to! <= from! {
            // Not carried by the common text: the passage's words, nearest where they were.
            let near = from ?? Int(Double(start) / Double(max(before.units.count, 1)) * Double(after.units.count))
            guard let found = Self.search(highlight.text, in: after, near: near) else { return nil }
            from = found.lowerBound
            to = found.upperBound
        }
        guard let from, var to else { return nil }
        let blockEnd = after.blockEnd(at: from)
        var clipped = false
        if to > blockEnd {
            to = blockEnd
            clipped = true
        }
        guard to > from else { return nil }
        return moved(highlight, to: from..<to, in: after, new: new, clipped: clipped, report: &report)
    }

    /// A highlight put on a stretch of the new text.
    private nonisolated static func moved(_ highlight: Highlight, to range: Range<Int>, in after: FileText, new: any BookContent,
                                          clipped: Bool, report: inout GenerationPlan.Report) -> Highlight {
        let from = range.lowerBound, to = range.upperBound
        let at = after.place(of: from)
        let words = after.text(from, to)
        // Where the reading did not change, the highlight stays exactly as saved.
        if !clipped, at.chapter == highlight.position.chapter, at.block == highlight.position.block,
           at.offset == (highlight.position.offset ?? 0), to - from == highlight.length, squeezed(words) == squeezed(highlight.text) {
            report.same += 1
            return highlight
        }
        var moved = highlight
        moved.position.chapter = at.chapter
        moved.position.block = at.block
        moved.position.offset = at.offset
        moved.position.char = nil
        if let blocks = try? new.blocks(inChapter: at.chapter), blocks.indices.contains(at.block) {
            if highlight.position.char != nil {
                moved.position.char = ChapterText.anchor(chapter: at.chapter, block: at.block, offset: at.offset, in: blocks).char
            }
            moved.position.fractionInChapter = Double(at.block) / Double(blocks.count)
            let words = blocks[at.block].plainText
            if !words.hasPrefix(highlight.position.snippet) {
                moved.position.snippet = String(words.prefix(highlight.position.snippet.count))
            }
        }
        if new.chapters.indices.contains(at.chapter) { moved.position.chapterTitle = new.chapters[at.chapter].title }
        moved.length = to - from
        if clipped {
            // The full words stay with the passage, so nothing the reader marked is forgotten (`Marks` finds a passage
            // whose words begin its stored text and run to the end of its paragraph).
            report.clipped += 1
        } else if squeezed(words) == squeezed(highlight.text) {
            report.same += 1
        } else {
            // The generation writes the passage otherwise ("[^1]" is "1" now): it keeps the words shown.
            moved.text = words
            report.changed += 1
        }
        return moved
    }

    /// Where `text` stands in the whole new text, the nearest to `near`.
    private nonisolated static func search(_ text: String, in after: FileText, near: Int) -> Range<Int>? {
        let wanted = Array(text.utf16)
        guard !wanted.isEmpty, wanted.count <= after.units.count else { return nil }
        // A window around the place keeps the search short in a long book; most passages are found close by.
        let window = 65536
        let low = max(0, near - window), high = min(after.units.count - wanted.count, near + window)
        guard low <= high else { return nil }
        var best: Int?
        for at in low...high where after.units[at] == wanted[0] && after.units[at..<(at + wanted.count)].elementsEqual(wanted) {
            if best == nil || abs(at - near) < abs(best! - near) { best = at }
        }
        return best.map { $0..<($0 + wanted.count) }
    }

    /// Words as compared: soft hyphens left out, every run of spaces one space, none at either end.
    private nonisolated static func squeezed(_ text: String) -> String {
        text.replacingOccurrences(of: "\u{AD}", with: "").split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    /// The parser generation new imports are read with, and the one `switchGeneration` moves files to: the release's
    /// own (`ParserGeneration.writtenByThisRelease`, 0 in release N) unless a test sets another.
    public var writesGeneration: Int {
        get { writtenGeneration ?? ParserGeneration.writtenByThisRelease }
        set { writtenGeneration = newValue }
    }

    /// Moves one file of a book to the parser generation this release writes. Before the
    /// first such move a confirmed copy of `library.json` is kept. The reading place, bookmarks, highlights, chapter
    /// titles and hidden chapters move along with the text; when any of them cannot be found again the file stays as it
    /// is read now. Does nothing while the release writes generation 0.
    @discardableResult
    public func switchGeneration(ofFile fileID: UUID, in id: Book.ID) async -> GenerationSwitchResult {
        let target = writesGeneration
        guard target > 0 else { return .off }
        // The reader may save a place or mark a passage while the file is read twice: then the work is done again.
        for _ in 0..<3 {
            guard let book = book(id), let file = book.files.first(where: { $0.id == fileID }) else { return .failed }
            guard !file.format.isPaged, file.options.generation < target else { return .nothingToDo }
            let files = book.files
            // Every place of the file, in the file's own chapter numbers.
            var keys: [UUID?] = []
            var places: [ReadingPosition] = []
            if let position = book.position, let mine = Self.local(position, of: fileID, in: files) {
                keys.append(nil)
                places.append(mine)
            }
            for mark in book.bookmarks {
                guard let mine = Self.local(mark.position, of: fileID, in: files) else { continue }
                keys.append(mark.id)
                places.append(mine)
            }
            var highlights: [Highlight] = []
            for mark in book.highlights {
                guard let mine = Self.local(mark.position, of: fileID, in: files) else { continue }
                var local = mark
                local.position = mine
                highlights.append(local)
            }
            let url = fileURL(file), format = file.format, previous = file.options, context = file.openContext
            let options = previous.with(model: target)
            let titles = file.titles, leading = file.hiddenLeading, trailing = file.hiddenTrailing
            let made = await Task.detached(priority: .utility) { () -> GenerationPlan? in
                guard let old = try? BookOpener.open(url: url, format: format, options: previous, context: context),
                      let new = try? BookOpener.open(url: url, format: format, options: options, context: context) else { return nil }
                return Self.generationPlan(old: old, new: new, places: places, highlights: highlights, titles: titles,
                                           hiddenLeading: leading, hiddenTrailing: trailing)
            }.value
            guard let plan = made else { return .failed }
            guard plan.report.safe else { return .stayed(plan.report) }
            guard let index = indexOfBook(id), books[index] == book else { continue }
            guard backUpLibraryBeforeGenerationSwitch() else { return .failed }
            var updated = book
            guard let place = updated.files.firstIndex(where: { $0.id == fileID }) else { return .failed }
            updated.files[place].options = options
            updated.files[place].chapterCount = plan.chapterCount
            updated.files[place].automatic = plan.automatic
            updated.files[place].titles = plan.titles
            updated.files[place].hiddenLeading = plan.hiddenLeading
            updated.files[place].hiddenTrailing = plan.hiddenTrailing
            let newFiles = updated.files
            func global(_ local: ReadingPosition) -> ReadingPosition {
                var position = local
                position.chapter = Self.chapter(of: (fileID, local.chapter), in: newFiles) ?? 0
                return position
            }
            for (key, moved) in zip(keys, plan.places) {
                if let key {
                    if let mark = updated.bookmarks.firstIndex(where: { $0.id == key }) { updated.bookmarks[mark].position = global(moved) }
                } else {
                    var position = global(moved)
                    position.bookFraction = nil
                    updated.position = position
                }
            }
            for moved in plan.highlights {
                guard let mark = updated.highlights.firstIndex(where: { $0.id == moved.id }) else { continue }
                var highlight = moved
                highlight.position = global(moved.position)
                updated.highlights[mark] = highlight
            }
            books[index] = updated
            save(modified: [id])
            return .switched
        }
        return .failed
    }

    /// The copy of `library.json` kept before the first move of a file to a newer parser generation, in the library folder.
    public var generationBackupURL: URL { root.appendingPathComponent("library-before-generation-\(ParserGeneration.newest).json") }

    /// Keeps a confirmed copy of `library.json` before the first generation switch: written, read back and compared byte
    /// for byte, and readable as a library. A copy confirmed before is kept as it is. False when no copy could be
    /// confirmed; nothing may switch then.
    func backUpLibraryBeforeGenerationSwitch() -> Bool {
        let manager = FileManager.default
        let backup = generationBackupURL
        func readable(_ data: Data) -> Bool { (try? ISO8601JSON.decoder.decode([Book].self, from: data)) != nil || Self.readBooks(data) != nil }
        if let kept = try? Data(contentsOf: backup), readable(kept) { return true }
        guard flushReadingCheckpoints() else { return false }
        guard let current = try? Data(contentsOf: indexURL) else { return !manager.fileExists(atPath: indexURL.path) }
        guard readable(current),
              (try? current.write(to: backup, options: .atomic)) != nil,
              let read = try? Data(contentsOf: backup), read == current else {
            try? manager.removeItem(at: backup)
            return false
        }
        return true
    }
}
