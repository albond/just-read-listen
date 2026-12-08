import Foundation

/// Tells a real series ("Harbour Tales", book 3) from a collection a file names as its series: a list the book was
/// put in ("The BBC's 100 Greatest British Novels (2015)", number 11), a publisher's line ("Penguin Classics") or an
/// award. A collection's number is no volume of the book, so the reader and the shelf leave it out.
public enum SeriesName {
    /// Whether `name`, with the book's `number` in it, is a collection rather than a series.
    public static func isCollection(_ name: String, number: Double?) -> Bool {
        let text = name.lowercased()
        let words = text.split { !$0.isLetter && !$0.isNumber }.map(String.init)
        guard !words.isEmpty else { return false }
        // A year in brackets dates a list: "(2015)", "[1999]".
        if text.range(of: #"[\(\[]\s*(1[5-9]|20)\d\d\s*[\)\]]"#, options: .regularExpression) != nil { return true }
        if words.contains(where: listWords.contains) { return true }
        if words.contains(where: { word in listStems.contains { word.hasPrefix($0) } }) { return true }
        // A library names a publisher's line when it leads the name ("Бібліотека всесвітньої літератури"); further on
        // it is a series' own word ("The Invisible Library" as "Die unsichtbare Bibliothek", "Невидима бібліотека").
        if let first = words.first, libraryStems.contains(where: { first.hasPrefix($0) }) { return true }
        let spaced = " " + words.joined(separator: " ") + " "
        if listPhrases.contains(where: { spaced.contains(" \($0) ") }) { return true }
        // "Top 10".
        if text.range(of: #"\btop\s*\d+"#, options: .regularExpression) != nil { return true }
        // "100 Novels", "1001 Books You Must Read": a count of the books in a list.
        if text.range(of: #"\b\d{2,4}\s+(\p{L}+\s+){0,2}(books|novels|works|stories|poems|classics|titles)\b"#,
                      options: .regularExpression) != nil { return true }
        // A trilogy has no book 11.
        if let number, let count = statedCount(words), number > Double(count) { return true }
        return false
    }

    /// Words that only a list, a line of a publisher or an award is named with.
    static let listWords: Set<String> = [
        "best", "greatest", "classics", "award", "awards", "prize", "prizes", "winner", "winners", "nominee",
        "nominees", "bestseller", "bestsellers", "masterpieces", "collection", "collections", "anthology", "anthologies",
        "list", "lists", "essential", "essentials", "canon", "picks",
        // German, French, Spanish, Italian, Portuguese.
        "besten", "klassiker", "sammlung", "classiques", "meilleurs", "clásicos", "mejores", "colección", "classici",
        "migliori", "collana", "clássicos", "melhores", "coleção",
    ]

    /// The beginnings of such words in languages that inflect them: Russian and Ukrainian.
    static let listStems = [
        "лучш", "величайш", "великих", "шедевр", "классик", "класик", "коллекц", "колекці", "бестселлер", "бестселер",
        "антолог", "найкращ", "преми", "премі", "лауреат",
    ]

    /// A library in the languages above but English ("Library Wars" is a series): a collection only as the first
    /// word of the name.
    static let libraryStems = ["bibliothek", "bibliothèque", "biblioteca", "библиотек", "бібліотек"]

    /// Phrases of several words that name a list.
    static let listPhrases = ["before you die", "big read", "reading list", "book club", "must read"]

    /// How many books a series says it has by its name: a trilogy three.
    static func statedCount(_ words: [String]) -> Int? {
        for word in words {
            for (stem, count) in countStems where word.hasPrefix(stem) { return count }
        }
        return nil
    }

    static let countStems: [(String, Int)] = [
        ("duology", 2), ("dilogy", 2), ("дилоги", 2), ("дилогі", 2), ("trilog", 3), ("трилоги", 3), ("трилогі", 3),
        ("tetralog", 4), ("quartet", 4), ("тетралоги", 4), ("тетралогі", 4), ("quintet", 5), ("pentalog", 5),
        ("пенталоги", 5), ("пенталогі", 5),
    ]
}
