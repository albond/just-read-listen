import Foundation

/// Builds a table of contents for text that has none, so no book is one endless sheet. Every format uses
/// the same rules, so a book is cut the same way whatever file it came in.
public enum AutoContents {
    /// Size of an automatic part, in thousands of characters, when the text has no chapter headings.
    public static let automaticPartSize = 12
    /// A chapter longer than this many characters, alone in its file, is worth cutting.
    public static let longChapter = 24_000
    /// A line longer than this is a paragraph, not a heading.
    public static let longestHeading = 90

    nonisolated(unsafe) private static let aloneHeading =
        /^(prologue|epilogue|interlude|пролог|эпилог|епілог|第\s*[0-9一二三四五六七八九十百千零]+\s*[章回节卷])([\s.:,—–-].*)?$/.ignoresCase()

    nonisolated(unsafe) private static let bareNumberLine = /(\d{1,4})\.?/

    /// True for a line that reads like a chapter heading: "Chapter 12", "Part Two: The Sea", "Частина 3",
    /// "Розділ 4", "第12章", "Prologue".
    public static func isHeadingLine(_ text: String) -> Bool {
        guard !text.isEmpty, text.count <= longestHeading else { return false }
        // Most lines start with none of the words, and saying so is much quicker than the full pattern.
        let start = text.prefix(9).lowercased()
        guard headingWords.contains(where: { start.hasPrefix($0) }) else { return false }
        // Words that stand alone as a heading may be followed by anything ("Prologue: The Ferry").
        if text.wholeMatch(of: aloneHeading) != nil { return true }
        // "Chapter", "Part" and the like make a heading only with a number after them ("Chapter 12", "Part Two",
        // "Розділ перший"), so a sentence such as "Part of me wanted to go." stays a sentence.
        guard let match = text.wholeMatch(of: numbered), let rest = match.output["rest"]?.substring else { return false }
        return isTitle(rest.trimmingCharacters(in: .whitespaces))
    }

    /// True when what follows the number of a heading is a title and not the rest of a sentence. After a
    /// mark such as ":" or "." anything short is a title ("Book 3. The Return."). Without one, words that run
    /// on in lower case ("Part one of the plan", "Part two began.") or end like a sentence ("…was simple.")
    /// are a sentence, except the old "Chapter 1 in which we meet…".
    static func isTitle(_ rest: String) -> Bool {
        let words = rest.split(separator: " ")
        guard words.count <= 12, !(rest.hasSuffix(",") || rest.hasSuffix(";")) else { return false }
        guard let first = rest.first, !titleMarks.contains(first) else { return true }
        let ends = rest.last.map { sentenceEnds.contains($0) } ?? false
        if first.isLowercase, !rest.lowercased().hasPrefix("in which ") {
            if words.count >= 3 || ends { return false }
        }
        if words.count > 3, ends { return false }
        return true
    }

    private static let titleMarks = Set(".:,;—–-)")
    private static let sentenceEnds = Set(".!?…")

