import Foundation

/// How a word or phrase is looked for.
public struct SearchOptions: Hashable, Sendable {
    /// Capitals and accents count: "River" does not find "river", "e" does not find "é".
    public var matchCase = false
    /// Only whole words: "rain" does not find "rainbow".
    public var wholeWord = false

    public init(matchCase: Bool = false, wholeWord: Bool = false) {
        self.matchCase = matchCase
        self.wholeWord = wholeWord
    }
}

/// One place where the words were found, with a little of the text around them.
public struct SearchHit: Hashable, Sendable, Identifiable {
    public var chapter: Int
    public var block: Int
    /// Where the found words start in the block's text, in UTF-16 units, and how many units they span.
    public var offset: Int
    public var length: Int
    /// The text as the block has it: the words found, and some of what comes before and after them.
    public var before: String
    public var match: String
    public var after: String

    public var id: String { "\(chapter):\(block):\(offset)" }

    public init(chapter: Int, block: Int, offset: Int, length: Int, before: String, match: String, after: String) {
        self.chapter = chapter
        self.block = block
        self.offset = offset
        self.length = length
        self.before = before
        self.match = match
        self.after = after
    }

    /// True when this place comes before `other` in the book.
    public func precedes(_ other: SearchHit) -> Bool {
        (chapter, block, offset) < (other.chapter, other.block, other.offset)
    }
}

/// Finds words in the text of a chapter.
///
/// Invisible hyphens inside words are passed over, and any run of spaces, tabs or no-break spaces matches any
/// other, so a phrase is found however the book spaces it. Without "match case", capitals and accents are
/// ignored.
public enum BookSearch {
    /// How much text is kept on each side of the words found.
    static let contextBefore = 32
    static let contextAfter = 48

    /// The find a place stands on, among finds in reading order: the one that starts there, or else the first after
    /// it, or else the last. A book opened at a find of the shelf's search steps through the book's finds from the
    /// one that was tapped. Nil when there are no finds.
    public static func index(of place: (chapter: Int, block: Int, offset: Int), in hits: [SearchHit]) -> Int? {
        guard !hits.isEmpty else { return nil }
        if let exact = hits.firstIndex(where: { ($0.chapter, $0.block, $0.offset) == place }) { return exact }
        return hits.firstIndex { ($0.chapter, $0.block, $0.offset) >= place } ?? hits.count - 1
    }

    /// `next`, for a book of pages, is the next page's blocks: words that go on over the page break ("beau-" +
    /// "tiful", a phrase cut by the break) are found where they start (`PageBreakJoin`).
    public static func hits(in blocks: [Block], chapter: Int, query: String, options: SearchOptions, next: [Block]? = nil) -> [SearchHit] {
        var found: [SearchHit] = []
        for (index, block) in blocks.enumerated() {
            let text = next == nil ? searchable(block) : joiningLineHyphens(searchable(block))
            found += hits(inText: text, chapter: chapter, block: index, query: query, options: options)
        }
        if let next { found += hits(across: blocks, next, chapter: chapter, query: query, options: options, known: found) }
        return found
    }

    /// The block's text as a search reads it, place for place: running heads and other runs that are not drawn are
    /// spaces, and a word split at a line end by a hyphen of the print (`.wrapHyphen`, then its `.wrap`) is whole, its
    /// hyphen and line break made invisible hyphens, which the search passes over.
    public static func searchable(_ block: Block) -> String {
        let runs = block.runs
        guard runs.contains(where: { $0.role == .hidden || $0.role == .wrapHyphen }) else { return block.plainText }
        var units: [UniChar] = []
        var joinsWord = false
        for (number, run) in runs.enumerated() {
            let inside = run.role == .wrapHyphen && runs[(number + 1)...].contains { $0.role == nil && !$0.text.isEmpty }
            let invisible = inside || (run.role == .wrap && joinsWord)
            for unit in run.text.utf16 {
                if invisible { units.append(0xAD) } else if run.role == .hidden, unit != 0x0A { units.append(0x20) } else { units.append(unit) }
            }
            if inside { joinsWord = true } else if run.role != .wrap { joinsWord = false }
        }
        return String(utf16CodeUnits: units, count: units.count)
    }

    /// The text of a page with each word split by a hyphen at a line end ("beau-⏎tiful", a letter, a hyphen, a line
    /// break, a letter in lower case) made whole, place for place: the hyphen and the break become invisible hyphens.
    static func joiningLineHyphens(_ text: String) -> String {
        var units = Array(text.utf16)
        guard units.count > 3, units.contains(0x0A) else { return text }
        func isLetter(_ unit: UInt16, lower: Bool) -> Bool {
            guard let scalar = Unicode.Scalar(unit) else { return false }
            return lower ? scalar.properties.isLowercase : scalar.properties.isAlphabetic
        }
        var changed = false
        for index in 1..<(units.count - 2) where units[index + 1] == 0x0A && (units[index] == 0x2D || units[index] == 0x2010)
            && isLetter(units[index - 1], lower: false) && isLetter(units[index + 2], lower: true) {
            units[index] = 0xAD
            units[index + 1] = 0xAD
            changed = true
        }
        return changed ? String(utf16CodeUnits: units, count: units.count) : text
    }

