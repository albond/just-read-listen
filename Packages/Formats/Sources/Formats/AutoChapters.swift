import Foundation
import ReaderCore

/// A chapter of an opened file together with its text.
struct Piece {
    var title: String
    var blocks: [Block]
    /// The app cut or named this chapter (see `ChapterInfo.automatic`).
    var automatic: Bool
    /// The app made up the title (see `ChapterInfo.madeUpTitle`).
    var madeUpTitle: Bool

    init(title: String, blocks: [Block], automatic: Bool, madeUpTitle: Bool? = nil) {
        self.title = title
        self.blocks = blocks
        self.automatic = automatic
        self.madeUpTitle = madeUpTitle ?? automatic
    }
}

enum AutoChapters {
    /// Names the parts `AutoContents.split` made of one chapter. A part that starts at a heading is called
    /// by it, the text before the first heading by `lead`, and an even part "Part n", counting on from
    /// `counter` so the parts of a whole book are numbered through. `even` says whether these are even
    /// parts; left out, they are when none of them has a title. `madeUp` is true for a title the text does
    /// not have: "Part n", and `lead` unless `ownLead` says it is the book's own title for this text.
    static func named(_ parts: [(title: String, blocks: [Block])], lead: String, ownLead: Bool = false, counter: inout Int,
                      even: Bool? = nil) -> [(title: String, blocks: [Block], madeUp: Bool)] {
        let even = even ?? parts.allSatisfy { $0.title.isEmpty }
        return parts.enumerated().map { index, part in
            if !part.title.isEmpty { return (part.title, part.blocks, false) }
            if even {
                counter += 1
                return ("Part \(counter)", part.blocks, true)
            }
            return index == 0 ? (lead, part.blocks, !ownLead) : ("", part.blocks, true)
        }
    }

    /// Front matter such as a cover, a title page or a copyright notice holds less text than this.
    static let frontMatter = 3_000

    static func length(of blocks: [Block]) -> Int { blocks.reduce(0) { $0 + $1.plainText.count } }

    /// Which of the chapters with these lengths hold the whole text of the book: the one chapter longer
    /// than `AutoContents.longChapter` when every other one is no more than front matter. Real chapters
    /// of a short book, two or three of them long, are never "alone".
    static func alone(_ lengths: [Int]) -> Int? {
        guard let long = lengths.firstIndex(where: { $0 > AutoContents.longChapter }) else { return nil }
        for (index, length) in lengths.enumerated() where index != long && length > frontMatter { return nil }
        return long
    }

    /// Cuts one chapter of an EPUB or FB2 file by the reader's `rule`, or when it holds the whole text (see `alone`).
    /// `nil` when it stays one chapter. `byLanguage` and `language` are passed on to `AutoContents.split`.
    static func split(_ blocks: [Block], rule: SplitRule?, alone: Bool, lead: String, ownLead: Bool = false,
                      joins: Bool = false, byLanguage: Bool = false, language: String? = nil, counter: inout Int) -> [Piece]? {
        let chosen: SplitRule
        switch rule {
        case .original:
            return nil
        case .headings, .size:
            chosen = rule ?? .automatic
        case .automatic, nil:
            guard alone else { return nil }
            chosen = .automatic
        }
        let parts = AutoContents.split(blocks, rule: chosen, joinsHeadingLines: joins, byLanguage: byLanguage, language: language)
        guard parts.count > 1 else { return nil }
        return named(parts, lead: lead, ownLead: ownLead, counter: &counter).map {
            Piece(title: $0.title, blocks: $0.blocks, automatic: true, madeUpTitle: $0.madeUp)
        }
    }
}
