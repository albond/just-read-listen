// Adapted from LiveKit Agents (https://github.com/livekit/agents), Apache License 2.0; modified.
// Source: livekit-agents/livekit/agents/tokenize/_basic_paragraph.py and basic.py (tokenize_paragraphs).

import Foundation

/// `_basic_paragraph.split_paragraphs`: paragraphs are split on one or more blank lines. Positions are code
/// points.
public enum BasicParagraph {
    private static let blankLines = PyRegex(#"\n"# + PyString.spaceClass + #"*\n"#)

    public static func split(_ input: String) -> [TokenSpan] {
        let text = PyString.scalars(input)
        let splits = blankLines.finditer(input)
        var paragraphs: [TokenSpan] = []
        var start = 0

        // no splits: a single paragraph
        if splits.isEmpty {
            let stripped = PyString.strip(text)
            if stripped.isEmpty { return paragraphs }
            let startIndex = PyString.find(text, stripped)
            return [TokenSpan(PyString.string(stripped), startIndex, startIndex + stripped.count)]
        }

        for split in splits {
            let end = split.start
            let piece = PyString.slice(text, start, end)
            let paragraph = PyString.strip(piece)
            if !paragraph.isEmpty {
                let paraStart = start + PyString.find(piece, paragraph)
                paragraphs.append(TokenSpan(PyString.string(paragraph), paraStart, paraStart + paragraph.count))
            }
            start = split.end
        }

        let rest = PyString.slice(text, start)
        let last = PyString.strip(rest)
        if !last.isEmpty {
            let paraStart = start + PyString.find(rest, last)
            paragraphs.append(TokenSpan(PyString.string(last), paraStart, paraStart + last.count))
        }
        return paragraphs
    }

    /// `basic.tokenize_paragraphs(text)`.
    public static func tokenize(_ text: String) -> [String] { split(text).map(\.text) }
}
