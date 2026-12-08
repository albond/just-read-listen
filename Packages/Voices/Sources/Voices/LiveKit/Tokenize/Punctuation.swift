// Adapted from LiveKit Agents (https://github.com/livekit/agents), Apache License 2.0; modified.
// Source: livekit-agents/livekit/agents/tokenize/tokenizer.py (PUNCTUATIONS, is_punctuation, TokenData).

import Foundation

public enum LiveKitTokenizer {
    /// `PUNCTUATIONS`, in the same order.
    public static let punctuations: [Unicode.Scalar] = [
        "!", "\"", "#", "$", "%", "&", "'", "(", ")", "*", "+", ",", "-", ".", "/", ":", ";", "<", "=", ">",
        "?", "@", "[", "\\", "]", "^", "_", "`", "{", "|", "}", "~", "±", "—", "‘", "’", "“", "”", "…",
    ]

    private static let punctuationSet = Set(punctuations)

    /// `is_punctuation(c)`: in `PUNCTUATIONS`, or a Unicode punctuation category (`P*`). The categories come
    /// from the system's Unicode tables, which may be a newer Unicode version than Python's `unicodedata`.
    public static func isPunctuation(_ c: Unicode.Scalar) -> Bool {
        punctuationSet.contains(c) || PyString.isPunctuationCategory(c)
    }

    /// `utils.shortuuid(prefix)`: the prefix and the first 12 hex digits of a random UUID, in lower case.
    public static func shortUUID(_ prefix: String = "") -> String {
        prefix + String(UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased().prefix(12))
    }
}

/// `TokenData`: one token a stream gives out, and the segment it belongs to.
public struct TokenData: Sendable, Hashable {
    public var segmentID: String
    public var token: String

    public init(segmentID: String = "", token: String = "") {
        self.segmentID = segmentID
        self.token = token
    }
}

/// A token and where it is in the text, in code points: `tuple[str, int, int]`.
public struct TokenSpan: Sendable, Hashable, CustomStringConvertible {
    public var text: String
    public var start: Int
    public var end: Int

    public init(_ text: String, _ start: Int, _ end: Int) {
        self.text = text
        self.start = start
        self.end = end
    }

    public var description: String { "(\(PyString.repr(text)), \(start), \(end))" }
}

/// What a tokenize function returns: `list[str] | list[tuple[str, int, int]]`.
public enum Tokens: Sendable, Hashable {
    case plain([String])
    case spans([TokenSpan])

    public var count: Int {
        switch self {
        case .plain(let a): a.count
        case .spans(let a): a.count
        }
    }

    public var texts: [String] {
        switch self {
        case .plain(let a): a
        case .spans(let a): a.map(\.text)
        }
    }
}

public typealias TokenizeFunction = @Sendable (String) -> Tokens

/// `tokenizer.SentenceTokenizer`.
public protocol SentenceTokenizer: Sendable {
    func tokenize(_ text: String, language: String?) -> [String]
    func stream(language: String?) -> BufferedTokenStream
}

/// `tokenizer.WordTokenizer`.
public protocol WordTokenizer: Sendable {
    func tokenize(_ text: String, language: String?) -> [String]
    func stream(language: String?) -> BufferedTokenStream
}

public extension WordTokenizer {
    /// `format_words(words)`.
    func formatWords(_ words: [String]) -> String { words.joined(separator: " ") }
}