    /// The heading word, then a number written in figures, in Roman numerals or in words, then the rest.
    nonisolated(unsafe) private static let numbered: Regex<AnyRegexOutput> = {
        let end = #"(?![\p{L}\p{N}])"#
        let roman = #"(?:m{0,3}(?:cm|cd|d?c{0,3})(?:xc|xl|l?x{0,3})(?:ix|iv|v?i{0,3}))"#
        // A Roman numeral other than a lone "I", or "I" at the end or before a mark.
        let romanNumber = #"(?:(?=[ivxlcdm])(?!i(?![\p{L}\p{N}]))"# + roman + end + #"|i(?=\s*(?:$|[.:,;—–)\-])))"#

        let unit = "one|two|three|four|five|six|seven|eight|nine"
        let unitOrdinal = "first|second|third|fourth|fifth|sixth|seventh|eighth|ninth"
        let teen = "ten|tenth|eleven|eleventh|twelve|twelfth|(?:thir|four|fif|six|seven|eigh|nine)teen(?:th)?"
        let tens = "(?:twen|thir|for|fif|six|seven|eigh|nine)(?:ty|tieth)"
        let belowHundred = "(?:(?:\(tens))(?:[\\s-]+(?:\(unitOrdinal)|\(unit)))?|\(teen)|\(unitOrdinal)|\(unit))"
        let english = "(?:(?:(?:one|a)[\\s-]+)?hundred(?:th)?(?:[\\s-]+(?:and[\\s-]+)?\(belowHundred))?|\(belowHundred)|last|final)"

        // Ordinal stems take an ending, from one East Slavic table shared by both stem lists.
        let apostrophe = "['’ʼ]"
        let eastSlavicStems = "перв|втор|трет|четв[её]рт|пят|шест|седьм|восьм|девят|десят|(?:один|две|три|четыр|пят|шест|сем|восем|девят)надцат"
            + "|двадцат|тридцат|сороков|пятидесят|шестидесят|семидесят|восьмидесят|девяност|сот|последн"
        let ukrainianStems = "перш|друг|трет|четверт|п\(apostrophe)ят|шост|сьом|восьм|дев\(apostrophe)ят|десят"
            + "|(?:одина|двана|трина|чотирна|п\(apostrophe)ятна|шістна|сімна|вісімна|дев\(apostrophe)ятна)дцят"
            + "|двадцят|тридцят|сороков|п\(apostrophe)ятдесят|шістдесят|сімдесят|вісімдесят|дев\(apostrophe)яност|сот|останн"
        let endings = "ый|ий|ій|ой|ая|яя|ое|ее|ье|ья|ей|ою|а|я|е|є"
        let ordinal = "(?:\(eastSlavicStems)|\(ukrainianStems))(?:\(endings))"
        let eastSlavicUnit = "один|одна|два|две|три|четыре|пять|шесть|семь|восемь|девять"
        let ukrainianUnit = "один|одна|два|дві|три|чотири|п\(apostrophe)ять|шість|сім|вісім|дев\(apostrophe)ять"
        let cyrillicTeen = "десять|(?:один|две|три|четыр|пят|шест|сем|восем|девят)надцать"
            + "|(?:одина|двана|трина|чотирна|п\(apostrophe)ятна|шістна|сімна|вісімна|дев\(apostrophe)ятна)дцять"
        let cyrillicTens = "двадцать|тридцать|сорок|пятьдесят|шестьдесят|семьдесят|восемьдесят|девяносто"
            + "|двадцять|тридцять|п\(apostrophe)ятдесят|шістдесят|сімдесят|вісімдесят|дев\(apostrophe)яносто"
        // "сорок перший", "сто двадцять третій", "двадцять один", "сто".
        let cyrillicBelow = "(?:(?:\(cyrillicTens))(?:\\s+(?:\(ordinal)|\(eastSlavicUnit)|\(ukrainianUnit)))?|\(cyrillicTeen)|\(ordinal)|\(eastSlavicUnit)|\(ukrainianUnit))"
        let cyrillic = "(?:сто(?:\\s+\(cyrillicBelow))?|\(cyrillicBelow))"

        let number = "(?:[0-9]{1,4}\(end)|\(romanNumber)|(?:\(english)|\(cyrillic))\(end))"
        let pattern = "^(?:chapter|part|book|глава|часть|розділ|частина)[\\s.:№#-]*\(number)(?<rest>.*)$"
        return try! Regex(pattern).ignoresCase()
    }()

    private static let headingWords = ["chapter", "part", "book", "prologue", "epilogue", "interlude", "глава", "часть",
                                       "пролог", "эпилог", "розділ", "частина", "епілог", "第"]

    /// The lines among `lines` that are only a chapter number, when they count up one by one.
    /// `soft` lets a long run through a few steps that are not "one more".
    public static func numberLines(_ lines: [String], soft: Bool = false) -> Set<Int> {
        var found: [(index: Int, number: Int)] = []
        for (index, line) in lines.enumerated() {
            guard let match = line.wholeMatch(of: bareNumberLine), let number = Int(match.1) else { continue }
            found.append((index, number))
        }
        guard found.count >= 3 else { return [] }
        let allowed = soft ? (found.count - 1) / 10 : 0
        var odd = 0
        for pair in zip(found, found.dropFirst()) where pair.1.number != pair.0.number + 1 {
            odd += 1
            if odd > allowed { return [] }
        }
        return Set(found.map(\.index))
    }

