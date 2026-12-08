// Adapted from LiveKit Agents (https://github.com/livekit/agents), Apache License 2.0; modified.
// Source: livekit-agents/livekit/agents/tokenize/blingfire.py (_split_sentences, SentenceTokenizer).

import Foundation
import NaturalLanguage

/// Where sentences end in a text, as code point offsets. Upstream this is the native blingfire library's
/// `text_to_sentences_with_offsets`, a trained model that cannot be reproduced here; the wrapper logic around it
/// is ported exactly and the boundaries come from a pluggable source.
public typealias SentenceBoundaries = @Sendable (String) -> [Int]

public enum BlingfireSentence {
    /// `_DANDA_BOUNDARY_RE`: a danda, plus any closing quotes or brackets it ends, followed by whitespace.
    static let dandaBoundary = PyRegex(#"[।॥]["'”’»)]*(?="# + PyString.spaceClass + ")")
    static let newlines = PyRegex(PyString.spaceClass + #"*\n+"# + PyString.spaceClass + "*")

    /// The boundary source used when none is given: the system's sentence tokenizer, with the whitespace after
    /// each sentence left out of it, as blingfire leaves it out.
    public static let systemBoundaries: SentenceBoundaries = { text in
        let tokenizer = NLTokenizer(unit: .sentence)
        tokenizer.string = text
        let utf16 = Array(text.utf16)
        let map = PyRegex.scalarIndexMap(utf16)
        var ends: [Int] = []
        tokenizer.enumerateTokens(in: text.startIndex..<text.endIndex) { range, _ in
            var end = range.upperBound.utf16Offset(in: text)
            while end > 0, let scalar = Unicode.Scalar(utf16[end - 1]), PyString.isSpace(scalar) { end -= 1 }
            ends.append(map[end])
            return true
        }
        return ends
    }

    /// `_split_sentences(text, min_sentence_len, retain_format)`.
    public static func split(_ input: String, minSentenceLength: Int, retainFormat: Bool = false,
                             boundaries: SentenceBoundaries = BlingfireSentence.systemBoundaries) -> [TokenSpan] {
        let text = PyString.scalars(input)
        if text.isEmpty || PyString.strip(text).isEmpty { return [] }

        // blingfire does not end a sentence at a danda ("।", "॥"), so a danda followed by whitespace ends one too
        let ends = Set(boundaries(input)).union(dandaBoundary.finditer(input).map(\.end)).sorted()

        var sentences: [TokenSpan] = []
        var start = 0
        for end in ends {
            let raw = PyString.slice(text, start, end)
            let rawString = PyString.string(raw)
            let sentence = PyString.strip(newlines.sub(rawString) { _ in " " })
            if sentence.isEmpty || PyString.len(sentence) < minSentenceLength { continue }
            sentences.append(TokenSpan(retainFormat ? rawString : sentence, start, end))
            start = end
        }

        if start < text.count {
            let raw = PyString.slice(text, start)
            if retainFormat {
                sentences.append(TokenSpan(PyString.string(raw), start, text.count))
            } else {
                let sentence = PyString.strip(raw)
                if !sentence.isEmpty { sentences.append(TokenSpan(PyString.string(sentence), start, text.count)) }
            }
        }
        return sentences
    }
}

/// `blingfire.SentenceTokenizer`, with the boundary source passed in.
public struct BlingfireSentenceTokenizer: SentenceTokenizer {
    public var minSentenceLength: Int
    public var streamContextLength: Int
    public var retainFormat: Bool
    public var maxTokenLength: Int?
    public var minTokenLength: Int?
    public var xmlAware: Bool
    public var boundaries: SentenceBoundaries

    public init(minSentenceLength: Int = 20, streamContextLength: Int = 10, retainFormat: Bool = false,
                maxTokenLength: Int? = nil, minTokenLength: Int? = nil, xmlAware: Bool = false,
                boundaries: @escaping SentenceBoundaries = BlingfireSentence.systemBoundaries) {
        self.minSentenceLength = minSentenceLength
        self.streamContextLength = streamContextLength
        self.retainFormat = retainFormat
        self.maxTokenLength = maxTokenLength
        self.minTokenLength = minTokenLength
        self.xmlAware = xmlAware
        self.boundaries = boundaries
    }

    private var function: TokenizeFunction {
        let min = minSentenceLength, retain = retainFormat, source = boundaries
        return { .spans(BlingfireSentence.split($0, minSentenceLength: min, retainFormat: retain, boundaries: source)) }
    }

    public func tokenize(_ text: String, language: String? = nil) -> [String] {
        let tokenize = xmlAware ? XMLMarkup.wrapTokenizer(function) : function
        return tokenize(text).texts
    }

    public func stream(language: String? = nil) -> BufferedTokenStream {
        BufferedTokenStream(tokenize: function, minTokenLength: minTokenLength ?? minSentenceLength,
                            minContextLength: streamContextLength, maxTokenLength: maxTokenLength, xmlAware: xmlAware)
    }
}
