// Adapted from LiveKit Agents (https://github.com/livekit/agents), Apache License 2.0; modified.
// Source: livekit-agents/livekit/agents/tokenize/token_stream.py (BufferedTokenStream, _XML_TAG_RE,
// _has_unclosed_xml_tags, _is_xml_only, _clean_to_orig, _xml_wrap_tokenizer).

import Foundation

/// `BufferedTokenStream` (and `BufferedSentenceStream`, `BufferedWordStream`): text arrives in pieces; whole
/// tokens leave as soon as a later token shows where they end, and the last token is held as context.
///
/// Upstream sends tokens into a channel from inside `push_text` and `flush`; here those calls return the tokens
/// they would have sent, in the same order, and `events` keeps every token sent so far.
public struct BufferedTokenStream: Sendable {
    public enum Failure: Error, Sendable { case closed }

    private let tokenizeFunction: TokenizeFunction
    public let minContextLength: Int
    public let minTokenLength: Int
    public let maxTokenLength: Int?
    public let retainFormat: Bool
    public let xmlAware: Bool
    public private(set) var currentSegmentID = LiveKitTokenizer.shortUUID()
    public private(set) var closed = false

    private var inBuffer: [Unicode.Scalar] = []
    private var outBuffer: [Unicode.Scalar] = []

    public init(tokenize: @escaping TokenizeFunction, minTokenLength: Int, minContextLength: Int,
                maxTokenLength: Int? = nil, retainFormat: Bool = false, xmlAware: Bool = false) {
        self.tokenizeFunction = xmlAware ? XMLMarkup.wrapTokenizer(tokenize) : tokenize
        self.minContextLength = minContextLength
        self.minTokenLength = minTokenLength
        self.maxTokenLength = maxTokenLength
        self.retainFormat = retainFormat
        self.xmlAware = xmlAware
    }

    private func tooLong(_ tokText: [Unicode.Scalar]) -> Bool {
        // `if self._max_token_len and ...`: zero or nil means no cap
        guard let max = maxTokenLength, max != 0, !outBuffer.isEmpty else { return false }
        return outBuffer.count + 1 + tokText.count > max
    }

    @discardableResult
    public mutating func push(_ text: String) throws(Failure) -> [TokenData] {
        guard !closed else { throw .closed }
        if text.isEmpty { return [] }
        var sent: [TokenData] = []
        inBuffer += text.unicodeScalars

        if inBuffer.count < minContextLength { return sent }

        while true {
            var tokens = tokenizeFunction(PyString.string(inBuffer))
            if tokens.count <= 1 { break }

            let tokText: [Unicode.Scalar]
            let spanEnd: Int?
            switch tokens {
            case .spans(let spans):
                tokText = PyString.scalars(spans[0].text)
                spanEnd = spans[0].end
            case .plain(let list):
                tokText = PyString.scalars(list[0])
                spanEnd = nil
            }

            // never emit a token that would split an XML tag
            if xmlAware && XMLMarkup.hasUnclosedTags(PyString.string(tokText)) { break }

            switch tokens {
            case .spans(var spans): spans.removeFirst(); tokens = .spans(spans)
            case .plain(var list): list.removeFirst(); tokens = .plain(list)
            }

            // if adding this sentence would exceed the cap, emit what there is first
            if tooLong(tokText) {
                sent.append(TokenData(segmentID: currentSegmentID, token: PyString.string(outBuffer)))
                outBuffer = []
            }
            if !outBuffer.isEmpty { outBuffer.append(" ") }
            outBuffer += tokText
            if outBuffer.count >= minTokenLength {
                sent.append(TokenData(segmentID: currentSegmentID, token: PyString.string(outBuffer)))
                outBuffer = []
            }

            if let spanEnd {
                inBuffer = PyString.slice(inBuffer, spanEnd)
            } else {
                let tokI = max(PyString.find(inBuffer, tokText), 0)
                inBuffer = PyString.lstrip(PyString.slice(inBuffer, tokI + tokText.count))
            }
        }
        events += sent
        return sent
    }

    @discardableResult
    public mutating func flush() throws(Failure) -> [TokenData] {
        guard !closed else { throw .closed }
        var sent: [TokenData] = []
        if !inBuffer.isEmpty || !outBuffer.isEmpty {
            let tokens = tokenizeFunction(PyString.string(inBuffer))
            for token in tokens.texts {
                let tokText = PyString.scalars(token)
                // the cap holds here too: emit the buffer before it would overflow, then keep batching
                if tooLong(tokText) {
                    sent.append(TokenData(segmentID: currentSegmentID, token: PyString.string(outBuffer)))
                    outBuffer = []
                }
                if !outBuffer.isEmpty { outBuffer.append(" ") }
                outBuffer += tokText
            }
            if !outBuffer.isEmpty {
                sent.append(TokenData(segmentID: currentSegmentID, token: PyString.string(outBuffer)))
            }
        }
        currentSegmentID = LiveKitTokenizer.shortUUID()
        inBuffer = []
        outBuffer = []
        events += sent
        return sent
    }

    @discardableResult
    public mutating func endInput() throws(Failure) -> [TokenData] {
        let sent = try flush()
        closed = true
        return sent
    }