    /// The lines among `lines` that are only a chapter number in capital Roman numerals ("I", "II.", "XIV"; Cyrillic
    /// "І" and "Х" count as "I" and "X"), in runs of at least three that count up one by one from "I". A run starts
    /// again at "I" (the chapters of a second part). Parser generation 1 cuts plain text at them; a lone "I" or a
    /// list of two is a word or a list, not chapters.
    public static func romanLines(_ lines: [String]) -> Set<Int> {
        var found = Set<Int>()
        var run: [Int] = []
        var last = 0
        func close() {
            if run.count >= 3 { found.formUnion(run) }
            run = []
            last = 0
        }
        for (index, line) in lines.enumerated() {
            guard !line.isEmpty, line.utf8.count <= 20, let value = romanValue(line) else { continue }
            if value == last + 1 {
                run.append(index)
                last = value
            } else {
                close()
                if value == 1 {
                    run = [index]
                    last = 1
                }
            }
        }
        close()
        return found
    }

    /// The value of a line that is a valid capital Roman numeral, with or without a full stop after it.
    static func romanValue(_ line: String) -> Int? {
        var text = Substring(line)
        if text.hasSuffix(".") { text = text.dropLast() }
        guard !text.isEmpty, text.count <= 8 else { return nil }
        let digits: [Character: Int] = ["I": 1, "V": 5, "X": 10, "L": 50, "C": 100, "D": 500, "M": 1000, "І": 1, "Х": 10]
        var values: [Int] = []
        for character in text {
            guard let value = digits[character] else { return nil }
            values.append(value)
        }
        var total = 0
        for (index, value) in values.enumerated() {
            if index + 1 < values.count, value < values[index + 1] { total -= value } else { total += value }
        }
        // Only the one way of writing the number counts ("IIII" and "IC" are not numbers).
        guard total > 0, total < 4000, roman(total) == String(text.map { $0 == "І" ? "I" : $0 == "Х" ? "X" : $0 }) else { return nil }
        return total
    }

    private static func roman(_ number: Int) -> String {
        let table: [(Int, String)] = [(1000, "M"), (900, "CM"), (500, "D"), (400, "CD"), (100, "C"), (90, "XC"), (50, "L"), (40, "XL"),
                                      (10, "X"), (9, "IX"), (5, "V"), (4, "IV"), (1, "I")]
        var rest = number, out = ""
        for (value, letters) in table {
            while rest >= value {
                out += letters
                rest -= value
            }
        }
        return out
    }

    /// Which of `lines` are chapter headings, by `isHeadingLine` alone or also by the patterns of `finder`.
    public static func headingLines(_ lines: [String], finder: HeadingFinder?) -> Set<Int> {
        var found = Set<Int>()
        var caseless: [(index: Int, language: String, kind: String, number: Int?)] = []
        for (index, line) in lines.enumerated() {
            if isHeadingLine(line) {
                found.insert(index)
                continue
            }
            guard let finder, let match = finder.match(line) else { continue }
            guard match.caseless else {
                found.insert(index)
                continue
            }
            let number = line.firstIndex(where: \.isNumber).map { start in
                line[start...].prefix(while: \.isNumber).reduce(0) { min($0 * 10 + ($1.wholeNumberValue ?? 0), 1_000_000) }
            }
            caseless.append((index, match.language, match.language + " " + HeadingFinder.firstWord(line), number))
        }
        guard !caseless.isEmpty else { return found }
        var runs = Set<String>()
        var languages = Set<String>()
        for (kind, members) in Dictionary(grouping: caseless, by: \.kind) where members.count >= 3 {
            let numbers = members.sorted { $0.index < $1.index }.compactMap(\.number)
            let up = zip(numbers, numbers.dropFirst()).filter { $0.1 > $0.0 }.count
            guard up * 2 >= numbers.count - 1 else { continue }
            runs.insert(kind)
            languages.insert(members[0].language)
        }
        for member in caseless where runs.contains(member.kind) || (member.number == nil && languages.contains(member.language)) {
            found.insert(member.index)
        }
        return found
    }

