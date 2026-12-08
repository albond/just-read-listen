import Foundation

/// Sentences of a book: LiveKit's rule-based splitter, then our book rules applied on top of its pieces.
/// Positions are code points of the original text; `ClipBridge.range(of:in:)` turns them into an `NSRange`.
public struct BookSentenceTokenizer: SentenceTokenizer {
    public var language: String
    public var minSentenceLength: Int

    public init(language: String, minSentenceLength: Int = 0) {
        self.language = language
        self.minSentenceLength = minSentenceLength
    }

    static let closing: Set<Unicode.Scalar> = ["»", "”", "’", "\"", "'", ")", "]", "}", "」", "』", "）", "】", "〉", "》", "›", "〕", "］", "｝"]
    static let opening: Set<Unicode.Scalar> = ["«", "“", "„", "‘", "\"", "'", "(", "[", "「", "『", "（", "【", "〈", "《", "‹"]
    static let dashes: Set<Unicode.Scalar> = ["—", "–", "-", "―"]

    public func tokenize(_ text: String, language: String? = nil) -> [String] {
        split(text).map(\.text)
    }

    public func stream(language: String? = nil) -> BufferedTokenStream {
        let rules = self
        return BufferedTokenStream(tokenize: { .spans(rules.split($0)) }, minTokenLength: minSentenceLength, minContextLength: 10)
    }

    /// Sentences with their places in the text.
    public func split(_ input: String) -> [TokenSpan] {
        let text = PyString.scalars(input)
        // LiveKit's pieces with no merging of its own, placed again in the original text: its positions skip
        // blank pieces, and the book needs every sentence exactly where it is.
        var pieces: [(start: Int, end: Int)] = []
        var cursor = 0
        let flat = text.map { $0 == "\n" ? Unicode.Scalar(" ") : $0 }
        for piece in BasicSentence.split(input, minSentenceLength: 0) {
            let wanted = PyString.scalars(piece.text)
            let found = PyString.find(flat, wanted, from: cursor)
            guard found >= 0 else { continue }
            pieces.append((found, found + wanted.count))
            cursor = found + wanted.count
        }

        let moved = moveClosingQuotes(pieces, text)
        pieces = splitAfterEllipses(moved.pieces, text)
        pieces = join(pieces, text, afterQuotes: moved.starts)

        var result: [TokenSpan] = []
        var pending: (start: Int, end: Int)?
        for piece in pieces {
            let merged = pending.map { ($0.start, piece.end) } ?? piece
            if merged.1 - merged.0 < minSentenceLength && piece.end < text.count {
                pending = merged
                continue
            }
            pending = nil
            result.append(span(merged.0, merged.1, text))
        }
        if let pending { result.append(span(pending.start, pending.end, text)) }
        return result
    }

    private func span(_ start: Int, _ end: Int, _ text: [Unicode.Scalar]) -> TokenSpan {
        // trimmed, with line breaks as spaces, as LiveKit gives its sentences
        var lower = start, upper = end
        while lower < upper, PyString.isSpace(text[lower]) { lower += 1 }
        while upper > lower, PyString.isSpace(text[upper - 1]) { upper -= 1 }
        let body = text[lower..<upper].map { $0 == "\n" ? Unicode.Scalar(" ") : $0 }
        return TokenSpan(PyString.string(body), lower, upper)
    }

    // MARK: Rules

    /// The pieces, and where a piece now starts after its closing quotes were moved off it.
    private func moveClosingQuotes(_ pieces: [(start: Int, end: Int)], _ text: [Unicode.Scalar]) -> (pieces: [(start: Int, end: Int)], starts: Set<Int>) {
        var result = pieces
        var quoteMoved: Set<Int> = []
        guard result.count > 1 else { return (result, quoteMoved) }
        for i in 1..<result.count {
            var start = result[i].start
            while start < result[i].end, Self.closing.contains(text[start]) { start += 1 }
            if start > result[i].start, result[i - 1].end == result[i].start || text[result[i - 1].end..<result[i].start].allSatisfy(PyString.isSpace) {
                // the quotes go to the sentence before, right after its end mark
                let quotes = result[i].start..<start
                if result[i - 1].end <= quotes.lowerBound {
                    result[i - 1].end = quotes.upperBound
                }
                result[i].start = start
                quoteMoved.insert(start)
            }
        }
        let kept = result.filter { piece in
            text[piece.start..<piece.end].contains { !PyString.isSpace($0) }
        }
        return (kept, quoteMoved)
    }