    /// The finds that start in the last text of a page and go on into the next page's first, as one find in the
    /// page's last block, cut at its end; finds already made inside that block are not made again.
    static func hits(across blocks: [Block], _ next: [Block], chapter: Int, query: String, options: SearchOptions, known: [SearchHit]) -> [SearchHit] {
        func hasText(_ block: Block) -> Bool { block.plainText.contains { $0.isLetter || $0.isNumber } }
        guard let last = blocks.lastIndex(where: hasText), let first = next.first(where: hasText) else { return [] }
        let end = joiningLineHyphens(searchable(blocks[last])), start = searchable(first)
        guard let join = PageBreakJoin.join(end, start, flowsOn: blocks[last].style?.flowsOn == true) else { return [] }
        // The page's own text, with the hyphen at its end invisible for a joined word, then the next page's start.
        var head = Array(end.utf16)
        while let unit = head.last, isReaderSpace(unit) { head.removeLast() }
        if join == .word, !head.isEmpty { head[head.count - 1] = 0xAD }
        let length = head.count
        let ahead = Array(start.utf16.drop { isReaderSpace($0) }.prefix(query.utf16.count * 2 + 64))
        let joined = head + (join == .space ? [0x20] : []) + ahead
        let text = String(utf16CodeUnits: joined, count: joined.count)
        let taken = Set(known.filter { $0.block == last }.map(\.offset))
        return hits(inText: text, chapter: chapter, block: last, query: query, options: options).compactMap { hit in
            guard hit.offset < length, hit.offset + hit.length > length, !taken.contains(hit.offset) else { return nil }
            var cut = hit
            cut.length = length - hit.offset
            return cut
        }
    }

    /// The finds in the text of one block, `block` of `chapter`, as `hits(in:...)` finds them there.
    public static func hits(inText plain: String, chapter: Int, block: Int, query: String, options: SearchOptions,
                            limit: Int = .max) -> [SearchHit] {
        let wanted = normalised(query as NSString).text.trimmingCharacters(in: .whitespaces)
        let original = plain as NSString
        guard !wanted.isEmpty, original.length >= 1, limit > 0 else { return [] }
        var compare: NSString.CompareOptions = []
        if !options.matchCase { compare.formUnion([.caseInsensitive, .diacriticInsensitive, .widthInsensitive]) }
        var found: [SearchHit] = []
        let (text, map) = normalised(original)
        let flat = text as NSString
        var search = NSRange(location: 0, length: flat.length)
        while search.length > 0, found.count < limit {
            let range = flat.range(of: wanted, options: compare, range: search)
            guard range.location != NSNotFound, range.length > 0 else { break }
            search = NSRange(location: NSMaxRange(range), length: flat.length - NSMaxRange(range))
            if options.wholeWord, !isWordEdge(flat, before: range.location) || !isWordEdge(flat, before: NSMaxRange(range)) { continue }
            let start = map[range.location], end = map[NSMaxRange(range) - 1] + 1
            found.append(hit(in: original, chapter: chapter, block: block, range: NSRange(location: start, length: end - start)))
        }
        return found
    }

    /// The text as a search that ignores capitals and accents compares it: invisible hyphens out, every run of spaces
    /// one space, capitals, accents and widths folded away. Text that holds the folded words is where such a search
    /// may find them; the shelf's search through every book looks in this form first (`TextIndexFile`).
    public static func folded(_ text: String) -> String {
        normalised(text as NSString).text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
    }

    private static func hit(in text: NSString, chapter: Int, block: Int, range: NSRange) -> SearchHit {
        var from = max(range.location - contextBefore, 0)
        // The context starts and ends on whole words where it can.
        if from > 0 {
            let space = text.rangeOfCharacter(from: .whitespacesAndNewlines, options: [], range: NSRange(location: from, length: range.location - from))
            if space.location != NSNotFound { from = NSMaxRange(space) }
        }
        var to = min(NSMaxRange(range) + contextAfter, text.length)
        if to < text.length {
            let space = text.rangeOfCharacter(from: .whitespacesAndNewlines, options: .backwards,
                                              range: NSRange(location: NSMaxRange(range), length: to - NSMaxRange(range)))
            if space.location != NSNotFound { to = space.location }
        }
        from = text.rangeOfComposedCharacterSequence(at: from).location
        if to < text.length { to = text.rangeOfComposedCharacterSequence(at: to).location }
        func clean(_ part: NSRange) -> String {
            text.substring(with: part).replacingOccurrences(of: "\u{AD}", with: "")
                .components(separatedBy: .newlines).joined(separator: " ")
        }
        var before = clean(NSRange(location: from, length: range.location - from))
        var after = clean(NSRange(location: NSMaxRange(range), length: max(to - NSMaxRange(range), 0)))
        if from > 0 { before = "…" + before.drop { $0 == " " } }
        if to < text.length { after += "…" }
        return SearchHit(chapter: chapter, block: block, offset: range.location, length: range.length, before: before,
                         match: clean(range), after: after)
    }

    /// The text without invisible hyphens and with every run of spaces made one space, and for each of its
    /// characters the index in `text` it came from.
    static func normalised(_ text: NSString) -> (text: String, map: [Int]) {
        var units: [UniChar] = []
        var map: [Int] = []
        units.reserveCapacity(text.length)
        map.reserveCapacity(text.length)
        var lastWasSpace = false
        for index in 0..<text.length {
            let unit = text.character(at: index)
            if unit == 0xAD { continue }
            if isReaderSpace(unit) {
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

    /// True when no letter or digit touches both sides of a place in the text.
    private static func isWordEdge(_ text: NSString, before index: Int) -> Bool {
        guard index > 0, index < text.length else { return true }
        // Whole characters on each side, so a letter outside the basic plane is read as one and an emoji is not a letter.
        let before = text.substring(with: text.rangeOfComposedCharacterSequence(at: index - 1))
        let after = text.substring(with: text.rangeOfComposedCharacterSequence(at: index))
        func isWord(_ character: String) -> Bool {
            character.unicodeScalars.first.map { CharacterSet.alphanumerics.contains($0) } ?? false
        }
        return !(isWord(before) && isWord(after))
    }
}