    /// The headings of a contents listed at the top of a text, as Chinese text files often repeat it: three or
    /// more heading lines with only blank lines between them, at least half of which come again later as
    /// headings. Their positions in `cuts`; the lines they stand in stay text.
    public static func listedContents(_ cuts: [(index: Int, title: String)], blankBetween: (Int, Int) -> Bool) -> Set<Int> {
        var dropped = Set<Int>()
        var start = 0
        while start < cuts.count {
            var end = start
            // A title met again ends the list: the first chapter may follow it with only blank lines between.
            var seen: Set<String> = [cuts[start].title.lowercased()]
            while end + 1 < cuts.count, blankBetween(cuts[end].index, cuts[end + 1].index),
                  seen.insert(cuts[end + 1].title.lowercased()).inserted { end += 1 }
            if end - start + 1 >= 3 {
                let later = Set(cuts[(end + 1)...].map { $0.title.lowercased() })
                let again = cuts[start...end].filter { later.contains($0.title.lowercased()) }.count
                if again * 2 >= end - start + 1 { dropped.formUnion(start...end) }
            }
            start = end + 1
        }
        return dropped
    }

    /// Cuts the blocks of a text into chapters by `rule`; each part keeps its heading as its first block.
    public static func split(_ blocks: [Block], rule: SplitRule, joinsHeadingLines: Bool = false, byLanguage: Bool = false,
                             language: String? = nil) -> [(title: String, blocks: [Block])] {
        let finder = byLanguage ? Finding(blocks: blocks, language: language) : nil
        switch rule {
        case .automatic:
            let cuts = headingCuts(in: blocks, single: false, joins: joinsHeadingLines, finder: finder)
            return cuts.count >= 2 ? parts(of: blocks, at: cuts) : evenParts(of: blocks, size: automaticPartSize)
        case .headings:
            return parts(of: blocks, at: headingCuts(in: blocks, single: true, joins: joinsHeadingLines, finder: finder))
        case .size(let size):
            return evenParts(of: blocks, size: size)
        case .original:
            return [("", blocks)]
        }
    }

    /// How heading paragraphs are found by the patterns of the text's language: the language is worked out
    /// only when the text has no headings of its own.
    struct Finding {
        var blocks: [Block]
        var language: String?

        var finder: HeadingFinder { HeadingFinder(sample: AutoContents.sample(of: blocks), metadata: language) }
    }

    /// Some thousands of characters of the paragraphs, from a third of the way in, where front matter is
    /// behind, to the end and then from the start: enough for `LetterLanguage`.
    static func sample(of blocks: [Block], size: Int = 6000) -> String {
        var text = ""
        let from = blocks.count / 3
        for index in Array(blocks.indices[from...]) + Array(blocks.indices[..<from]) {
            guard case .paragraph = blocks[index] else { continue }
            text += blocks[index].plainText
            text += "\n"
            if text.count >= size { break }
        }
        return text
    }

    /// Where chapters start: block index and title.
    static func headingCuts(in blocks: [Block], single: Bool, joins: Bool = false, finder: Finding? = nil) -> [(index: Int, title: String)] {
        var counts: [Int: Int] = [:]
        for block in blocks {
            if case .heading(let runs, let level, _) = block, level <= 3, !runs.plainText.isEmpty { counts[level, default: 0] += 1 }
        }
        // Headings the book marked as such come first: two of a kind are the contents. When the chapters they
        // make are still long, as with only "Part One" and "Part Two" over many chapters, the next smaller
        // headings are taken as well.
        let levels = counts.filter { $0.value >= 2 }.keys.sorted()
        if !levels.isEmpty {
            let length = blocks.reduce(0) { $0 + $1.plainText.count }
            for level in levels {
                let found = headings(in: blocks, upTo: level)
                if level == levels.last || length / (found.count + 1) <= longChapter { return found }
            }
        }
        let lines = headingParagraphs(in: blocks, finder: finder?.finder)
        let paragraphs = joins ? inARow(lines, in: blocks, sameOnly: finder != nil) : lines
        if paragraphs.count >= (single ? 1 : 2) { return paragraphs }
        if single, let level = counts.keys.min() { return headings(in: blocks, upTo: level) }
        return []
    }

