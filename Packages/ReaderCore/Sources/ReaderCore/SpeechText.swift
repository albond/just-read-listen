import Foundation
import NaturalLanguage

/// A sentence to be read aloud: where it stands in its chapter and what is said.
public struct SpokenSentence: Hashable, Sendable {
    public var chapter: Int
    public var block: Int
    /// Where the sentence starts in the block's text, in UTF-16 units, and how many units it spans.
    public var offset: Int
    public var length: Int
    /// The words as they are said: without invisible hyphens, line breaks made spaces.
    public var text: String
    /// The sentence as the block has it, to find it again in the text on screen.
    public var original: String
    /// True for the last piece of a paragraph or heading, where the longer pause between paragraphs goes.
    public var endsParagraph: Bool
    /// The language the book says the sentence is in (its run's, then its block's); nil when it says nothing.
    public var language: String?
    /// The sentence goes on over a page break, and `text` says the first piece of the next chapter too
    /// (`SpeechText.carried`): that piece is not said again when the voice reaches it.
    public var carriesNext = false

    /// Canonical coordinates from the chapter as it was cut, even when the screen still shows another chapter.
    fileprivate var blockStart = 0
    fileprivate var chapterLength = 0
    fileprivate var blockSnippet = ""

    public func readingPosition(atOriginalOffset within: Int) -> ReadingPosition {
        let at = offset + min(max(within, 0), length)
        let exact = blockStart + at
        return ReadingPosition(chapter: chapter, block: block,
                               fractionInChapter: chapterLength > 0 ? Double(exact) / Double(chapterLength) : 0,
                               snippet: blockSnippet, offset: at, char: chapterLength > 0 ? exact : nil)
    }

    public init(chapter: Int, block: Int, offset: Int, length: Int, text: String, original: String, endsParagraph: Bool = false,
                language: String? = nil) {
        self.chapter = chapter
        self.block = block
        self.offset = offset
        self.length = length
        self.text = text
        self.original = original
        self.endsParagraph = endsParagraph
        self.language = language
    }
}

/// How much is read at a time: each piece is said on its own, with the pause between pieces after it.
public enum SpeechUnit: String, CaseIterable, Codable, Sendable {
    /// Parts of sentences, cut at commas, semicolons, colons and dashes: short pieces, steady pauses.
    case phrase
    /// Whole sentences.
    case sentence
    /// Whole paragraphs; a very long one is read in groups of sentences.
    case paragraph
}

public extension SpokenSentence {
    /// A place in the words as said, as a place in the sentence as the book has it: invisible hyphens are left
    /// out of what is said, and a line break of two characters becomes one space.
    func originalOffset(ofSaid location: Int) -> Int {
        let units = Array(original.utf16)
        var said = 0, index = 0
        while index < units.count, said < location {
            if units[index] == 0xAD { index += 1; continue }
            if units[index] == 0x0D, index + 1 < units.count, units[index + 1] == 0x0A { index += 1 }
            index += 1
            said += 1
        }
        return index
    }

    /// The part of the sentence the voice has said once it begins the word at `location` in the words as said: from
    /// the start of the sentence as the book has it through the end of that word, in UTF-16 units, with its text.
    /// The mark of the spoken sentence grows by it word by word, so it moves with the voice. Nil before the first
    /// word.
    func said(throughWordAt location: Int) -> (length: Int, text: String)? {
        let units = Array(original.utf16)
        var end = min(originalOffset(ofSaid: max(location, 0)), units.count)
        // Through the word: up to the next space or line break, past any spaces before it.
        func isSpace(_ unit: UInt16) -> Bool {
            guard let scalar = Unicode.Scalar(unit) else { return false }
            return scalar.properties.isWhitespace
        }
        while end < units.count, isSpace(units[end]) { end += 1 }
        while end < units.count, !isSpace(units[end]) { end += 1 }
        end = min(end, length > 0 ? length : units.count)
        guard end > 0 else { return nil }
        return (end, String(decoding: units[0..<end], as: UTF16.self))
    }
}

