// Adapted from LiveKit Agents (https://github.com/livekit/agents), Apache License 2.0; modified.
// Source: livekit-agents/livekit/agents/tokenize/_basic_sent.py and basic.py (SentenceTokenizer).

import Foundation

/// `_basic_sent.split_sentences`: the rule-based sentence splitter. Positions are code points.
public enum BasicSentence {
    private static let s = PyString.spaceClass
    private static let alphabets = "([A-Za-z])"
    private static let prefixes = "(Mr|St|Mrs|Ms|Dr)[.]"
    private static let suffixes = "(Inc|Ltd|Jr|Sr|Co)"
    private static let starters = "(Mr|Mrs|Ms|Dr|Prof|Capt|Cpt|Lt|He\(s)|She\(s)|It\(s)|They\(s)|Their\(s)|Our\(s)|We\(s)|But\(s)|However\(s)|That\(s)|This\(s)|Wherever)"
    private static let acronyms = "([A-Z][.][A-Z][.](?:[A-Z][.])?)"
    private static let websites = "[.](com|net|org|io|gov|edu|me)"
    private static let digits = "[0-9]"
    private static let multipleDots = #"\.{2,}"#

    private static let prefixesRE = PyRegex(prefixes)
    private static let websitesRE = PyRegex(websites)
    private static let innerDotRE = PyRegex("(?<=" + digits + #")\.(?="# + digits + ")")
    private static let multipleDotsRE = PyRegex(multipleDots)
    private static let singleLetterRE = PyRegex(s + alphabets + "[.] ")
    private static let acronymStarterRE = PyRegex(acronyms + " " + starters)
    private static let threeLettersRE = PyRegex(alphabets + "[.]" + alphabets + "[.]" + alphabets + "[.]")
    private static let twoLettersRE = PyRegex(alphabets + "[.]" + alphabets + "[.]")
    private static let suffixStarterRE = PyRegex(" " + suffixes + "[.] " + starters)
    private static let suffixRE = PyRegex(" " + suffixes + "[.]")
    private static let spaceLetterRE = PyRegex(" " + alphabets + "[.]")
    private static let quotedStopRE = PyRegex(#"(?<![.!?。！？؟۔।॥])([.!?。！？؟۔।॥]+)(["”])"#)
    private static let stopRE = PyRegex(#"(?<![.!?。！？؟۔।॥])([.!?。！？؟۔।॥]+)(?!["”.!?。！？؟۔।॥])"#)

    /// The text may not contain "<prd>" or "<stop>".
    public static func split(_ input: String, minSentenceLength: Int = 20, retainFormat: Bool = false) -> [TokenSpan] {
        typealias T = PyRegex.TemplatePart
        var text = input
        if retainFormat {
            text = PyString.replace(text, "\n", "<nel><stop>")
        } else {
            text = PyString.replace(text, "\n", " ")
        }

        text = prefixesRE.sub(text, template: [T.group(1), .text("<prd>")])
        text = websitesRE.sub(text, template: [.text("<prd>"), .group(1)])
        // a number can hold several dot-separated groups ("1.2.3", "192.168.1.1"), and re.sub skips
        // overlapping matches, so every inner dot is protected by lookaround
        text = innerDotRE.sub(text, template: [.text("<prd>")])
        text = multipleDotsRE.sub(text) { String(repeating: "<prd>", count: PyString.len($0.group(0))) }
        if PyString.contains(PyString.scalars(text), PyString.scalars("Ph.D")) {
            text = PyString.replace(text, "Ph.D.", "Ph<prd>D<prd>")
        }
        text = singleLetterRE.sub(text, template: [.text(" "), .group(1), .text("<prd> ")])
        text = acronymStarterRE.sub(text, template: [.group(1), .text("<stop> "), .group(2)])
        text = threeLettersRE.sub(text, template: [.group(1), .text("<prd>"), .group(2), .text("<prd>"), .group(3), .text("<prd>")])
        text = twoLettersRE.sub(text, template: [.group(1), .text("<prd>"), .group(2), .text("<prd>")])
        text = suffixStarterRE.sub(text, template: [.text(" "), .group(1), .text("<stop> "), .group(2)])
        text = suffixRE.sub(text, template: [.text(" "), .group(1), .text("<prd>")])
        text = spaceLetterRE.sub(text, template: [.text(" "), .group(1), .text("<prd>")])

        // the end of a sentence (also Arabic "؟", Urdu "۔" and the dandas "।" "॥"); a run like "?!" ends one
        // sentence, and the lookbehind starts a match only at the start of a run
        text = quotedStopRE.sub(text, template: [.group(1), .group(2), .text("<stop>")])
        text = stopRE.sub(text, template: [.group(1), .text("<stop>")])

        text = PyString.replace(text, "<prd>", ".")

        if retainFormat {
            text = PyString.replace(text, "<nel>", "\n")
        }
        var scalars = PyString.scalars(text)
        let stop = PyString.scalars("<stop>")
        let pieces = PyString.split(scalars, stop)
        scalars = PyString.replace(scalars, stop, [])

        var sentences: [TokenSpan] = []
        var buff: [Unicode.Scalar] = []
        var startPos = 0
        var endPos = 0
        let prePad: [Unicode.Scalar] = retainFormat ? [] : [" "]
        for piece in pieces {
            let sentence = retainFormat ? piece : PyString.strip(piece)
            if sentence.isEmpty {
                // as in the original, a skipped piece's length is not added to the end position
                continue
            }
            buff += prePad + sentence
            endPos += piece.count
            if buff.count > minSentenceLength {
                sentences.append(TokenSpan(PyString.string(buff[prePad.count...]), startPos, endPos))
                startPos = endPos
                buff = []
            }
        }
        if !buff.isEmpty {
            sentences.append(TokenSpan(PyString.string(buff[prePad.count...]), startPos, scalars.count))
        }
        return sentences
    }
}

/// `basic.SentenceTokenizer`: rule based; only English is really tested upstream.
public struct BasicSentenceTokenizer: SentenceTokenizer {
    public var language: String
    public var minSentenceLength: Int
    public var streamContextLength: Int
    public var retainFormat: Bool

    public init(language: String = "english", minSentenceLength: Int = 20, streamContextLength: Int = 10, retainFormat: Bool = false) {
        self.language = language
        self.minSentenceLength = minSentenceLength
        self.streamContextLength = streamContextLength
        self.retainFormat = retainFormat
    }

    public func tokenize(_ text: String, language: String? = nil) -> [String] {
        BasicSentence.split(text, minSentenceLength: minSentenceLength, retainFormat: retainFormat).map(\.text)
    }

    public func stream(language: String? = nil) -> BufferedTokenStream {
        let min = minSentenceLength
        let retain = retainFormat
        return BufferedTokenStream(tokenize: { .spans(BasicSentence.split($0, minSentenceLength: min, retainFormat: retain)) },
                                   minTokenLength: minSentenceLength, minContextLength: streamContextLength)
    }
}