    /// Heading lines that follow one another with nothing but blank lines between, as "Chapter 255" and then
    /// "Chapter 255 - The true strength", start one chapter, named by the fuller of them. Headings the book
    /// marked keep their own levels ("Part One" over "Chapter 1"), so this is for lines set as text only.
    /// `sameOnly` joins them only when one starts with the other, so "Том 1" over "Розділ 1" stays two entries.
    private static func inARow(_ found: [(index: Int, title: String)], in blocks: [Block], sameOnly: Bool = false) -> [(index: Int, title: String)] {
        var merged: [(index: Int, title: String)] = []
        var end = -1
        for cut in found {
            if !merged.isEmpty, blocks[(end + 1)..<cut.index].allSatisfy({ $0 == .blank }),
               !sameOnly || oneStartsTheOther(merged[merged.count - 1].title, cut.title) {
                if cut.title.count > merged[merged.count - 1].title.count { merged[merged.count - 1].title = cut.title }
            } else {
                merged.append(cut)
            }
            end = cut.index
        }
        return merged
    }

    private static func oneStartsTheOther(_ first: String, _ second: String) -> Bool {
        let one = first.lowercased(), two = second.lowercased()
        return one.hasPrefix(two) || two.hasPrefix(one)
    }

    private static func headings(in blocks: [Block], upTo level: Int) -> [(index: Int, title: String)] {
        blocks.enumerated().compactMap { index, block in
            guard case .heading(let runs, let found, _) = block, found <= level else { return nil }
            let text = runs.plainText
            guard !text.isEmpty else { return nil }
            return (index, text)
        }
    }

    /// Short paragraphs that read like chapter headings: "Chapter 4" set as ordinary text. With a `finder`,
    /// by the patterns of the text's language too, a long run of bare numbers survives a gap, and a contents
    /// listed at the top is not cut (see `listedContents`).
    private static func headingParagraphs(in blocks: [Block], finder: HeadingFinder? = nil) -> [(index: Int, title: String)] {
        var texts: [String] = []
        var places: [Int] = []
        for (index, block) in blocks.enumerated() {
            guard case .paragraph = block else { continue }
            let text = block.plainText.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty, text.count <= longestHeading else { continue }
            texts.append(text)
            places.append(index)
        }
        let numbers = numberLines(texts, soft: finder != nil)
        guard let finder else {
            return texts.indices.compactMap { at in
                isHeadingLine(texts[at]) || numbers.contains(at) ? (places[at], texts[at]) : nil
            }
        }
        let headings = headingLines(texts, finder: finder).union(numbers)
        let cuts = texts.indices.filter { headings.contains($0) }.map { (index: places[$0], title: texts[$0]) }
        let listed = listedContents(cuts) { from, to in blocks[(from + 1)..<to].allSatisfy { $0 == .blank } }
        return cuts.indices.filter { !listed.contains($0) }.map { cuts[$0] }
    }

    private static func parts(of blocks: [Block], at cuts: [(index: Int, title: String)]) -> [(title: String, blocks: [Block])] {
        var result: [(title: String, blocks: [Block])] = []
        var start = 0
        var title = ""
        for cut in cuts {
            result.append((title, Array(blocks[start..<cut.index])))
            start = cut.index
            title = cut.title
        }
        result.append((title, Array(blocks[start...])))
        return cleaned(result)
    }

    private static func evenParts(of blocks: [Block], size: Int) -> [(title: String, blocks: [Block])] {
        let limit = max(1, size) * 1000
        var result: [(title: String, blocks: [Block])] = []
        var part: [Block] = []
        var length = 0
        for block in blocks {
            part.append(block)
            length += block.plainText.count
            var ends = true
            switch block {
            case .blank, .heading: ends = false
            default: break
            }
            if length >= limit, ends {
                result.append(("", part))
                part = []
                length = 0
            }
        }
        result.append(("", part))
        return cleaned(result)
    }

    /// Drops blank lines at the ends of each part and parts left empty.
    private static func cleaned(_ parts: [(title: String, blocks: [Block])]) -> [(title: String, blocks: [Block])] {
        parts.compactMap { part in
            var blocks = part.blocks[...]
            while blocks.first == .blank { blocks.removeFirst() }
            while blocks.last == .blank { blocks.removeLast() }
            return blocks.isEmpty ? nil : (part.title, Array(blocks))
        }
    }
}

