import Foundation
import ReaderCore

/// Where one file stands in a book arranged by hand, and the chapters it hides at either end. A file hidden
/// whole has `hiddenLeading` equal to its chapter count.
public struct FileLayout: Hashable, Sendable {
    public var file: UUID
    public var hiddenLeading: Int
    public var hiddenTrailing: Int

    public init(file: UUID, hiddenLeading: Int = 0, hiddenTrailing: Int = 0) {
        self.file = file
        self.hiddenLeading = hiddenLeading
        self.hiddenTrailing = hiddenTrailing
    }

    /// Indices of the chapters shown, for a file of `count` chapters.
    public func shown(of count: Int) -> Range<Int> {
        let lower = min(max(hiddenLeading, 0), count)
        return lower..<max(lower, count - max(hiddenTrailing, 0))
    }
}

/// What the editor compares a chapter by: its number and its title made comparable. Worked out once per file,
/// since both take some work and every joint needs them.
public struct ChapterMark: Hashable, Sendable {
    public var number: Int?
    public var key: String?

    public init(number: Int?, key: String?) {
        self.number = number
        self.key = key
    }
}

/// How the text runs on from one shown file to the next one that shows chapters.
public struct Seam: Hashable, Sendable {
    public enum Kind: Hashable, Sendable {
        /// The next file starts with the chapter after the last one shown.
        case continues
        /// The next file starts again with chapters already shown: this many of its first entries.
        case repeats(Int)
        /// Chapters are missing between the two: numbers `from` to `to`, both included.
        case gap(from: Int, to: Int)
        /// The titles do not say.
        case unknown
    }

    public var earlier: UUID
    public var later: UUID
    public var kind: Kind
    /// For a repeat: how many last entries of the earlier file to skip instead, so the repeated chapters are
    /// read in the later file. Nil when the repeat is not at the earlier file's end, or would take all of it.
    public var earlierTrailing: Int?
    /// Up to three last titles the earlier file shows.
    public var lastShown: [String]
    /// Up to three first titles the later file shows.
    public var firstShown: [String]

    public init(earlier: UUID, later: UUID, kind: Kind, earlierTrailing: Int? = nil, lastShown: [String], firstShown: [String]) {
        self.earlier = earlier
        self.later = later
        self.kind = kind
        self.earlierTrailing = earlierTrailing
        self.lastShown = lastShown
        self.firstShown = firstShown
    }
}

/// The book editor's arithmetic: how the files of a book meet, and how to arrange them so each chapter is
/// read once.
public enum BookLayout {
    /// The number of a chapter, or nil; a title the app made up ("Part 3") says nothing about the book.
    static func number(_ chapter: ChapterInfo) -> Int? {
        chapter.madeUpTitle ? nil : ChapterNumber.of(chapter.title)
    }

    static func key(_ chapter: ChapterInfo) -> String? {
        chapter.madeUpTitle ? nil : ChapterMatch.key(chapter.title)
    }

    /// The number and key of each chapter.
    public static func marks(_ chapters: [ChapterInfo]) -> [ChapterMark] {
        chapters.map { ChapterMark(number: number($0), key: key($0)) }
    }

    /// The seams between the files that show at least one chapter, in order.
    public static func seams(_ files: [(file: UUID, chapters: [ChapterInfo], layout: FileLayout)]) -> [Seam] {
        seams(files.map { ($0.file, $0.chapters, marks($0.chapters), $0.layout) })
    }

    /// The same, with each file's marks worked out already. Chapter numbers decide, as long as the chapters a
    /// later file repeats have the same titles too; without numbers a later file that starts with the titles
    /// the earlier one ends with repeats them.
    public static func seams(_ files: [(file: UUID, chapters: [ChapterInfo], marks: [ChapterMark], layout: FileLayout)]) -> [Seam] {
        let shown = files.compactMap { item -> (file: UUID, chapters: ArraySlice<ChapterInfo>, marks: ArraySlice<ChapterMark>)? in
            let range = item.layout.shown(of: min(item.chapters.count, item.marks.count))
            return range.isEmpty ? nil : (item.file, item.chapters[range], item.marks[range])
        }
        return zip(shown, shown.dropFirst()).map { earlier, later in
            let (kind, trailing) = kind(earlier.marks, later.marks)
            return Seam(earlier: earlier.file, later: later.file, kind: kind, earlierTrailing: trailing,
                        lastShown: earlier.chapters.suffix(3).map(\.title), firstShown: later.chapters.prefix(3).map(\.title))
        }
    }

