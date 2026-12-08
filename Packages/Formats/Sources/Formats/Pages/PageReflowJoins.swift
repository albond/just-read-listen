import Foundation
import ReaderCore

/// Join rules of the adapted view: how a page's line-wrapped text becomes running text, and how a block
/// continues over a page break.
public enum PageReflowJoin {
    /// How a flowing block meets its continuation on the next page with text.
    public enum Across: Hashable, Sendable {
        /// A space between them: the sentence goes on.
        case space
        /// Nothing between them: a script without spaces, or a hyphen kept ("Anglo-" + "Saxon").
        case none
        /// The word is joined: the page-end hyphen is dropped ("beau-" + "tiful").
        case word
    }

    /// The characters that end a sentence, before any closing quotes or brackets.
    static let terminators: Set<Character> = [".", "!", "?", "…", "。", "！", "？", "‼", "⁇", "⁈", "⁉", "؟", "۔", "।", "॥"]
    /// Closing quotes and brackets that may follow the end of a sentence.
    static let closers: Set<Character> = ["\"", "'", "”", "’", "»", "›", ")", "]", "}", "」", "』", "）", "】", "〉", "》", "“", "‘", "«"]

    /// The text ends a sentence: its last character, past closing quotes and brackets, is a full stop, a question or
    /// an exclamation mark, or an ellipsis. Empty text ends nothing.
    public static func endsSentence(_ text: some StringProtocol) -> Bool {
        var last: Character?
        for character in text.reversed() {
            if character.isWhitespace || closers.contains(character) { continue }
            last = character
            break
        }
        guard let last else { return false }
        return terminators.contains(last)
    }

    // The hyphen and dash rules are `LineEndJoin`'s (ReaderCore): the voice and the search join over a page break by the
    // same rules (`PageBreakJoin`).
    static func isHyphen(_ character: Character) -> Bool { LineEndJoin.isHyphen(character) }
    static func isDash(_ character: Character) -> Bool { LineEndJoin.isDash(character) }
    static func endsWithWordHyphen(_ line: some StringProtocol) -> Bool { LineEndJoin.endsWithWordHyphen(line) }
    static func continuesWord(_ next: some StringProtocol) -> Bool { LineEndJoin.continuesWord(next) }
    static func dropsHyphen(_ line: some StringProtocol, before next: some StringProtocol) -> Bool {
        LineEndJoin.dropsHyphen(line, before: next)
    }
    static func joinsClose(_ before: Character?, _ after: Character?, previous: Character?) -> Bool {
        LineEndJoin.joinsClose(before, after, previous: previous)
    }

    /// How a flowing block whose visible text ends with `end` meets the continuation whose visible text starts with
    /// `start`.
    public static func across(_ end: some StringProtocol, _ start: some StringProtocol) -> Across {
        if dropsHyphen(end, before: start) { return .word }
        let tail = end.reversed().drop(while: \.isWhitespace)
        let head = start.first(where: { !$0.isWhitespace })
        return joinsClose(tail.first, head, previous: tail.dropFirst().first) ? .none : .space
    }

    /// The text of runs as the reader sets it and the voice reads it, by the rules above.
    public static func setText(_ runs: [TextRun]) -> String {
        var out = ""
        var droppedHyphen = false
        for (index, run) in runs.enumerated() {
            switch run.role {
            case .hidden?:
                continue
            case .wrapHyphen?:
                droppedHyphen = true
            case .wrap?:
                // The wrap ends the block when no visible text follows it.
                let rest = runs[(index + 1)...].first { $0.role == nil && !$0.text.isEmpty }
                guard let rest else { continue }
                if droppedHyphen {
                    droppedHyphen = false
                    continue
                }
                let tail = out.reversed().drop(while: \.isWhitespace)
                if tail.first == nil { continue }
                if !joinsClose(tail.first, rest.text.first(where: { !$0.isWhitespace }), previous: tail.dropFirst().first) {
                    out.append(" ")
                }
            default:
                droppedHyphen = false
                out += run.text
            }
        }
        return out
    }
}