/// Finds chapters that two files of one book both have, as when chapters 1–700 and 651–1400 were
/// downloaded one after the other.
public enum ChapterMatch {
    /// The most chapters two files are expected to share.
    public static let longest = 200

    /// A title made comparable: lower case, punctuation gone, spaces made single. `nil` for a title too
    /// plain to tell chapters apart: one with no digit and no more than three letters.
    public static func key(_ title: String) -> String? {
        var words: [String] = []
        var word = ""
        var letters = 0
        var digits = false
        for character in title.lowercased() {
            if character.isLetter || character.isNumber {
                word.append(character)
                if character.isNumber { digits = true } else { letters += 1 }
            } else if !word.isEmpty {
                words.append(word)
                word = ""
            }
        }
        if !word.isEmpty { words.append(word) }
        guard digits || letters > 3 else { return nil }
        return words.joined(separator: " ")
    }

    /// At most this many entries at the edges of a file are passed over as front or back matter.
    public static let edge = 3

    /// Chapters two files share, found by `shared(older:newer:)`.
    public struct Overlap: Equatable, Sendable {
        /// How many chapters both files have.
        public var length: Int
        /// How many entries at the end of the older file to hide: the shared chapters and any back matter after them.
        public var olderTrailing: Int
        /// How many entries at the start of the newer file to hide: any front matter and the shared chapters.
        public var newerLeading: Int

        public init(length: Int, olderTrailing: Int, newerLeading: Int) {
            self.length = length
            self.olderTrailing = olderTrailing
            self.newerLeading = newerLeading
        }
    }

    /// The run of last chapters of `older` that are the first chapters of `newer`, by title. `nil` when there is no run.
    public static func shared(older: [String], newer: [String]) -> Overlap? {
        let olderKeys = Array(older.suffix(longest + edge).map(key))
        let newerKeys = Array(newer.prefix(longest + edge).map(key))
        func matter(_ key: String?) -> Bool { key.map { !$0.contains(where: \.isNumber) } ?? true }
        var back = 0
        while back < edge, back < olderKeys.count, matter(olderKeys[olderKeys.count - 1 - back]) { back += 1 }
        var front = 0
        while front < edge, front < newerKeys.count, matter(newerKeys[front]) { front += 1 }
        var best: Overlap?
        for skipped in 0...(back + front) {
            for olderSkip in max(0, skipped - front)...min(skipped, back) {
                let newerSkip = skipped - olderSkip
                let tail = olderKeys.dropLast(olderSkip)
                let head = newerKeys.dropFirst(newerSkip)
                var length = min(tail.count, head.count, longest)
                if let found = best { guard length > found.length else { continue } }
                while length > 0 {
                    let run = tail.suffix(length)
                    let start = head.prefix(length)
                    if zip(run, start).allSatisfy({ $0 != nil && $0 == $1 }), Set(start.compactMap { $0 }).count == length { break }
                    length -= 1
                }
                if length > (best?.length ?? 0) {
                    best = Overlap(length: length, olderTrailing: length + olderSkip, newerLeading: newerSkip + length)
                }
            }
        }
        return best
    }

    /// The same for contents entries: a title the app made up ("Part 3", "Section 2") never counts, since two
    /// files cut the same way would seem to share chapters they do not. A heading the app cut the text at does.
    public static func shared(older: [ChapterInfo], newer: [ChapterInfo]) -> Overlap? {
        shared(older: older.map { $0.madeUpTitle ? "" : $0.title }, newer: newer.map { $0.madeUpTitle ? "" : $0.title })
    }

    /// How many entries to hide at the end of `older`, or at the start of `newer`, so the shared chapters
    /// are read once: the smaller of the two counts of `shared`. It is exact when neither file has edge
    /// matter; otherwise it may leave a shared chapter shown twice or hide edge matter, but it never hides a numbered chapter only one file has. A caller that knows which file it hides
    /// takes that file's count from `shared` instead. 0 when there is no run.
    public static func overlap(older: [String], newer: [String]) -> Int {
        shared(older: older, newer: newer).map { min($0.olderTrailing, $0.newerLeading) } ?? 0
    }