    private static func kind(_ earlier: ArraySlice<ChapterMark>, _ later: ArraySlice<ChapterMark>) -> (Seam.Kind, Int?) {
        // Front or back matter ("Afterword", a cover) may stand at the edge; the numbered chapter next to it counts.
        if let last = earlier.reversed().prefix(ChapterMatch.edge).lazy.compactMap(\.number).first,
           let first = later.prefix(ChapterMatch.edge).lazy.compactMap(\.number).first {
            if first == last + 1 { return (.continues, nil) }
            if first > last { return (.gap(from: last + 1, to: first - 1), nil) }
            if startsAnew(later, after: earlier) { return (.continues, nil) }
            let count = repeats(in: later, of: index(earlier), upTo: last)
            // Same numbers under other titles: a chapter cut in two, or sections like "3.11" after "3.10".
            guard count > 0 else { return (.unknown, nil) }
            return (.repeats(count), givingWay(earlier, to: later.prefix(count), highest: last))
        }
        // Without numbers only a run of titles that ends the earlier file counts; a title met in its middle is
        // another chapter of the same name.
        guard let firstKey = later.first?.key else { return (.unknown, nil) }
        let keys = Array(earlier.suffix(ChapterMatch.longest).map(\.key))
        guard let start = keys.lastIndex(of: firstKey) else { return (.unknown, nil) }
        let laterKeys = later.prefix(keys.count - start).map(\.key)
        var run = 0
        while run < laterKeys.count, keys[start + run] != nil, keys[start + run] == laterKeys[run] { run += 1 }
        guard run > 0, start + run == keys.count else { return (.unknown, nil) }
        return (.repeats(run), run < earlier.count ? run : nil)
    }

    /// The keys of the numbered chapters of `chapters`, by number.
    static func index(_ chapters: ArraySlice<ChapterMark>) -> [Int: Set<String>] {
        var found: [Int: Set<String>] = [:]
        for mark in chapters {
            if let number = mark.number, let key = mark.key { found[number, default: []].insert(key) }
        }
        return found
    }

    /// How many first entries of `chapters` are already read when the book has shown up to chapter `highest`,
    /// with the chapters in `seen`: those up to the last one shown already, by its number and its title, with
    /// any unnumbered entries among them. The first numbered chapter not read yet ends the run.
    static func repeats(in chapters: ArraySlice<ChapterMark>, of seen: [Int: Set<String>], upTo highest: Int) -> Int {
        var count = 0
        for (offset, mark) in chapters.enumerated() {
            guard let number = mark.number else { continue }
            guard number <= highest, let key = mark.key, seen[number]?.contains(key) == true else { break }
            count = offset + 1
        }
        return count
    }

    /// A later volume that numbers its chapters from the start again: it begins at or below the earlier file's
    /// lowest number, lacks the earlier file's last numbered chapter, and shares no chapter with a title
    /// besides the number. Two such files share bare titles like "Chapter 1" without sharing chapters.
    static func startsAnew(_ later: ArraySlice<ChapterMark>, after earlier: ArraySlice<ChapterMark>) -> Bool {
        guard let first = later.prefix(ChapterMatch.edge).lazy.compactMap(\.number).first,
              let lowest = earlier.lazy.compactMap(\.number).min(), first <= lowest,
              let last = earlier.last(where: { $0.number != nil }) else { return false }
        func titled(_ key: String?) -> String? {
            guard let key, key.contains(where: \.isNumber), key.split(separator: " ").count >= 3 else { return nil }
            return key
        }
        let earlierTitled = Set(earlier.compactMap { titled($0.key) })
        return !later.contains { $0 == last || titled($0.key).map(earlierTitled.contains) == true }
    }