/// Cuts the text of a chapter into the sentences it is read aloud in.
public enum SpeechText {
    /// Every sentence of the chapter, in order. Headings are read as sentences of their own; pictures and
    /// separators are passed over.
    public static func sentences(in blocks: [Block], chapter: Int, language: String? = nil, unit: SpeechUnit = .sentence) -> [SpokenSentence] {
        let tokenizer = NLTokenizer(unit: .sentence)
        if let language { tokenizer.setLanguage(NLLanguage(rawValue: language)) }
        let starts = ChapterText.starts(of: blocks)
        var result: [SpokenSentence] = []
        for (index, block) in blocks.enumerated() {
            switch block {
            case .heading, .paragraph: break
            default: continue
            }
            let text = block.plainText
            guard text.contains(where: { $0.isLetter || $0.isNumber }) else { continue }
            let units = text as NSString
            // Runs that are not read (a list marker, a note mark, a hidden run, the hyphen of a joined wrap) are said
            // as spaces of the same length, so every place in what is said is still a place in the block.
            let runs = block.runs
            var said = units
            var languages: [(start: Int, language: String?)] = []
            var start = 0
            var masked: [UniChar]?
            // A word split at a line end by a hyphen of the print (`.wrapHyphen`, then its `.wrap`) is said whole: the
            // hyphen and the line break become invisible hyphens, which the voice and `originalOffset` pass over.
            var joinsWord = false
            var joined = false
            for (number, run) in runs.enumerated() {
                let length = (run.text as NSString).length
                languages.append((start, run.language))
                let role = run.role
                // A hyphen at the very end of the block (the end of a page) stays: the join over the page break
                // decides it (`carried`).
                let inside = role == .wrapHyphen && runs[(number + 1)...].contains { $0.role == nil && !$0.text.isEmpty }
                let invisible = inside || (role == .wrap && joinsWord)
                if role == .marker || role == .noteRef || role == .hidden || invisible {
                    if masked == nil {
                        var all = [UniChar](repeating: 0, count: units.length)
                        units.getCharacters(&all, range: NSRange(location: 0, length: units.length))
                        masked = all
                    }
                    for index in start..<min(start + length, units.length) {
                        if invisible {
                            masked![index] = 0xAD
                            joined = true
                        } else if masked![index] != 0xAD && masked![index] != 0x0D && masked![index] != 0x0A {
                            masked![index] = 0x20
                        }
                    }
                }
                if inside { joinsWord = true } else if role != .wrap { joinsWord = false }
                start += length
            }
            if let masked { said = String(utf16CodeUnits: masked, count: masked.count) as NSString }
            // The sentence as the book has it, with the joined hyphens invisible, so a place in what is said is found
            // in it (`originalOffset`); every other character as the block has it.
            var spelled = units
            if joined, let masked {
                var plain = [UniChar](repeating: 0, count: units.length)
                units.getCharacters(&plain, range: NSRange(location: 0, length: units.length))
                for index in plain.indices where masked[index] == 0xAD { plain[index] = 0xAD }
                spelled = String(utf16CodeUnits: plain, count: plain.count) as NSString
            }
            let blockLanguage = block.style?.language
            var spans: [NSRange] = []
            tokenizer.string = text
            tokenizer.enumerateTokens(in: text.startIndex..<text.endIndex) { range, _ in
                if let span = trimmed(NSRange(range, in: text), in: units) { spans.append(span) }
                return true
            }
            // The tokenizer cuts after "Mrs." and "Т. Г."; those cuts are joined back.
            spans = SentenceJoins.mend(spans, in: units, language: language)
            switch unit {
            case .sentence: break
            case .phrase: spans = spans.flatMap { phrases(of: $0, in: units) }
            case .paragraph: spans = paragraphs(of: spans)
            }
            let snippet = String(text.prefix(48))
            var pieces: [SpokenSentence] = []
            for span in spans {
                let original = spelled.substring(with: span)
                let words = spoken(said.substring(with: span))
                guard words.contains(where: { $0.isLetter || $0.isNumber }) else { continue }
                // The language of the first word said: a mark or a hidden run before it says nothing.
                var first = span.location
                while first < NSMaxRange(span) - 1, said.character(at: first) == 0x20 { first += 1 }
                let language = languages.last { $0.start <= first }?.language ?? blockLanguage
                var sentence = SpokenSentence(chapter: chapter, block: index, offset: span.location, length: span.length,
                                              text: words, original: original, language: language)
                sentence.blockStart = starts[index]
                sentence.chapterLength = starts[blocks.count]
                sentence.blockSnippet = snippet
                pieces.append(sentence)
            }
            if !pieces.isEmpty { pieces[pieces.count - 1].endsParagraph = true }
            result += pieces
        }
        return result
    }

