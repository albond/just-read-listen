// Adapted from LiveKit Agents (https://github.com/livekit/agents), Apache License 2.0; modified.
// Source: livekit-agents/livekit/agents/tokenize/_basic_word.py and basic.py (WordTokenizer, split_words).

import Foundation

/// `_basic_word.split_words`. Positions are code points.
public enum BasicWord {
    /// `_CJK_CLAUSE_PUNCTUATION`: full-width clause and sentence punctuation.
    static let cjkClausePunctuation: Set<Unicode.Scalar> = ["，", "。", "！", "？", "；", "：", "、"]

    /// `_CJK_SCRIPTS`: ideographs and kana.
    static func isCJKScript(_ c: Unicode.Scalar) -> Bool {
        switch c.value {
        case 0x3040...0x30FF, 0x3400...0x4DBF, 0x4E00...0x9FFF: true
        default: false
        }
    }

    /// `_CHAR_BASED_CODES`: CJK scripts and Thai, each character a word with `split_character`.
    static func isCharacterBased(_ c: Unicode.Scalar) -> Bool {
        isCJKScript(c) || (0x0E00...0x0E7F).contains(c.value)
    }

    /// `_CJK_TEXT`: CJK scripts, CJK symbols and punctuation, compatibility ideographs, Hangul syllables,
    /// halfwidth and fullwidth forms.
    static func isCJKText(_ c: Unicode.Scalar) -> Bool {
        if isCJKScript(c) { return true }
        switch c.value {
        case 0x3000...0x303F, 0xF900...0xFAFF, 0xAC00...0xD7AF, 0xFF00...0xFFEF: return true
        default: return false
        }
    }

    public static func split(_ input: String, ignorePunctuation: Bool = true, splitCharacter: Bool = false,
                             retainFormat: Bool = false, splitCJKClauses: Bool = false) -> [TokenSpan] {
        let text = PyString.scalars(input)
        var words: [TokenSpan] = []

        func addCurrentWord(_ start: Int, _ end: Int) {
            var word = PyString.slice(text, start, end)
            if ignorePunctuation && !word.isEmpty {
                word = word.filter { !LiveKitTokenizer.isPunctuation($0) }
            }
            if !word.isEmpty {
                words.append(TokenSpan(PyString.string(word), start, end))
            }
        }

        var wordStart = 0
        for (pos, char) in text.enumerated() {
            if PyString.isSpace(char) {
                if retainFormat && PyString.strip(PyString.slice(text, wordStart, pos)).isEmpty {
                    continue
                }
                // reached whitespace, commit the current word
                addCurrentWord(wordStart, pos)
                wordStart = retainFormat ? pos : pos + 1
            } else if splitCharacter && isCharacterBased(char) {
                if wordStart < pos {
                    addCurrentWord(wordStart, pos)
                }
                // the character is a word of its own
                addCurrentWord(pos, pos + 1)
                wordStart = pos + 1
            } else if splitCJKClauses
                        && cjkClausePunctuation.contains(char)
                        && pos > 0
                        && isCJKText(text[pos - 1])
                        // a "，" or "：" inside a full-width number like １，０００ or １０：３０
                        && !((char == "，" || char == "：") && PyString.isDigit(text[pos - 1])) {
                // commit the word with its punctuation
                addCurrentWord(wordStart, pos + 1)
                wordStart = pos + 1
            }
        }
        // the last word, if there is one
        addCurrentWord(wordStart, text.count)
        return words
    }
}

/// `basic.WordTokenizer`.
public struct BasicWordTokenizer: WordTokenizer {
    public var ignorePunctuation: Bool
    public var splitCharacter: Bool
    public var retainFormat: Bool

    public init(ignorePunctuation: Bool = true, splitCharacter: Bool = false, retainFormat: Bool = false) {
        self.ignorePunctuation = ignorePunctuation
        self.splitCharacter = splitCharacter
        self.retainFormat = retainFormat
    }

    public func tokenize(_ text: String, language: String? = nil) -> [String] {
        BasicWord.split(text, ignorePunctuation: ignorePunctuation, splitCharacter: splitCharacter,
                        retainFormat: retainFormat, splitCJKClauses: true).map(\.text)
    }

    public func stream(language: String? = nil) -> BufferedTokenStream {
        let ignore = ignorePunctuation, character = splitCharacter, retain = retainFormat
        // a CJK reply has no spaces, so a word stream would otherwise hold all of it until the end
        return BufferedTokenStream(tokenize: {
            .spans(BasicWord.split($0, ignorePunctuation: ignore, splitCharacter: character, retainFormat: retain, splitCJKClauses: true))
        }, minTokenLength: 1, minContextLength: 1)
    }

    /// `basic.split_words(text, ignore_punctuation, split_character)`: without CJK clause splitting.
    public static func splitWords(_ text: String, ignorePunctuation: Bool = true, splitCharacter: Bool = false) -> [TokenSpan] {
        BasicWord.split(text, ignorePunctuation: ignorePunctuation, splitCharacter: splitCharacter)
    }
}