    /// The same, for contents entries.
    public static func overlap(older: [ChapterInfo], newer: [ChapterInfo]) -> Int {
        shared(older: older, newer: newer).map { min($0.olderTrailing, $0.newerLeading) } ?? 0
    }
}

/// Book identifiers as files write them, made comparable.
public enum BookIdentifier {
    /// "isbn:9780000000000" (an ISBN-10 is turned into its ISBN-13), "uuid:…" in lower case, or "url:host/path"
    /// (no scheme, no "www.", no fragment, no trailing slash, host in lower case). `nil` for anything else,
    /// such as a number one program gave its own copy, which says nothing about the book.
    public static func normalise(_ raw: String) -> String? {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = text.lowercased()
        for prefix in ["urn:isbn:", "isbn:", "isbn"] where lower.hasPrefix(prefix) {
            var rest = String(lower.dropFirst(prefix.count))
            // "ISBN-13: 978…" and "ISBN 10: …" name the kind of number before it.
            if let label = rest.prefixMatch(of: /[-\s]?1[03]\s*:/) { rest = String(rest[label.range.upperBound...]) }
            return isbn(rest, checked: false)
        }
        for prefix in ["urn:uuid:", "uuid:"] where lower.hasPrefix(prefix) {
            return uuid(String(lower.dropFirst(prefix.count)))
        }
        for prefix in ["http://", "https://", "url:"] where lower.hasPrefix(prefix) {
            return address(String(text.dropFirst(prefix.count)))
        }
        if let found = uuid(lower) { return found }
        return isbn(lower, checked: true)
    }

    /// Every identifier that can be made comparable, each once, in the order given.
    public static func normalised(_ raws: [String]) -> [String] {
        var result: [String] = []
        for raw in raws {
            if let found = normalise(raw), !result.contains(found) { result.append(found) }
        }
        return result
    }

    /// `checked` asks for a correct check digit, for a bare number that may be anything.
    private static func isbn(_ text: String, checked: Bool) -> String? {
        var digits: [Int] = []
        for character in text {
            if let digit = character.wholeNumberValue, character.isASCII { digits.append(digit) }
            else if character == "x", digits.count == 9 { digits.append(10) }
            else if character == "-" || character == " " || character == ":" { continue }
            else { return nil }
        }
        switch digits.count {
        case 10:
            guard !digits[..<9].contains(10) else { return nil }
            if checked {
                let sum = digits.enumerated().reduce(0) { $0 + (10 - $1.offset) * $1.element }
                guard sum % 11 == 0 else { return nil }
            }
            let body = [9, 7, 8] + digits[..<9]
            return "isbn:" + (body + [check13(body)]).map(String.init).joined()
        case 13:
            guard !digits.contains(10) else { return nil }
            if checked { guard [9, 7, 8] == Array(digits[..<3]) || [9, 7, 9] == Array(digits[..<3]),
                               check13(Array(digits[..<12])) == digits[12] else { return nil } }
            return "isbn:" + digits.map(String.init).joined()
        default:
            return nil
        }
    }

    private static func check13(_ body: [Int]) -> Int {
        let sum = body.enumerated().reduce(0) { $0 + ($1.offset % 2 == 0 ? 1 : 3) * $1.element }
        return (10 - sum % 10) % 10
    }

    private static func uuid(_ text: String) -> String? {
        let bare = text.trimmingCharacters(in: CharacterSet(charactersIn: "{}"))
        guard bare.wholeMatch(of: /[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}/) != nil else { return nil }
        return "uuid:" + bare
    }

    private static func address(_ text: String) -> String? {
        var rest = text.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? text
        let end = rest.firstIndex { $0 == "/" || $0 == "?" } ?? rest.endIndex
        var host = rest[..<end].lowercased()
        if host.hasPrefix("www.") { host.removeFirst(4) }
        guard !host.isEmpty, !host.contains(" ") else { return nil }
        rest = String(rest[end...])
        if let query = rest.firstIndex(of: "?") {
            var path = rest[..<query]
            while path.hasSuffix("/") { path.removeLast() }
            rest = String(path + rest[query...])
        } else {
            while rest.hasSuffix("/") { rest.removeLast() }
        }
        return "url:" + host + rest
    }
}