    private func splitAfterEllipses(_ pieces: [(start: Int, end: Int)], _ text: [Unicode.Scalar]) -> [(start: Int, end: Int)] {
        var result: [(start: Int, end: Int)] = []
        for piece in pieces {
            var start = piece.start
            var i = piece.start
            while i < piece.end {
                var markEnd = -1
                if text[i] == "…" {
                    markEnd = i + 1
                } else if text[i] == ".", i + 2 < piece.end, text[i + 1] == ".", text[i + 2] == "." {
                    markEnd = i + 3
                    while markEnd < piece.end, text[markEnd] == "." { markEnd += 1 }
                }
                guard markEnd > 0 else { i += 1; continue }
                // closing quotes stay with the sentence the ellipsis ends
                while markEnd < piece.end, Self.closing.contains(text[markEnd]) { markEnd += 1 }
                if markEnd < piece.end, PyString.isSpace(text[markEnd]), startsCapital(text, markEnd, piece.end) {
                    result.append((start, markEnd))
                    start = markEnd
                }
                i = markEnd
            }
            result.append((start, piece.end))
        }
        return result
    }

    private func join(_ pieces: [(start: Int, end: Int)], _ text: [Unicode.Scalar], afterQuotes: Set<Int>) -> [(start: Int, end: Int)] {
        guard var current = pieces.first else { return [] }
        var result: [(start: Int, end: Int)] = []
        let abbreviations = BookLanguages.abbreviations(for: language)
        for next in pieces.dropFirst() {
            if continues(text, next) || endsWithInitial(text, current) || endsWithAbbreviation(text, current, abbreviations)
                || (afterQuotes.contains(next.start) && continuesAfterQuote(text, next)) {
                current.end = next.end
            } else {
                result.append(current)
                current = next
            }
        }
        result.append(current)
        return result
    }

    /// After a closing quote, the piece goes on with a letter that is not a capital: lower case, or a script
    /// without case, as in Japanese 「行こう。」と言った。
    private func continuesAfterQuote(_ text: [Unicode.Scalar], _ piece: (start: Int, end: Int)) -> Bool {
        var i = piece.start
        while i < piece.end, PyString.isSpace(text[i]) || Self.dashes.contains(text[i]) { i += 1 }
        guard i < piece.end else { return false }
        return PyString.isAlpha(text[i]) && !text[i].properties.isUppercase
    }

    /// The first character of the piece, past spaces, dashes and opening quotes, is a lower-case letter.
    private func continues(_ text: [Unicode.Scalar], _ piece: (start: Int, end: Int)) -> Bool {
        var i = piece.start
        while i < piece.end, PyString.isSpace(text[i]) || Self.dashes.contains(text[i]) || Self.opening.contains(text[i]) { i += 1 }
        guard i < piece.end else { return false }
        return text[i].properties.isLowercase
    }

    /// After spaces, dashes and opening quotes, a capital letter.
    private func startsCapital(_ text: [Unicode.Scalar], _ from: Int, _ end: Int) -> Bool {
        var i = from
        while i < end, PyString.isSpace(text[i]) || Self.dashes.contains(text[i]) || Self.opening.contains(text[i]) { i += 1 }
        return i < end && text[i].properties.isUppercase
    }

    /// " А." or a piece that is only "А.": one capital letter, alone, and a dot.
    private func endsWithInitial(_ text: [Unicode.Scalar], _ piece: (start: Int, end: Int)) -> Bool {
        var end = piece.end
        while end > piece.start, PyString.isSpace(text[end - 1]) { end -= 1 }
        guard end - piece.start >= 2, text[end - 1] == ".", text[end - 2].properties.isUppercase else { return false }
        return end - 2 == piece.start || !PyString.isAlpha(text[end - 3]) && text[end - 3] != "."
    }

    /// The last word before the final dot, with inner dots and hyphens ("т.б", "д-р"), is a known abbreviation.
    private func endsWithAbbreviation(_ text: [Unicode.Scalar], _ piece: (start: Int, end: Int), _ known: Set<String>) -> Bool {
        var end = piece.end
        while end > piece.start, PyString.isSpace(text[end - 1]) { end -= 1 }
        guard end > piece.start, text[end - 1] == "." else { return false }
        var start = end - 1
        while start > piece.start, PyString.isAlpha(text[start - 1]) || text[start - 1] == "." || text[start - 1] == "-"
                || (text[start - 1] == " " && start >= 2 && text[start - 2] == "." && start - 2 > piece.start) {
            start -= 1
        }
        let word = PyString.string(text[start..<(end - 1)]).lowercased().replacingOccurrences(of: " ", with: "")
        if known.contains(word) { return true }
        // "т. б." as two pieces: the last part alone
        if let lastDot = word.lastIndex(of: "."), known.contains(String(word[word.index(after: lastDot)...])) { return true }
        return false
    }
}