    /// Suggests an ordering of the book's files and the chapters to hide when files overlap. Every file appears once.
    public static func suggest(_ files: [(file: UUID, name: String, chapters: [ChapterInfo], added: Date)]) -> [FileLayout] {
        let byName = files.indices.sorted { a, b in
            let order = files[a].name.localizedStandardCompare(files[b].name)
            return order == .orderedSame ? a < b : order == .orderedAscending
        }
        let allMarks = files.map { marks($0.chapters) }
        let first = allMarks.map { $0.lazy.compactMap(\.number).first }
        // Numbered files are sorted among the places numbered files take in name order; the others stay put.
        // Volumes that each start at chapter 1 keep their name order.
        let slots = byName.indices.filter { first[byName[$0]] != nil }
        let numbered = slots.map { byName[$0] }.enumerated().sorted { a, b in
            let x = first[a.element] ?? 0, y = first[b.element] ?? 0
            return x == y ? a.offset < b.offset : x < y
        }.map(\.element)
        var order = byName
        for (slot, file) in zip(slots, numbered) { order[slot] = file }

        let chapters = order.map { files[$0].chapters }
        let marks = order.map { allMarks[$0] }
        let added = order.map { files[$0].added }
        var layouts = order.map { FileLayout(file: files[$0].file) }
        let whole = LibraryStore.covered(chapters, added: added)
        for index in whole { layouts[index].hiddenLeading = chapters[index].count }

        var previous: Int?
        var highest: Int?
        // The numbered chapters shown so far, by number, with their keys.
        var seen: [Int: Set<String>] = [:]
        for index in order.indices where !whole.contains(index) && !chapters[index].isEmpty {
            defer {
                previous = index
                let shown = marks[index][layouts[index].shown(of: marks[index].count)]
                highest = ([highest].compactMap { $0 } + shown.compactMap(\.number)).max()
                seen.merge(Self.index(shown)) { $0.union($1) }
            }
            guard let earlier = previous else { continue }
            let next = marks[index][...]
            let shownBefore = layouts[earlier].shown(of: marks[earlier].count)
            let before = marks[earlier][shownBefore]
            let newer = added[index] > added[earlier]
            if let highest, next.prefix(ChapterMatch.edge).contains(where: { $0.number != nil }) {
                if startsAnew(next, after: before) { continue }
                let count = repeats(in: next, of: seen, upTo: highest)
                guard count > 0 else { continue }
                if newer, let trailing = givingWay(before, to: next.prefix(count), highest: highest) {
                    layouts[earlier].hiddenTrailing += trailing
                } else if count < next.count {
                    layouts[index].hiddenLeading = count
                }
            } else {
                let older = Array(chapters[earlier][shownBefore])
                guard let shared = ChapterMatch.shared(older: older, newer: chapters[index]), shared.length > 0 else { continue }
                if newer {
                    if shared.olderTrailing < before.count { layouts[earlier].hiddenTrailing += shared.olderTrailing }
                } else if shared.newerLeading < next.count {
                    layouts[index].hiddenLeading = shared.newerLeading
                }
            }
        }
        return layouts
    }

    /// How many last entries of `earlier` to hide so `repeated`, the first entries of the next file, are read
    /// there instead: the chapters numbered from the lowest repeated number on, with any unnumbered ones after
    /// them. Nil when that would not do: the highest number shown so far is not in `earlier`, the next file
    /// lacks one of those chapters (by number and title), or all of `earlier` would go.
    private static func givingWay(_ earlier: ArraySlice<ChapterMark>, to repeated: ArraySlice<ChapterMark>, highest: Int) -> Int? {
        let numbered = Set(repeated.filter { $0.number != nil })
        guard let lowest = numbered.compactMap(\.number).min(), earlier.compactMap(\.number).max() == highest else { return nil }
        var count = 0
        var tail: Set<ChapterMark> = []
        for mark in earlier.reversed() {
            if let found = mark.number {
                if found < lowest { break }
                tail.insert(mark)
            }
            count += 1
        }
        guard !tail.isEmpty, tail.isSubset(of: numbered), count < earlier.count else { return nil }
        return count
    }
}