    /// The longest text read as one piece; longer paragraphs are read in groups of sentences.
    static let longestPiece = 600

    /// A range without the blank characters at its ends; nil when nothing is left.
    private static func trimmed(_ range: NSRange, in units: NSString) -> NSRange? {
        var span = range
        while span.length > 0, isReaderSpace(units.character(at: span.location)) { span.location += 1; span.length -= 1 }
        while span.length > 0, isReaderSpace(units.character(at: NSMaxRange(span) - 1)) { span.length -= 1 }
        return span.length > 0 ? span : nil
    }

    /// A sentence cut after commas, semicolons, colons and dashes that are followed by a space, and after the
    /// full-width marks of Chinese and Japanese, which have none. A piece too short to stand alone is joined to the
    /// next, so the voice does not stop after every word.
    private static func phrases(of sentence: NSRange, in units: NSString) -> [NSRange] {
        let breakers: Set<UniChar> = [0x2C, 0x3B, 0x3A, 0x2014, 0x2013]
        let wide: Set<UniChar> = [0xFF0C, 0x3001, 0xFF1B, 0xFF1A]
        var cuts: [Int] = []
        var index = sentence.location
        let end = NSMaxRange(sentence)
        while index < end - 1 {
            let unit = units.character(at: index)
            if wide.contains(unit) {
                cuts.append(index + 1)
            } else if breakers.contains(unit), isReaderSpace(units.character(at: index + 1)), !isRange(at: index, in: units) {
                cuts.append(index + 1)
            }
            index += 1
        }
        var pieces: [NSRange] = []
        var start = sentence.location
        for cut in cuts + [end] {
            guard let piece = trimmed(NSRange(location: start, length: cut - start), in: units) else { start = cut; continue }
            if let last = pieces.last, isShort(units.substring(with: last)) {
                pieces[pieces.count - 1] = NSRange(location: last.location, length: NSMaxRange(piece) - last.location)
            } else {
                pieces.append(piece)
            }
            start = cut
        }
        // A short last piece goes with the one before it.
        if pieces.count > 1, let last = pieces.last, isShort(units.substring(with: last)) {
            pieces.removeLast()
            pieces[pieces.count - 1] = NSRange(location: pieces[pieces.count - 1].location, length: NSMaxRange(last) - pieces[pieces.count - 1].location)
        }
        return pieces.isEmpty ? [sentence] : pieces
    }

    /// The sentences of a paragraph joined into one piece, or into groups no longer than `longestPiece`.
    private static func paragraphs(of sentences: [NSRange]) -> [NSRange] {
        var groups: [NSRange] = []
        for sentence in sentences {
            if let last = groups.last, NSMaxRange(sentence) - last.location <= longestPiece {
                groups[groups.count - 1] = NSRange(location: last.location, length: NSMaxRange(sentence) - last.location)
            } else {
                groups.append(sentence)
            }
        }
        return groups
    }

    /// Fewer than three words; in Chinese or Japanese, written without spaces, fewer than six letters.
    private static func isShort(_ text: String) -> Bool {
        let unspaced = text.unicodeScalars.contains { (0x3040...0x30FF).contains($0.value) || (0x3400...0x9FFF).contains($0.value) }
        return unspaced ? text.filter(\.isLetter).count < 6 : text.split { $0.isWhitespace }.count < 3
    }

