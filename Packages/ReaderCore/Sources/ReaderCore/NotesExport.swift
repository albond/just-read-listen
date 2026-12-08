import Foundation

public extension ReadingPosition {
    /// True when this place comes before `other` in the book.
    func precedes(_ other: ReadingPosition) -> Bool {
        (chapter, block, offset ?? 0) < (other.chapter, other.block, other.offset ?? 0)
    }
}

public extension Highlight {
    /// The words of the passage as they read, without the invisible hyphens a book may put inside words.
    var shownText: String { text.replacingOccurrences(of: "\u{AD}", with: "") }
}

/// The highlights and notes of a book as one Markdown file: the book's title and author, then every passage in
/// the order of the book under the title of its chapter, each with its note.
public enum NotesExport {
    public static func markdown(title: String, author: String, highlights: [Highlight]) -> String {
        let name = title.split(whereSeparator: \.isNewline).joined(separator: " ").trimmingCharacters(in: .whitespaces)
        var out = "# \(escaped(name.isEmpty ? "Book" : name))\n"
        if !author.isEmpty { out += "\n\(author)\n" }
        var chapter: Int?
        for mark in highlights.sorted(by: { $0.position.precedes($1.position) }) {
            if mark.chapter != chapter {
                chapter = mark.chapter
                let name = mark.position.chapterTitle.trimmingCharacters(in: .whitespacesAndNewlines)
                out += "\n## \(name.isEmpty ? "Chapter \(mark.chapter + 1)" : name)\n"
            }
            let lines = mark.shownText.split(whereSeparator: \.isNewline).map { "> \(escaped(String($0)))" }
            out += "\n" + lines.joined(separator: "  \n") + "\n"
            if mark.hasNote {
                // Each line of the note keeps its break, and nothing in it is read as Markdown.
                let note = mark.note.trimmingCharacters(in: .whitespacesAndNewlines).split(whereSeparator: \.isNewline)
                    .map { escaped(String($0)) }
                out += "\n" + note.joined(separator: "  \n") + "\n"
            }
        }
        return out
    }

    /// A line with the characters Markdown would read as formatting made plain: marks at the start that would
    /// begin a heading, a quote or a list, and the ones inside that would begin emphasis, code or a link.
    static func escaped(_ line: String) -> String {
        var text = ""
        for character in line {
            if "\\*_`[]<".contains(character) { text.append("\\") }
            text.append(character)
        }
        let trimmed = text.drop { $0 == " " }
        let lead = text.prefix(text.count - trimmed.count)
        if let first = trimmed.first, "#>-+".contains(first) { return lead + "\\" + trimmed }
        // "12. " or "3) " would start a numbered list.
        let digits = trimmed.prefix { $0.isNumber }
        if !digits.isEmpty, let after = trimmed.dropFirst(digits.count).first, after == "." || after == ")" {
            return lead + digits + "\\" + trimmed.dropFirst(digits.count)
        }
        return text
    }

    /// A file name for the export, without characters a file system refuses.
    public static func fileName(title: String) -> String {
        let clean = title.components(separatedBy: CharacterSet(charactersIn: "/\\:?%*|\"<>")).joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return "\(clean.isEmpty ? "Book" : clean) highlights.md"
    }
}