    /// `aclose()`.
    public mutating func close() { closed = true }

    /// Every token sent so far, in order: what iterating the upstream stream yields.
    public private(set) var events: [TokenData] = []
}

/// The XML helpers of `token_stream.py`, used when markup must stay whole.
public enum XMLMarkup {
    /// `_XML_TAG_RE`: the name starts with a letter, so "<5>" or "<3 wins>" are not tags.
    public static let tagRE = PyRegex("<(/?)([A-Za-z]" + PyString.wordClass + "*)[^>]*?(/?)" + PyString.spaceClass + "*>")

    /// `_has_unclosed_xml_tags`.
    public static func hasUnclosedTags(_ input: String) -> Bool {
        let text = PyString.scalars(input)
        guard text.contains("<") else { return false }

        // an incomplete tag at the end: a "<" followed by "/" or a letter (or nothing yet) with no ">"
        let lastOpen = PyString.rfind(text, ["<"])
        let lastClose = PyString.rfind(text, [">"])
        if lastOpen > lastClose {
            let next = PyString.slice(text, lastOpen + 1, lastOpen + 2)
            if next.isEmpty || next == ["/"] || PyString.isAlpha(next[0]) { return true }
        }

        // unbalanced open and close pairs
        var depth = 0
        for match in tagRE.finditer(input) {
            let isClosing = match.group(1) == "/"
            let isSelfClosing = match.group(3) == "/"
            if isSelfClosing {
                continue
            } else if isClosing {
                // a closing tag whose opener is not in this text must not cancel a later opening tag
                depth = max(depth - 1, 0)
            } else {
                depth += 1
            }
        }
        return depth > 0
    }

    /// `_is_xml_only`.
    public static func isXMLOnly(_ text: String) -> Bool {
        guard text.unicodeScalars.contains("<") else { return false }
        return PyString.strip(tagRE.sub(text) { _ in "" }).unicodeScalars.isEmpty
    }

    /// `_clean_to_orig`: a position in the tag-stripped text as a position in the original. Tags right at the
    /// boundary go with the next sentence.
    public static func cleanToOrig(_ cleanPos: Int, _ tagSpans: [(Int, Int)]) -> Int {
        var orig = cleanPos
        for (tagStart, tagEnd) in tagSpans {
            if tagStart < orig {
                orig += tagEnd - tagStart
            } else {
                break
            }
        }
        return orig
    }

    /// `_xml_wrap_tokenizer`: tags are taken out before tokenizing, the offsets are mapped back, and sentences
    /// with unclosed or tag-only content are merged forward. Upstream falls back to the whole text when the
    /// inner code raises; nothing here can raise.
    public static func wrapTokenizer(_ tokenize: @escaping TokenizeFunction) -> TokenizeFunction {
        { input in
            let text = PyString.scalars(input)
            let matches = tagRE.finditer(input)
            let tagSpans = matches.map { ($0.start, $0.end) }
            if tagSpans.isEmpty { return tokenize(input) }

            let cleanInput = tagRE.sub(input) { _ in "" }
            let cleanText = PyString.scalars(cleanInput)
            if PyString.strip(cleanText).isEmpty {
                return PyString.strip(text).isEmpty ? .spans([]) : .spans([TokenSpan(input, 0, text.count)])
            }

            let rawTokens = tokenize(cleanInput)
            if rawTokens.count == 0 { return .spans([]) }

            // the clean-text end offsets; without offsets they are found from the tokens' text
            var cleanEnds: [Int]
            switch rawTokens {
            case .spans(let spans):
                cleanEnds = spans.map(\.end)
            case .plain(let list):
                var pos = 0
                cleanEnds = []
                for token in list {
                    let tok = PyString.scalars(token)
                    let idx = PyString.find(cleanText, tok, from: pos)
                    pos = (idx >= 0 ? idx : pos) + tok.count
                    cleanEnds.append(pos)
                }
            }

            // back to original positions, rebuilding the sentences
            var result: [TokenSpan] = []
            var start = 0
            for cleanEnd in cleanEnds {
                let origEnd = cleanToOrig(cleanEnd, tagSpans)
                let sentence = PyString.strip(PyString.slice(text, start, origEnd))
                if !sentence.isEmpty {
                    result.append(TokenSpan(PyString.string(sentence), start, origEnd))
                }
                start = origEnd
            }
            if start < text.count {
                let sentence = PyString.strip(PyString.slice(text, start))
                if !sentence.isEmpty {
                    result.append(TokenSpan(PyString.string(sentence), start, text.count))
                }
            }

            // merge sentences with unclosed tags or tag-only content
            if !result.isEmpty {
                var merged = [result[0]]
                for span in result.dropFirst() {
                    let previous = merged[merged.count - 1]
                    if hasUnclosedTags(previous.text) || isXMLOnly(previous.text) {
                        merged[merged.count - 1] = TokenSpan(PyString.string(PyString.strip(PyString.slice(text, previous.start, span.end))),
                                                             previous.start, span.end)
                    } else {
                        merged.append(span)
                    }
                }
                result = merged
            }
            return .spans(result)
        }
    }
}