    /// An en dash between numbers, "10–20" or "10 – 20": a range, read as it is written, not as a pause.
    private static func isRange(at index: Int, in units: NSString) -> Bool {
        guard units.character(at: index) == 0x2013 else { return false }
        func digit(from start: Int, step: Int) -> Bool {
            var place = start + step
            while place >= 0, place < units.length, isReaderSpace(units.character(at: place)) { place += step }
            guard place >= 0, place < units.length else { return false }
            let unit = units.character(at: place)
            return unit >= 0x30 && unit <= 0x39
        }
        return digit(from: index, step: -1) && digit(from: index, step: 1)
    }

    /// The words as a voice should get them. Invisible hyphens go and line breaks become spaces; dashes become
    /// commas and marks that voices read out by name ("asterisk", "underscore") become spaces. Each mark is
    /// replaced by one character, so places in what is said still match places in the book.
    static func spoken(_ original: String) -> String {
        var units: [UniChar] = []
        units.reserveCapacity(original.utf16.count)
        let raw = Array(original.utf16)
        let text = original as NSString
        var index = 0
        while index < raw.count {
            let unit = raw[index]
            switch unit {
            case 0xAD: break
            case 0x0D where index + 1 < raw.count && raw[index + 1] == 0x0A:
                units.append(0x20)
                index += 1
            case 0x0A, 0x0D, 0x2028, 0x2029: units.append(0x20)
            case 0x2013 where isRange(at: index, in: text): units.append(0x2D)
            case 0x2014, 0x2013, 0x2015: units.append(0x2C)
            case 0x2A, 0x5F, 0x23, 0x7E, 0x7C: units.append(0x20)
            default: units.append(unit)
            }
            index += 1
        }
        return String(utf16CodeUnits: units, count: units.count)
    }

    /// The last piece of a page said together with the first piece of the next page, when the sentence goes on over
    /// the break (`PageBreakJoin`): one sentence, with no pause in it. The piece keeps its own place, so the mark on
    /// the page stays on the page's part; nil when the sentence ends at the break. `flowsOn` is the block's own word.
    public static func carried(_ last: SpokenSentence, into next: SpokenSentence?, flowsOn: Bool = false) -> SpokenSentence? {
        guard let next, last.endsParagraph, let join = PageBreakJoin.join(last.text, next.text, flowsOn: flowsOn) else { return nil }
        var said = last.text
        while said.last?.isWhitespace == true { said.removeLast() }
        let rest = next.text.drop(while: \.isWhitespace)
        switch join {
        case .word: said.removeLast()
        case .space: said += " "
        case .close: break
        }
        var joined = last
        joined.text = said + rest
        joined.endsParagraph = next.endsParagraph
        joined.carriesNext = true
        return joined
    }

    /// Where a sentence being said stands among its chapter's sentences: at `hint`, the index it was handed to the
    /// voice from, when the sentence there starts at the same place; else the sentence that starts there. A sentence
    /// carried over a page break (`carried`) says more words than the one it was made from, so it is found by its
    /// place, never by its words. Nil when the chapter was cut anew and no sentence starts there.
    public static func index(of sentence: SpokenSentence, in sentences: [SpokenSentence], hint: Int? = nil) -> Int? {
        func same(_ other: SpokenSentence) -> Bool {
            other.chapter == sentence.chapter && other.block == sentence.block && other.offset == sentence.offset
        }
        if let hint, sentences.indices.contains(hint), same(sentences[hint]) { return hint }
        return sentences.firstIndex(where: same)
    }

    /// The sentence to start from for a place in the chapter: the one that holds it, or the first after it.
    public static func start(in sentences: [SpokenSentence], block: Int, offset: Int) -> Int {
        sentences.firstIndex { ($0.block, $0.offset + $0.length) > (block, offset) } ?? max(sentences.count - 1, 0)
    }
}
